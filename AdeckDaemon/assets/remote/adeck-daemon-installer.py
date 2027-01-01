#!/usr/bin/env python3
"""AdeckDaemon Remote Installer, Probe & Scoped RuntimeHome Materializer (stdlib-only).

Supports:
  --mode probe             Inspect host capabilities (uid, shell, clis, tmux, git)
  --mode install-global    Idempotently patch 11+ CLI configs for host-wide passive monitoring
  --mode uninstall-global  Cleanly remove only AdeckDaemon-owned hook entries
  --mode materialize-home  Create isolated per-(session, executor) RuntimeHome with safe
                           credential projection and scoped AdeckDaemon hooks (never mutates
                           the user's global ~/.claude / ~/.codex / ~/.cursor configs!)
"""

import argparse
import base64
import json
import os
import pathlib
import re
import shutil
import socket
import sys

MARKER = "adeck-daemon-hook.py"
CLIS = [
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
    "qodercli",
    "traecli",
    "traex",
    "hermes",
    "codebuddy",
]


def _load_json(path):
    if path.exists():
        try:
            text = path.read_text(encoding="utf-8")
            cleaned = re.sub(r"^\s*//.*$", "", text, flags=re.MULTILINE)
            data = json.loads(cleaned)
            return data if isinstance(data, dict) else {}
        except Exception:
            return {}
    return {}


