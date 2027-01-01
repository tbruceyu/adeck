#!/usr/bin/env python3
"""
Headless L1 unit tests for Adeck's automated test pipeline harness:
- `mock_agent_engine.py` across all 7 primary agents (WRITE_FILE, SLOW_TASK +
  Esc interrupt in cbreak mode, /model, /effort, /permissions, /compact,
  session resume with prior_turns preservation, headless mode, probe subcommands).
- `check-case-sync.py` registry integrity, agent parity, and glob matching.
- `report.py` JSON / Markdown / HTML report generation.
"""

from __future__ import annotations

import json
import os
import pty
import select
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[3]
PIPELINE_DIR = REPO_ROOT / "Testing/pipeline"
MOCK_ENGINE = PIPELINE_DIR / "mock-agents/mock_agent_engine.py"
MOCK_BUILD = PIPELINE_DIR / "mock-agents/build-mock-bin.sh"
CASE_SYNC = PIPELINE_DIR / "check-case-sync.py"
RULE_SYNC = REPO_ROOT / ".agents/scripts/check-rules-sync.py"
RULE_REGISTRY = REPO_ROOT / ".agents/rules/registry.json"
CODE_BOUNDARIES = REPO_ROOT / ".agents/scripts/check-code-boundaries.py"
CODE_BOUNDARY_BASELINE = REPO_ROOT / ".agents/scripts/code-boundary-baseline.json"
REPORT_SCRIPT = PIPELINE_DIR / "report.py"
CASES_PATH = PIPELINE_DIR / "cases.json"

