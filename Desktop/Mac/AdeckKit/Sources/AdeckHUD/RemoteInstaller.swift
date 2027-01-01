import AdeckCore
import Foundation

struct RemoteInstallResult: Sendable {
    let ok: Bool
    let message: String
}

private struct RemoteCommandResult: Sendable {
    let stdout: String
    let stderr: String
    let exitCode: Int32

    var ok: Bool { exitCode == 0 }
}

enum RemoteInstaller {
    private static let remoteHookVersion = "0.4.0"
    private static let remoteOpencodePluginVersion = "v4"

    static func installAll(
        host: RemoteHost,
        remoteSocketPath: String,
        controlSocketPath: String? = nil
    ) async -> RemoteInstallResult {
        guard let source = remoteHookSource() else {
            return RemoteInstallResult(ok: false, message: L10n.shared["remote_hook_resource_missing"])
        }
        guard let opencodePlugin = remoteOpencodePluginSource() else {
            return RemoteInstallResult(ok: false, message: L10n.shared["remote_opencode_resource_missing"])
        }

        let upload = await uploadRemoteHook(source: source, host: host, controlSocketPath: controlSocketPath)
        guard upload.ok else {
            return RemoteInstallResult(
                ok: false,
                message: L10n.shared["remote_upload_failed"]
                    .replacingOccurrences(of: "%@", with: upload.stderrSummary)
            )
        }

        let uploadOpencode = await uploadRemoteOpencodePlugin(
            source: opencodePlugin,
            host: host,
            remoteSocketPath: remoteSocketPath,
            controlSocketPath: controlSocketPath
        )
        guard uploadOpencode.ok else {
            return RemoteInstallResult(
                ok: false,
                message: L10n.shared["remote_opencode_upload_failed"]
                    .replacingOccurrences(of: "%@", with: uploadOpencode.stderrSummary)
            )
        }

        let configure = await configureRemoteHooks(
            host: host,
            remoteSocketPath: remoteSocketPath,
            controlSocketPath: controlSocketPath
        )
        guard configure.ok else {
            return RemoteInstallResult(
                ok: false,
                message: L10n.shared["remote_install_failed"]
                    .replacingOccurrences(of: "%@", with: configure.stderrSummary)
            )
        }

        let summary = configure.stdoutSummary.isEmpty
            ? L10n.shared["remote_hooks_installed"]
            : localizedInstallSummary(configure.stdoutSummary)
        return RemoteInstallResult(ok: true, message: summary)
    }

    static func uninstallAll(
        host: RemoteHost,
        controlSocketPath: String? = nil
    ) async -> RemoteInstallResult {
        let py = uninstallRemoteHooksScript()
        let encoded = Data(py.utf8).base64EncodedString()
        let inner = "echo '\(encoded)' | base64 -d | python3"
        let command = "\"${SHELL:-/bin/bash}\" -lc \"\(inner)\""
        let result = await runSSH(
            host: host,
            command: command,
            timeout: 25,
            controlSocketPath: controlSocketPath
        )
        guard result.ok else {
            return RemoteInstallResult(ok: false, message: result.stderrSummary)
        }
        return RemoteInstallResult(
            ok: true,
            message: result.stdoutSummary.isEmpty ? L10n.shared["remote_hooks_uninstalled"] : result.stdoutSummary
        )
    }

    static func diagnose(
        host: RemoteHost,
        controlSocketPath: String? = nil
    ) async -> RemoteInstallResult {
        let cmd = """
        /bin/sh -c 'echo "host=$(hostname 2>/dev/null || uname -n)"; echo "uid=$(id -u 2>/dev/null)"; echo "shell=${SHELL:-unknown}"; if command -v python3 >/dev/null 2>&1; then echo "python3=$(python3 --version 2>&1)"; else echo "python3=missing"; fi; if [ -x "$HOME/.adeck/adeck-remote-hook.py" ]; then echo "hook=$(python3 "$HOME/.adeck/adeck-remote-hook.py" --version 2>/dev/null || echo present)"; else echo "hook=not_installed"; fi; found=""; for c in claude codex cursor-agent agent gemini agy opencode copilot kimi kiro qodercli traecli hermes auggie goose crush amp aider; do command -v "$c" >/dev/null 2>&1 && found="$found $c"; done; echo "clis=${found# }"'
        """
        let result = await runSSH(
            host: host,
            command: cmd,
            timeout: 12,
            controlSocketPath: controlSocketPath
        )
        if result.ok {
            return RemoteInstallResult(ok: true, message: result.stdoutSummary)
        }
        return RemoteInstallResult(ok: false, message: result.stderrSummary)
    }

    private static func localizedInstallSummary(_ summary: String) -> String {
        summary
            .split(whereSeparator: \.isNewline)
            .map { localizedInstallStatus(String($0)) }
            .joined(separator: "\n")
    }

    private static func localizedInstallStatus(_ status: String) -> String {
        let mappings: [(suffix: String, key: String)] = [
            (" config unreadable", "remote_hook_status_config_unreadable"),
            (" plugin missing", "remote_hook_status_plugin_missing"),
            (" read failed", "remote_hook_status_read_failed"),
            (" skipped", "remote_hook_status_skipped"),
            (" ok", "remote_hook_status_ok"),
        ]
        for mapping in mappings where status.hasSuffix(mapping.suffix) {
            let name = String(status.dropLast(mapping.suffix.count))
            return L10n.shared[mapping.key].replacingOccurrences(of: "%@", with: name)
        }
        return status
    }

    /// Probe the remote user's UID and return a per-user socket path so that multiple
    /// OS users on a shared host don't collide on a single `/tmp/adeck.sock` (#193).
    /// Falls back to the legacy shared path when the probe fails (older / restricted host).
    static func prepareRemoteSocketPath(
        host: RemoteHost,
        controlSocketPath: String? = nil
    ) async -> String {
        // `id -u` is a bare external command, so it returns the remote uid identically
        // under any login shell (bash / zsh / fish / csh). A fancier `$(...)` pipeline
        // would break under non-POSIX login shells like fish and silently fall back.
        let probe = await runSSH(host: host, command: "id -u", timeout: 8, controlSocketPath: controlSocketPath)
        let uid = probe.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if probe.ok, !uid.isEmpty, uid.allSatisfy({ $0.isNumber }) {
            return SocketPath.remoteSocketPath(uid: uid)
        }
        return host.remoteSocketPath
    }

