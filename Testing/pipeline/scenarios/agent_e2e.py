#!/usr/bin/env python3
"""
L2 Isolated Live-App Multi-Agent & Lifecycle E2E Runner for Adeck.

Launches an isolated Debug `Adeck.app` (dedicated TMPDIR, UserDefaults suite,
temp config, isolated AdeckDaemon data dir, fixture Git repo, and native
Mach-O-wrapped Mock Agent CLIs on PATH) — never touching `/Applications/Adeck.app`
or real user CLI configurations — and drives real user scenarios via `adeck +ctl`.

Registered scenarios:
- S-AGENT-MATRIX       : Launch each primary Agent CLI, run a file-writing task, verify hooks/screen/files, exit cleanly.
- S-AGENT-INTERRUPT    : Trigger a long-running task, interrupt via `+ctl agent interrupt`, verify recovery.
- S-AGENT-APPROVAL     : Trigger a real `PermissionRequest` hook, resolve via `+ctl agent resolve-prompt`, verify completion.
- S-AGENT-CLOSE-RESTORE: Multi-turn work -> clean close -> live-list removal -> resume same session ID -> follow-up turn.
- S-AGENT-CONCURRENT   : Launch multiple distinct Agents concurrently in separate tabs and verify strict isolation.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import time
import uuid
from pathlib import Path
from typing import Any


REPO_ROOT = Path(__file__).resolve().parents[3]
MOCK_BUILD_SCRIPT = REPO_ROOT / "Testing/pipeline/mock-agents/build-mock-bin.sh"
MOCK_ENGINE_PATH = REPO_ROOT / "Testing/pipeline/mock-agents/mock_agent_engine.py"
VERIFY_SCRIPT = REPO_ROOT / ".agents/skills/macos-verifier/scripts/verify.sh"
CAPABILITIES_PATH = REPO_ROOT / "Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json"

ALL_SCENARIOS = [
    "S-AGENT-MATRIX",
    "S-AGENT-INTERRUPT",
    "S-AGENT-APPROVAL",
    "S-AGENT-CLOSE-RESTORE",
    "S-AGENT-CONCURRENT",
    "S-AGENT-CONTROLS",
    "S-CTL-CONFIG-AND-SUBPROJECT",
]

DEFAULT_AGENTS = ["claude", "codex", "cursor", "traecli", "agy", "gemini", "opencode"]


def normalize_agent_id(raw: str) -> str:
    lower = raw.strip().lower()
    aliases = {
        "cursor-agent": "cursor",
        "cursor-cli": "cursor",
        "trae-cli": "traecli",
        "traex": "traecli",
        "google-antigravity": "agy",
        "antigravity": "agy",
        "open-code": "opencode",
    }
    return aliases.get(lower, lower)


def load_resume_templates() -> dict[str, str]:
    data = json.loads(CAPABILITIES_PATH.read_text(encoding="utf-8"))
    out: dict[str, str] = {}
    for entry in data.get("agents", []):
        aid = entry.get("id")
        tmpl = (entry.get("detection") or {}).get("resumeSessionCommand")
        if aid and tmpl:
            out[aid] = tmpl
    return out


def read_bundle_id(app_bundle: Path) -> str:
    plist = app_bundle / "Contents/Info.plist"
    if not plist.is_file():
        return ""
    proc = subprocess.run(
        ["/usr/libexec/PlistBuddy", "-c", "Print :CFBundleIdentifier", str(plist)],
        capture_output=True,
        text=True,
        check=False,
    )
    return proc.stdout.strip() if proc.returncode == 0 else ""


def resolve_debug_app_bundle(preferred: Path | None) -> Path:
    candidates: list[Path] = []
    if preferred is not None:
        candidates.append(preferred)
    else:
        candidates.extend(
            [
                REPO_ROOT / "out/mac/Adeck.app",
                REPO_ROOT / "Desktop/Mac/build/Debug/Adeck.app",
            ]
        )
        dd_root = Path.home() / "Library/Developer/Xcode/DerivedData"
        if dd_root.is_dir():
            candidates.extend(dd_root.glob("Adeck-*/Build/Products/Debug/Adeck.app"))

    valid: list[tuple[float, Path]] = []
    for cand in candidates:
        resolved = cand.resolve()
        if str(resolved) == "/Applications/Adeck.app":
            continue
        bin_path = resolved / "Contents/MacOS/adeck"
        if not bin_path.is_file() or not os.access(bin_path, os.X_OK):
            continue
        bid = read_bundle_id(resolved)
        if bid.lower().endswith(".debug"):
            valid.append((bin_path.stat().st_mtime, resolved))

    if valid:
        valid.sort(key=lambda pair: pair[0], reverse=True)
        return valid[0][1]

    if preferred is not None:
        bid = read_bundle_id(preferred)
        raise RuntimeError(
            f"Refusing non-Debug bundle '{preferred}' (CFBundleIdentifier={bid!r}). "
            "Isolated pipeline tests require a *.debug bundle so HookServer uses "
            "/tmp/adeck-hook-<uid>-debug.sock and never touches /Applications/Adeck.app."
        )
    raise RuntimeError(
        "No Debug Adeck.app (*.debug) found in out/mac, Desktop/Mac/build/Debug, or Xcode DerivedData. "
        "Pass --app <debug-bundle> or run with --build."
    )


class IsolatedAdeckHarness:
    def __init__(self, app_bundle: Path | None, run_dir: Path, keep_artifacts: bool = False) -> None:
        self.app_bundle = resolve_debug_app_bundle(app_bundle)
        self.bin_path = self.app_bundle / "Contents/MacOS/adeck"

        self.run_dir = run_dir.resolve()
        self.run_dir.mkdir(parents=True, exist_ok=True)
        self.keep_artifacts = keep_artifacts

        short_id = uuid.uuid4().hex[:8]
        self.sock_tmp = Path(f"/tmp/adeck-p-{short_id}")
        self.sock_tmp.mkdir(parents=True, exist_ok=True)

        self.uid = os.getuid()
        self.ctl_sock = self.sock_tmp / f"adeck-{self.uid}-debug.ctl.sock"
        self.agent_sock = self.sock_tmp / f"adeck-{self.uid}-debug.agent.sock"
        self.daemon_ctl_sock = self.sock_tmp / f"ad-{self.uid}.ctl.sock"
        self.daemon_hook_sock = self.sock_tmp / f"ad-{self.uid}.hook.sock"
        self.mock_state_dir = self.run_dir / "mock-state"
        self.mock_state_dir.mkdir(parents=True, exist_ok=True)
        self.fixture_repo = self.run_dir / "fixture-repo"
        self.screenshots_dir = self.run_dir / "screenshots"
        self.screenshots_dir.mkdir(parents=True, exist_ok=True)

        self.mock_bin_dir = self._build_mock_bins()
        self._create_fixture_git_repo()

        self.proc: subprocess.Popen[bytes] | None = None
        self.catalog_id_map: dict[str, str] = {}
        self._last_send_at: dict[str, float] = {}
        self._approvals_prev: str | None = None

    def _build_mock_bins(self) -> Path:
        proc = subprocess.run(
            ["/bin/bash", str(MOCK_BUILD_SCRIPT)],
            capture_output=True,
            text=True,
            check=True,
        )
        return Path(proc.stdout.strip().splitlines()[-1])

    def _create_fixture_git_repo(self) -> None:
        self.fixture_repo.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "-C", str(self.fixture_repo), "init", "--quiet", "-b", "main"], check=True)
        subprocess.run(["git", "-C", str(self.fixture_repo), "config", "user.name", "Adeck Pipeline"], check=True)
        subprocess.run(["git", "-C", str(self.fixture_repo), "config", "user.email", "pipeline@adeck.local"], check=True)
        (self.fixture_repo / "sample.swift").write_text("line 1\nbase value\nline 3\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(self.fixture_repo), "add", "."], check=True)
        subprocess.run(["git", "-C", str(self.fixture_repo), "commit", "--quiet", "-m", "initial fixture"], check=True)

    def _python_bin(self) -> str:
        for candidate in ("/opt/homebrew/bin/python3", sys.executable, "/usr/bin/python3"):
            if candidate and os.access(candidate, os.X_OK):
                return candidate
        return "/usr/bin/python3"

    def start(self) -> None:
        cfg = self.run_dir / "config.ghostty"
        cfg.write_text(
            "\n".join(
                [
                    "confirm-close-surface = false",
                    "window-save-state = never",
                    f"working-directory = {self.fixture_repo}",
                ]
            )
            + "\n",
            encoding="utf-8",
        )

        env = os.environ.copy()
        env["PATH"] = f"{self.mock_bin_dir}:{env.get('PATH', '/usr/bin:/bin')}"
        env["TMPDIR"] = str(self.sock_tmp)
        env["GHOSTTY_CONFIG_PATH"] = str(cfg)
        env["GHOSTTY_USER_DEFAULTS_SUITE"] = f"dev.adeck.pipeline.{uuid.uuid4().hex[:8]}"
        env["ADECK_DAEMON_DATA_DIR"] = str(self.run_dir / "daemon")
        env["ADECK_DAEMON_CONTROL_SOCKET"] = str(self.daemon_ctl_sock)
        env["ADECK_DAEMON_HOOK_SOCKET_PATH"] = str(self.daemon_hook_sock)
        env.pop("ADECK_DAEMON_SESSION_ID", None)
        env["ADECK_CTL_SOCKET_PATH"] = str(self.ctl_sock)
        env["ADECK_AGENT_SOCKET_PATH"] = str(self.agent_sock)
        env["ADECK_MOCK_AGENT_ENGINE"] = str(MOCK_ENGINE_PATH)
        env["ADECK_MOCK_PYTHON"] = self._python_bin()
        env["ADECK_MOCK_STATE_DIR"] = str(self.mock_state_dir)

        stdout_log = (self.run_dir / "adeck-stdout.log").open("wb")
        stderr_log = (self.run_dir / "adeck-stderr.log").open("wb")
        self.proc = subprocess.Popen(
            [
                str(self.bin_path),
                "-ApplePersistenceIgnoreState",
                "YES",
            ],
            env=env,
            stdout=stdout_log,
            stderr=stderr_log,
        )

        deadline = time.monotonic() + 20.0
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                err = (self.run_dir / "adeck-stderr.log").read_text(encoding="utf-8", errors="replace")
                raise RuntimeError(f"Isolated Adeck exited early (code={self.proc.returncode}):\n{err[-2000:]}")
            if self.ctl_sock.exists() and self.agent_sock.exists():
                break
            time.sleep(0.15)
        else:
            raise RuntimeError(f"Timed out waiting for isolated sockets in {self.sock_tmp}")

        # Verify +ctl responds and load canonical -> catalog agent ID mapping.
        self._wait_for_ctl_ready()
        self._load_catalog_mapping()
        self._enable_in_status_approvals()

    def _enable_in_status_approvals(self) -> None:
        """Route hook permission prompts to `agent read` / `agent resolve-prompt`.

        Agent Status intercepts prompts only when
        `agent.handle-approvals-in-status` is enabled. Capture the previous
        value so `stop()` restores the developer's local preference.
        """
        key = "agent.handle-approvals-in-status"
        try:
            current = self.ctl("config", "get", key)
            if isinstance(current, dict) and isinstance(current.get("value"), bool):
                self._approvals_prev = "true" if current["value"] else "false"
            self.ctl("config", "set", key, "true")
        except Exception as exc:
            print(f"[agent-e2e] Warning: could not enable in-status approvals: {exc}", file=sys.stderr)

    def list_surfaces(self) -> list[dict[str, Any]]:
        """Normalize `+ctl list` JSON (`{"terminals": [...]}`) to a surface list."""
        res = self.ctl("list")
        if isinstance(res, dict):
            items = res.get("terminals", [])
        elif isinstance(res, list):
            items = res
        else:
            items = []
        return [item for item in items if isinstance(item, dict)]

    def _wait_for_ctl_ready(self) -> None:
        deadline = time.monotonic() + 15.0
        last_err = ""
        while time.monotonic() < deadline:
            try:
                if len(self.list_surfaces()) >= 1:
                    return
            except Exception as exc:
                last_err = str(exc)
            time.sleep(0.25)
        raise RuntimeError(f"Isolated Adeck did not open an initial terminal surface: {last_err}")

    def _load_catalog_mapping(self) -> None:
        deadline = time.monotonic() + 15.0
        last_err = ""
        while time.monotonic() < deadline:
            try:
                cat = self.ctl("agent", "catalog")
                if isinstance(cat, dict) and isinstance(cat.get("agents"), list):
                    for item in cat["agents"]:
                        raw_id = str(item.get("id", ""))
                        if raw_id:
                            self.catalog_id_map[normalize_agent_id(raw_id)] = raw_id
                    return
            except Exception as exc:
                last_err = str(exc)
            time.sleep(0.25)
        raise RuntimeError(f"Isolated Adeck agent control socket did not become ready: {last_err}")

    def _stop_isolated_adeck_daemon(self) -> None:
        pids: set[int] = set()
        if self.daemon_ctl_sock.exists():
            try:
                res = subprocess.run(
                    [
                        "curl",
                        "-sS",
                        "--max-time",
                        "1.5",
                        "--unix-socket",
                        str(self.daemon_ctl_sock),
                        "http://localhost/v1/health",
                    ],
                    capture_output=True,
                    text=True,
                    timeout=3.0,
                    check=False,
                )
                if res.returncode == 0 and res.stdout.strip():
                    data = json.loads(res.stdout)
                    pid = data.get("pid")
                    if isinstance(pid, int) and pid > 1:
                        pids.add(pid)
            except Exception:
                pass
        pid_file = self.run_dir / "daemon" / "adeck-daemon.pid"
        if pid_file.exists():
            try:
                pid = int(pid_file.read_text(encoding="utf-8").strip())
                if pid > 1:
                    pids.add(pid)
            except Exception:
                pass
        for pid in pids:
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            except Exception:
                pass

    def stop(self) -> None:
        if self.proc is not None and self.proc.poll() is None:
            if self._approvals_prev is not None:
                try:
                    self.ctl(
                        "config",
                        "set",
                        "agent.handle-approvals-in-status",
                        self._approvals_prev,
                        timeout=5.0,
                    )
                except Exception:
                    pass
            try:
                self.proc.terminate()
                self.proc.wait(timeout=5.0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=3.0)
            except Exception:
                pass
        self._stop_isolated_adeck_daemon()
        if self.sock_tmp.exists():
            shutil.rmtree(self.sock_tmp, ignore_errors=True)

    def ctl(self, *args: str, timeout: float = 30.0) -> Any:
        env = os.environ.copy()
        env["ADECK_CTL_SOCKET_PATH"] = str(self.ctl_sock)
        env["ADECK_AGENT_SOCKET_PATH"] = str(self.agent_sock)
        env["ADECK_DAEMON_DATA_DIR"] = str(self.run_dir / "daemon")
        env["ADECK_DAEMON_CONTROL_SOCKET"] = str(self.daemon_ctl_sock)
        env["ADECK_DAEMON_HOOK_SOCKET_PATH"] = str(self.daemon_hook_sock)
        env.pop("ADECK_DAEMON_SESSION_ID", None)
        env["TMPDIR"] = str(self.sock_tmp)
        proc = None
        # The app creates the socket files slightly before the listeners start
        # accepting, so retry transient "could not connect" errors briefly.
        for attempt in range(5):
            proc = subprocess.run(
                [str(self.bin_path), "+ctl", *args],
                env=env,
                capture_output=True,
                text=True,
                timeout=timeout,
                check=False,
            )
            if proc.returncode == 0:
                break
            detail = proc.stderr.strip() or proc.stdout.strip()
            if "could not connect to a running Adeck" in detail and attempt < 4:
                time.sleep(0.3)
                continue
            break
        assert proc is not None
        if proc.returncode != 0:
            detail = proc.stderr.strip() or proc.stdout.strip()
            raise RuntimeError(
                f"adeck +ctl {' '.join(args)} failed (rc={proc.returncode}): {detail} "
                f"[stdout={proc.stdout!r} stderr={proc.stderr!r}]"
            )
        out = proc.stdout.strip()
        if not out:
            return {}
        try:
            return json.loads(out)
        except json.JSONDecodeError:
            return out

    def send_agent(
        self,
        target: str,
        message: str,
        *,
        wait: bool = False,
        timeout: float = 30.0,
        wait_timeout: float = 20.0,
    ) -> Any:
        """Send a message to a live agent, respecting Adeck's 3s submission cooldown."""
        args = ["agent", "send", target]
        if wait:
            args += ["--wait", "--timeout", str(int(wait_timeout))]
        args.append(message)
        effective_timeout = max(timeout, wait_timeout + 10.0) if wait else timeout
        deadline = time.monotonic() + 8.0
        last = self._last_send_at.get(target)
        if last is not None:
            remaining = 3.2 - (time.monotonic() - last)
            if remaining > 0:
                time.sleep(remaining)
        while True:
            self._last_send_at[target] = time.monotonic()
            try:
                return self.ctl(*args, timeout=effective_timeout)
            except RuntimeError as exc:
                if "agent_busy" in str(exc) and time.monotonic() < deadline:
                    time.sleep(0.4)
                    continue
                raise

    def agent_list(self) -> list[dict[str, Any]]:
        res = self.ctl("agent", "list")
        if isinstance(res, dict):
            return list(res.get("agents", []))
        if isinstance(res, list):
            return res
        return []

    def mock_events(self) -> list[dict[str, Any]]:
        path = self.mock_state_dir / "events.jsonl"
        if not path.exists():
            return []
        out: list[dict[str, Any]] = []
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                out.append(json.loads(line))
            except Exception:
                pass
        return out

    def wait_for_mock_event(
        self,
        *,
        agent: str,
        kind: str,
        session_id: str | None = None,
        after_count: int = 0,
        predicate: Any = None,
        timeout: float = 15.0,
    ) -> dict[str, Any]:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            events = self.mock_events()
            for ev in events[after_count:]:
                if ev.get("agent") != agent or ev.get("kind") != kind:
                    continue
                if session_id and ev.get("session_id") != session_id:
                    continue
                if predicate and not predicate(ev):
                    continue
                return ev
            time.sleep(0.15)
        raise AssertionError(
            f"Timed out waiting for mock event agent={agent} kind={kind} session_id={session_id}"
        )

    def wait_for_live_agent(
        self,
        *,
        agent_id: str,
        surface_id: str | None = None,
        session_id: str | None = None,
        timeout: float = 15.0,
    ) -> dict[str, Any]:
        canonical = normalize_agent_id(agent_id)
        deadline = time.monotonic() + timeout
        last_snapshot: list[dict[str, Any]] = []
        while time.monotonic() < deadline:
            agents = self.agent_list()
            last_snapshot = agents
            for item in agents:
                src = normalize_agent_id(str(item.get("source", "")))
                if surface_id and str(item.get("surface_id", "")) != surface_id:
                    continue
                if session_id and str(item.get("session_id", "")) != session_id:
                    # Also match by surface_id when Adeck maps a mobile/hook session UUID.
                    if not surface_id:
                        continue
                if src == canonical:
                    return item
            time.sleep(0.25)
        raise AssertionError(
            f"Timed out waiting for live agent '{agent_id}' (surface={surface_id}, sid={session_id}). "
            f"Last agent list: {json.dumps(last_snapshot)}"
        )

    def wait_for_agent_gone(self, *, surface_id: str, timeout: float = 12.0) -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            agents = self.agent_list()
            if not any(str(a.get("surface_id", "")) == surface_id for a in agents):
                return
            time.sleep(0.25)
        raise AssertionError(f"Live agent on surface {surface_id} did not clear after exit")

    def wait_for_agent_terminal_tail(
        self,
        ctl_session_id: str,
        expected_substring: str,
        *,
        timeout: float = 10.0,
    ) -> str:
        """Wait for the live agent's terminal viewport tail to contain a marker."""
        deadline = time.monotonic() + timeout
        last_tail = ""
        while time.monotonic() < deadline:
            details = self.ctl("agent", "read", ctl_session_id)
            if isinstance(details, dict):
                last_tail = str(details.get("terminal_tail", ""))
                if expected_substring in last_tail:
                    return last_tail
            time.sleep(0.2)
        raise AssertionError(
            f"Timed out waiting for '{expected_substring}' on agent terminal tail "
            f"for session {ctl_session_id}; last tail: {last_tail[-500:]!r}"
        )

    def wait_for_file(self, rel_path: str, expected_substring: str, timeout: float = 12.0) -> None:
        target = self.fixture_repo / rel_path
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if target.exists():
                content = target.read_text(encoding="utf-8", errors="replace")
                if expected_substring in content:
                    return
            time.sleep(0.15)
        raise AssertionError(f"Timed out waiting for {rel_path} to contain '{expected_substring}'")

    def launch_agent_via_ctl(self, canonical_agent: str) -> tuple[dict[str, Any], dict[str, Any]]:
        """Launch a mock agent using `adeck +ctl agent launch` and wait for live binding."""
        catalog_id = self.catalog_id_map.get(canonical_agent, canonical_agent)
        before_events = len(self.mock_events())
        self.ctl("agent", "launch", "--agent", catalog_id, "--cwd", str(self.fixture_repo))

        start_ev = self.wait_for_mock_event(
            agent=canonical_agent,
            kind="session_start",
            after_count=before_events,
            timeout=15.0,
        )
        surface_id = str(start_ev.get("surface_id", ""))
        live = self.wait_for_live_agent(
            agent_id=canonical_agent,
            surface_id=surface_id or None,
            timeout=15.0,
        )
        return live, start_ev

    def launch_command_in_new_tab(self, command: str) -> str:
        """Open a fresh tab and type a shell command + CR via `+ctl send`."""
        surfaces = self.list_surfaces()
        base_surface = str(surfaces[0]["id"])
        before_ids = {str(s["id"]) for s in surfaces}
        self.ctl("new-tab", "--surface", base_surface)

        new_surface = ""
        deadline = time.monotonic() + 8.0
        while time.monotonic() < deadline:
            cur = self.list_surfaces()
            added = [str(s["id"]) for s in cur if str(s["id"]) not in before_ids]
            if added:
                new_surface = added[0]
                break
            time.sleep(0.15)
        if not new_surface:
            raise AssertionError("Failed to observe new terminal tab surface after new-tab")

        # Interactive shells may reset PATH from user rc files, so invoke the
        # mock launcher by absolute path to guarantee the deterministic mock
        # agent (never the developer's real CLI) runs in the new tab.
        parts = command.split()
        if parts:
            mock_exe = self.mock_bin_dir / parts[0]
            if mock_exe.is_file() and os.access(mock_exe, os.X_OK):
                parts[0] = str(mock_exe)
                command = " ".join(parts)

        # Wait for the shell prompt inside the new tab to render before typing.
        prompt_deadline = time.monotonic() + 5.0
        while time.monotonic() < prompt_deadline:
            screen = str(self.ctl("read", "--surface", new_surface, "--plain"))
            if screen.strip():
                break
            time.sleep(0.15)
        time.sleep(0.5)
        self.ctl("send", "--surface", new_surface, f"{command}\r")
        return new_surface

    def capture_visual_health(self, name: str) -> Path | None:
        if not self.proc or self.proc.poll() is not None:
            return None
        out_png = self.screenshots_dir / f"{name}.png"
        proc = subprocess.run(
            [str(VERIFY_SCRIPT), "capture", "--pid", str(self.proc.pid), "--out", str(out_png)],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 2:
            raise AssertionError(f"Blank/black screen detected in {out_png}: {proc.stderr} {proc.stdout}")
        if proc.returncode != 0:
            # Window capture may fail on headless/locked displays without Screen Recording permission;
            # keep non-fatal note unless blank check failed.
            return None
        return out_png


# MARK: - Scenarios


def scenario_agent_matrix(harness: IsolatedAdeckHarness, agents: list[str]) -> str:
    verified: list[str] = []
    for agent_id in agents:
        canonical = normalize_agent_id(agent_id)
        live, start_ev = harness.launch_agent_via_ctl(canonical)
        ctl_sid = str(live["session_id"])
        mock_sid = str(start_ev["session_id"])
        surface_id = str(live["surface_id"])

        fname = f"matrix_{canonical}.txt"
        marker = f"verified-{canonical}-{mock_sid}"
        before = len(harness.mock_events())

        # Drive the live agent through Adeck's inter-agent messaging API.
        harness.send_agent(ctl_sid, f"WRITE_FILE {fname} {marker}", wait=True, wait_timeout=20.0)
        harness.wait_for_file(fname, marker, timeout=12.0)
        harness.wait_for_mock_event(
            agent=canonical,
            kind="hook_send",
            session_id=mock_sid,
            after_count=before,
            predicate=lambda e: e.get("event") == "Stop",
            timeout=10.0,
        )

        # Verify terminal viewport shows the mock agent's deterministic completion line.
        harness.wait_for_agent_terminal_tail(ctl_sid, f"WROTE {fname}", timeout=10.0)

        # Clean exit.
        harness.send_agent(ctl_sid, "exit")
        harness.wait_for_mock_event(
            agent=canonical,
            kind="session_end",
            session_id=mock_sid,
            after_count=before,
            timeout=10.0,
        )
        harness.wait_for_agent_gone(surface_id=surface_id, timeout=12.0)
        verified.append(canonical)

    harness.capture_visual_health("l2-agent-matrix")
    return f"Verified {len(verified)} agents: {', '.join(verified)}"


def scenario_agent_interrupt(harness: IsolatedAdeckHarness, agents: list[str]) -> str:
    chosen = [normalize_agent_id(a) for a in agents if normalize_agent_id(a) in ("claude", "codex")]
    if not chosen:
        chosen = [normalize_agent_id(agents[0])]

    for canonical in chosen:
        live, start_ev = harness.launch_agent_via_ctl(canonical)
        ctl_sid = str(live["session_id"])
        mock_sid = str(start_ev["session_id"])
        surface_id = str(live["surface_id"])

        before = len(harness.mock_events())
        harness.send_agent(ctl_sid, "SLOW_TASK 15")
        harness.wait_for_mock_event(
            agent=canonical,
            kind="hook_send",
            session_id=mock_sid,
            after_count=before,
            predicate=lambda e: e.get("event") == "PreToolUse",
            timeout=10.0,
        )

        # Interrupt via +ctl agent interrupt and confirm clean cancellation.
        harness.ctl("agent", "interrupt", ctl_sid)
        done_ev = harness.wait_for_mock_event(
            agent=canonical,
            kind="slow_task_finished",
            session_id=mock_sid,
            after_count=before,
            timeout=10.0,
        )
        if done_ev.get("interrupted") is not True:
            raise AssertionError(f"Expected slow_task_finished(interrupted=True) for {canonical}, got {done_ev}")

        # Verify the agent recovers and completes a follow-up task after interruption.
        fname = f"after_interrupt_{canonical}.txt"
        harness.send_agent(ctl_sid, f"WRITE_FILE {fname} recovered-ok", wait=True, wait_timeout=20.0)
        harness.wait_for_file(fname, "recovered-ok", timeout=10.0)

        harness.send_agent(ctl_sid, "exit")
        harness.wait_for_agent_gone(surface_id=surface_id, timeout=12.0)

    return f"Interrupted and recovered cleanly for: {', '.join(chosen)}"


def scenario_agent_approval(harness: IsolatedAdeckHarness, _agents: list[str]) -> str:
    canonical = "claude"
    live, start_ev = harness.launch_agent_via_ctl(canonical)
    ctl_sid = str(live["session_id"])
    mock_sid = str(start_ev["session_id"])
    surface_id = str(live["surface_id"])

    resolved_decisions: list[str] = []
    for decision in ("allow", "deny"):
        before = len(harness.mock_events())
        harness.send_agent(ctl_sid, f"APPROVAL_TASK echo-pipeline-{decision}")

        # Wait for Adeck's HookServer to surface the open PermissionRequest prompt.
        prompt_id = ""
        deadline = time.monotonic() + 12.0
        while time.monotonic() < deadline:
            details = harness.ctl("agent", "read", ctl_sid)
            open_prompts = details.get("open_prompts", []) if isinstance(details, dict) else []
            if open_prompts:
                prompt_id = str(open_prompts[0].get("prompt_id", ""))
                if prompt_id:
                    break
            time.sleep(0.25)

        if not prompt_id:
            raise AssertionError(
                f"Timed out waiting for PermissionRequest ({decision}) in `agent read` open_prompts"
            )

        harness.ctl("agent", "resolve-prompt", prompt_id, "--decision", decision)
        harness.wait_for_mock_event(
            agent=canonical,
            kind="hook_response",
            session_id=mock_sid,
            after_count=before,
            timeout=10.0,
        )
        harness.wait_for_mock_event(
            agent=canonical,
            kind="hook_send",
            session_id=mock_sid,
            after_count=before,
            predicate=lambda e: e.get("event") == "Stop",
            timeout=10.0,
        )
        harness.wait_for_agent_terminal_tail(ctl_sid, f"APPROVAL_RESULT={decision}", timeout=10.0)
        resolved_decisions.append(f"{decision}({prompt_id[:8]})")

    harness.send_agent(ctl_sid, "exit")
    harness.wait_for_agent_gone(surface_id=surface_id, timeout=12.0)
    return f"Resolved PermissionRequest prompts: {', '.join(resolved_decisions)}"


def scenario_agent_close_restore(harness: IsolatedAdeckHarness, agents: list[str]) -> str:
    resume_templates = load_resume_templates()
    candidates = [
        normalize_agent_id(a)
        for a in agents
        if normalize_agent_id(a) in ("claude", "codex", "traecli") and normalize_agent_id(a) in resume_templates
    ]
    if not candidates:
        candidates = ["claude"]

    resumed_ok: list[str] = []
    for canonical in candidates:
        live, start_ev = harness.launch_agent_via_ctl(canonical)
        ctl_sid = str(live["session_id"])
        mock_sid = str(start_ev["session_id"])
        surface_id = str(live["surface_id"])

        # Execute 2 turns before closing.
        harness.send_agent(ctl_sid, f"WRITE_FILE close_{canonical}_t1.txt turn1", wait=True, wait_timeout=20.0)
        harness.wait_for_file(f"close_{canonical}_t1.txt", "turn1", timeout=10.0)
        harness.send_agent(ctl_sid, f"WRITE_FILE close_{canonical}_t2.txt turn2", wait=True, wait_timeout=20.0)
        harness.wait_for_file(f"close_{canonical}_t2.txt", "turn2", timeout=10.0)

        before_exit = len(harness.mock_events())
        harness.send_agent(ctl_sid, "exit")
        harness.wait_for_mock_event(
            agent=canonical,
            kind="session_end",
            session_id=mock_sid,
            after_count=before_exit,
            timeout=10.0,
        )
        harness.wait_for_agent_gone(surface_id=surface_id, timeout=12.0)

        # Resume the exact closed session using AgentCapabilities.json's canonical resume template.
        resume_cmd = resume_templates[canonical].replace("{{sessionId}}", mock_sid)
        before_resume = len(harness.mock_events())
        resumed_surface = harness.launch_command_in_new_tab(resume_cmd)

        resumed_ev = harness.wait_for_mock_event(
            agent=canonical,
            kind="session_start",
            session_id=mock_sid,
            after_count=before_resume,
            predicate=lambda e: e.get("resumed") is True,
            timeout=15.0,
        )
        if resumed_ev.get("prior_turns") != 2:
            raise AssertionError(
                f"Expected prior_turns=2 on resumed {canonical} session {mock_sid}, got {resumed_ev.get('prior_turns')}"
            )

        # `+ctl list` exposes core surface IDs, while agent items use the
        # Ghostty surface UUID reported by the mock's SessionStart event.
        resumed_surface_uuid = str(resumed_ev.get("surface_id") or resumed_surface)
        resumed_live = harness.wait_for_live_agent(
            agent_id=canonical,
            surface_id=resumed_surface_uuid,
            timeout=15.0,
        )
        resumed_ctl_sid = str(resumed_live["session_id"])

        harness.send_agent(resumed_ctl_sid, f"WRITE_FILE close_{canonical}_t3.txt turn3", wait=True, wait_timeout=20.0)
        harness.wait_for_file(f"close_{canonical}_t3.txt", "turn3", timeout=10.0)

        harness.send_agent(resumed_ctl_sid, "exit")
        harness.wait_for_agent_gone(surface_id=resumed_surface_uuid, timeout=12.0)
        resumed_ok.append(canonical)

    return f"Closed and resumed sessions preserving turns for: {', '.join(resumed_ok)}"


def scenario_agent_concurrent(harness: IsolatedAdeckHarness, agents: list[str]) -> str:
    chosen = [normalize_agent_id(a) for a in agents if normalize_agent_id(a) in ("claude", "codex", "traecli")]
    if len(chosen) < 2:
        chosen = ["claude", "codex"]

    launched: list[tuple[str, str, str, str]] = []  # (canonical, ctl_sid, mock_sid, surface_id)
    for canonical in chosen:
        live, start_ev = harness.launch_agent_via_ctl(canonical)
        launched.append((canonical, str(live["session_id"]), str(start_ev["session_id"]), str(live["surface_id"])))

    # Assert all surfaces and session IDs are simultaneously live and distinct.
    live_all = harness.agent_list()
    live_surfaces = {str(a.get("surface_id", "")) for a in live_all}
    expected_surfaces = {surf for _, _, _, surf in launched}
    if not expected_surfaces.issubset(live_surfaces):
        raise AssertionError(f"Expected all concurrent surfaces {expected_surfaces} in live list {live_surfaces}")

    # Dispatch independent tasks without waiting sequentially, then verify all finish cleanly.
    for canonical, ctl_sid, mock_sid, _ in launched:
        harness.send_agent(ctl_sid, f"WRITE_FILE concurrent_{canonical}.txt isolated-{mock_sid}")

    for canonical, _, mock_sid, _ in launched:
        harness.wait_for_file(f"concurrent_{canonical}.txt", f"isolated-{mock_sid}", timeout=15.0)

    harness.capture_visual_health("l2-agent-concurrent")

    for _, ctl_sid, _, surface_id in launched:
        harness.send_agent(ctl_sid, "exit")
        harness.wait_for_agent_gone(surface_id=surface_id, timeout=12.0)

    return f"Ran {len(launched)} agents concurrently with full isolation: {', '.join(chosen)}"


def scenario_agent_controls(harness: IsolatedAdeckHarness, agents: list[str]) -> str:
    """Verify live Agent runtime controls (/model, /effort, /permissions, /compact) and `agent read`."""
    chosen = [normalize_agent_id(a) for a in agents if normalize_agent_id(a) in ("claude", "codex")]
    if not chosen:
        chosen = [normalize_agent_id(agents[0])]

    verified: list[str] = []
    for canonical in chosen:
        live, start_ev = harness.launch_agent_via_ctl(canonical)
        ctl_sid = str(live["session_id"])
        mock_sid = str(start_ev["session_id"])
        surface_id = str(live["surface_id"])

        before = len(harness.mock_events())
        target_model = "claude-opus-4-6" if canonical == "claude" else "gpt-5.4-codex"
        harness.send_agent(ctl_sid, f"/model {target_model}")
        harness.wait_for_mock_event(
            agent=canonical,
            kind="model_switched",
            session_id=mock_sid,
            after_count=before,
            predicate=lambda e, m=target_model: e.get("model") == m,
            timeout=10.0,
        )

        harness.send_agent(ctl_sid, "/effort high")
        harness.wait_for_mock_event(
            agent=canonical,
            kind="effort_switched",
            session_id=mock_sid,
            after_count=before,
            predicate=lambda e: e.get("effort") == "high",
            timeout=10.0,
        )

        harness.send_agent(ctl_sid, "/permissions accept-edits")
        harness.wait_for_mock_event(
            agent=canonical,
            kind="mode_switched",
            session_id=mock_sid,
            after_count=before,
            predicate=lambda e: e.get("mode") == "accept-edits",
            timeout=10.0,
        )

        harness.send_agent(ctl_sid, "/compact")
        harness.wait_for_mock_event(
            agent=canonical,
            kind="compact_requested",
            session_id=mock_sid,
            after_count=before,
            timeout=10.0,
        )

        harness.wait_for_agent_terminal_tail(ctl_sid, "COMPACTED", timeout=10.0)
        details = harness.ctl("agent", "read", ctl_sid)
        if not isinstance(details, dict) or not str(details.get("terminal_tail", "")).strip():
            raise AssertionError(f"`agent read` returned empty terminal_tail for {canonical}: {details}")

        harness.send_agent(ctl_sid, "exit")
        harness.wait_for_agent_gone(surface_id=surface_id, timeout=12.0)
        verified.append(canonical)

    return f"Verified model/effort/mode/compact controls for: {', '.join(verified)}"


def scenario_ctl_config_and_subproject(harness: IsolatedAdeckHarness, _agents: list[str]) -> str:
    """Verify `+ctl config` round-trip, `+ctl subproject` CRUD, and terminal split/details."""
    surfaces = harness.list_surfaces()
    if not surfaces:
        raise AssertionError("Expected at least one open terminal surface")
    base_surface = str(surfaces[0]["id"])

    # 1. `+ctl details` returns live terminal metadata.
    details = harness.ctl("details", "--surface", base_surface)
    if not isinstance(details, dict) or not details.get("pid"):
        raise AssertionError(f"Unexpected `+ctl details` response: {details}")

    # 2. `+ctl config list/get` returns registered settings cleanly.
    cfg_list = harness.ctl("config", "list", "--query", "handle-approvals")
    if not isinstance(cfg_list, (dict, list)) or not cfg_list:
        raise AssertionError(f"Expected non-empty `+ctl config list` response, got {cfg_list}")
    cfg_get = harness.ctl("config", "get", "agent.handle-approvals-in-status")
    if not isinstance(cfg_get, dict) or "value" not in cfg_get:
        raise AssertionError(f"Expected `+ctl config get` value payload, got {cfg_get}")

    # 3. `+ctl subproject` add -> list -> rename -> remove inside fixture repo.
    sub_dir = harness.fixture_repo / "sub-service"
    sub_dir.mkdir(parents=True, exist_ok=True)
    ws = str(harness.fixture_repo)
    harness.ctl("subproject", "add", str(sub_dir), "--name", "SubSvc", "--workspace", ws)
    listed = harness.ctl("subproject", "list", "--workspace", ws)
    items = listed.get("sub_projects", listed.get("items", [])) if isinstance(listed, dict) else listed
    if not any("SubSvc" in json.dumps(item) or "sub-service" in json.dumps(item) for item in (items or [])):
        raise AssertionError(f"Added subproject not found in list output: {listed}")

    harness.ctl("subproject", "rename", "SubSvc", "SubSvcRenamed", "--workspace", ws)
    listed2 = harness.ctl("subproject", "list", "--workspace", ws)
    if "SubSvcRenamed" not in json.dumps(listed2):
        raise AssertionError(f"Renamed subproject not reflected in list output: {listed2}")

    harness.ctl("subproject", "remove", "SubSvcRenamed", "--workspace", ws)
    listed3 = harness.ctl("subproject", "list", "--workspace", ws)
    if "SubSvcRenamed" in json.dumps(listed3):
        raise AssertionError(f"Removed subproject still present in list output: {listed3}")

    # 4. `+ctl split` creates a distinct split surface in the same window.
    before_ids = {str(s["id"]) for s in harness.list_surfaces()}
    harness.ctl("split", "--surface", base_surface, "--direction", "right")
    deadline = time.monotonic() + 8.0
    added: list[str] = []
    while time.monotonic() < deadline:
        after_ids = {str(s["id"]) for s in harness.list_surfaces()}
        added = sorted(after_ids - before_ids)
        if added:
            break
        time.sleep(0.15)
    if not added:
        raise AssertionError("Expected `+ctl split` to create a new terminal surface")

    return f"Verified +ctl details, config, subproject CRUD, and split ({added[0]})"


SCENARIO_DISPATCH = {
    "S-AGENT-MATRIX": scenario_agent_matrix,
    "S-AGENT-INTERRUPT": scenario_agent_interrupt,
    "S-AGENT-APPROVAL": scenario_agent_approval,
    "S-AGENT-CLOSE-RESTORE": scenario_agent_close_restore,
    "S-AGENT-CONCURRENT": scenario_agent_concurrent,
    "S-AGENT-CONTROLS": scenario_agent_controls,
    "S-CTL-CONFIG-AND-SUBPROJECT": scenario_ctl_config_and_subproject,
}


def main() -> int:
    parser = argparse.ArgumentParser(description="Run L2 isolated Adeck multi-agent E2E scenarios.")
    parser.add_argument(
        "--app",
        default="",
        help="Path to a Debug Adeck.app (*.debug). Auto-discovers the freshest Debug bundle when omitted.",
    )
    parser.add_argument("--run-dir", required=True, help="Directory for logs, mock state, screenshots, results")
    parser.add_argument("--results-file", required=True, help="Path to append JSONL scenario result records")
    parser.add_argument(
        "--scenarios",
        default=",".join(ALL_SCENARIOS),
        help="Comma-separated scenario IDs to run",
    )
    parser.add_argument(
        "--agents",
        default=",".join(DEFAULT_AGENTS),
        help="Comma-separated agent IDs for matrix scenarios",
    )
    parser.add_argument("--keep-artifacts", action="store_true", help="Keep mock state and fixture repo")
    args = parser.parse_args()

    selected = [s.strip() for s in args.scenarios.split(",") if s.strip()]
    agents = [normalize_agent_id(a) for a in args.agents.split(",") if a.strip()]
    run_dir = Path(args.run_dir)
    results_file = Path(args.results_file)

    harness = IsolatedAdeckHarness(
        app_bundle=Path(args.app) if args.app else None,
        run_dir=run_dir,
        keep_artifacts=args.keep_artifacts,
    )

    any_failed = False
    try:
        print(f"[agent-e2e] Launching isolated Debug Adeck from {harness.app_bundle} ...")
        harness.start()
        print(f"[agent-e2e] Isolated sockets ready (ctl={harness.ctl_sock.name}, agents={agents})")

        for sid in selected:
            fn = SCENARIO_DISPATCH.get(sid)
            if fn is None:
                raise ValueError(f"Unknown L2 scenario: {sid}")
            t0 = time.monotonic()
            print(f"[agent-e2e] >>> Running {sid} ...")
            try:
                detail = fn(harness, agents)
                status = "PASS"
                print(f"[agent-e2e] PASS {sid}: {detail}")
            except Exception as exc:
                status = "FAIL"
                detail = str(exc)
                any_failed = True
                print(f"[agent-e2e] FAIL {sid}: {detail}", file=sys.stderr)
                harness.capture_visual_health(f"fail-{sid.lower()}")
            duration = round(time.monotonic() - t0, 2)
            record = {
                "id": sid,
                "layer": "L2",
                "status": status,
                "duration_sec": duration,
                "detail": detail,
                "log_file": str(run_dir / "adeck-stderr.log"),
            }
            with results_file.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(record, ensure_ascii=False) + "\n")
    finally:
        print("[agent-e2e] Stopping isolated Adeck instance and cleaning sockets ...")
        harness.stop()

    return 1 if any_failed else 0


if __name__ == "__main__":
    sys.exit(main())
