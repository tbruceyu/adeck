#!/usr/bin/env python3
"""
Automated test-case maintenance gate for Adeck's user-simulation test pipeline.

Checks:
1. Registry schema integrity (`Testing/pipeline/cases.json`).
2. Agent coverage parity: every primary agent with a `cliContract` in
   `Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json` is listed in
   `cases.json` (`primary_agents`), covered by `S-AGENT-MATRIX`, supported by
   `mock_agent_engine.py`, and cloned by `build-mock-bin.sh`.
3. Target existence: every scenario entry resolves to a real script, L2
   scenario function, XCTest suite, or XCUITest method in the repository.
4. Optional `--diff [base_ref]`: maps changed git files against `feature_globs`
   to report impacted scenarios and remind/gate developers when core features
   change without reviewing/updating tests or `cases.json`.
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Any


REPO_ROOT = Path(__file__).resolve().parents[2]
CASES_PATH = REPO_ROOT / "Testing/pipeline/cases.json"
CAPABILITIES_PATH = REPO_ROOT / "Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json"
MOCK_ENGINE_PATH = REPO_ROOT / "Testing/pipeline/mock-agents/mock_agent_engine.py"
MOCK_BUILD_PATH = REPO_ROOT / "Testing/pipeline/mock-agents/build-mock-bin.sh"
AGENT_E2E_PATH = REPO_ROOT / "Testing/pipeline/scenarios/agent_e2e.py"
UI_TESTS_DIR = REPO_ROOT / "Desktop/Mac/AdeckUITests"
UNIT_TESTS_DIR = REPO_ROOT / "Desktop/Mac/Tests"

# Map canonical agent IDs to expected executable names in build-mock-bin.sh.
AGENT_BINARY_NAME = {
    "claude": "claude",
    "codex": "codex",
    "cursor": "cursor-agent",
    "traecli": "traecli",
    "agy": "agy",
    "gemini": "gemini",
    "opencode": "opencode",
}


def load_json(path: Path) -> Any:
    return json.loads(path.read_text(encoding="utf-8"))


def glob_matches(file_path: str, pattern: str) -> bool:
    # Support `**` recursive globs cleanly.
    if "**" in pattern:
        regex = re.escape(pattern).replace(r"\*\*", ".*").replace(r"\*", "[^/]*")
        return re.fullmatch(regex, file_path) is not None
    return fnmatch.fnmatch(file_path, pattern)


def check_registry_integrity(cases: dict[str, Any]) -> list[str]:
    errors: list[str] = []
    scenarios = cases.get("scenarios", [])
    seen_ids: set[str] = set()

    for sc in scenarios:
        sid = sc.get("id", "")
        if not sid or not re.fullmatch(r"S-[A-Z0-9-]+", sid):
            errors.append(f"Invalid scenario id: {sid!r} (expected S-<DOMAIN>-<NAME>)")
        if sid in seen_ids:
            errors.append(f"Duplicate scenario id: {sid}")
        seen_ids.add(sid)

        for field in ("title", "category", "layer", "runner", "entry", "feature_globs", "description"):
            if not sc.get(field):
                errors.append(f"Scenario {sid}: missing required field '{field}'")

        layer = sc.get("layer")
        if layer not in ("L1", "L2", "L3", "L4"):
            errors.append(f"Scenario {sid}: invalid layer {layer!r}")

    return errors


def check_agent_parity(cases: dict[str, Any]) -> list[str]:
    errors: list[str] = []
    caps = load_json(CAPABILITIES_PATH)
    excluded = {
        entry["id"]
        for entry in cases.get("excluded_non_launcher_agents", [])
        if isinstance(entry, dict) and entry.get("id") and entry.get("reason")
    }
    primary_from_caps = [
        a["id"]
        for a in caps.get("agents", [])
        if isinstance(a, dict)
        and a.get("cliContract")
        and a.get("id")
        and a["id"] not in excluded
    ]
    declared_primary = cases.get("primary_agents", [])

    missing_in_cases = sorted(set(primary_from_caps) - set(declared_primary))
    if missing_in_cases:
        errors.append(
            "AgentCapabilities.json defines cliContract agents missing from "
            f"Testing/pipeline/cases.json primary_agents: {missing_in_cases}"
        )

    matrix_scenario = next(
        (s for s in cases.get("scenarios", []) if s.get("id") == "S-AGENT-MATRIX"),
        None,
    )
    if not matrix_scenario:
        errors.append("Missing mandatory scenario 'S-AGENT-MATRIX' in cases.json")
    else:
        matrix_agents = set(matrix_scenario.get("agents", []))
        uncovered = sorted(set(primary_from_caps) - matrix_agents)
        if uncovered:
            errors.append(
                f"Scenario S-AGENT-MATRIX does not cover all primary agents: missing {uncovered}"
            )

    engine_src = MOCK_ENGINE_PATH.read_text(encoding="utf-8")
    build_src = MOCK_BUILD_PATH.read_text(encoding="utf-8")

    for agent_id in primary_from_caps:
        if f'"{agent_id}"' not in engine_src:
            errors.append(
                f"Mock agent engine ({MOCK_ENGINE_PATH.relative_to(REPO_ROOT)}) "
                f"is missing support for primary agent '{agent_id}'"
            )
        bin_name = AGENT_BINARY_NAME.get(agent_id, agent_id)
        if not re.search(rf"(?m)^\s*{re.escape(bin_name)}\s*$", build_src):
            errors.append(
                f"Mock launcher build script ({MOCK_BUILD_PATH.relative_to(REPO_ROOT)}) "
                f"does not clone binary '{bin_name}' for primary agent '{agent_id}'"
            )

    return errors


def check_targets_exist(cases: dict[str, Any]) -> list[str]:
    errors: list[str] = []
    e2e_src = AGENT_E2E_PATH.read_text(encoding="utf-8") if AGENT_E2E_PATH.exists() else ""

    for sc in cases.get("scenarios", []):
        sid = sc["id"]
        runner = sc["runner"]
        entry = sc["entry"]

        if runner in ("script", "python-unittest"):
            target = REPO_ROOT / str(entry)
            if not target.exists():
                errors.append(f"Scenario {sid}: script target missing: {entry}")
        elif runner == "agent-e2e":
            if not AGENT_E2E_PATH.exists():
                errors.append(f"Scenario {sid}: {AGENT_E2E_PATH.relative_to(REPO_ROOT)} missing")
            elif f'"{entry}":' not in e2e_src:
                errors.append(
                    f"Scenario {sid}: L2 scenario '{entry}' not registered in SCENARIO_DISPATCH in "
                    f"{AGENT_E2E_PATH.relative_to(REPO_ROOT)}"
                )
        elif runner == "xcuitest":
            parts = str(entry).split("/")
            cls_name = parts[0]
            method_name = parts[1] if len(parts) > 1 else None
            matches = list(UI_TESTS_DIR.rglob(f"{cls_name}.swift"))
            if not matches:
                errors.append(
                    f"Scenario {sid}: XCUITest class '{cls_name}' not found under "
                    f"{UI_TESTS_DIR.relative_to(REPO_ROOT)}"
                )
            elif method_name:
                src = matches[0].read_text(encoding="utf-8")
                if f"func {method_name}(" not in src:
                    errors.append(
                        f"Scenario {sid}: XCUITest method '{method_name}' not found in "
                        f"{matches[0].relative_to(REPO_ROOT)}"
                    )
        elif runner == "xctest-macos":
            entries = entry if isinstance(entry, list) else [entry]
            for item in entries:
                parts = str(item).split("/")
                suite_name = parts[1] if len(parts) > 1 else parts[0]
                if not list(UNIT_TESTS_DIR.rglob(f"*{suite_name}*.swift")):
                    # Fall back to searching class/struct definition inside Tests.
                    found = any(
                        re.search(rf"\b(class|struct)\s+{re.escape(suite_name)}\b", p.read_text(encoding="utf-8", errors="ignore"))
                        for p in UNIT_TESTS_DIR.rglob("*.swift")
                    )
                    if not found:
                        errors.append(
                            f"Scenario {sid}: XCTest suite '{suite_name}' not found under "
                            f"{UNIT_TESTS_DIR.relative_to(REPO_ROOT)}"
                        )
        elif runner == "verify-fast":
            pass
        else:
            errors.append(f"Scenario {sid}: unknown runner '{runner}'")

    return errors


def git_changed_files(base_ref: str | None) -> list[str]:
    files: set[str] = set()
    cmds = []
    if base_ref:
        cmds.append(["git", "-C", str(REPO_ROOT), "diff", "--name-only", f"{base_ref}...HEAD"])
    cmds.append(["git", "-C", str(REPO_ROOT), "diff", "--name-only"])
    cmds.append(["git", "-C", str(REPO_ROOT), "diff", "--name-only", "--cached"])
    cmds.append(["git", "-C", str(REPO_ROOT), "ls-files", "--others", "--exclude-standard"])

    for cmd in cmds:
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if proc.returncode == 0:
            for line in proc.stdout.splitlines():
                line = line.strip()
                if line:
                    files.add(line)
    return sorted(files)


def check_diff_impact(cases: dict[str, Any], base_ref: str | None, strict: bool) -> int:
    changed = git_changed_files(base_ref)
    if not changed:
        print("[case-sync] No changed files detected.")
        return 0

    impacted: list[dict[str, Any]] = []
    for sc in cases.get("scenarios", []):
        matched_files = [
            f for f in changed if any(glob_matches(f, pat) for pat in sc.get("feature_globs", []))
        ]
        if matched_files:
            impacted.append({"scenario": sc, "files": matched_files})

    if not impacted:
        print("[case-sync] Changed files do not touch tracked Agent/UI pipeline feature globs.")
        return 0

    tests_touched = any(
        f.startswith("Testing/pipeline/")
        or f.startswith("Desktop/Mac/AdeckUITests/")
        or f.startswith("Desktop/Mac/Tests/")
        or f.startswith("Desktop/Mac/AdeckKit/Tests/")
        for f in changed
    )

    print(f"[case-sync] Impacted test scenarios ({len(impacted)}):")
    for item in impacted:
        sc = item["scenario"]
        print(f"  - {sc['id']} [{sc['layer']}] {sc['title']}")
        print(f"      matched: {', '.join(item['files'][:4])}")

    ids = ",".join(item["scenario"]["id"] for item in impacted)
    print(f"[case-sync] Recommended command: ./Testing/pipeline/run.sh --scenario {ids}")

    if not tests_touched:
        msg = (
            "[case-sync] Feature code in tracked Agent/UI areas changed without updating any test "
            "or Testing/pipeline/cases.json. Review impacted scenarios and update test cases if behavior changed."
        )
        if strict:
            print(msg, file=sys.stderr)
            return 2
        print(f"WARNING: {msg}")

    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Validate Adeck automated test case registry sync.")
    parser.add_argument(
        "--diff",
        nargs="?",
        const="",
        default=None,
        help="Check changed git files (optionally relative to BASE_REF) against scenario feature_globs.",
    )
    parser.add_argument(
        "--strict",
        action="store_true",
        help="Fail with exit code 2 when --diff finds tracked feature changes with no test updates.",
    )
    args = parser.parse_args()

    cases = load_json(CASES_PATH)
    errors = []
    errors.extend(check_registry_integrity(cases))
    errors.extend(check_agent_parity(cases))
    errors.extend(check_targets_exist(cases))

    if errors:
        print("[case-sync] FAILED:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(
        f"[case-sync] PASS: {len(cases.get('scenarios', []))} scenarios verified across "
        f"{len(cases.get('primary_agents', []))} primary agents."
    )

    if args.diff is not None:
        base_ref = args.diff if args.diff else None
        return check_diff_impact(cases, base_ref=base_ref, strict=args.strict)

    return 0


if __name__ == "__main__":
    sys.exit(main())