    /// Dynamically opens a reverse Unix-socket tunnel (`-R <remote>:<local>`) on
    /// an already-running OpenSSH ControlMaster socket so bridge injection takes
    /// effect immediately on the current interactive SSH tab without reconnecting.
    static func activateControlSocketReverseForward(
        host: RemoteHost,
        remoteSocketPath: String,
        localSocketPath: String,
        controlSocketPath: String
    ) async -> Bool {
        guard !controlSocketPath.isEmpty,
              !remoteSocketPath.isEmpty,
              !localSocketPath.isEmpty,
              !host.sshTarget.isEmpty else { return false }
        let quotedRemote = "'\(remoteSocketPath.replacingOccurrences(of: "'", with: "'\\''"))'"
        _ = await runSSH(
            host: host,
            command: "rm -f -- \(quotedRemote)",
            timeout: 8,
            controlSocketPath: controlSocketPath
        )
        let result = await runSSHControlCommand(
            host: host,
            controlCommand: "forward",
            remoteSocketPath: remoteSocketPath,
            localSocketPath: localSocketPath,
            controlSocketPath: controlSocketPath
        )
        return result.ok
    }

    /// Cancels a previously opened reverse Unix-socket tunnel on an active
    /// ControlMaster socket when the user removes the remote bridge.
    static func cancelControlSocketReverseForward(
        host: RemoteHost,
        remoteSocketPath: String,
        localSocketPath: String,
        controlSocketPath: String
    ) async {
        guard !controlSocketPath.isEmpty,
              !remoteSocketPath.isEmpty,
              !localSocketPath.isEmpty,
              !host.sshTarget.isEmpty else { return }
        _ = await runSSHControlCommand(
            host: host,
            controlCommand: "cancel",
            remoteSocketPath: remoteSocketPath,
            localSocketPath: localSocketPath,
            controlSocketPath: controlSocketPath
        )
    }

