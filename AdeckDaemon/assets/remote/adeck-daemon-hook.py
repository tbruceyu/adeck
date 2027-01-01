#!/usr/bin/env python3
"""AdeckDaemon Hook Bridge (stdlib-only, local + SSH reverse-UDS).

Receives CLI hook JSON payloads on stdin, enriches them with turn-context or
host-wide target identity, normalizes event names across 11+ CLI agents, and
forwards them to the AdeckDaemon HookWorkerServer over a Unix domain socket.

Also supports `--ping` to verify end-to-end reverse tunnel connectivity.
"""

import json
import os
import pathlib
import socket
import subprocess
import sys
import time

VERSION = "0.5.0"
TIMEOUT_SECONDS = 300


def _load_turn_context():
    ctx_path = os.environ.get("ADECK_DAEMON_TURN_CONTEXT_FILE", "").strip()
    if not ctx_path:
        return {}
    try:
        raw = pathlib.Path(ctx_path).read_text(encoding="utf-8")
        data = json.loads(raw)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _resolve_socket_path(ctx):
    return (
        ctx.get("socket_path")
        or os.environ.get("ADECK_DAEMON_HOOK_SOCKET_PATH")
        or os.environ.get("ADECK_HOOK_SOCKET_PATH")
        or f"/tmp/adeck-daemon-hook-{os.getuid()}.sock"
    )


def _normalize_event(name):
    if not isinstance(name, str):
        return ""
    mapping = {
        # Cursor (camelCase)
        "beforeSubmitPrompt": "UserPromptSubmit",
        "beforeShellExecution": "PreToolUse",
        "afterShellExecution": "PostToolUse",
        "beforeReadFile": "PreToolUse",
        "afterFileEdit": "PostToolUse",
        "beforeMCPExecution": "PreToolUse",
        "afterMCPExecution": "PostToolUse",
        "afterAgentThought": "Notification",
        "afterAgentResponse": "AfterAgentResponse",
        "stop": "Stop",
        # Gemini
        "BeforeTool": "PermissionRequest",
        "AfterTool": "PostToolUse",
        "BeforeAgent": "UserPromptSubmit",
        "AfterAgent": "Stop",
        # GitHub Copilot CLI
        "sessionStart": "SessionStart",
        "sessionEnd": "SessionEnd",
        "userPromptSubmitted": "UserPromptSubmit",
        "preToolUse": "PreToolUse",
        "postToolUse": "PostToolUse",
        "agentStop": "Stop",
        "errorOccurred": "Notification",
        # TraeCLI / snake_case
        "session_start": "SessionStart",
        "session_end": "SessionEnd",
        "user_prompt_submit": "UserPromptSubmit",
        "pre_tool_use": "PreToolUse",
        "post_tool_use": "PostToolUse",
        "post_tool_use_failure": "PostToolUseFailure",
        "permission_request": "PermissionRequest",
        "subagent_start": "SubagentStart",
        "subagent_stop": "SubagentStop",
        "pre_compact": "PreCompact",
        "post_compact": "PostCompact",
        "notification": "Notification",
        # Hermes
        "pre_tool_call": "PreToolUse",
        "post_tool_call": "PostToolUse",
        "pre_llm_call": "UserPromptSubmit",
        "post_llm_call": "Stop",
        "on_session_start": "SessionStart",
        "on_session_end": "Stop",
        "on_session_reset": "SessionEnd",
    }
    return mapping.get(name, name)


def _get_tty():
    pid = os.getppid()
    for _ in range(16):
        if pid <= 1:
            break
        try:
            res = subprocess.run(
                ["ps", "-p", str(pid), "-o", "tty=,ppid="],
                capture_output=True,
                text=True,
                timeout=2,
            )
            parts = res.stdout.strip().split()
            if not parts:
                break
            tty = parts[0]
            if tty and tty not in {"??", "-"}:
                return tty if tty.startswith("/dev/") else f"/dev/{tty}"
            if len(parts) >= 2:
                pid = int(parts[1])
            else:
                break
        except Exception:
            break
    return None