sys.path.insert(0, str(PIPELINE_DIR))
import importlib.util


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class PipelineHarnessTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="adeck-pipeline-unit-")
        self.tmp_dir = Path(self._tmp.name)
        self.state_dir = self.tmp_dir / "mock-state"
        self.work_dir = self.tmp_dir / "workspace"
        self.state_dir.mkdir(parents=True, exist_ok=True)
        self.work_dir.mkdir(parents=True, exist_ok=True)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _base_env(self) -> dict[str, str]:
        env = os.environ.copy()
        env["ADECK_MOCK_STATE_DIR"] = str(self.state_dir)
        env["ADECK_MOCK_AGENT_ENGINE"] = str(MOCK_ENGINE)
        env["ADECK_MOCK_PYTHON"] = sys.executable
        env.pop("ADECK_HOOK_SOCKET_PATH", None)
        return env

    def _read_events(self) -> list[dict]:
        p = self.state_dir / "events.jsonl"
        if not p.exists():
            return []
        return [json.loads(line) for line in p.read_text(encoding="utf-8").splitlines() if line.strip()]

    def test_mock_engine_probe_subcommands_exit_silently(self) -> None:
        proc = subprocess.run(
            [sys.executable, "-u", str(MOCK_ENGINE), "--agent", "agy", "--parent-pid", "1", "--", "usage", "--json"],
            cwd=str(self.work_dir),
            env=self._base_env(),
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        self.assertEqual(proc.returncode, 0)
        self.assertEqual(proc.stdout.strip(), "{}")
        self.assertEqual(self._read_events(), [])

    def test_mock_engine_headless_mode_all_primary_agents(self) -> None:
        cases = json.loads(CASES_PATH.read_text(encoding="utf-8"))
        primary_agents = cases["primary_agents"]
        argv0_map = {"cursor": "cursor-agent"}
        flag_map = {
            "claude": ["-p", "hello world"],
            "codex": ["exec", "hello world"],
            "cursor": ["-p", "hello world"],
            "traecli": ["exec", "hello world"],
            "agy": ["-p", "hello world"],
            "gemini": ["-p", "hello world"],
            "opencode": ["run", "hello world"],
        }
        for agent in primary_agents:
            argv0 = argv0_map.get(agent, agent)
            proc = subprocess.run(
                [sys.executable, "-u", str(MOCK_ENGINE), "--agent", argv0, "--parent-pid", "1", "--", *flag_map[agent]],
                cwd=str(self.work_dir),
                env=self._base_env(),
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, f"{agent} failed: {proc.stderr}")
            self.assertIn("HEADLESS_DONE", proc.stdout, f"{agent} missing HEADLESS_DONE output")

    def test_mock_engine_interactive_controls_write_and_resume(self) -> None:
        script_input = "\n".join(
            [
                "WRITE_FILE out.txt alpha-1",
                "/model claude-opus-4-6",
                "/effort high",
                "/permissions accept-edits",
                "/compact",
                "exit",
            ]
        ) + "\n"
        proc = subprocess.run(
            [sys.executable, "-u", str(MOCK_ENGINE), "--agent", "claude", "--parent-pid", "1", "--"],
            input=script_input,
            cwd=str(self.work_dir),
            env=self._base_env(),
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual((self.work_dir / "out.txt").read_text(encoding="utf-8").strip(), "alpha-1")
        self.assertIn("MODEL_SET=claude-opus-4-6", proc.stdout)
        self.assertIn("EFFORT_SET=high", proc.stdout)
        self.assertIn("COMPACTED", proc.stdout)

        events = self._read_events()
        start_ev = next(e for e in events if e.get("kind") == "session_start")
        sid = start_ev["session_id"]
        self.assertTrue(any(e.get("kind") == "model_switched" and e.get("model") == "claude-opus-4-6" for e in events))
        self.assertTrue(any(e.get("kind") == "effort_switched" and e.get("effort") == "high" for e in events))
        self.assertTrue(any(e.get("kind") == "mode_switched" and e.get("mode") == "accept-edits" for e in events))
        self.assertTrue(any(e.get("kind") == "compact_requested" for e in events))

        # Resume exact session ID and confirm persisted turns & model/effort state.
        proc2 = subprocess.run(
            [sys.executable, "-u", str(MOCK_ENGINE), "--agent", "claude", "--parent-pid", "1", "--", "--resume", sid],
            input="WRITE_FILE out2.txt beta-2\nexit\n",
            cwd=str(self.work_dir),
            env=self._base_env(),
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        self.assertEqual(proc2.returncode, 0, proc2.stderr)
        self.assertEqual((self.work_dir / "out2.txt").read_text(encoding="utf-8").strip(), "beta-2")
        events2 = self._read_events()
        resumed = next(
            e for e in events2 if e.get("kind") == "session_start" and e.get("resumed") is True and e.get("session_id") == sid
        )
        self.assertEqual(resumed["prior_turns"], 1)

    def test_mock_engine_slow_task_interrupts_on_raw_escape_over_pty(self) -> None:
        master_fd, slave_fd = pty.openpty()
        proc = subprocess.Popen(
            [sys.executable, "-u", str(MOCK_ENGINE), "--agent", "claude", "--parent-pid", "1", "--"],
            stdin=slave_fd,
            stdout=slave_fd,
            stderr=slave_fd,
            cwd=str(self.work_dir),
            env=self._base_env(),
            close_fds=True,
        )
        os.close(slave_fd)
        try:
            # Wait deterministically for the interactive prompt before typing.
            output = b""
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline and b"claude> " not in output:
                r, _, _ = select.select([master_fd], [], [], 0.2)
                if r:
                    output += os.read(master_fd, 4096)
            self.assertIn(b"claude> ", output)

            os.write(master_fd, b"SLOW_TASK 15\r")

            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline and b"SLOW_TASK_STARTED" not in output:
                r, _, _ = select.select([master_fd], [], [], 0.2)
                if r:
                    output += os.read(master_fd, 4096)
            self.assertIn(b"SLOW_TASK_STARTED", output)

            os.write(master_fd, b"\x1b")
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline and b"INTERRUPTED" not in output:
                r, _, _ = select.select([master_fd], [], [], 0.2)
                if r:
                    output += os.read(master_fd, 4096)
            self.assertIn(b"INTERRUPTED", output)

            # Wait for the next prompt after interruption before sending exit.
            after_int = output.split(b"INTERRUPTED", 1)[1]
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline and b"claude> " not in after_int:
                r, _, _ = select.select([master_fd], [], [], 0.2)
                if r:
                    chunk = os.read(master_fd, 4096)
                    output += chunk
                    after_int += chunk
            self.assertIn(b"claude> ", after_int)

            os.write(master_fd, b"exit\r")
            end_deadline = time.monotonic() + 5.0
            while proc.poll() is None and time.monotonic() < end_deadline:
                r, _, _ = select.select([master_fd], [], [], 0.1)
                if r:
                    try:
                        chunk = os.read(master_fd, 4096)
                        if not chunk:
                            break
                        output += chunk
                    except OSError:
                        break
            proc.wait(timeout=2)
            self.assertEqual(proc.returncode, 0)
        finally:
            try:
                os.close(master_fd)
            except OSError:
                pass
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3)

        events = self._read_events()
        self.assertTrue(
            any(e.get("kind") == "slow_task_finished" and e.get("interrupted") is True for e in events)
        )

    def test_case_sync_gate_and_glob_matching(self) -> None:
        sync_mod = _load_module("check_case_sync", CASE_SYNC)
        cases = sync_mod.load_json(CASES_PATH)
        self.assertEqual(sync_mod.check_registry_integrity(cases), [])
        self.assertEqual(sync_mod.check_agent_parity(cases), [])
        self.assertEqual(sync_mod.check_targets_exist(cases), [])
        self.assertTrue(sync_mod.glob_matches("Desktop/Mac/AdeckKit/Sources/AdeckHUD/HookServer.swift", "Desktop/Mac/AdeckKit/Sources/**"))
        self.assertFalse(sync_mod.glob_matches("Server/app.py", "Desktop/Mac/AdeckKit/Sources/**"))

    def test_rule_sync_gate_index_and_diff_impact(self) -> None:
        rule_mod = _load_module("check_rules_sync", RULE_SYNC)
        registry = rule_mod.load_json(RULE_REGISTRY)
        self.assertEqual(rule_mod.check_registry_integrity(registry), [])
        self.assertEqual(rule_mod.check_entrypoint_coverage_and_links(registry), [])
        self.assertEqual(rule_mod.sync_or_check_index(registry, write=False), [])

        # Verify `**/` glob matching supports zero and multiple intermediate directories.
        self.assertTrue(rule_mod.glob_matches("a/b.swift", "a/**/b.swift"))
        self.assertTrue(rule_mod.glob_matches("a/x/y/b.swift", "a/**/b.swift"))
        self.assertFalse(rule_mod.glob_matches("a/xb.swift", "a/**/b.swift"))
        self.assertFalse(rule_mod.glob_matches("a/x/y.swift", "a/*.swift"))

        # Verify diff impact flags impacted rules and detects when updated in the same diff.
        unupdated = rule_mod.compute_diff_impact(
            registry,
            ["Desktop/Mac/Sources/Features/Terminal/VisualAgentCreationView.swift"],
        )
        interaction_entry = next(item for item in unupdated if item["id"] == "R-INTERACTIONS")
        self.assertFalse(interaction_entry["already_updated"])

        updated = rule_mod.compute_diff_impact(
            registry,
            [
                "Desktop/Mac/Sources/Features/Terminal/VisualAgentCreationView.swift",
                ".agents/rules/complete-feature-interactions.md",
            ],
        )
        interaction_entry_updated = next(item for item in updated if item["id"] == "R-INTERACTIONS")
        self.assertTrue(interaction_entry_updated["already_updated"])

        # Verify orphan rule files, dead globs, broad globs, broken links/source paths,
        # and forbidden `git add -A` in Cursor rules are caught deterministically.
        fixture_root = self.tmp_dir / "fake-repo"
        (fixture_root / ".agents/rules").mkdir(parents=True, exist_ok=True)
        (fixture_root / ".cursor/rules").mkdir(parents=True, exist_ok=True)
        (fixture_root / "Rules").mkdir(parents=True, exist_ok=True)
        (fixture_root / "src").mkdir(parents=True, exist_ok=True)
        (fixture_root / "src/a.txt").write_text("ok\n", encoding="utf-8")
        (fixture_root / "many").mkdir(parents=True, exist_ok=True)
        for idx in range(rule_mod.MAX_GLOB_MATCH_COUNT + 5):
            (fixture_root / f"many/file_{idx}.swift").write_text("// ok\n", encoding="utf-8")

        (fixture_root / ".agents/rules/known.md").write_text(
            "# Known\nSee `.agents/rules/missing.md` and `Desktop/Mac/Sources/MissingFile.swift`.\n",
            encoding="utf-8",
        )
        (fixture_root / ".agents/rules/orphan.md").write_text("# Orphan\n", encoding="utf-8")
        (fixture_root / ".cursor/rules/bad.mdc").write_text(
            "---\ndescription: test\n---\n```bash\ngit add -A\n```\n",
            encoding="utf-8",
        )
        (fixture_root / "AGENTS.md").write_text("Follow `.agents/rules/known.md`.\n", encoding="utf-8")
        fake_registry = {
            "schema_version": 1,
            "updated_at": "2026-12-26",
            "rules": [
                {
                    "id": "R-KNOWN",
                    "title": "Known Rule",
                    "category": "governance",
                    "path": ".agents/rules/known.md",
                    "watched_globs": ["src/**", "dead-dir/**", "many/**"],
                    "update_triggers": ["Any src contract changes"],
                    "mirrors": [],
                }
            ],
        }
        integrity_errors = rule_mod.check_registry_integrity(fake_registry, repo_root=fixture_root)
        self.assertTrue(any("orphan.md" in e for e in integrity_errors), integrity_errors)
        self.assertTrue(any("dead watched_glob" in e and "dead-dir/**" in e for e in integrity_errors), integrity_errors)
        self.assertTrue(any("overly broad watched_glob" in e and "many/**" in e for e in integrity_errors), integrity_errors)

        # Opting into `allow_broad_glob: true` permits intentional broad globs.
        fake_registry["rules"][0]["watched_globs"] = ["src/**", "many/**"]
        fake_registry["rules"][0]["allow_broad_glob"] = True
        opt_in_errors = rule_mod.check_registry_integrity(fake_registry, repo_root=fixture_root)
        self.assertFalse(any("overly broad watched_glob" in e for e in opt_in_errors), opt_in_errors)

        link_errors = rule_mod.check_entrypoint_coverage_and_links(fake_registry, repo_root=fixture_root)
        self.assertTrue(any("missing.md" in e for e in link_errors), link_errors)
        self.assertTrue(any("MissingFile.swift" in e for e in link_errors), link_errors)
        self.assertTrue(any("git add -A" in e for e in link_errors), link_errors)

    def test_code_boundaries_gate_enforces_baseline_ratchet(self) -> None:
        cb_mod = _load_module("check_code_boundaries", CODE_BOUNDARIES)
        baseline = json.loads(CODE_BOUNDARY_BASELINE.read_text(encoding="utf-8"))
        live_findings = cb_mod.scan_repository(REPO_ROOT)
        regressions, _ = cb_mod.evaluate_against_baseline(live_findings, baseline)
        self.assertEqual(regressions, [], f"Live repo regressed against baseline: {regressions}")

        # Verify scanner accuracy and baseline ratchet on a synthetic fixture repo.
        fixture = self.tmp_dir / "boundary-repo"
        src_dir = fixture / "Desktop/Mac/Sources/Features/Terminal"
        helpers_dir = fixture / "Desktop/Mac/Sources/Helpers"
        core_dir = fixture / "Desktop/Mac/AdeckKit/Sources/AdeckCore"
        src_dir.mkdir(parents=True, exist_ok=True)
        helpers_dir.mkdir(parents=True, exist_ok=True)
        core_dir.mkdir(parents=True, exist_ok=True)

        # Approved exemptions should produce zero findings.
        (helpers_dir / "AdeckStorage.swift").write_text(
            "sqlite3_open_v2(path, &db, 0, nil)\n",
            encoding="utf-8",
        )
        (core_dir / "WarpPaneResolver.swift").write_text(
            "sqlite3_open_v2(path, &db, 0, nil)\n",
            encoding="utf-8",
        )
        (helpers_dir / "WorkspaceTarget.swift").write_text(
            'let py = """\n# glob /*.jsonl must not start Swift block comment\nprint("py")\nlet p = "~/.claude/projects"\n"""\n',
            encoding="utf-8",
        )
        # Non-exempt file with comments ignored and real hits counted.
        sample_file = src_dir / "Sample.swift"
        sample_file.write_text(
            "\n".join(
                [
                    "// sqlite3_open_v2(ignored, &db, 0, nil)",
                    "/* DispatchSemaphore(value: 0) */",
                    "func print(_ x: String) {}",
                    "let sem = DispatchSemaphore(value: 0)",
                    'NSLog("legacy")',
                ]
            )
            + "\n",
            encoding="utf-8",
        )

        initial = cb_mod.scan_repository(fixture)
        self.assertEqual(initial["upper-layer-sqlite"], {})
        self.assertEqual(initial["upper-layer-transcript-path"], {"Desktop/Mac/Sources/Helpers/WorkspaceTarget.swift": [4]})
        self.assertEqual(initial["sync-semaphore-wait"], {"Desktop/Mac/Sources/Features/Terminal/Sample.swift": [4]})
        self.assertEqual(initial["raw-print-nslog"], {"Desktop/Mac/Sources/Features/Terminal/Sample.swift": [5]})

        frozen = cb_mod.findings_to_baseline(initial)
        reg0, imp0 = cb_mod.evaluate_against_baseline(initial, frozen)
        self.assertEqual(reg0, [])
        self.assertEqual(imp0, [])

        # Adding a new sqlite3_open_v2 triggers a regression.
        sample_file.write_text(
            sample_file.read_text(encoding="utf-8") + "sqlite3_open_v2(bad, &db, 0, nil)\n",
            encoding="utf-8",
        )
        reg1, _ = cb_mod.evaluate_against_baseline(cb_mod.scan_repository(fixture), frozen)
        self.assertEqual(len(reg1), 1)
        self.assertEqual(reg1[0]["rule"], "upper-layer-sqlite")

        # Removing the legacy NSLog passes and reports an improvement.
        sample_file.write_text("let sem = DispatchSemaphore(value: 0)\n", encoding="utf-8")
        reg2, imp2 = cb_mod.evaluate_against_baseline(cb_mod.scan_repository(fixture), frozen)
        self.assertEqual(reg2, [])
        self.assertEqual(len(imp2), 1)
        self.assertEqual(imp2[0]["rule"], "raw-print-nslog")

    def test_report_generator_outputs_json_md_html(self) -> None:
        run_dir = self.tmp_dir / "sample-run"
        run_dir.mkdir(parents=True, exist_ok=True)
        rows = [
            {"id": "S-GATE-CASE-SYNC", "layer": "L1", "status": "PASS", "duration_sec": 0.2, "detail": "ok", "log_file": str(run_dir / "a.log")},
            {"id": "S-AGENT-MATRIX", "layer": "L2", "status": "PASS", "duration_sec": 12.4, "detail": "7 agents", "log_file": str(run_dir / "b.log")},
        ]
        (run_dir / "results.jsonl").write_text("\n".join(json.dumps(r) for r in rows) + "\n", encoding="utf-8")
        proc = subprocess.run(
            [sys.executable, str(REPORT_SCRIPT), str(run_dir)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        summary = json.loads((run_dir / "report.json").read_text(encoding="utf-8"))
        self.assertEqual(summary["verdict"], "PASS")
        self.assertEqual(summary["counts"]["passed"], 2)
        self.assertTrue((run_dir / "report.md").is_file())
        self.assertTrue((run_dir / "report.html").is_file())


if __name__ == "__main__":
    unittest.main()