    private static func runSSHControlCommand(
        host: RemoteHost,
        controlCommand: String,
        remoteSocketPath: String,
        localSocketPath: String,
        controlSocketPath: String
    ) async -> RemoteCommandResult {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            var args: [String] = [
                "-o", "BatchMode=yes",
                "-o", "ControlMaster=no",
                "-o", "ControlPath=\(controlSocketPath)",
                "-O", controlCommand,
                "-R", "\(remoteSocketPath):\(localSocketPath)",
            ]
            if let port = host.port {
                args += ["-p", String(port)]
            }
            args.append(host.sshTarget)
            process.arguments = args

            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr
            process.standardInput = FileHandle.nullDevice

            do {
                try process.run()
            } catch {
                continuation.resume(returning: RemoteCommandResult(stdout: "", stderr: error.localizedDescription, exitCode: -1))
                return
            }

            let timeoutTask = Task.detached {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                if process.isRunning {
                    process.terminate()
                }
            }

            Task.detached {
                process.waitUntilExit()
                timeoutTask.cancel()
                let outData = stdout.fileHandleForReading.readDataToEndOfFile()
                let errData = stderr.fileHandleForReading.readDataToEndOfFile()
                let out = String(data: outData, encoding: .utf8) ?? ""
                let err = String(data: errData, encoding: .utf8) ?? ""
                continuation.resume(returning: RemoteCommandResult(stdout: out, stderr: err, exitCode: process.terminationStatus))
            }
        }
    }

    private static func remoteHookSource() -> String? {
        if let url = Bundle.appModule.url(forResource: "adeck-remote-hook", withExtension: "py", subdirectory: "Resources"),
           let src = try? String(contentsOf: url) {
            return src
        }
        if let url = Bundle.appModule.url(forResource: "adeck-remote-hook", withExtension: "py"),
           let src = try? String(contentsOf: url) {
            return src
        }
        return nil
    }

    private static func remoteOpencodePluginSource() -> String? {
        if let url = Bundle.appModule.url(forResource: "adeck-opencode-remote", withExtension: "js", subdirectory: "Resources"),
           let src = try? String(contentsOf: url) {
            return src
        }
        if let url = Bundle.appModule.url(forResource: "adeck-opencode-remote", withExtension: "js"),
           let src = try? String(contentsOf: url) {
            return src
        }
        return nil
    }

    private static func uploadRemoteHook(
        source: String,
        host: RemoteHost,
        controlSocketPath: String? = nil
    ) async -> RemoteCommandResult {
        let encoded = Data(source.utf8).base64EncodedString()
        let py = """
import base64, os, pathlib

target = pathlib.Path.home() / ".adeck" / "adeck-remote-hook.py"
target.parent.mkdir(parents=True, exist_ok=True)
target.write_bytes(base64.b64decode('''\(encoded)'''))
os.chmod(target, 0o755)
print(target)
"""
        return await runSSH(
            host: host,
            command: "python3 - <<'PY'\n\(py)\nPY",
            timeout: 25,
            controlSocketPath: controlSocketPath
        )
    }

    private static func uploadRemoteOpencodePlugin(
        source: String,
        host: RemoteHost,
        remoteSocketPath: String,
        controlSocketPath: String? = nil
    ) async -> RemoteCommandResult {
        let configuredSource = remoteOpencodePluginForInstall(source: source, host: host, remoteSocketPath: remoteSocketPath)
        let encoded = Data(configuredSource.utf8).base64EncodedString()
        let py = """
import base64, os, pathlib

target = pathlib.Path.home() / ".adeck" / "adeck-opencode-remote.js"
target.parent.mkdir(parents=True, exist_ok=True)
target.write_bytes(base64.b64decode('''\(encoded)'''))
os.chmod(target, 0o644)
print(target)
"""
        return await runSSH(
            host: host,
            command: "python3 - <<'PY'\n\(py)\nPY",
            timeout: 25,
            controlSocketPath: controlSocketPath
        )
    }

    private static func configureRemoteHooks(
        host: RemoteHost,
        remoteSocketPath: String,
        controlSocketPath: String? = nil
    ) async -> RemoteCommandResult {
        let py = configureRemoteHooksScript(host: host, remoteSocketPath: remoteSocketPath)
        // Run via the remote user's login shell so ~/.zprofile / ~/.bash_profile etc. are
        // sourced — that's how $CODEX_HOME (and similar) reach a non-interactive ssh session.
        // base64 keeps the script intact regardless of shell quoting.
        let encoded = Data(py.utf8).base64EncodedString()
        let inner = "echo '\(encoded)' | base64 -d | python3"
        let command = "\"${SHELL:-/bin/bash}\" -lc \"\(inner)\""
        return await runSSH(
            host: host,
            command: command,
            timeout: 30,
            controlSocketPath: controlSocketPath
        )
    }

    static func configureRemoteHooksScript(
        host: RemoteHost,
        remoteSocketPath: String? = nil,
        customCLIs: [CLIConfig] = ConfigInstaller.customCLIs()
    ) -> String {
        let hostId = pythonStringLiteral(host.id)
        let hostName = pythonStringLiteral(host.name)
        let version = pythonStringLiteral(remoteHookVersion)
        let opencodePluginVersion = pythonStringLiteral(remoteOpencodePluginVersion)
        let socketPath = pythonStringLiteral(remoteSocketPath ?? host.remoteSocketPath)
        let customCLIsLiteral = remoteCustomCLIsLiteral(customCLIs)
        return """
import json
import pathlib
import shutil
import os
import re

home = pathlib.Path.home()
hook_path = home / ".adeck" / "adeck-remote-hook.py"
host_id = \(hostId)
host_name = \(hostName)
version = \(version)
opencode_plugin_version = \(opencodePluginVersion)
socket_path = \(socketPath)
custom_clis = \(customCLIsLiteral)

def _codex_home():
    raw = (os.environ.get("CODEX_HOME") or "").strip()
    if not raw:
        return home / ".codex"
    expanded = os.path.expanduser(raw)
    return pathlib.Path(expanded)

def ensure_json(path):
    if path.exists():
        try:
            return json.loads(path.read_text())
        except Exception:
            return {}
    return {}

def strip_json_comments(text):
    out = []
    i = 0
    in_string = False
    escaped = False
    while i < len(text):
        ch = text[i]
        nxt = text[i + 1] if i + 1 < len(text) else ""
        if in_string:
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\\\":
                escaped = True
            elif ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue
        if ch == "/" and nxt == "/":
            i += 2
            while i < len(text) and text[i] != "\\n":
                i += 1
            continue
        if ch == "/" and nxt == "*":
            i += 2
            while i + 1 < len(text) and not (text[i] == "*" and text[i + 1] == "/"):
                i += 1
            i += 2
            continue
        out.append(ch)
        i += 1
    return "".join(out)

def ensure_jsonc_object(path):
    if path.exists():
        try:
            data = json.loads(strip_json_comments(path.read_text()))
            return data if isinstance(data, dict) else None
        except Exception:
            return None
    return {}

def write_json(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\\n")

def write_text_atomic(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(text, encoding="utf-8")
    tmp.replace(path)

def write_opencode_config(path, data):
    write_json(path, data)

def command_for(source):
    return f"ADECK_HOOK_SOCKET_PATH={socket_path} ADECK_REMOTE_HOST_ID={json.dumps(host_id)} ADECK_REMOTE_HOST_NAME={json.dumps(host_name)} ADECK_HOOK_SOURCE={source} python3 ~/.adeck/adeck-remote-hook.py"

def remove_our_hooks(hooks):
    for event in list(hooks.keys()):
        entries = hooks.get(event)
        if not isinstance(entries, list):
            continue
        next_entries = []
        for entry in entries:
            if not isinstance(entry, dict):
                next_entries.append(entry)
                continue
            commands = []
            if isinstance(entry.get("hooks"), list):
                commands.extend([h.get("command", "") for h in entry["hooks"] if isinstance(h, dict)])
            if isinstance(entry.get("command"), str):
                commands.append(entry["command"])
            if isinstance(entry.get("bash"), str):
                commands.append(entry["bash"])
            if any("adeck-remote-hook.py" in c for c in commands):
                continue
            next_entries.append(entry)
        if next_entries:
            hooks[event] = next_entries
        else:
            hooks.pop(event, None)

TRAECLI_EVENTS = [
    ("SessionStart", 5),
    ("SessionEnd", 5),
    ("UserPromptSubmit", 5),
    ("PreToolUse", 5),
    ("PostToolUse", 5),
    ("PostToolUseFailure", 5),
    ("PermissionRequest", 86400),
    ("Notification", 86400),
    ("SubagentStart", 5),
    ("SubagentStop", 5),
    ("Stop", 5),
    ("PreCompact", 5),
    ("PostCompact", 5),
]

def _is_traecli_toml_hook_group_header(trimmed):
    import re
    return re.match(r"^\\[\\[hooks\\.[A-Za-z0-9_]+\\]\\]$", trimmed) is not None

def _is_traecli_toml_non_hook_table_header(trimmed):
    if not trimmed.startswith("["):
        return False
    if trimmed.startswith("[[hooks.") or trimmed.startswith("[hooks."):
        return False
    return trimmed.startswith("[[") or trimmed.startswith("[")

def _normalize_hook_cmd(c):
    s = " ".join((c or "").strip().split())
    if not s:
        return s
    if s.startswith('"'):
        end = s.find('"', 1)
        if end != -1:
            first = s[1:end]
            rest = s[end+1:].strip()
            s = first + (" " + rest if rest else "")
    parts = s.split(" ", 1)
    first = parts[0]
    rest = parts[1] if len(parts) > 1 else ""
    if first.startswith("~/"):
        first = str(home) + "/" + first[2:]
    return first + (" " + rest if rest else "")

def _remove_managed_traecli_hooks(contents):
    import re
    normalized = contents.replace("\\r\\n", "\\n")
    lines = normalized.split("\\n")
    result = []
    i = 0
    cmd = command_for("traecli")
    while i < len(lines):
        trimmed = lines[i].strip()
        if _is_traecli_toml_hook_group_header(trimmed):
            block = [lines[i]]
            j = i + 1
            while j < len(lines):
                nxt = lines[j].strip()
                if _is_traecli_toml_hook_group_header(nxt) or _is_traecli_toml_non_hook_table_header(nxt):
                    break
                block.append(lines[j])
                j += 1
            block_text = "\\n".join(block)
            if "adeck-remote-hook.py" in block_text or _normalize_hook_cmd(cmd) in _normalize_hook_cmd(block_text):
                i = j
                continue
            result.extend(block)
            i = j
            continue
        result.append(lines[i])
        i += 1
    while len(result) >= 2 and all(not x.strip() for x in result[-2:]):
        result.pop()
    out = "\\n".join(result)
    if out and not out.endswith("\\n"):
        out += "\\n"
    return out

def _ensure_traecli_toml_hooks_feature(contents):
    import re
    if re.search(r"(?m)^\\s*hooks\\s*=\\s*true\\s*(#.*)?$", contents):
        return contents
    if re.search(r"(?m)^\\s*hooks\\s*=\\s*false\\s*(#.*)?$", contents):
        return re.sub(r"(?m)^\\s*hooks\\s*=\\s*false\\s*(#.*)?$", "hooks = true", contents, count=1)
    lines = contents.split("\\n")
    for i, line in enumerate(lines):
        if line.strip() == "[features]":
            lines.insert(i + 1, "hooks = true")
            return "\\n".join(lines)
    if lines and lines[-1] != "":
        lines.append("")
    lines.append("[features]")
    lines.append("hooks = true")
    return "\\n".join(lines)

def _merge_traecli_hooks(contents, cmd):
    cleaned = _ensure_traecli_toml_hooks_feature(_remove_managed_traecli_hooks(contents))
    toml_cmd = json.dumps(cmd, ensure_ascii=False)
    blocks = []
    for event, timeout in TRAECLI_EVENTS:
        block = f"[[hooks.{event}]]\\n[[hooks.{event}.hooks]]\\ntype = \\"command\\"\\ncommand = {toml_cmd}"
        if timeout >= 86400:
            block += f"\\ntimeout = {timeout}"
        blocks.append(block)
    while cleaned.endswith("\\n\\n"):
        cleaned = cleaned[:-1]
    if cleaned and not cleaned.endswith("\\n"):
        cleaned += "\\n"
    if cleaned:
        cleaned += "\\n"
    cleaned += "\\n\\n".join(blocks)
    if not cleaned.endswith("\\n"):
        cleaned += "\\n"
    return cleaned

def append_hook_entries(hooks, event, entries):
    existing = hooks.get(event)
    if not isinstance(existing, list):
        existing = []
    hooks[event] = existing + entries

def install_claude_like(root_dir, binary_names, source_name, display_name):
    if not root_dir.exists() and not any(shutil.which(b) is not None for b in binary_names):
        return f"{display_name} skipped"

    settings_path = root_dir / "settings.json"
    data = ensure_json(settings_path)
    hooks = data.get("hooks") or {}
    remove_our_hooks(hooks)

    cmd = command_for(source_name)
    without_matcher = [{"hooks": [{"type": "command", "command": cmd, "timeout": 60}]}]
    with_matcher = [{"matcher": "*", "hooks": [{"type": "command", "command": cmd, "timeout": 60}]}]
    with_long_timeout = [{"matcher": "*", "hooks": [{"type": "command", "command": cmd, "timeout": 86400}]}]
    precompact = [
        {"matcher": "auto", "hooks": [{"type": "command", "command": cmd, "timeout": 60}]},
        {"matcher": "manual", "hooks": [{"type": "command", "command": cmd, "timeout": 60}]},
    ]
    append_hook_entries(hooks, "UserPromptSubmit", without_matcher)
    append_hook_entries(hooks, "PreToolUse", with_matcher)
    append_hook_entries(hooks, "PostToolUse", with_matcher)
    append_hook_entries(hooks, "PostToolUseFailure", with_matcher)
    append_hook_entries(hooks, "SubagentStart", with_matcher)
    append_hook_entries(hooks, "SubagentStop", with_matcher)
    append_hook_entries(hooks, "PermissionRequest", with_long_timeout)
    append_hook_entries(hooks, "Notification", with_matcher)
    append_hook_entries(hooks, "Stop", without_matcher)
    append_hook_entries(hooks, "SessionStart", without_matcher)
    append_hook_entries(hooks, "SessionEnd", without_matcher)
    append_hook_entries(hooks, "PreCompact", precompact)
    data["hooks"] = hooks
    write_json(settings_path, data)
    return f"{display_name} ok"

def install_claude():
    return install_claude_like(home / ".claude", ["claude"], "claude", "Claude")

def install_qoder():
    return install_claude_like(home / ".qoder", ["qodercli", "qoder"], "qoder-cli", "Qoder")

def install_cursor():
    cursor_root = home / ".cursor"
    if not cursor_root.exists() and shutil.which("cursor-agent") is None and shutil.which("agent") is None:
        return "Cursor skipped"

    hooks_path = cursor_root / "hooks.json"
    data = ensure_json(hooks_path)
    if not isinstance(data, dict):
        data = {}
    data.setdefault("version", 1)
    hooks = data.get("hooks") or {}
    remove_our_hooks(hooks)

    cmd = command_for("cursor-cli")
    cursor_events = [
        "beforeSubmitPrompt",
        "beforeShellExecution",
        "afterShellExecution",
        "beforeReadFile",
        "afterFileEdit",
        "beforeMCPExecution",
        "afterMCPExecution",
        "afterAgentResponse",
        "postToolUseFailure",
        "subagentStart",
        "subagentStop",
        "preCompact",
        "stop",
    ]
    for ev in cursor_events:
        append_hook_entries(hooks, ev, [{"command": cmd}])
    data["hooks"] = hooks
    # Cursor CLI strips `//` and `/*` comments with naive regexes before JSON.parse,
    # so unescaped `https://...` or `/*` inside other hook entries corrupts hooks.json.
    import re
    serialized = json.dumps(data, indent=2, sort_keys=True)
    serialized = serialized.replace("/*", "\\\\u002f*")
    serialized = re.sub(r"/(?=/)|(?<=/)/", r"\\/", serialized)
    hooks_path.parent.mkdir(parents=True, exist_ok=True)
    hooks_path.write_text(serialized + "\\n")
    return "Cursor ok"

def install_gemini():
    gemini_root = home / ".gemini"
    if not gemini_root.exists() and shutil.which("gemini") is None:
        return "Gemini skipped"

    settings_path = gemini_root / "settings.json"
    data = ensure_json(settings_path)
    hooks = data.get("hooks") or {}
    remove_our_hooks(hooks)

    cmd = command_for("gemini")
    for ev, timeout_ms, matcher in [
        ("SessionStart", 10000, None),
        ("SessionEnd", 10000, None),
        ("BeforeTool", 10000, ".*"),
        ("AfterTool", 10000, ".*"),
        ("BeforeAgent", 10000, None),
        ("AfterAgent", 10000, None),
        ("Notification", 10000, ".*"),
        ("PreCompress", 10000, ".*"),
    ]:
        ev_cmd = f"{cmd} --event {ev}"
        entry = {"hooks": [{"type": "command", "command": ev_cmd, "timeout": timeout_ms}]}
        if matcher:
            entry["matcher"] = matcher
        append_hook_entries(hooks, ev, [entry])
    data["hooks"] = hooks
    write_json(settings_path, data)
    return "Gemini ok"

def install_antigravity():
    agy_config_dir = home / ".gemini" / "config"
    agy_cli_dir = home / ".gemini" / "antigravity-cli"
    if not agy_config_dir.exists() and not agy_cli_dir.exists() and shutil.which("agy") is None:
        return "Antigravity skipped"

    hooks_path = agy_config_dir / "hooks.json"
    data = ensure_json(hooks_path)
    hooks = data.get("adeck") or {}
    remove_our_hooks(hooks)

    base_cmd = command_for("google-antigravity")
    for ev in ("SessionStart", "PreInvocation", "PostInvocation", "Stop"):
        cmd = f"{base_cmd} --event {ev}"
        append_hook_entries(hooks, ev, [{"type": "command", "command": cmd, "timeout": 5}])
    for ev in ("PreToolUse", "PostToolUse"):
        cmd = f"{base_cmd} --event {ev}"
        append_hook_entries(hooks, ev, [{"matcher": "*", "hooks": [{"type": "command", "command": cmd, "timeout": 5}]}])
    data["adeck"] = hooks
    write_json(hooks_path, data)
    return "Antigravity ok"

def install_copilot():
    copilot_root = home / ".copilot"
    if not copilot_root.exists() and shutil.which("copilot") is None:
        return "Copilot skipped"

    hooks_path = copilot_root / "hooks" / "adeck.json"
    cmd = command_for("copilot")
    data = {
        "version": 1,
        "hooks": {
            ev: [{"type": "command", "bash": cmd, "timeoutSec": 60}]
            for ev in ("sessionStart", "sessionEnd", "userPromptSubmitted", "preToolUse", "postToolUse", "agentStop", "errorOccurred")
        },
    }
    write_json(hooks_path, data)
    return "Copilot ok"

# Hermes (Nous Research) is NOT a Claude Code fork. It reads shell hooks from
# ~/.hermes/config.yaml under a `hooks:` MAP keyed by snake_case event names whose
# values are lists of { command, timeout }. settings.json is never parsed (#226).
HERMES_EVENTS = [
    ("pre_tool_call", 5),
    ("post_tool_call", 5),
    ("pre_llm_call", 5),
    ("post_llm_call", 5),
    ("on_session_start", 5),
    ("on_session_end", 5),
    ("subagent_stop", 5),
]

def _parse_yaml_scalar(raw):
    raw = raw.strip()
    if raw.startswith("'") and raw.endswith("'") and len(raw) >= 2:
        return raw[1:-1].replace("''", "'")
    if raw.startswith('"') and raw.endswith('"') and len(raw) >= 2:
        inner = raw[1:-1]
        bs = chr(92)
        return inner.replace(bs + bs, bs).replace(bs + '"', '"')
    return raw

def _merge_hermes_hooks(contents, cmd):
    # Event-key-aware merge for Hermes' nested `hooks:` MAP. We parse the existing
    # map into an ordered {event: [item-blocks]} structure, drop our prior managed
    # entries (matched by command), prepend a fresh managed entry under each of our
    # status events, then re-emit a single `hooks:` block. This is idempotent and
    # never produces duplicate event keys (#226).
    normalized = contents.replace("\\r\\n", "\\n")
    lines = normalized.split("\\n")
    target_cmd = _normalize_hook_cmd(cmd)

    def _is_top_level_key(line):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            return False
        if line != stripped:
            return False
        return ":" in stripped

    # Locate a top-level `hooks:` mapping key (empty scalar or block-mapping).
    hooks_index = None
    for i, line in enumerate(lines):
        stripped = line.strip()
        if line != stripped:
            continue
        if stripped == "hooks:" or stripped.startswith("hooks:"):
            tail = stripped[len("hooks:"):].split("#", 1)[0].strip()
            if tail in ("", "{}", "null", "~"):
                hooks_index = i
                break

    # Ordered list of (event, [item_blocks]); item_block is a list of raw lines
    # for one `- ...` list entry, re-indented to 4 spaces on emit.
    order = []
    events = {}

    def _ensure_event(ev):
        if ev not in events:
            events[ev] = []
            order.append(ev)

    head_lines = []
    tail_lines = []
    if hooks_index is not None:
        head_lines = lines[:hooks_index]
        j = hooks_index + 1
        current_event = None
        while j < len(lines):
            line = lines[j]
            stripped = line.strip()
            if stripped and _is_top_level_key(line):
                break  # left the hooks: block
            if stripped == "" or stripped.startswith("#"):
                j += 1
                continue
            indent = len(line) - len(line.lstrip(" "))
            # An event sub-key like "  pre_tool_call:".
            if not stripped.startswith("- ") and stripped.endswith(":") and indent >= 1:
                current_event = stripped[:-1].strip()
                _ensure_event(current_event)
                j += 1
                continue
            # A list item under the current event.
            if stripped.startswith("- ") and current_event is not None:
                item_indent = indent
                k = j + 1
                while k < len(lines):
                    nxt = lines[k]
                    nxt_stripped = nxt.strip()
                    nxt_indent = len(nxt) - len(nxt.lstrip(" "))
                    if nxt_stripped == "":
                        k += 1
                        continue
                    if nxt_indent <= item_indent:
                        break
                    k += 1
                raw_block = [bl for bl in lines[j:k] if bl.strip() != ""]
                cmd_value = None
                for bl in raw_block:
                    bstr = bl.strip()
                    key = bstr[2:].strip() if bstr.startswith("- ") else bstr
                    if key.startswith("command:"):
                        cmd_value = _parse_yaml_scalar(key.split(":", 1)[1])
                        break
                # Re-indent the user item to a canonical 4-space list indent so it
                # composes with our managed entries (avoids mixed-indent YAML).
                base = min(len(bl) - len(bl.lstrip(" ")) for bl in raw_block)
                block = []
                for bl in raw_block:
                    cur = len(bl) - len(bl.lstrip(" "))
                    block.append(" " * (4 + (cur - base)) + bl.lstrip(" "))
                # Drop our prior managed entries; keep user entries.
                if not (cmd_value is not None and _normalize_hook_cmd(cmd_value) == target_cmd):
                    events[current_event].append(block)
                j = k
                continue
            j += 1
        tail_lines = lines[j:]
    else:
        head_lines = list(lines)
        while head_lines and head_lines[-1] == "":
            head_lines.pop()

    # Prepend our managed entry under each status event.
    escaped = cmd.replace("'", "''")
    for (event, timeout) in HERMES_EVENTS:
        _ensure_event(event)
        managed_item = [
            f"    - command: '{escaped}'",
            f"      timeout: {timeout}",
        ]
        events[event].insert(0, managed_item)

    out = list(head_lines)
    if out and out[-1].strip() != "":
        out.append("")
    out.append("hooks:")
    for event in order:
        out.append(f"  {event}:")
        for block in events[event]:
            out.extend(block)
    out.extend(tail_lines)

    merged = "\\n".join(out)
    if not merged.endswith("\\n"):
        merged += "\\n"
    return merged

def install_hermes():
    hermes_root = home / ".hermes"
    if not hermes_root.exists() and shutil.which("hermes") is None:
        return "Hermes skipped"

    config_path = hermes_root / "config.yaml"
    try:
        original = config_path.read_text(encoding="utf-8") if config_path.exists() else ""
    except Exception:
        return "Hermes read failed"
    cmd = command_for("hermes")
    merged = _merge_hermes_hooks(original, cmd)
    write_text_atomic(config_path, merged)
    return "Hermes ok"

def ensure_toml_codex_hooks(path):
    content = path.read_text() if path.exists() else ""
    current_hooks_pattern = r"(?m)^\\s*hooks\\s*=\\s*(true|false)\\s*(#.*)?$"
    hooks_true_pattern = r"(?m)^\\s*hooks\\s*=\\s*true\\s*(#.*)?$"
    hooks_false_pattern = r"(?m)^\\s*hooks\\s*=\\s*false\\s*(#.*)?$"
    legacy_hooks_pattern = r"(?m)^\\s*codex_hooks\\s*=\\s*(true|false)\\s*(#.*)?$"
    has_current_hooks = re.search(current_hooks_pattern, content) is not None
    had_legacy_hooks = re.search(legacy_hooks_pattern, content) is not None
    if re.search(legacy_hooks_pattern, content):
        replacement = "" if has_current_hooks else "hooks = true"
        content = re.sub(legacy_hooks_pattern, replacement, content)
    if re.search(hooks_true_pattern, content):
        if had_legacy_hooks:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content.rstrip() + "\\n")
        return
    if re.search(hooks_false_pattern, content):
        content = re.sub(hooks_false_pattern, "hooks = true", content)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content.rstrip() + "\\n")
        return
    lines = content.splitlines()
    try:
        idx = next(i for i, line in enumerate(lines) if line.strip() == "[features]")
        lines.insert(idx + 1, "hooks = true")
    except StopIteration:
        if lines and lines[-1].strip():
            lines.append("")
        lines.extend(["[features]", "hooks = true"])
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\\n".join(lines).rstrip() + "\\n")

def install_codex():
    codex_root = _codex_home()
    if not codex_root.exists() and shutil.which("codex") is None:
        return "Codex skipped"

    hooks_path = codex_root / "hooks.json"
    data = ensure_json(hooks_path)
    hooks = data.get("hooks") or {}
    remove_our_hooks(hooks)

    cmd = command_for("codex")
    for ev, timeout in [
        ("SessionStart", 60),
        ("SessionEnd", 60),
        ("UserPromptSubmit", 60),
        ("PreToolUse", 60),
        ("PostToolUse", 60),
        ("PostToolUseFailure", 60),
        ("PermissionRequest", 86400),
        ("Notification", 60),
        ("PreCompact", 60),
        ("Stop", 60),
    ]:
        append_hook_entries(hooks, ev, [{"hooks": [{"type": "command", "command": cmd, "timeout": timeout}]}])
    data["hooks"] = hooks
    write_json(hooks_path, data)
    ensure_toml_codex_hooks(codex_root / "config.toml")
    return "Codex ok"

def install_auggie():
    augment_root = home / ".augment"
    if not augment_root.exists() and shutil.which("auggie") is None:
        return "Auggie skipped"
    settings_path = augment_root / "settings.json"
    data = ensure_json(settings_path)
    hooks = data.get("hooks") or {}
    remove_our_hooks(hooks)
    cmd = command_for("auggie")
    for ev in ("SessionStart", "UserPromptSubmit", "Stop", "SessionEnd"):
        append_hook_entries(hooks, ev, [{"hooks": [{"type": "command", "command": f"{cmd} --event {ev}", "timeout": 5000}]}])
    for ev in ("PreToolUse", "PostToolUse"):
        append_hook_entries(hooks, ev, [{"matcher": ".*", "hooks": [{"type": "command", "command": f"{cmd} --event {ev}", "timeout": 5000}]}])
    data["hooks"] = hooks
    write_json(settings_path, data)
    return "Auggie ok"

def install_goose():
    goose_root = home / ".config" / "goose"
    if not goose_root.exists() and shutil.which("goose") is None:
        return "Goose skipped"
    hooks_path = home / ".agents" / "plugins" / "adeck" / "hooks" / "hooks.json"
    data = ensure_json(hooks_path)
    hooks = data.get("hooks") or {}
    remove_our_hooks(hooks)
    cmd = command_for("goose")
    for ev in ("SessionStart", "Stop"):
        append_hook_entries(hooks, ev, [{"hooks": [{"type": "command", "command": f"{cmd} --event {ev}"}]}])
    for ev in ("PreToolUse", "PostToolUse"):
        append_hook_entries(hooks, ev, [{"matcher": ".*", "hooks": [{"type": "command", "command": f"{cmd} --event {ev}"}]}])
    data["hooks"] = hooks
    write_json(hooks_path, data)
    return "Goose ok"

def install_crush():
    crush_root = home / ".config" / "crush"
    if not crush_root.exists() and shutil.which("crush") is None:
        return "Crush skipped"
    config_path = crush_root / "crush.json"
    data = ensure_json(config_path)
    hooks = data.get("hooks") or {}
    remove_our_hooks(hooks)
    cmd = command_for("crush")
    append_hook_entries(hooks, "PreToolUse", [{"name": "adeck", "command": f"{cmd} --event PreToolUse", "timeout": 5, "on_error": "allow"}])
    append_hook_entries(hooks, "PostToolUse", [{"name": "adeck", "command": f"{cmd} --event PostToolUse", "timeout": 5}])
    append_hook_entries(hooks, "Stop", [{"name": "adeck", "command": f"{cmd} --event Stop", "timeout": 5}])
    data["hooks"] = hooks
    write_json(config_path, data)
    return "Crush ok"

def install_codebuddy():
    codebuddy_root = home / ".codebuddy"
    if not codebuddy_root.exists() and shutil.which("codebuddy") is None:
        return "CodeBuddy skipped"

    settings_path = codebuddy_root / "settings.json"
    data = ensure_json(settings_path)
    hooks = data.get("hooks") or {}
    remove_our_hooks(hooks)

    cmd = command_for("codebuddy")
    without_matcher = [{"hooks": [{"type": "command", "command": cmd, "timeout": 60}]}]
    with_matcher = [{"matcher": "*", "hooks": [{"type": "command", "command": cmd, "timeout": 60}]}]
    with_long_timeout = [{"matcher": "*", "hooks": [{"type": "command", "command": cmd, "timeout": 86400}]}]
    precompact = [
        {"matcher": "auto", "hooks": [{"type": "command", "command": cmd, "timeout": 60}]},
        {"matcher": "manual", "hooks": [{"type": "command", "command": cmd, "timeout": 60}]},
    ]
    hooks["UserPromptSubmit"] = without_matcher
    hooks["PermissionRequest"] = with_long_timeout
    hooks["Notification"] = with_matcher
    hooks["Stop"] = without_matcher
    hooks["SessionStart"] = without_matcher
    hooks["SessionEnd"] = without_matcher
    hooks["PreCompact"] = precompact
    data["hooks"] = hooks
    write_json(settings_path, data)
    return "CodeBuddy ok"

def install_traecli():
    traecli_root = home / ".trae"
    if not traecli_root.exists() and shutil.which("traecli") is None and shutil.which("traex") is None:
        return "Traecli skipped"

    # Modern traex/traecli reads Codex-style hooks from traecli.toml (not legacy YAML).
    config_path = traecli_root / "traecli.toml"
    try:
        original = config_path.read_text(encoding="utf-8") if config_path.exists() else ""
    except Exception:
        return "Traecli read failed"
    cmd = command_for("traecli")
    merged = _merge_traecli_hooks(original, cmd)
    write_text_atomic(config_path, merged)
    return "Traecli ok"

def install_opencode():
    opencode_root = home / ".config" / "opencode"
    if not opencode_root.exists() and shutil.which("opencode") is None:
        return "OpenCode skipped"

    plugin_path = home / ".adeck" / "adeck-opencode-remote.js"
    if not plugin_path.exists():
        return "OpenCode plugin missing"

    target_path = opencode_root / "opencode.jsonc"
    if not target_path.exists():
        target_path = opencode_root / "opencode.json"
    data = ensure_jsonc_object(target_path)
    if data is None:
        return "OpenCode config unreadable"

    plugin_ref = "file://" + str(plugin_path)
    plugins = data.get("plugin")
    if not isinstance(plugins, list):
        plugins = []
    plugins = [
        p for p in plugins
        if not (isinstance(p, str) and "adeck-opencode-remote" in p)
    ]
    plugins.append(plugin_ref)
    data["plugin"] = plugins
    data.setdefault("$schema", "https://opencode.ai/config.json")
    write_opencode_config(target_path, data)

    legacy_path = opencode_root / "config.json"
    if legacy_path.exists():
        legacy = ensure_jsonc_object(legacy_path)
        if isinstance(legacy, dict) and isinstance(legacy.get("plugin"), list):
            cleaned = [p for p in legacy["plugin"] if not (isinstance(p, str) and "adeck-opencode-remote" in p)]
            if cleaned != legacy["plugin"]:
                if cleaned:
                    legacy["plugin"] = cleaned
                else:
                    legacy.pop("plugin", None)
                write_opencode_config(legacy_path, legacy)
    return "OpenCode ok"

def install_custom():
    results = []
    for cli in custom_clis:
        source = cli["source"]
        config_path = home / cli["config_path"]
        if not config_path.parent.exists() and shutil.which(source) is None:
            results.append(cli["name"] + " skipped")
            continue
        data = ensure_json(config_path)
        if not isinstance(data, dict):
            data = {}
        hooks = data.get(cli["config_key"])
        if not isinstance(hooks, dict):
            hooks = {}
        remove_our_hooks(hooks)
        cmd = command_for(source)
        for ev in cli["events"]:
            event = ev[0]
            timeout = ev[1]
            if cli["format"] == "claude":
                hooks[event] = [{"matcher": "*", "hooks": [{"type": "command", "command": cmd, "timeout": timeout}]}]
            else:
                hooks[event] = [{"hooks": [{"type": "command", "command": cmd, "timeout": timeout}]}]
        data[cli["config_key"]] = hooks
        write_json(config_path, data)
        results.append(cli["name"] + " ok")
    return results

parts = [
    install_claude(),
    install_codex(),
    install_cursor(),
    install_gemini(),
    install_antigravity(),
    install_opencode(),
    install_copilot(),
    install_qoder(),
    install_hermes(),
    install_codebuddy(),
    install_traecli(),
    install_auggie(),
    install_goose(),
    install_crush(),
] + install_custom()
print(" · ".join(parts))
"""
    }

    static func uninstallRemoteHooksScript() -> String {
        """
import json
import pathlib
import os
import re

home = pathlib.Path.home()

def clean_traecli_hooks(path):
    if not path.exists():
        return
    try:
        contents = path.read_text(encoding="utf-8")
    except Exception:
        return
    normalized = contents.replace("\\r\\n", "\\n")
    lines = normalized.split("\\n")
    result = []
    changed = False
    i = 0
    while i < len(lines):
        trimmed = lines[i].strip()
        if re.match(r"^\\[\\[hooks\\.[A-Za-z0-9_]+\\]\\]$", trimmed):
            block = [lines[i]]
            j = i + 1
            while j < len(lines):
                nxt = lines[j].strip()
                if re.match(r"^\\[\\[hooks\\.[A-Za-z0-9_]+\\]\\]$", nxt) or (
                    nxt.startswith("[") and not nxt.startswith("[[hooks.") and not nxt.startswith("[hooks.")
                ):
                    break
                block.append(lines[j])
                j += 1
            if "adeck-remote-hook.py" in "\\n".join(block):
                changed = True
                i = j
                continue
            result.extend(block)
            i = j
            continue
        result.append(lines[i])
        i += 1
    if changed:
        while len(result) >= 2 and all(not x.strip() for x in result[-2:]):
            result.pop()
        out = "\\n".join(result)
        if out and not out.endswith("\\n"):
            out += "\\n"
        path.write_text(out, encoding="utf-8")

def clean_json_hooks(path, key="hooks"):
    if not path.exists():
        return
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return
    if not isinstance(data, dict):
        return
    hooks = data.get(key)
    if not isinstance(hooks, dict):
        return
    changed = False
    for event in list(hooks.keys()):
        entries = hooks.get(event)
        if not isinstance(entries, list):
            continue
        kept = []
        for entry in entries:
            if not isinstance(entry, dict):
                kept.append(entry)
                continue
            commands = []
            if isinstance(entry.get("hooks"), list):
                commands.extend([h.get("command", "") for h in entry["hooks"] if isinstance(h, dict)])
            if isinstance(entry.get("command"), str):
                commands.append(entry["command"])
            if isinstance(entry.get("bash"), str):
                commands.append(entry["bash"])
            if any("adeck-remote-hook.py" in c for c in commands):
                changed = True
                continue
            kept.append(entry)
        if kept:
            hooks[event] = kept
        else:
            hooks.pop(event, None)
    if changed:
        data[key] = hooks
        path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\\n", encoding="utf-8")

codex_raw = (os.environ.get("CODEX_HOME") or "").strip()
codex_home = pathlib.Path(os.path.expanduser(codex_raw)) if codex_raw else home / ".codex"

for path in [
    home / ".claude" / "settings.json",
    home / ".qoder" / "settings.json",
    home / ".codebuddy" / "settings.json",
    home / ".cursor" / "hooks.json",
    home / ".gemini" / "settings.json",
    codex_home / "hooks.json",
    home / ".augment" / "settings.json",
    home / ".agents" / "plugins" / "adeck" / "hooks" / "hooks.json",
    home / ".config" / "crush" / "crush.json",
]:
    clean_json_hooks(path)

clean_json_hooks(home / ".gemini" / "config" / "hooks.json", key="adeck")
clean_traecli_hooks(home / ".trae" / "traecli.toml")

copilot_file = home / ".copilot" / "hooks" / "adeck.json"
if copilot_file.exists():
    copilot_file.unlink(missing_ok=True)

for rel in [
    home / ".adeck" / "adeck-remote-hook.py",
    home / ".adeck" / "adeck-opencode-remote.js",
]:
    rel.unlink(missing_ok=True)

print("Uninstalled Adeck remote hooks")
"""
    }

    private static func runSSH(
        host: RemoteHost,
        command: String,
        timeout: TimeInterval,
        controlSocketPath: String? = nil
    ) async -> RemoteCommandResult {
        guard !host.sshTarget.isEmpty else {
            return RemoteCommandResult(stdout: "", stderr: "invalid host", exitCode: -1)
        }
        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = sshArguments(host: host, controlSocketPath: controlSocketPath) + [command]

            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr
            process.standardInput = FileHandle.nullDevice

            var env = ProcessInfo.processInfo.environment
            let trimmedAuth = host.authSocket.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedAuth.isEmpty {
                env["SSH_AUTH_SOCK"] = (trimmedAuth as NSString).expandingTildeInPath
            }
            process.environment = env

            do {
                try process.run()
            } catch {
                continuation.resume(returning: RemoteCommandResult(stdout: "", stderr: error.localizedDescription, exitCode: -1))
                return
            }

            let timeoutTask = Task.detached {
                let ns = UInt64(timeout * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
                if process.isRunning {
                    process.terminate()
                }
            }

            Task.detached {
                process.waitUntilExit()
                timeoutTask.cancel()
                let outData = stdout.fileHandleForReading.readDataToEndOfFile()
                let errData = stderr.fileHandleForReading.readDataToEndOfFile()
                let out = String(data: outData, encoding: .utf8) ?? ""
                let err = String(data: errData, encoding: .utf8) ?? ""
                continuation.resume(returning: RemoteCommandResult(stdout: out, stderr: err, exitCode: process.terminationStatus))
            }
        }
    }

    private static func sshArguments(host: RemoteHost, controlSocketPath: String? = nil) -> [String] {
        var args: [String] = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=8",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=2",
        ]
        if let controlSocketPath, !controlSocketPath.isEmpty {
            args += [
                "-o", "ControlMaster=no",
                "-o", "ControlPath=\(controlSocketPath)",
            ]
        }
        if let port = host.port {
            args += ["-p", String(port)]
        }
        let trimmedIdentity = host.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedIdentity.isEmpty {
            args += ["-i", trimmedIdentity]
        }
        args.append(host.sshTarget)
        return args
    }

    /// Serialize custom CLI configs into a Python list literal for the remote install
    /// script. Only `.claude` / `.nested` formats are emitted — their stdin carries
    /// `hook_event_name`, so the remote hook handles them with no `--event` flag.
    /// Other formats (flat/Cursor, traecli, copilot, kimi, …) are skipped remotely (#192).
    private static func remoteCustomCLIsLiteral(_ clis: [CLIConfig]) -> String {
        let supported = clis.filter { $0.format == .claude || $0.format == .nested }
        let entries = supported.map { cli -> String in
            let fmt = cli.format == .claude ? "claude" : "nested"
            let events = cli.events
                .map { "[\(pythonStringLiteral($0.0)), \($0.1)]" }
                .joined(separator: ", ")
            return "{"
                + "\"name\": \(pythonStringLiteral(cli.name)), "
                + "\"source\": \(pythonStringLiteral(cli.source)), "
                + "\"config_path\": \(pythonStringLiteral(cli.configPath)), "
                + "\"config_key\": \(pythonStringLiteral(cli.configKey)), "
                + "\"format\": \(pythonStringLiteral(fmt)), "
                + "\"events\": [\(events)]"
                + "}"
        }
        return "[\(entries.joined(separator: ", "))]"
    }

    private static func pythonStringLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }

    static func remoteOpencodePluginForInstall(source: String, host: RemoteHost, remoteSocketPath: String? = nil) -> String {
        let socketPath = remoteSocketPath ?? host.remoteSocketPath
        return source
            .replacingOccurrences(
                of: #"const SOCKET_PATH = process.env.ADECK_HOOK_SOCKET_PATH || "/tmp/adeck-hook.sock";"#,
                with: #"const SOCKET_PATH = \#(jsonStringLiteral(socketPath));"#
            )
            .replacingOccurrences(
                of: #"const REMOTE_HOST_ID = process.env.ADECK_REMOTE_HOST_ID || "";"#,
                with: #"const REMOTE_HOST_ID = \#(jsonStringLiteral(host.id));"#
            )
            .replacingOccurrences(
                of: #"const REMOTE_HOST_NAME = process.env.ADECK_REMOTE_HOST_NAME || "";"#,
                with: #"const REMOTE_HOST_NAME = \#(jsonStringLiteral(host.name));"#
            )
    }

    private static func jsonStringLiteral(_ value: String) -> String {
        let escaped = value.reduce(into: "") { result, ch in
            switch ch {
            case "\\":
                result += "\\\\"
            case "\"":
                result += "\\\""
            case "\n":
                result += "\\n"
            case "\r":
                result += "\\r"
            case "\t":
                result += "\\t"
            default:
                result.append(ch)
            }
        }
        return "\"\(escaped)\""
    }
}

private extension RemoteCommandResult {
    var stderrSummary: String {
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "unknown error" : trimmed
    }

    var stdoutSummary: String {
        stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
