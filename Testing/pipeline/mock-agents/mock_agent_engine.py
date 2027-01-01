#!/usr/bin/env python3
"""
Deterministic multi-agent CLI simulator for Adeck's automated test pipeline.

Supports all primary Adeck agents (`claude`, `codex`, `cursor-agent`/`agent`,
`traecli`/`traex`, `agy`, `gemini`, `opencode`) in both interactive terminal
mode and headless `-p`/`exec`/`run` mode.

Emits real `ADECK-HOOK/1` HookTransportEnvelope payloads to
`ADECK_HOOK_SOCKET_PATH`, writes provider-compatible JSONL transcripts inside
`ADECK_MOCK_STATE_DIR` (never touching real user `~/.claude` or `~/.codex`
directories), and logs every action to `$ADECK_MOCK_STATE_DIR/events.jsonl`.
"""

from __future__ import annotations

import datetime
import json
import os
import select
import signal
import socket
import sys
import termios
import time
import tty
import uuid
from pathlib import Path
from typing import Any


AGENT_SOURCE_MAP = {
    "claude": "claude",
    "codex": "codex",
    "cursor-agent": "cursor-cli",
    "agent": "cursor-cli",
    "traecli": "traecli",
    "traex": "traecli",
    "agy": "google-antigravity",
    "gemini": "gemini",
    "opencode": "opencode",
}

CANONICAL_ID_MAP = {
    "claude": "claude",
    "codex": "codex",
    "cursor-agent": "cursor",
    "agent": "cursor",
    "traecli": "traecli",
    "traex": "traecli",
    "agy": "agy",
    "gemini": "gemini",
    "opencode": "opencode",
}

DEFAULT_MODELS = {
    "claude": "claude-sonnet-4-5",
    "codex": "gpt-5.3-codex",
    "cursor": "claude-4-sonnet",
    "traecli": "gpt-5.3-codex",
    "agy": "gemini-3-pro",
    "gemini": "gemini-2.5-pro",
    "opencode": "claude-sonnet-4-5",
}

MODES_CYCLE = [
    ("default", "default mode"),
    ("accept-edits", "accept edits on"),
    ("plan", "plan mode on"),
    ("full-access", "bypass permissions on"),
]