def _save_json(path, data, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    try:
        os.chmod(path, mode)
    except OSError:
        pass


def _hook_cmd(hook_path, socket_path, target_id, target_name, source):
    return (
        f"ADECK_DAEMON_HOOK_SOCKET_PATH={json.dumps(socket_path)} "
        f"ADECK_DAEMON_TARGET_ID={json.dumps(target_id)} "
        f"ADECK_DAEMON_TARGET_NAME={json.dumps(target_name)} "
        f"ADECK_DAEMON_HOOK_SOURCE={json.dumps(source)} "
        f"python3 {json.dumps(str(hook_path))}"
    )


def _scoped_hook_cmd(hook_path, source):
    # Scoped hooks inherit ADECK_DAEMON_TURN_CONTEXT_FILE from the dispatched process env.
    return f"ADECK_DAEMON_HOOK_SOURCE={json.dumps(source)} python3 {json.dumps(str(hook_path))}"


def _is_ours(entry):
    return MARKER in json.dumps(entry, ensure_ascii=False)


def _ensure_symlink(src, dst):
    if not src.exists():
        return False
    if dst.is_symlink() or dst.exists():
        return True
    try:
        os.symlink(str(src), str(dst))
        return True
    except OSError:
        return False


def _copy_if_missing(src, dst, mode=0o600):
    if not src.exists() or dst.exists():
        return False
    try:
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(str(src), str(dst))
        os.chmod(dst, mode)
        return True
    except OSError:
        return False


def _merge_claude_hooks(cfg, cmd):
    hooks = cfg.setdefault("hooks", {})
    events = [
        "SessionStart",
        "SessionEnd",
        "UserPromptSubmit",
        "PreToolUse",
        "PostToolUse",
        "PostToolUseFailure",
        "PermissionRequest",
        "Notification",
        "Stop",
        "SubagentStart",
        "SubagentStop",
    ]
    for ev in events:
        items = hooks.get(ev)
        if not isinstance(items, list):
            items = []
        items = [x for x in items if not _is_ours(x)]
        items.append({"matcher": "", "hooks": [{"type": "command", "command": cmd}]})
        hooks[ev] = items
    return cfg


def _install_claude_like(root, binaries, source, hook_path, socket_path, target_id, target_name):
    if not root.exists() and not any(shutil.which(b) for b in binaries):
        return f"{source}:skipped"
    settings_path = root / "settings.json"
    cfg = _load_json(settings_path)
    cmd = _hook_cmd(hook_path, socket_path, target_id, target_name, source)
    _merge_claude_hooks(cfg, cmd)
    _save_json(settings_path, cfg, mode=0o600)
    return f"{source}:ok"


def _uninstall_hooks_file(path, mode=0o600):
    if not path.exists():
        return
    cfg = _load_json(path)
    hooks = cfg.get("hooks")
    if not isinstance(hooks, dict):
        return
    changed = False
    for ev in list(hooks.keys()):
        items = hooks.get(ev)
        if isinstance(items, list):
            filtered = [x for x in items if not _is_ours(x)]
            if len(filtered) != len(items):
                changed = True
                if filtered:
                    hooks[ev] = filtered
                else:
                    del hooks[ev]
    if changed:
        _save_json(path, cfg, mode=mode)


def _uninstall_claude_like(root):
    _uninstall_hooks_file(root / "settings.json", mode=0o600)


def _uninstall_codex(home):
    codex_home = pathlib.Path(os.path.expanduser(os.environ.get("CODEX_HOME") or str(home / ".codex")))
    _uninstall_hooks_file(codex_home / "hooks.json", mode=0o644)


def _install_cursor(home, hook_path, socket_path, target_id, target_name):
    root = home / ".cursor"
    if not root.exists() and not shutil.which("cursor-agent") and not shutil.which("agent"):
        return "cursor-cli:skipped"
    path = root / "hooks.json"
    cfg = _load_json(path)
    cfg.setdefault("version", 1)
    hooks = cfg.setdefault("hooks", {})
    cmd = _hook_cmd(hook_path, socket_path, target_id, target_name, "cursor-cli")
    for ev in [
        "beforeSubmitPrompt",
        "beforeShellExecution",
        "afterShellExecution",
        "beforeReadFile",
        "afterFileEdit",
        "beforeMCPExecution",
        "afterMCPExecution",
        "afterAgentResponse",
        "stop",
    ]:
        items = hooks.get(ev)
        if not isinstance(items, list):
            items = []
        items = [x for x in items if not _is_ours(x)]
        items.append({"command": cmd})
        hooks[ev] = items
    _save_json(path, cfg, mode=0o644)
    return "cursor-cli:ok"


def _uninstall_cursor(home):
    path = home / ".cursor" / "hooks.json"
    if not path.exists():
        return
    cfg = _load_json(path)
    hooks = cfg.get("hooks")
    if not isinstance(hooks, dict):
        return
    changed = False
    for ev in list(hooks.keys()):
        items = hooks.get(ev)
        if isinstance(items, list):
            filtered = [x for x in items if not _is_ours(x)]
            if len(filtered) != len(items):
                changed = True
                if filtered:
                    hooks[ev] = filtered
                else:
                    del hooks[ev]
    if changed:
        _save_json(path, cfg, mode=0o644)


def _install_gemini(home, hook_path, socket_path, target_id, target_name):
    root = home / ".gemini"
    if not root.exists() and not shutil.which("gemini"):
        return "gemini:skipped"
    path = root / "settings.json"
    cfg = _load_json(path)
    hooks = cfg.setdefault("hooks", {})
    cmd = _hook_cmd(hook_path, socket_path, target_id, target_name, "gemini")
    for ev in ["BeforeAgent", "AfterAgent", "BeforeTool", "AfterTool"]:
        items = hooks.get(ev)
        if not isinstance(items, list):
            items = []
        items = [x for x in items if not _is_ours(x)]
        items.append({"matcher": "*", "hooks": [{"type": "command", "command": cmd}]})
        hooks[ev] = items
    _save_json(path, cfg, mode=0o600)
    return "gemini:ok"


def _install_codex(home, hook_path, socket_path, target_id, target_name):
    codex_home = pathlib.Path(os.path.expanduser(os.environ.get("CODEX_HOME") or str(home / ".codex")))
    if not codex_home.exists() and not shutil.which("codex"):
        return "codex:skipped"
    path = codex_home / "hooks.json"
    cfg = _load_json(path)
    hooks = cfg.setdefault("hooks", {})
    cmd = _hook_cmd(hook_path, socket_path, target_id, target_name, "codex")
    for ev in ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop"]:
        items = hooks.get(ev)
        if not isinstance(items, list):
            items = []
        items = [x for x in items if not _is_ours(x)]
        items.append({"matcher": "", "hooks": [{"type": "command", "command": cmd}]})
        hooks[ev] = items
    _save_json(path, cfg, mode=0o644)
    return "codex:ok"


def _install_opencode(home, plugin_path):
    root = home / ".config" / "opencode"
    if not root.exists() and not shutil.which("opencode"):
        return "opencode:skipped"
    target = root / "opencode.jsonc"
    if not target.exists():
        target = root / "opencode.json"
    cfg = _load_json(target)
    plugins = cfg.get("plugin")
    if not isinstance(plugins, list):
        plugins = []
    uri = f"file://{plugin_path}"
    plugins = [p for p in plugins if "adeck-daemon-opencode.js" not in str(p)]
    plugins.append(uri)
    cfg["plugin"] = plugins
    _save_json(target, cfg, mode=0o644)
    return "opencode:ok"


def _uninstall_opencode(home):
    root = home / ".config" / "opencode"
    for name in ("opencode.jsonc", "opencode.json"):
        target = root / name
        if not target.exists():
            continue
        cfg = _load_json(target)
        plugins = cfg.get("plugin")
        if isinstance(plugins, list):
            filtered = [p for p in plugins if "adeck-daemon-opencode.js" not in str(p)]
            if len(filtered) != len(plugins):
                cfg["plugin"] = filtered
                _save_json(target, cfg, mode=0o644)


def _project_isolated_state(home, state_dir, executor, hook_path):
    """Project safe auth/config/rules from user home into an isolated CLI state dir
    while keeping mutable session/history/SQLite databases completely isolated, and
    writing a scoped AdeckDaemon hook config inside the isolated directory."""
    norm = executor.strip().lower()
    if norm.startswith("coord-"):
        norm = norm[len("coord-"):]
    projected = []

    if norm in ("claude", "claude_code", "claude-code"):
        src_root = home / ".claude"
        # Copy .claude.json so concurrent sessions never race writing the shared file.
        for candidate in (src_root / ".claude.json", home / ".claude.json"):
            if _copy_if_missing(candidate, state_dir / ".claude.json", mode=0o600):
                projected.append(".claude.json")
                break
        # Project read-only auth/rules/skills/plugins via symlink.
        for name in (".credentials.json", "credentials.json", "CLAUDE.md", "skills", "rules", "plugins", "commands", "agents"):
            if _ensure_symlink(src_root / name, state_dir / name):
                projected.append(name)
        # Copy settings.json and inject scoped AdeckDaemon hooks into the isolated copy.
        base_cfg = _load_json(src_root / "settings.json")
        # Strip any host-wide adeck/adeck-daemon hooks from the isolated copy to prevent duplicate events.
        existing_hooks = base_cfg.get("hooks")
        if isinstance(existing_hooks, dict):
            for ev in list(existing_hooks.keys()):
                items = existing_hooks.get(ev)
                if isinstance(items, list):
                    existing_hooks[ev] = [
                        x for x in items
                        if not _is_ours(x)
                        and "adeck-remote-hook.py" not in json.dumps(x, ensure_ascii=False)
                        and "adeck-bridge" not in json.dumps(x, ensure_ascii=False)
                    ]
        _merge_claude_hooks(base_cfg, _scoped_hook_cmd(hook_path, "claude"))
        _save_json(state_dir / "settings.json", base_cfg, mode=0o600)
        projected.append("settings.json(scoped)")

    elif norm == "codex":
        src_root = pathlib.Path(os.path.expanduser(os.environ.get("CODEX_HOME") or str(home / ".codex")))
        for name in ("auth.json", "AGENTS.md", "skills", "packages", "plugins"):
            if _ensure_symlink(src_root / name, state_dir / name):
                projected.append(name)
        if _copy_if_missing(src_root / "config.toml", state_dir / "config.toml", mode=0o600):
            projected.append("config.toml")
        # Write scoped hooks.json inside isolated CODEX_HOME.
        hooks_cfg = _load_json(src_root / "hooks.json")
        hooks = hooks_cfg.setdefault("hooks", {})
        cmd = _scoped_hook_cmd(hook_path, "codex")
        for ev in ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop"]:
            items = hooks.get(ev)
            if not isinstance(items, list):
                items = []
            items = [
                x for x in items
                if not _is_ours(x)
                and "adeck-remote-hook.py" not in json.dumps(x, ensure_ascii=False)
            ]
            items.append({"matcher": "", "hooks": [{"type": "command", "command": cmd}]})
            hooks[ev] = items
        _save_json(state_dir / "hooks.json", hooks_cfg, mode=0o644)
        projected.append("hooks.json(scoped)")

    elif norm in ("cursor", "cursor-cli", "cursor_cli", "cursor-agent"):
        src_root = home / ".cursor"
        for name in ("cli-config.json", "agent-cli-state.json"):
            if _copy_if_missing(src_root / name, state_dir / name, mode=0o600):
                projected.append(name)
        for name in ("skills-cursor", "plugins", "sandbox-policies"):
            if _ensure_symlink(src_root / name, state_dir / name):
                projected.append(name)
        cfg = _load_json(src_root / "hooks.json")
        cfg.setdefault("version", 1)
        hooks = cfg.setdefault("hooks", {})
        cmd = _scoped_hook_cmd(hook_path, "cursor-cli")
        for ev in ["beforeSubmitPrompt", "beforeShellExecution", "afterShellExecution", "afterAgentResponse", "stop"]:
            items = [x for x in (hooks.get(ev) or []) if not _is_ours(x)]
            items.append({"command": cmd})
            hooks[ev] = items
        _save_json(state_dir / "hooks.json", cfg, mode=0o644)
        projected.append("hooks.json(scoped)")

    elif norm == "gemini":
        src_root = home / ".gemini"
        for name in ("oauth_creds.json", "google_accounts.json"):
            if _ensure_symlink(src_root / name, state_dir / name):
                projected.append(name)
        cfg = _load_json(src_root / "settings.json")
        hooks = cfg.setdefault("hooks", {})
        cmd = _scoped_hook_cmd(hook_path, "gemini")
        for ev in ["BeforeAgent", "AfterAgent", "BeforeTool", "AfterTool"]:
            items = [x for x in (hooks.get(ev) or []) if not _is_ours(x)]
            items.append({"matcher": "*", "hooks": [{"type": "command", "command": cmd}]})
            hooks[ev] = items
        _save_json(state_dir / "settings.json", cfg, mode=0o600)
        projected.append("settings.json(scoped)")

    elif norm in ("traecli", "traex", "trae", "trae-cli"):
        src_root = pathlib.Path(os.path.expanduser(os.environ.get("TRAE_HOME") or str(home / ".trae")))
        for name in ("auth.json", "model-provider", "AGENTS.md", "skills", "rules", "plugins", "extensions", ".hook-trust"):
            if _ensure_symlink(src_root / name, state_dir / name):
                projected.append(name)
        for name in ("traecli.toml", "traecli.yaml", "argv.json"):
            if _copy_if_missing(src_root / name, state_dir / name, mode=0o600):
                projected.append(name)
        hooks_cfg = _load_json(src_root / "hooks.json")
        hooks = hooks_cfg.setdefault("hooks", {})
        cmd = _scoped_hook_cmd(hook_path, "traecli")
        for ev in ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop"]:
            items = hooks.get(ev)
            if not isinstance(items, list):
                items = []
            items = [
                x for x in items
                if not _is_ours(x)
                and "adeck-remote-hook.py" not in json.dumps(x, ensure_ascii=False)
            ]
            items.append({"matcher": "", "hooks": [{"type": "command", "command": cmd}]})
            hooks[ev] = items
        _save_json(state_dir / "hooks.json", hooks_cfg, mode=0o644)
        projected.append("hooks.json(scoped)")

    elif norm == "opencode":
        src_root = home / ".config" / "opencode"
        dst_root = state_dir / "opencode"
        dst_root.mkdir(parents=True, exist_ok=True)
        for name in ("config.json", "opencode.json", "opencode.jsonc", "tui.json"):
            if _copy_if_missing(src_root / name, dst_root / name, mode=0o600):
                projected.append(f"opencode/{name}")
        for name in ("plugins", "skills", "commands", "AGENTS.md", "node_modules", "package.json"):
            if _ensure_symlink(src_root / name, dst_root / name):
                projected.append(f"opencode/{name}")

    return projected


def cmd_materialize_home(args):
    home = pathlib.Path.home()
    root_dir = pathlib.Path(os.path.expanduser(args.root_dir))
    base = root_dir / args.digest / args.executor
    state_dir = base / "state"
    hooks_dir = base / "hooks"
    journals_dir = base / "journals"
    for d in (base, state_dir, hooks_dir, journals_dir):
        d.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(d, 0o700)
        except OSError:
            pass

    projected = _project_isolated_state(home, state_dir, args.executor, pathlib.Path(os.path.expanduser(args.hook_path)))

    turn_ctx_path = ""
    if args.turn_ctx_b64:
        ctx_file = base / "turn-context.json"
        raw = base64.b64decode(args.turn_ctx_b64)
        ctx_file.write_bytes(raw)
        try:
            os.chmod(ctx_file, 0o600)
        except OSError:
            pass
        turn_ctx_path = str(ctx_file)

    print(
        json.dumps(
            {
                "ok": True,
                "runtime_home": str(base),
                "state_dir": str(state_dir),
                "turn_context_file": turn_ctx_path,
                "projected": projected,
            },
            ensure_ascii=False,
        )
    )
    return 0


def cmd_probe():
    home = pathlib.Path.home()
    found_clis = [c for c in CLIS if shutil.which(c)]
    hook_script = home / ".adeck" / "adeck-daemon" / "engine" / "adeck-daemon-hook.py"
    info = {
        "hostname": socket.gethostname(),
        "uid": os.getuid(),
        "home": str(home),
        "shell": os.environ.get("SHELL", "/bin/sh"),
        "python3": sys.version.split()[0],
        "has_tmux": shutil.which("tmux") is not None,
        "has_git": shutil.which("git") is not None,
        "installed_clis": found_clis,
        "hook_installed": hook_script.exists(),
    }
    print(json.dumps(info, ensure_ascii=False))
    return 0


def cmd_install_global(args):
    home = pathlib.Path.home()
    hook_path = pathlib.Path(os.path.expanduser(args.hook_path))
    plugin_path = pathlib.Path(os.path.expanduser(args.opencode_plugin_path))
    results = [
        _install_claude_like(home / ".claude", ["claude"], "claude", hook_path, args.socket_path, args.target_id, args.target_name),
        _install_claude_like(home / ".codebuddy", ["codebuddy"], "codebuddy", hook_path, args.socket_path, args.target_id, args.target_name),
        _install_claude_like(home / ".qoder", ["qodercli"], "qoder", hook_path, args.socket_path, args.target_id, args.target_name),
        _install_codex(home, hook_path, args.socket_path, args.target_id, args.target_name),
        _install_cursor(home, hook_path, args.socket_path, args.target_id, args.target_name),
        _install_gemini(home, hook_path, args.socket_path, args.target_id, args.target_name),
        _install_opencode(home, plugin_path),
    ]
    print(json.dumps({"ok": True, "results": results}, ensure_ascii=False))
    return 0


def cmd_uninstall_global():
    home = pathlib.Path.home()
    for root in (home / ".claude", home / ".codebuddy", home / ".qoder", home / ".gemini"):
        _uninstall_claude_like(root)
    _uninstall_codex(home)
    _uninstall_cursor(home)
    _uninstall_opencode(home)
    print(json.dumps({"ok": True}, ensure_ascii=False))
    return 0


def main():
    parser = argparse.ArgumentParser(prog="adeck-daemon-installer")
    parser.add_argument(
        "--mode",
        required=True,
        choices=["probe", "install-global", "uninstall-global", "materialize-home"],
    )
    parser.add_argument("--hook-path", default=str(pathlib.Path.home() / ".adeck" / "adeck-daemon" / "engine" / "adeck-daemon-hook.py"))
    parser.add_argument("--opencode-plugin-path", default=str(pathlib.Path.home() / ".adeck" / "adeck-daemon" / "engine" / "adeck-daemon-opencode.js"))
    parser.add_argument("--socket-path", default=f"/tmp/adeck-daemon-hook-{os.getuid()}.sock")
    parser.add_argument("--target-id", default=socket.gethostname())
    parser.add_argument("--target-name", default=socket.gethostname())
    parser.add_argument("--root-dir", default=str(pathlib.Path.home() / ".adeck" / "adeck-daemon" / "runtime-homes"))
    parser.add_argument("--digest", default="")
    parser.add_argument("--executor", default="claude")
    parser.add_argument("--turn-ctx-b64", default="")
    args = parser.parse_args()

    if args.mode == "probe":
        return cmd_probe()
    if args.mode == "install-global":
        return cmd_install_global(args)
    if args.mode == "uninstall-global":
        return cmd_uninstall_global()
    if args.mode == "materialize-home":
        return cmd_materialize_home(args)
    return 1


if __name__ == "__main__":
    sys.exit(main())