def _send_uds(socket_path, payload, expects_response, timeout=TIMEOUT_SECONDS):
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        sock.connect(socket_path)
        wire = (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")
        sock.sendall(wire)
        sock.shutdown(socket.SHUT_WR)
        if not expects_response:
            return None
        chunks = []
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            chunks.append(chunk)
        raw = b"".join(chunks).decode("utf-8", errors="replace").strip()
        return raw if raw else None
    except OSError:
        return None
    finally:
        try:
            sock.close()
        except Exception:
            pass


def _format_cli_response(source, raw_response):
    try:
        resp = json.loads(raw_response)
    except Exception:
        return raw_response

    decision = resp.get("decision")
    if isinstance(decision, str):
        if source == "gemini":
            return json.dumps({"decision": "allow" if decision == "allow" else "deny"})
        if source == "cursor-cli":
            return json.dumps({"permission": "allow" if decision == "allow" else "deny"})
        return json.dumps(
            {
                "hookSpecificOutput": {
                    "hookEventName": "PermissionRequest",
                    "decision": {"behavior": "allow" if decision == "allow" else "deny"},
                }
            }
        )
    return raw_response


def main():
    if "--version" in sys.argv:
        print(VERSION)
        return 0

    if "--ping" in sys.argv:
        ctx = _load_turn_context()
        socket_path = _resolve_socket_path(ctx)
        if "--socket" in sys.argv:
            idx = sys.argv.index("--socket")
            if idx + 1 < len(sys.argv):
                socket_path = sys.argv[idx + 1]
        t0 = time.monotonic()
        resp = _send_uds(socket_path, {"_kind": "ping"}, True, timeout=8)
        elapsed_ms = int((time.monotonic() - t0) * 1000)
        if not resp:
            print(json.dumps({"ok": False, "socket_path": socket_path, "error": "no_response"}))
            return 1
        try:
            parsed = json.loads(resp)
        except Exception:
            parsed = {"raw": resp}
        parsed["rtt_ms"] = elapsed_ms
        parsed["socket_path"] = socket_path
        print(json.dumps(parsed, ensure_ascii=False))
        return 0 if parsed.get("ok") else 1

    try:
        data = json.load(sys.stdin)
    except Exception:
        return 1

    if not isinstance(data, dict):
        return 1

    declared_event = None
    if "--event" in sys.argv:
        idx = sys.argv.index("--event")
        if idx + 1 < len(sys.argv):
            declared_event = sys.argv[idx + 1].strip() or None

    event_name = (
        data.get("hook_event_name")
        or data.get("hookEventName")
        or data.get("event")
        or data.get("event_name")
        or declared_event
    )
    session_id = (
        data.get("session_id")
        or data.get("sessionId")
        or data.get("conversation_id")
        or data.get("conversationId")
        or data.get("taskId")
        or "unknown"
    )
    workspace_roots = data.get("workspace_roots") or data.get("workspacePaths")
    first_root = (
        workspace_roots[0]
        if isinstance(workspace_roots, list) and workspace_roots
        else None
    )
    cwd = data.get("cwd") or first_root or os.getcwd()
    if not event_name:
        return 1

    ctx = _load_turn_context()
    source = (
        data.get("_source")
        or os.environ.get("ADECK_DAEMON_HOOK_SOURCE")
        or os.environ.get("ADECK_HOOK_SOURCE")
        or ctx.get("executor")
        or ""
    )

    if source in ("google-antigravity", "agy"):
        if not data.get("transcript_path") and data.get("transcriptPath"):
            data["transcript_path"] = data["transcriptPath"]
        if not data.get("prompt") and data.get("lastUserInput"):
            data["prompt"] = data["lastUserInput"]
        tool_call = data.get("toolCall")
        if isinstance(tool_call, dict):
            data.setdefault("tool_use_id", tool_call.get("id"))
            data.setdefault("tool_name", tool_call.get("name"))
            if "tool_input" not in data and isinstance(tool_call.get("args"), dict):
                data["tool_input"] = tool_call["args"]

    normalized = _normalize_event(event_name)
    socket_path = _resolve_socket_path(ctx)

    envelope = {
        "_kind": "hook_event",
        "event": normalized,
        "raw_event": event_name,
        "source": source,
        "cli_session_id": str(session_id),
        "cwd": cwd,
        "target_id": ctx.get("target_id")
        or os.environ.get("ADECK_DAEMON_TARGET_ID")
        or os.environ.get("ADECK_REMOTE_HOST_ID")
        or socket.gethostname(),
        "target_name": ctx.get("target_name")
        or os.environ.get("ADECK_DAEMON_TARGET_NAME")
        or os.environ.get("ADECK_REMOTE_HOST_NAME")
        or socket.gethostname(),
        "dispatch_id": ctx.get("dispatch_id") or os.environ.get("ADECK_DAEMON_DISPATCH_ID"),
        "session_id": ctx.get("session_id") or os.environ.get("ADECK_DAEMON_SESSION_ID"),
        "lease_token": ctx.get("lease_token") or os.environ.get("ADECK_DAEMON_LEASE_TOKEN"),
        "tty": _get_tty(),
        "ppid": os.getppid(),
        "payload": data,
    }

    expects_response = normalized == "PermissionRequest" or (
        normalized == "Notification" and bool(data.get("question"))
    )
    response = _send_uds(socket_path, envelope, expects_response)
    if response:
        sys.stdout.write(_format_cli_response(source, response))
        sys.stdout.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