class MockAgent:
    def __init__(self, agent_name: str, parent_pid: int, cli_args: list[str]) -> None:
        self.agent_name = agent_name
        self.canonical_id = CANONICAL_ID_MAP.get(agent_name, agent_name)
        self.hook_source = AGENT_SOURCE_MAP.get(agent_name, self.canonical_id)
        self.parent_pid = parent_pid
        self.cli_args = cli_args
        self.cwd = os.getcwd()
        self.state_dir = Path(
            os.environ.get("ADECK_MOCK_STATE_DIR", "/tmp/adeck-mock-agent-state")
        )
        self.state_dir.mkdir(parents=True, exist_ok=True)
        (self.state_dir / "sessions" / self.canonical_id).mkdir(parents=True, exist_ok=True)
        (self.state_dir / "transcripts" / self.canonical_id).mkdir(parents=True, exist_ok=True)

        self.model = DEFAULT_MODELS.get(self.canonical_id, "mock-model-1")
        self.effort = "medium"
        self.mode_index = 0
        self.headless = False
        self.initial_prompt: str | None = None
        self.resume_session_id: str | None = None
        self.interrupt_requested = False
        self.shutdown_requested = False

        self._parse_cli_args(cli_args)

        if self.resume_session_id:
            self.session_id = self.resume_session_id
            self.resumed = True
        else:
            self.session_id = f"mock-{self.canonical_id}-{uuid.uuid4().hex[:10]}"
            self.resumed = False

        self.session_file = (
            self.state_dir / "sessions" / self.canonical_id / f"{self.session_id}.json"
        )
        self.transcript_file = (
            self.state_dir / "transcripts" / self.canonical_id / f"{self.session_id}.jsonl"
        )
        self.turns: list[dict[str, Any]] = []
        self._load_session_if_exists()

    def _parse_cli_args(self, args: list[str]) -> None:
        # Handle background probe subcommands issued by Adeck's QuotaProviders
        # (e.g. `agy usage --json`, `codex app-server --listen stdio://`) without
        # polluting `events.jsonl` or pretending to be an interactive terminal session.
        if args and args[0] in ("usage", "app-server", "mcp-server", "exec-server", "models"):
            if args[0] == "usage":
                print("{}")
            sys.exit(0)

        i = 0
        positionals: list[str] = []
        after_double_dash = False
        while i < len(args):
            arg = args[i]
            if after_double_dash:
                positionals.append(arg)
                i += 1
                continue
            if arg == "--":
                after_double_dash = True
                i += 1
                continue
            if arg in ("--version", "-V"):
                print(f"mock-{self.agent_name} 1.0.0")
                sys.exit(0)
            if arg in ("--help", "-h"):
                print(f"Mock {self.agent_name} CLI for Adeck automated testing")
                sys.exit(0)
            if arg in ("--resume", "--session", "-r") and i + 1 < len(args):
                self.resume_session_id = args[i + 1]
                i += 2
                continue
            if arg.startswith("--resume="):
                self.resume_session_id = arg.split("=", 1)[1]
                i += 1
                continue
            if arg.startswith("--session="):
                self.resume_session_id = arg.split("=", 1)[1]
                i += 1
                continue
            if arg == "resume" and i + 1 < len(args) and not args[i + 1].startswith("-"):
                self.resume_session_id = args[i + 1]
                i += 2
                continue
            if arg in ("--model", "-m") and i + 1 < len(args):
                self.model = args[i + 1]
                i += 2
                continue
            if arg.startswith("--model="):
                self.model = arg.split("=", 1)[1]
                i += 1
                continue
            if arg in ("-p", "--print"):
                self.headless = True
                if self.canonical_id == "gemini" and i + 1 < len(args):
                    self.initial_prompt = args[i + 1]
                    i += 2
                    continue
                i += 1
                continue
            if arg.startswith("-p="):
                self.headless = True
                self.initial_prompt = arg.split("=", 1)[1]
                i += 1
                continue
            if arg in ("exec", "run") and self.canonical_id in ("codex", "traecli", "opencode"):
                self.headless = True
                i += 1
                continue
            if arg in (
                "--output-format",
                "--format",
                "--sandbox",
                "--permission-mode",
                "--approval-mode",
                "--effort",
                "-C",
                "--cd",
                "-c",
            ):
                if arg == "--effort" and i + 1 < len(args):
                    self.effort = args[i + 1]
                if arg in ("--permission-mode", "--approval-mode") and i + 1 < len(args):
                    self._set_mode_by_name(args[i + 1])
                i += 2 if i + 1 < len(args) else 1
                continue
            if arg.startswith("-"):
                if "dangerously-skip-permissions" in arg or "yolo" in arg or "bypass" in arg:
                    self._set_mode_by_name("full-access")
                i += 1
                continue
            positionals.append(arg)
            i += 1

        if positionals and self.initial_prompt is None:
            self.initial_prompt = " ".join(positionals)

    def _set_mode_by_name(self, raw: str) -> None:
        lower = raw.strip().lower()
        mapping = {
            "default": 0,
            "accept-edits": 1,
            "acceptedits": 1,
            "auto": 1,
            "plan": 2,
            "full-access": 3,
            "fullaccess": 3,
            "bypass": 3,
            "bypasspermissions": 3,
            "yolo": 3,
        }
        if lower in mapping:
            self.mode_index = mapping[lower]

    def _load_session_if_exists(self) -> None:
        if not self.session_file.exists():
            return
        try:
            data = json.loads(self.session_file.read_text(encoding="utf-8"))
            self.turns = data.get("turns", [])
            self.model = data.get("model", self.model)
            self.effort = data.get("effort", self.effort)
            self.mode_index = int(data.get("mode_index", self.mode_index)) % len(MODES_CYCLE)
        except Exception:
            self.turns = []

    def _save_session(self) -> None:
        payload = {
            "session_id": self.session_id,
            "agent": self.canonical_id,
            "hook_source": self.hook_source,
            "cwd": self.cwd,
            "model": self.model,
            "effort": self.effort,
            "mode_index": self.mode_index,
            "turns": self.turns,
            "updated_at": self._now_iso(),
        }
        self.session_file.write_text(json.dumps(payload, indent=2), encoding="utf-8")

    def _now_iso(self) -> str:
        return datetime.datetime.now(datetime.timezone.utc).isoformat()

    def _audit(self, kind: str, **extra: Any) -> None:
        record = {
            "ts": self._now_iso(),
            "agent": self.canonical_id,
            "argv0": self.agent_name,
            "session_id": self.session_id,
            "parent_pid": self.parent_pid,
            "surface_id": os.environ.get("ADECK_SURFACE_ID", ""),
            "kind": kind,
            **extra,
        }
        log_path = self.state_dir / "events.jsonl"
        try:
            with log_path.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(record, ensure_ascii=False) + "\n")
        except Exception:
            pass

    def _append_transcript(self, role: str, text: str, tool_name: str | None = None) -> None:
        now = self._now_iso()
        if self.canonical_id in ("codex", "traecli"):
            if role == "user":
                entry = {
                    "timestamp": now,
                    "type": "event_msg",
                    "payload": {"type": "user_message", "message": text},
                }
            else:
                entry = {
                    "timestamp": now,
                    "type": "event_msg",
                    "payload": {"type": "agent_message", "message": text},
                }
        else:
            # Claude-compatible JSONL format understood across transcript parsers.
            content: Any = [{"type": "text", "text": text}]
            if tool_name:
                content = [
                    {
                        "type": "tool_use",
                        "id": f"toolu_{uuid.uuid4().hex[:8]}",
                        "name": tool_name,
                        "input": {"summary": text},
                    }
                ]
            entry = {
                "type": role,
                "uuid": str(uuid.uuid4()),
                "sessionId": self.session_id,
                "cwd": self.cwd,
                "timestamp": now,
                "message": {
                    "role": role,
                    "model": self.model,
                    "content": content,
                    "usage": {
                        "input_tokens": 120,
                        "output_tokens": 48,
                        "cache_read_input_tokens": 0,
                    },
                },
            }
        with self.transcript_file.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(entry, ensure_ascii=False) + "\n")

    def _tty_name(self) -> str | None:
        for fd in (0, 1, 2):
            try:
                if os.isatty(fd):
                    return os.ttyname(fd)
            except OSError:
                pass
        return None

    def _send_hook(
        self,
        event_name: str,
        payload_extra: dict[str, Any] | None = None,
        expect_response: bool = False,
        timeout: float = 15.0,
    ) -> dict[str, Any] | None:
        sock_path = os.environ.get("ADECK_HOOK_SOCKET_PATH", "").strip()
        if not sock_path or not os.path.exists(sock_path):
            self._audit("hook_skipped_no_socket", event=event_name, socket=sock_path)
            return None

        env_subset: dict[str, str] = {}
        for key in (
            "TERM_PROGRAM",
            "__CFBundleIdentifier",
            "ADECK_SURFACE_ID",
            "ADECK_CWD",
            "ADECK_RUN_ID",
            "ADECK_HOOK_SOCKET_PATH",
        ):
            val = os.environ.get(key)
            if val:
                env_subset[key] = val

        metadata = {
            "source": self.hook_source,
            "event": event_name,
            "immediateParentPID": self.parent_pid,
            "workingDirectory": self.cwd,
            "tty": self._tty_name(),
            "environment": env_subset,
        }
        payload: dict[str, Any] = {
            "hook_event_name": event_name,
            "session_id": self.session_id,
            "cwd": self.cwd,
            "transcript_path": str(self.transcript_file),
            "model": self.model,
        }
        if payload_extra:
            payload.update(payload_extra)

        frame = (
            b"ADECK-HOOK/1\n"
            + json.dumps(metadata, separators=(",", ":")).encode("utf-8")
            + b"\n"
            + json.dumps(payload, separators=(",", ":")).encode("utf-8")
        )

        self._audit("hook_send", event=event_name, socket=sock_path, expect_response=expect_response)
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(timeout)
        try:
            sock.connect(sock_path)
            sock.sendall(frame)
            sock.shutdown(socket.SHUT_WR)
            if not expect_response:
                # Drain optional fast ack without blocking.
                sock.settimeout(0.25)
                try:
                    sock.recv(4096)
                except socket.timeout:
                    pass
                return None
            chunks: list[bytes] = []
            while True:
                data = sock.recv(8192)
                if not data:
                    break
                chunks.append(data)
            raw = b"".join(chunks).decode("utf-8", errors="replace").strip()
            if not raw:
                return None
            parsed = json.loads(raw)
            self._audit("hook_response", event=event_name, response=parsed)
            return parsed
        except Exception as exc:
            self._audit("hook_error", event=event_name, error=str(exc))
            return None
        finally:
            try:
                sock.close()
            except Exception:
                pass

    def _print_footer(self) -> None:
        _, mode_banner = MODES_CYCLE[self.mode_index]
        print(
            f"[mock:{self.canonical_id}:{self.session_id}] "
            f"model={self.model} effort={self.effort} | {mode_banner}",
            flush=True,
        )

    def _handle_turn(self, prompt: str) -> bool:
        """Process one user prompt. Returns False if the session should exit."""
        text = prompt.strip()
        if not text:
            return True

        self._audit("turn_received", prompt=text)

        if text.lower() in ("exit", "/exit", "quit", "/quit"):
            return False

        if text.startswith("/model"):
            parts = text.split(None, 1)
            if len(parts) == 2 and parts[1].strip():
                self.model = parts[1].strip()
                self._save_session()
                self._audit("model_switched", model=self.model)
                print(f"[mock:{self.canonical_id}:{self.session_id}] MODEL_SET={self.model}", flush=True)
            else:
                print(f"[mock:{self.canonical_id}:{self.session_id}] MODEL_CURRENT={self.model}", flush=True)
            self._print_footer()
            return True

        if text.startswith("/effort"):
            parts = text.split(None, 1)
            if len(parts) == 2 and parts[1].strip():
                self.effort = parts[1].strip()
                self._save_session()
                self._audit("effort_switched", effort=self.effort)
                print(f"[mock:{self.canonical_id}:{self.session_id}] EFFORT_SET={self.effort}", flush=True)
            self._print_footer()
            return True

        if text.startswith("/permissions") or text.startswith("/mode"):
            parts = text.split(None, 1)
            if len(parts) == 2 and parts[1].strip():
                self._set_mode_by_name(parts[1].strip())
                self._save_session()
                self._audit("mode_switched", mode=MODES_CYCLE[self.mode_index][0])
            self._print_footer()
            return True

        if text == "/compact":
            self._audit("compact_requested")
            print(f"[mock:{self.canonical_id}:{self.session_id}] COMPACTED", flush=True)
            return True

        self.interrupt_requested = False
        self._append_transcript("user", text)
        self._send_hook("UserPromptSubmit", {"prompt": text})

        if text.startswith("SLOW_TASK"):
            parts = text.split()
            duration = float(parts[1]) if len(parts) > 1 else 15.0
            self._send_hook(
                "PreToolUse",
                {"tool_name": "Bash", "tool_input": {"command": f"sleep {duration}"}},
            )
            fd = sys.stdin.fileno()
            old_attrs = None
            if os.isatty(fd):
                try:
                    old_attrs = termios.tcgetattr(fd)
                    # Enter cbreak mode BEFORE announcing SLOW_TASK_STARTED so an
                    # immediate single-byte Esc (`0x1b`) wakes `select()` without waiting
                    # for a canonical-mode newline.
                    tty.setcbreak(fd)
                except Exception:
                    old_attrs = None
            print(
                f"[mock:{self.canonical_id}:{self.session_id}] SLOW_TASK_STARTED ({duration:.1f}s)",
                flush=True,
            )
            deadline = time.monotonic() + duration
            interrupted = False
            try:
                while time.monotonic() < deadline:
                    if self.interrupt_requested or self.shutdown_requested:
                        interrupted = True
                        break
                    # Also watch stdin for Esc (0x1b) or Ctrl-C (0x03) sent by UI Stop button.
                    if self._poll_escape_or_ctrlc(0.1):
                        interrupted = True
                        break
            finally:
                if old_attrs is not None:
                    try:
                        termios.tcsetattr(fd, termios.TCSADRAIN, old_attrs)
                    except Exception:
                        pass
            self._send_hook(
                "PostToolUse",
                {"tool_name": "Bash", "tool_input": {"command": f"sleep {duration}"}},
            )
            reply = (
                f"[mock:{self.canonical_id}:{self.session_id}] INTERRUPTED"
                if interrupted
                else f"[mock:{self.canonical_id}:{self.session_id}] SLOW_TASK_DONE"
            )
            self._record_assistant_turn(text, reply)
            print(reply, flush=True)
            self._send_hook("Stop", {"last_assistant_message": reply})
            self._audit("slow_task_finished", interrupted=interrupted)
            return not self.shutdown_requested

        if text.startswith("APPROVAL_TASK"):
            cmd = text[len("APPROVAL_TASK"):].strip() or "echo mock-approved"
            self._send_hook(
                "PreToolUse",
                {"tool_name": "Bash", "tool_input": {"command": cmd}},
            )
            print(
                f"[mock:{self.canonical_id}:{self.session_id}] AWAITING_APPROVAL: {cmd}",
                flush=True,
            )
            resp = self._send_hook(
                "PermissionRequest",
                {
                    "tool_name": "Bash",
                    "tool_input": {"command": cmd},
                    "message": f"Allow running `{cmd}`?",
                },
                expect_response=True,
                timeout=30.0,
            )
            decision = self._extract_permission_decision(resp)
            self._send_hook(
                "PostToolUse",
                {"tool_name": "Bash", "tool_input": {"command": cmd}},
            )
            reply = (
                f"[mock:{self.canonical_id}:{self.session_id}] APPROVAL_RESULT={decision} cmd={cmd}"
            )
            self._record_assistant_turn(text, reply)
            print(reply, flush=True)
            self._send_hook("Stop", {"last_assistant_message": reply})
            return True

        if text.startswith("WRITE_FILE "):
            rest = text[len("WRITE_FILE "):].strip()
            parts = rest.split(None, 1)
            rel_path = parts[0]
            content = parts[1] if len(parts) > 1 else f"written by {self.canonical_id}"
            target = (Path(self.cwd) / rel_path).resolve()
            self._send_hook(
                "PreToolUse",
                {"tool_name": "Write", "tool_input": {"file_path": str(target)}},
            )
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(content + "\n", encoding="utf-8")
            self._send_hook(
                "PostToolUse",
                {"tool_name": "Write", "tool_input": {"file_path": str(target)}},
            )
            reply = (
                f"[mock:{self.canonical_id}:{self.session_id}] "
                f"WROTE {rel_path} (turns={len(self.turns) + 1})"
            )
            self._record_assistant_turn(text, reply)
            print(reply, flush=True)
            self._send_hook("Stop", {"last_assistant_message": reply})
            return True

        # Standard deterministic coding task turn.
        self._send_hook(
            "PreToolUse",
            {"tool_name": "Read", "tool_input": {"file_path": os.path.join(self.cwd, "sample.swift")}},
        )
        time.sleep(0.08)
        self._send_hook(
            "PostToolUse",
            {"tool_name": "Read", "tool_input": {"file_path": os.path.join(self.cwd, "sample.swift")}},
        )
        reply = (
            f"[mock:{self.canonical_id}:{self.session_id}] "
            f"DONE(turn={len(self.turns) + 1}): {text}"
        )
        self._record_assistant_turn(text, reply)
        print(reply, flush=True)
        self._send_hook("Stop", {"last_assistant_message": reply})
        return True

    def _record_assistant_turn(self, prompt: str, reply: str) -> None:
        self.turns.append({"prompt": prompt, "reply": reply, "ts": self._now_iso()})
        self._append_transcript("assistant", reply)
        self._save_session()

    def _extract_permission_decision(self, resp: dict[str, Any] | None) -> str:
        if not isinstance(resp, dict):
            return "timeout"
        hook_out = resp.get("hookSpecificOutput")
        if isinstance(hook_out, dict):
            dec = hook_out.get("decision")
            if isinstance(dec, dict):
                behavior = str(dec.get("behavior", "")).lower()
                if behavior in ("allow", "deny"):
                    return behavior
        decision = str(resp.get("decision", "")).lower()
        if decision in ("allow", "approve", "always"):
            return "allow"
        if decision in ("deny", "block"):
            return "deny"
        return "unknown"

    def _poll_escape_or_ctrlc(self, wait_sec: float) -> bool:
        try:
            ready, _, _ = select.select([sys.stdin.fileno()], [], [], wait_sec)
        except (ValueError, OSError, InterruptedError):
            return self.interrupt_requested
        if not ready:
            return False
        try:
            chunk = os.read(sys.stdin.fileno(), 64)
        except OSError:
            return False
        if not chunk:
            self.shutdown_requested = True
            return True
        if b"\x1b" in chunk or b"\x03" in chunk:
            self.interrupt_requested = True
            return True
        return False

    def _read_interactive_line(self) -> str | None:
        """Read a line in cbreak mode so Shift+Tab (`ESC [ Z`) and Ctrl+C work smoothly."""
        fd = sys.stdin.fileno()
        if not os.isatty(fd):
            line = sys.stdin.readline()
            return line if line else None

        old_attrs = termios.tcgetattr(fd)
        buf: list[str] = []
        try:
            tty.setcbreak(fd)
            sys.stdout.write(f"{self.canonical_id}> ")
            sys.stdout.flush()
            while not self.shutdown_requested:
                try:
                    ready, _, _ = select.select([fd], [], [], 0.25)
                except InterruptedError:
                    if self.interrupt_requested:
                        self.interrupt_requested = False
                        buf.clear()
                        sys.stdout.write("^C\n" + f"{self.canonical_id}> ")
                        sys.stdout.flush()
                    continue
                if not ready:
                    continue
                ch = os.read(fd, 1)
                if not ch:
                    return None
                if ch == b"\x04":  # Ctrl-D
                    if not buf:
                        sys.stdout.write("\n")
                        sys.stdout.flush()
                        return None
                    continue
                if ch == b"\x03":  # Ctrl-C
                    buf.clear()
                    sys.stdout.write("^C\n" + f"{self.canonical_id}> ")
                    sys.stdout.flush()
                    continue
                if ch in (b"\r", b"\n"):
                    sys.stdout.write("\n")
                    sys.stdout.flush()
                    return "".join(buf)
                if ch in (b"\x7f", b"\x08"):  # Backspace
                    if buf:
                        buf.pop()
                        sys.stdout.write("\b \b")
                        sys.stdout.flush()
                    continue
                if ch == b"\x1b":
                    # Check if this is an ANSI escape sequence such as Shift+Tab (`ESC [ Z`).
                    seq = ch
                    r2, _, _ = select.select([fd], [], [], 0.05)
                    if r2:
                        seq += os.read(fd, 8)
                    if seq == b"\x1b[Z":
                        self.mode_index = (self.mode_index + 1) % len(MODES_CYCLE)
                        self._save_session()
                        self._audit("mode_cycled", mode=MODES_CYCLE[self.mode_index][0])
                        sys.stdout.write("\n")
                        self._print_footer()
                        sys.stdout.write(f"{self.canonical_id}> " + "".join(buf))
                        sys.stdout.flush()
                    continue
                decoded = ch.decode("utf-8", errors="ignore")
                if decoded:
                    buf.append(decoded)
                    sys.stdout.write(decoded)
                    sys.stdout.flush()
        finally:
            try:
                termios.tcsetattr(fd, termios.TCSADRAIN, old_attrs)
            except Exception:
                pass
        return None

    def _run_headless(self) -> int:
        prompt = self.initial_prompt or ""
        self._audit("headless_start", prompt=prompt, resumed=self.resumed)
        reply = f"[mock:{self.canonical_id}:{self.session_id}] HEADLESS_DONE: {prompt}"
        self._record_assistant_turn(prompt, reply)
        if self.canonical_id in ("codex", "traecli"):
            print(json.dumps({"type": "thread.started", "thread_id": self.session_id}))
            print(
                json.dumps(
                    {
                        "type": "item.completed",
                        "item": {"type": "agent_message", "text": reply},
                    }
                )
            )
        elif self.canonical_id == "opencode":
            print(json.dumps({"type": "text", "sessionID": self.session_id, "text": reply}))
        else:
            print(
                json.dumps(
                    {
                        "type": "result",
                        "session_id": self.session_id,
                        "conversation_id": self.session_id,
                        "result": reply,
                        "response": reply,
                    }
                )
            )
        return 0

    def run(self) -> int:
        def on_sigint(_signum: int, _frame: Any) -> None:
            self.interrupt_requested = True

        def on_sigterm(_signum: int, _frame: Any) -> None:
            self.shutdown_requested = True

        signal.signal(signal.SIGINT, on_sigint)
        signal.signal(signal.SIGTERM, on_sigterm)

        if self.headless:
            return self._run_headless()

        self._save_session()
        if not self.transcript_file.exists():
            self.transcript_file.write_text("", encoding="utf-8")

        self._audit(
            "session_start",
            resumed=self.resumed,
            prior_turns=len(self.turns),
            cli_args=self.cli_args,
        )
        self._send_hook("SessionStart", {"resumed": self.resumed})

        if self.resumed:
            print(
                f"[mock:{self.canonical_id}:{self.session_id}] RESUMED (turns={len(self.turns)})",
                flush=True,
            )
        else:
            print(
                f"[mock:{self.canonical_id}:{self.session_id}] READY",
                flush=True,
            )
        self._print_footer()

        if self.initial_prompt:
            if not self._handle_turn(self.initial_prompt):
                self._send_hook("SessionEnd", {})
                self._audit("session_end", turns=len(self.turns))
                return 0

        try:
            while not self.shutdown_requested:
                line = self._read_interactive_line()
                if line is None:
                    break
                if not self._handle_turn(line):
                    break
        finally:
            self._send_hook("SessionEnd", {})
            self._audit("session_end", turns=len(self.turns))
            print(f"[mock:{self.canonical_id}:{self.session_id}] BYE", flush=True)

        return 0


def main() -> int:
    argv = sys.argv[1:]
    agent_name = "claude"
    parent_pid = os.getppid()
    cli_args: list[str] = []

    i = 0
    while i < len(argv):
        if argv[i] == "--agent" and i + 1 < len(argv):
            agent_name = argv[i + 1]
            i += 2
        elif argv[i] == "--parent-pid" and i + 1 < len(argv):
            parent_pid = int(argv[i + 1])
            i += 2
        elif argv[i] == "--":
            cli_args = argv[i + 1 :]
            break
        else:
            cli_args = argv[i:]
            break

    agent = MockAgent(agent_name=agent_name, parent_pid=parent_pid, cli_args=cli_args)
    return agent.run()


if __name__ == "__main__":
    sys.exit(main())
