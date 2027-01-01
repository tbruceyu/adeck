#!/usr/bin/env bash
#
# Deterministic zero-token telemetry collector for Adeck's Daily Health Check.
#
# Safety invariants:
#   - Strictly read-only on all git-tracked repository files.
#   - Never restarts, kills, or modifies /Applications/Adeck.app or ~/.adeck/daemon.
#   - Never triggers a full macOS .app bundle build.
#   - Writes outputs exclusively under gitignored tmp/health-check/.
#
# Usage:
#   collect.sh [--with-l1] [--full-l1] [--since "24 hours ago"] [--date YYYY-MM-DD]
#
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../../../.." && pwd)"
cd "$repo_root"

WITH_L1=0
FULL_L1=0
SINCE="24 hours ago"
REPORT_DATE="$(date +%Y-%m-%d)"

while [ $# -gt 0 ]; do
  case "$1" in
    --with-l1)
      WITH_L1=1
      ;;
    --full-l1)
      WITH_L1=1
      FULL_L1=1
      ;;
    --since)
      shift
      SINCE="${1:-24 hours ago}"
      ;;
    --date)
      shift
      REPORT_DATE="${1:-$REPORT_DATE}"
      ;;
    -h|--help)
      sed -n '2,14p' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
  shift
done

out_root="$repo_root/tmp/health-check"
snapshots_dir="$out_root/snapshots"
reports_dir="$out_root/reports"
mkdir -p "$snapshots_dir" "$reports_dir"
snapshot_path="$snapshots_dir/${REPORT_DATE}.json"

python3 - "$repo_root" "$snapshot_path" "$REPORT_DATE" "$SINCE" "$WITH_L1" "$FULL_L1" <<'PY'
import datetime
import http.client
import json
import os
import re
import shutil
import socket
import sqlite3
import subprocess
import sys
import time
from pathlib import Path

repo_root = Path(sys.argv[1])
snapshot_path = Path(sys.argv[2])
report_date = sys.argv[3]
since_window = sys.argv[4]
with_l1 = sys.argv[5] == "1"
full_l1 = sys.argv[6] == "1"

DEEP_DIVE_BY_WEEKDAY = {
    0: ("Monday", "Upstream Engines & Dependency Security"),
    1: ("Tuesday", "Isolated UI & Multi-Agent Interaction Patrol"),
    2: ("Wednesday", "7-Day Performance, Memory & Storage Trend"),
    3: ("Thursday", "Supported Agent CLI Real-World Contract & Encapsulation Audit"),
    4: ("Friday", "Docs, Rules & Roadmap Freshness Sweep"),
    5: ("Saturday", "Similar Apps Deep Review & Roadmap Calibration"),
    6: ("Sunday", "Weekly Health Digest & Next-Week Backlog"),
}


def run_cmd(cmd, timeout=30, cwd=None, max_stdout=4000):
    """Run a command safely with a timeout and optional stdout cap."""
    t0 = time.monotonic()
    try:
        proc = subprocess.run(
            cmd,
            cwd=str(cwd or repo_root),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
            check=False,
        )
        duration_ms = int((time.monotonic() - t0) * 1000)
        stdout = proc.stdout.strip()
        stderr = proc.stderr.strip()
        if max_stdout is not None:
            stdout = stdout[:max_stdout]
        return {
            "ok": proc.returncode == 0,
            "returncode": proc.returncode,
            "duration_ms": duration_ms,
            "stdout": stdout,
            "stderr": stderr[:2000],
        }
    except subprocess.TimeoutExpired:
        return {
            "ok": False,
            "returncode": -1,
            "duration_ms": int((time.monotonic() - t0) * 1000),
            "stdout": "",
            "stderr": f"Timed out after {timeout}s",
        }
    except FileNotFoundError as exc:
        return {
            "ok": False,
            "returncode": 127,
            "duration_ms": 0,
            "stdout": "",
            "stderr": str(exc),
        }


def collect_git():
    head = run_cmd(["git", "rev-parse", "--short", "HEAD"])["stdout"]
    branch = run_cmd(["git", "rev-parse", "--abbrev-ref", "HEAD"])["stdout"]
    status_out = run_cmd(["git", "status", "--porcelain"])["stdout"]
    dirty_lines = [l for l in status_out.splitlines() if l.strip()]

    log_out = run_cmd(
        ["git", "log", f"--since={since_window}", "--pretty=format:%h|%ai|%an|%s"],
        max_stdout=None,
    )["stdout"]
    commits = []
    for line in log_out.splitlines():
        parts = line.split("|", 3)
        if len(parts) == 4:
            commits.append(
                {
                    "sha": parts[0],
                    "date": parts[1],
                    "author": parts[2],
                    "subject": parts[3],
                }
            )

    changed_files = []
    if commits:
        oldest_sha = commits[-1]["sha"]
        parent_check = run_cmd(["git", "rev-parse", "--verify", f"{oldest_sha}^"])
        base_ref = f"{oldest_sha}^" if parent_check["ok"] else oldest_sha
        diff_names = run_cmd(
            ["git", "diff", "--name-only", base_ref, "HEAD"],
            max_stdout=None,
        )["stdout"]
        changed_files = [f for f in diff_names.splitlines() if f.strip()]
    return {
        "branch": branch,
        "head": head,
        "dirty_count": len(dirty_lines),
        "since": since_window,
        "commits_count": len(commits),
        "commits": commits[:40],
        "changed_files_count": len(changed_files),
        "changed_files": changed_files[:200],
    }


def collect_gates():
    gates = {}
    gate_cmds = {
        "rules_sync": ["python3", ".agents/scripts/check-rules-sync.py", "--check-index"],
        "case_sync": ["python3", "Testing/pipeline/check-case-sync.py"],
        "localizations": [".agents/scripts/check-localizations.sh"],
        "subagent_sync": [
            ".agents/skills/macos-verifier/scripts/sync-agent-configs.sh",
            "--check",
        ],
        "git_identity": [".agents/scripts/check-git-identity.sh"],
    }
    for name, cmd in gate_cmds.items():
        res = run_cmd(cmd, timeout=45)
        gates[name] = {
            "ok": res["ok"],
            "returncode": res["returncode"],
            "duration_ms": res["duration_ms"],
            "summary": (res["stdout"] or res["stderr"]).splitlines()[-1]
            if (res["stdout"] or res["stderr"])
            else "",
        }

    if with_l1:
        l1_cmd = ["./Testing/pipeline/run.sh", "--stage", "fast"]
        if not full_l1:
            l1_cmd.append("--skip-macos-unit")
        res = run_cmd(l1_cmd, timeout=600)
        tail = "\n".join((res["stdout"] + "\n" + res["stderr"]).splitlines()[-25:])
        gates["pipeline_l1"] = {
            "ok": res["ok"],
            "returncode": res["returncode"],
            "duration_ms": res["duration_ms"],
            "mode": "full" if full_l1 else "fast-skip-macos-unit",
            "tail": tail,
        }
    return gates


def collect_static_hygiene(changed_files):
    """Run lightweight rule checks on source files touched in the recent window."""
    findings = {
        "raw_system_blue": [],
        "direct_nstextview": [],
        "add_child_window": [],
        "cjk_code_comments": [],
        "large_changed_files": [],
    }
    blue_re = re.compile(r"\b(Color\.blue|NSColor\.systemBlue)\b")
    nstextview_re = re.compile(r"\bNSTextView\b")
    child_win_re = re.compile(r"\baddChildWindow\s*\(")
    cjk_comment_re = re.compile(r"(?:^|\s)//[^\n]*[\u4e00-\u9fff]")

    code_exts = {".swift", ".rs", ".zig", ".m", ".mm", ".h", ".c", ".ts", ".tsx", ".py"}
    for rel in changed_files:
        p = repo_root / rel
        if not p.is_file() or p.suffix not in code_exts:
            continue
        if "Tests/" in rel or rel.endswith("Tests.swift"):
            continue
        try:
            text = p.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        lines = text.splitlines()
        if len(lines) >= 1500:
            findings["large_changed_files"].append({"file": rel, "lines": len(lines)})
        for idx, line in enumerate(lines, start=1):
            if p.suffix == ".swift":
                if blue_re.search(line) and "AdeckHighlight" not in rel:
                    findings["raw_system_blue"].append(f"{rel}:{idx}")
                if nstextview_re.search(line) and "Winc" not in rel:
                    findings["direct_nstextview"].append(f"{rel}:{idx}")
                if child_win_re.search(line):
                    findings["add_child_window"].append(f"{rel}:{idx}")
            if p.suffix in {".swift", ".rs", ".zig", ".m", ".mm", ".ts", ".tsx"}:
                if cjk_comment_re.search(line):
                    findings["cjk_code_comments"].append(f"{rel}:{idx}")

    for k in ("raw_system_blue", "direct_nstextview", "add_child_window", "cjk_code_comments"):
        findings[k] = findings[k][:25]
    return findings


def collect_agent_clis():
    """Detect installed Agent CLIs and their local version strings."""
    candidates = [
        ("claude", ["claude"]),
        ("codex", ["codex"]),
        ("cursor", ["cursor-agent", "agent"]),
        ("traecli", ["traecli", "traex"]),
        ("agy", ["agy"]),
        ("gemini", ["gemini"]),
        ("opencode", ["opencode"]),
        ("copilot", ["copilot"]),
        ("kimi", ["kimi"]),
        ("qwen", ["qwen"]),
        ("kiro", ["kiro-cli", "kiro"]),
        ("hermes", ["hermes"]),
        ("pi", ["pi"]),
        ("goose", ["goose"]),
        ("amp", ["amp"]),
        ("aider", ["aider"]),
    ]
    results = {}
    for canonical, bins in candidates:
        found = None
        for b in bins:
            path = shutil.which(b)
            if path:
                found = (b, path)
                break
        if not found:
            results[canonical] = {"installed": False}
            continue
        bin_name, bin_path = found
        ver_res = run_cmd([bin_path, "--version"], timeout=5)
        raw_ver = (ver_res["stdout"] or ver_res["stderr"]).splitlines()
        version_line = raw_ver[0].strip() if raw_ver else ""
        results[canonical] = {
            "installed": True,
            "binary": bin_name,
            "path": bin_path,
            "version": version_line[:120],
        }
    return results


def collect_agent_encapsulation_audit():
    """Deterministically audit Adeck's encapsulation completeness for every supported Agent."""
    primary_specs = [
        {
            "id": "claude",
            "manifest_id": "claude",
            "adapter_id": "claude",
            "config_installer_id": "claude",
            "launcher_case": "claude",
            "aliases": ["claude"],
            "docs_col": "Claude",
        },
        {
            "id": "codex",
            "manifest_id": "codex",
            "adapter_id": "codex",
            "config_installer_id": "codex",
            "launcher_case": "codex",
            "aliases": ["codex"],
            "docs_col": "Codex",
        },
        {
            "id": "cursor",
            "manifest_id": "cursor",
            "adapter_id": "cursor",
            "config_installer_id": "cursor",
            "launcher_case": "cursor",
            "aliases": ["cursor", "cursor-cli"],
            "docs_col": "Cursor",
        },
        {
            "id": "traecli",
            "manifest_id": "traecli",
            "adapter_id": "traecli",
            "config_installer_id": "traecli",
            "launcher_case": "traeCli",
            "aliases": ["traecli", "traex"],
            "docs_col": "TraeCli",
        },
        {
            "id": "agy",
            "manifest_id": "antigravity",
            "adapter_id": "antigravity",
            "config_installer_id": "google-antigravity",
            "launcher_case": "agy",
            "aliases": ["agy", "google-antigravity", "antigravity-cli", "googleantigravity"],
            "docs_col": "Antigravity (`agy`)",
        },
        {
            "id": "gemini",
            "manifest_id": "gemini",
            "adapter_id": "gemini",
            "config_installer_id": "gemini",
            "launcher_case": "gemini",
            "aliases": ["gemini"],
            "docs_col": "Gemini",
        },
        {
            "id": "opencode",
            "manifest_id": "opencode",
            "adapter_id": "opencode",
            "config_installer_id": "opencode",
            "launcher_case": "openCode",
            "aliases": ["opencode"],
            "docs_col": "OpenCode",
        },
    ]

    def read_text(rel_path):
        p = repo_root / rel_path
        return p.read_text(encoding="utf-8", errors="ignore") if p.is_file() else ""

    def extract_switch_cases(source_text, anchor, end_anchor=None):
        """Return dict mapping each quoted case label -> body slice inside a Swift switch."""
        start = source_text.find(anchor)
        if start < 0:
            return {}
        segment = source_text[start:]
        if end_anchor:
            end_idx = segment.find(end_anchor, len(anchor))
            if end_idx > 0:
                segment = segment[:end_idx]
        case_iter = list(re.finditer(r"^\s*(case\s+.+?:|default:)\s*$", segment, re.M))
        out = {}
        for idx, m in enumerate(case_iter):
            header = m.group(1)
            body_start = m.end()
            body_end = case_iter[idx + 1].start() if idx + 1 < len(case_iter) else len(segment)
            body = segment[body_start:body_end]
            if header == "default:":
                out["__default__"] = body
                continue
            for label in re.findall(r'"([^"]+)"', header):
                out[label.lower()] = body
        return out

    # 1. AgentCapabilities.json
    caps_by_id = {}
    caps_path = repo_root / "Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json"
    if caps_path.is_file():
        try:
            for item in json.loads(caps_path.read_text(encoding="utf-8")).get("agents", []):
                if isinstance(item, dict) and item.get("id"):
                    caps_by_id[item["id"]] = item
        except json.JSONDecodeError:
            pass

    # 2. AdeckDaemon/assets/agent-manifest.json
    manifest_ids = set()
    manifest_path = repo_root / "AdeckDaemon/assets/agent-manifest.json"
    if manifest_path.is_file():
        try:
            for item in json.loads(manifest_path.read_text(encoding="utf-8")).get("agents", []):
                if isinstance(item, dict):
                    if item.get("id"):
                        manifest_ids.add(item["id"])
                    if item.get("desktop_id"):
                        manifest_ids.add(item["desktop_id"])
        except json.JSONDecodeError:
            pass

    # 3. AdeckDaemon/assets/cli-adapters.toml
    adapters_text = read_text("AdeckDaemon/assets/cli-adapters.toml")
    adapter_ids = set(re.findall(r'^id\s*=\s*"([^"]+)"', adapters_text, re.M))

    # 4. Brand icons, hook installer, launcher catalog, session providers
    brand_text = read_text("Desktop/Mac/AdeckKit/Sources/AdeckHUD/AgentBrandIcon.swift")
    brand_cases = set(re.findall(r'"([^"]+)"', "\n".join(re.findall(r"case\s+[^\n:]+:", brand_text))))

    installer_text = read_text("Desktop/Mac/AdeckKit/Sources/AdeckHUD/ConfigInstaller.swift")
    launcher_text = read_text("Desktop/Mac/Sources/Features/AgenticLauncher/ALAgentCatalog.swift")
    session_support_text = read_text("Desktop/Mac/Sources/Features/Terminal/AgentSessionSupport.swift")

    # 5. macOS composer capabilities & slash commands
    drawer_composer_text = read_text("Desktop/Mac/Sources/Features/Terminal/AgentDrawerComposerView.swift")
    macos_cap_cases = extract_switch_cases(
        drawer_composer_text,
        "static func forAgent(_ rawID: String) -> AgentComposerCapabilities",
        "/// Interactive confirmation",
    )

    composer_core_text = read_text("Desktop/Mac/Sources/Features/Terminal/AgentComposerCore.swift")
    macos_slash_section = ""
    slash_start = composer_core_text.find("static func defaults(for agentID: String)")
    if slash_start >= 0:
        slash_end = composer_core_text.find("static func matchScore(", slash_start)
        macos_slash_section = (
            composer_core_text[slash_start:slash_end]
            if slash_end > 0
            else composer_core_text[slash_start : slash_start + 5000]
        )
    macos_slash_cases = extract_switch_cases(
        macos_slash_section,
        "static func defaults(for agentID: String)",
    )
    generic_macos_cmds = re.findall(
        r'AgentComposerSlashCommand\(name:\s*"([^"]+)"',
        macos_slash_section[macos_slash_section.find("var list:") :]
        if "var list:" in macos_slash_section
        else "",
    )[:5]

    # 6. iOS composer capabilities & slash commands
    ios_engine_text = read_text("Mobile/iOS/AdeckMobile/Features/CodexComposerEngine.swift")
    ios_cap_cases = extract_switch_cases(
        ios_engine_text,
        "static func forAgent(_ rawSource: String) -> Self",
        "func modelSwitchCommand(",
    )
    ios_slash_cases = extract_switch_cases(
        ios_engine_text,
        "static func defaultSlashCommands(for agentSource: String?)",
        "static func matchScore(",
    )

    # 7. Testing/pipeline/cases.json
    cases_path = repo_root / "Testing/pipeline/cases.json"
    pipeline_primary = set()
    l2_counts = {}
    if cases_path.is_file():
        try:
            cases_data = json.loads(cases_path.read_text(encoding="utf-8"))
            pipeline_primary = set(cases_data.get("primary_agents", []))
            for sc in cases_data.get("scenarios", []):
                if sc.get("layer") == "L2":
                    for a in sc.get("agents", []):
                        l2_counts[a] = l2_counts.get(a, 0) + 1
        except json.JSONDecodeError:
            pass

    # 8. docs/agent-capabilities.md matrix gaps
    docs_text = read_text("docs/agent-capabilities.md")
    docs_gaps_by_col = {}
    header_cols = []
    for line in docs_text.splitlines():
        if line.startswith("| Capability |"):
            header_cols = [c.strip() for c in line.strip("|").split("|")]
            continue
        if header_cols and line.startswith("|") and not line.startswith("|---"):
            cells = [c.strip() for c in line.strip("|").split("|")]
            if len(cells) == len(header_cols):
                cap_name = cells[0]
                for col_name, cell in zip(header_cols[1:], cells[1:]):
                    if "❌" in cell or "🟡" in cell:
                        docs_gaps_by_col.setdefault(col_name, []).append(
                            {"capability": cap_name, "status": cell}
                        )
        elif header_cols and not line.startswith("|"):
            header_cols = []

    def lookup_case(case_map, aliases):
        for a in aliases:
            if a.lower() in case_map:
                return case_map[a.lower()]
        return None

    primary_results = {}
    summary_gaps = {}
    for spec in primary_specs:
        aid = spec["id"]
        aliases = spec["aliases"]
        cap_entry = caps_by_id.get(aid, {})
        detection = cap_entry.get("detection", {}) if isinstance(cap_entry, dict) else {}
        resources = cap_entry.get("resources", {}) if isinstance(cap_entry, dict) else {}
        has_resources = bool(
            isinstance(resources, dict)
            and any(isinstance(v, list) and len(v) > 0 for v in resources.values())
        )

        macos_cap_body = lookup_case(macos_cap_cases, aliases)
        macos_slash_body = lookup_case(macos_slash_cases, aliases)
        ios_cap_body = lookup_case(ios_cap_cases, aliases)
        ios_slash_body = lookup_case(ios_slash_cases, aliases)

        macos_slash_cmds = (
            re.findall(r'AgentComposerSlashCommand\(name:\s*"([^"]+)"', macos_slash_body)
            if macos_slash_body is not None
            else []
        )
        # Non-early-return branches (codex/claude/traecli) augment the generic base list.
        if macos_slash_body is not None and "return [" not in macos_slash_body:
            macos_slash_cmds = list(dict.fromkeys(generic_macos_cmds + macos_slash_cmds))

        ios_slash_cmds = (
            re.findall(r'name:\s*"([^"]+)"', ios_slash_body)
            if ios_slash_body is not None
            else []
        )

        def extract_field(body, field):
            if not body:
                return None
            m = re.search(rf"{field}:\s*([^\n,]+)", body)
            return m.group(1).strip() if m else None

        surfaces = {
            "capabilities_json": bool(cap_entry),
            "resume_command": bool(detection.get("resumeSessionCommand")),
            "fork_command": bool(detection.get("forkSessionCommand")),
            "cli_contract": bool(cap_entry.get("cliContract")),
            "adapter_mappings": bool((cap_entry.get("adapter") or {}).get("mappings")),
            "resources": has_resources,
            "daemon_manifest": spec["manifest_id"] in manifest_ids or aid in manifest_ids,
            "daemon_cli_adapter": spec["adapter_id"] in adapter_ids,
            "brand_icon": any(a in brand_cases for a in aliases),
            "hook_installer": f'"{spec["config_installer_id"]}"' in installer_text,
            "launcher_catalog": bool(re.search(rf"\b{re.escape(spec['launcher_case'])}\b", launcher_text)),
            "session_provider": f'"{aid}":' in session_support_text,
            "macos_composer_explicit": macos_cap_body is not None,
            "macos_slash_dedicated": macos_slash_body is not None,
            "ios_composer_explicit": ios_cap_body is not None,
            "ios_slash_dedicated": ios_slash_body is not None,
            "pipeline_primary": aid in pipeline_primary,
        }

        missing = [k for k, ok in surfaces.items() if not ok]
        passed = sum(1 for ok in surfaces.values() if ok)
        total = len(surfaces)

        primary_results[aid] = {
            "score": f"{passed}/{total}",
            "surfaces": surfaces,
            "missing_or_fallback": missing,
            "macos_composer": {
                "model_switching": extract_field(macos_cap_body, "modelSwitching"),
                "effort_switching": extract_field(macos_cap_body, "effortSwitching"),
                "mode_switching": extract_field(macos_cap_body, "modeSwitching"),
                "skill_prefix": extract_field(macos_cap_body, "skillPrefix"),
                "compact_command": extract_field(macos_cap_body, "compactCommand"),
                "slash_command_count": len(macos_slash_cmds),
                "slash_commands": macos_slash_cmds,
            },
            "ios_composer": {
                "slash_command_count": len(ios_slash_cmds),
                "slash_commands": ios_slash_cmds,
            },
            "pipeline_l2_scenarios": l2_counts.get(aid, 0),
            "docs_matrix_gaps": docs_gaps_by_col.get(spec["docs_col"], []),
        }
        if missing:
            summary_gaps[aid] = missing

    # Tier 1 agents drift check (non-primary agents in AgentCapabilities.json)
    primary_ids = {s["id"] for s in primary_specs}
    tier1_drift = []
    for aid, entry in sorted(caps_by_id.items()):
        if aid in primary_ids or aid == "xcode":
            continue
        t_missing = []
        if aid not in brand_cases:
            t_missing.append("brand_icon")
        if aid not in manifest_ids:
            t_missing.append("daemon_manifest")
        if not (entry.get("detection") or {}).get("resumeSessionCommand"):
            t_missing.append("resume_command")
        if t_missing:
            tier1_drift.append({"id": aid, "missing": t_missing})

    return {
        "primary_agents": primary_results,
        "primary_gap_summary": summary_gaps,
        "tier1_drift": tier1_drift,
    }


def collect_hooks_status():
    """Query read-only hook health via the installed Adeck CLI if available."""
    adeck_bin = shutil.which("adeck")
    if not adeck_bin:
        app_bin = Path("/Applications/Adeck.app/Contents/MacOS/adeck")
        if app_bin.is_file() and os.access(app_bin, os.X_OK):
            adeck_bin = str(app_bin)
    if not adeck_bin:
        return {"available": False, "reason": "adeck binary not found"}
    res = run_cmd(
        [adeck_bin, "+ctl", "hooks", "status", "--installed-only", "--json"],
        timeout=8,
        max_stdout=None,
    )
    if not res["ok"]:
        return {
            "available": False,
            "binary": adeck_bin,
            "returncode": res["returncode"],
            "error": (res["stderr"] or res["stdout"])[:500],
        }
    try:
        parsed = json.loads(res["stdout"])
        parsed["available"] = True
        parsed["binary"] = adeck_bin
        return parsed
    except json.JSONDecodeError as exc:
        return {"available": False, "error": f"Invalid JSON: {exc}"}


def parse_ips_metadata(path):
    """Extract process path, coalition, and exception type from an Apple .ips crash report."""
    meta = {"channel": "unknown", "proc_path": None, "coalition": None, "exception": None}
    try:
        with path.open("r", encoding="utf-8", errors="ignore") as fh:
            _header_line = fh.readline()
            body_text = fh.read(250000)
        body = json.loads(body_text)
    except (OSError, json.JSONDecodeError):
        return meta
    proc_path = body.get("procPath") or ""
    coalition = body.get("coalitionName") or ""
    exc = body.get("exception") or {}
    term = body.get("termination") or {}
    exc_summary = " / ".join(
        p for p in (exc.get("type"), exc.get("signal"), term.get("indicator")) if p
    )
    if proc_path.startswith("/Applications/Adeck.app/") or (
        coalition == "dev.adeck.mac"
    ):
        channel = "release"
    elif (
        "Debug/Adeck.app" in proc_path
        or "DerivedData" in proc_path
        or "/tmp/" in proc_path
        or coalition.endswith(".debug")
    ):
        channel = "debug"
    else:
        channel = "other"
    meta["channel"] = channel
    meta["proc_path"] = proc_path or None
    meta["coalition"] = coalition or None
    meta["exception"] = exc_summary or None
    return meta


def collect_crashes_24h():
    diag_dir = Path.home() / "Library" / "Logs" / "DiagnosticReports"
    cutoff = time.time() - 86400
    matches = []
    release_count = 0
    debug_count = 0
    if diag_dir.is_dir():
        for entry in diag_dir.iterdir():
            name_lower = entry.name.lower()
            if not (name_lower.startswith("adeck") or "adeck-daemon" in name_lower):
                continue
            try:
                st = entry.stat()
            except OSError:
                continue
            if st.st_mtime >= cutoff:
                ips_meta = parse_ips_metadata(entry) if entry.suffix == ".ips" else {
                    "channel": "unknown",
                    "proc_path": None,
                    "coalition": None,
                    "exception": None,
                }
                if ips_meta["channel"] == "release":
                    release_count += 1
                elif ips_meta["channel"] == "debug":
                    debug_count += 1
                matches.append(
                    {
                        "name": entry.name,
                        "path": str(entry),
                        "size_bytes": st.st_size,
                        "mtime": datetime.datetime.fromtimestamp(st.st_mtime).isoformat(
                            timespec="seconds"
                        ),
                        "channel": ips_meta["channel"],
                        "exception": ips_meta["exception"],
                        "proc_path": ips_meta["proc_path"],
                    }
                )
    matches.sort(key=lambda x: x["mtime"], reverse=True)
    return {
        "count": len(matches),
        "release_count": release_count,
        "debug_count": debug_count,
        "files": matches[:25],
    }


def collect_runtime_resources():
    """Sample live Adeck and adeck-daemon processes plus SQLite/WAL storage."""
    ps_res = run_cmd(["ps", "-axo", "pid,pcpu,rss,comm"], max_stdout=None)
    production_procs = []
    debug_or_orphan_procs = []
    if ps_res["ok"]:
        for line in ps_res["stdout"].splitlines()[1:]:
            parts = line.strip().split(None, 3)
            if len(parts) < 4:
                continue
            pid_s, cpu_s, rss_s, comm = parts
            base = os.path.basename(comm)
            if (
                base in {"adeck", "Adeck", "adeck-daemon", "adeck-bridge", "superagent"}
                or "Adeck.app" in comm
            ):
                try:
                    pid = int(pid_s)
                    cpu = float(cpu_s)
                    rss_mb = round(int(rss_s) / 1024.0, 2)
                except ValueError:
                    continue
                is_prod = comm.startswith("/Applications/Adeck.app/")
                fd_count = None
                if is_prod:
                    lsof_res = run_cmd(["lsof", "-p", str(pid)], timeout=5, max_stdout=None)
                    if lsof_res["ok"]:
                        fd_count = max(0, len(lsof_res["stdout"].splitlines()) - 1)
                proc_entry = {
                    "pid": pid,
                    "name": base,
                    "comm": comm,
                    "cpu_percent": cpu,
                    "rss_mb": rss_mb,
                    "fd_count": fd_count,
                }
                if is_prod:
                    production_procs.append(proc_entry)
                else:
                    debug_or_orphan_procs.append(proc_entry)

    storage_files = []
    total_bytes = 0
    wal_bytes = 0
    roots = [
        Path.home() / "Library" / "Application Support" / "dev.adeck.mac",
        Path.home() / ".adeck",
    ]
    for root in roots:
        if not root.is_dir():
            continue
        for pattern in ("*.sqlite*", "*.db*", "session-state.json"):
            for fp in root.rglob(pattern):
                if not fp.is_file():
                    continue
                # Limit recursion depth to avoid walking deep runtime homes
                try:
                    rel_parts = fp.relative_to(root).parts
                except ValueError:
                    continue
                if len(rel_parts) > 3:
                    continue
                try:
                    size = fp.stat().st_size
                except OSError:
                    continue
                total_bytes += size
                if fp.name.endswith("-wal"):
                    wal_bytes += size
                storage_files.append(
                    {
                        "path": str(fp).replace(str(Path.home()), "~"),
                        "size_mb": round(size / (1024 * 1024), 3),
                    }
                )
    storage_files.sort(key=lambda x: x["size_mb"], reverse=True)
    return {
        "production_processes": production_procs,
        "debug_or_orphan_processes": debug_or_orphan_procs,
        "storage_total_mb": round(total_bytes / (1024 * 1024), 2),
        "wal_total_mb": round(wal_bytes / (1024 * 1024), 2),
        "largest_storage_files": storage_files[:15],
    }


def collect_dependencies():
    deps = {}

    # Ghostty / Zig from Desktop/Vendor/ghostty/build.zig.zon
    zon_path = repo_root / "Desktop" / "Vendor" / "ghostty" / "build.zig.zon"
    if zon_path.is_file():
        zon = zon_path.read_text(encoding="utf-8", errors="ignore")
        ver_m = re.search(r'\.version\s*=\s*"([^"]+)"', zon)
        zig_m = re.search(r'\.minimum_zig_version\s*=\s*"([^"]+)"', zon)
        deps["ghostty"] = {
            "version": ver_m.group(1) if ver_m else None,
            "minimum_zig_version": zig_m.group(1) if zig_m else None,
        }

    # Winc submodule SHA
    winc_res = run_cmd(["git", "submodule", "status", "Desktop/Vendor/winc"])
    deps["winc_submodule"] = winc_res["stdout"] if winc_res["ok"] else None

    # AdeckDaemon Rust key crates
    cargo_path = repo_root / "AdeckDaemon" / "Cargo.toml"
    if cargo_path.is_file():
        cargo = cargo_path.read_text(encoding="utf-8", errors="ignore")
        watched_crates = [
            "aes-gcm",
            "axum",
            "reqwest",
            "rusqlite",
            "tokio",
            "tokio-tungstenite",
            "webrtc",
            "x25519-dalek",
        ]
        crate_versions = {}
        for c in watched_crates:
            m = re.search(rf'^{re.escape(c)}\s*=\s*(?:"([^"]+)"|\{{[^}}]*version\s*=\s*"([^"]+)")', cargo, re.M)
            if m:
                crate_versions[c] = m.group(1) or m.group(2)
        deps["rust_daemon_crates"] = crate_versions

    if shutil.which("cargo-audit"):
        audit_res = run_cmd(["cargo", "audit", "--json"], cwd=repo_root / "AdeckDaemon", timeout=45)
        try:
            audit_json = json.loads(audit_res["stdout"]) if audit_res["stdout"] else {}
            vulns = audit_json.get("vulnerabilities", {}).get("list", [])
            deps["cargo_audit"] = {
                "available": True,
                "vulnerability_count": len(vulns),
                "advisories": [v.get("advisory", {}).get("id") for v in vulns[:10]],
            }
        except json.JSONDecodeError:
            deps["cargo_audit"] = {"available": True, "ok": audit_res["ok"]}
    else:
        deps["cargo_audit"] = {"available": False}

    # SwiftPM AdeckKit dependencies
    pkg_path = repo_root / "Desktop" / "Mac" / "AdeckKit" / "Package.swift"
    if pkg_path.is_file():
        pkg = pkg_path.read_text(encoding="utf-8", errors="ignore")
        deps["swiftpm_adeckkit"] = re.findall(
            r'\.package\(url:\s*"([^"]+)",\s*from:\s*"([^"]+)"\)', pkg
        )

    # Mobile iOS XcodeGen sync check (mtime heuristic)
    proj_yml = repo_root / "Mobile" / "iOS" / "project.yml"
    pbxproj = repo_root / "Mobile" / "iOS" / "AdeckMobile.xcodeproj" / "project.pbxproj"
    if proj_yml.is_file() and pbxproj.is_file():
        yml_m = proj_yml.stat().st_mtime
        pbx_m = pbxproj.stat().st_mtime
        deps["ios_xcodegen"] = {
            "project_yml_newer_than_xcodeproj": yml_m > pbx_m + 2.0,
        }

    deps["private_cloud_present"] = (repo_root / "Private" / "Cloud").is_dir()
    return deps


def _uds_get_json(sock_path, path, timeout=2.0):
    """Perform a strictly read-only HTTP GET over a local Unix domain socket."""

    class _UnixHTTPConnection(http.client.HTTPConnection):
        def connect(self):
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(self.timeout)
            s.connect(str(sock_path))
            self.sock = s

    conn = None
    try:
        conn = _UnixHTTPConnection("localhost", timeout=timeout)
        conn.request("GET", path, headers={"Accept": "application/json"})
        resp = conn.getresponse()
        body = resp.read(2_000_000)
        if 200 <= resp.status < 300:
            return json.loads(body.decode("utf-8", errors="replace"))
        return None
    except Exception:
        return None
    finally:
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass


def _parse_iso_age_minutes(raw_ts, now_dt):
    if not raw_ts or not isinstance(raw_ts, str):
        return None
    s = raw_ts.strip()
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    try:
        dt_val = datetime.datetime.fromisoformat(s)
        if dt_val.tzinfo is None:
            dt_val = dt_val.replace(tzinfo=datetime.timezone.utc)
        return round(max(0.0, (now_dt - dt_val).total_seconds() / 60.0), 1)
    except ValueError:
        return None


def _pid_is_alive(pid):
    if not isinstance(pid, int) or pid <= 1:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def collect_daemon_live_health():
    """Strictly read-only live probe of ~/.adeck/daemon to catch real stuck
    Cron/Bot turns, zombie PIDs, blocking open attentions, and channel errors."""
    daemon_dir = Path.home() / ".adeck" / "daemon"
    sock_path = daemon_dir / "control.sock"
    db_path = daemon_dir / "state.db"
    now_dt = datetime.datetime.now(datetime.timezone.utc)

    result = {
        "daemon_dir_present": daemon_dir.is_dir(),
        "uds_reachable": False,
        "sqlite_readable": False,
        "active_coordinator_turns": 0,
        "stuck_or_zombie_turns": [],
        "active_dispatches": 0,
        "stuck_or_zombie_dispatches": [],
        "open_attentions_count": 0,
        "stale_or_orphaned_attentions": [],
        "stuck_cron_jobs": [],
        "stuck_cron_runs": [],
        "error_channels": [],
    }
    if not daemon_dir.is_dir():
        return result

    live_running_turn_sessions = set()
    live_running_dispatch_ids = set()

    # 1. Read-only UDS query against the live daemon for in-memory coordinator turns.
    if sock_path.exists():
        snap = _uds_get_json(sock_path, "/v1/debug/snapshot?event_limit=10", timeout=2.0)
        if isinstance(snap, dict) and snap.get("ok"):
            result["uds_reachable"] = True
            for turn in snap.get("coordinator_turns", []):
                if not isinstance(turn, dict):
                    continue
                if str(turn.get("phase", "")).lower() != "running":
                    continue
                result["active_coordinator_turns"] += 1
                sid = turn.get("session_id") or ""
                if sid:
                    live_running_turn_sessions.add(sid)
                age_min = _parse_iso_age_minutes(
                    turn.get("started_at") or turn.get("updated_at"), now_dt
                )
                pid = turn.get("pid")
                pid_dead = isinstance(pid, int) and pid > 1 and not _pid_is_alive(pid)
                if pid_dead or (age_min is not None and age_min >= 25.0):
                    result["stuck_or_zombie_turns"].append(
                        {
                            "run_id": turn.get("run_id"),
                            "session_id": sid,
                            "session_title": turn.get("session_title"),
                            "channel_kind": turn.get("channel_kind"),
                            "coordinator_cli": turn.get("coordinator_cli"),
                            "pid": pid,
                            "pid_dead": pid_dead,
                            "age_minutes": age_min,
                        }
                    )

    # 2. Strictly read-only SQLite inspection of persistent dispatches, attentions, cron, channels.
    if db_path.is_file():
        con = None
        try:
            con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=2.0)
            con.row_factory = sqlite3.Row
            result["sqlite_readable"] = True

            # Active dispatches
            active_states = (
                "preparing",
                "launching",
                "running",
                "waiting_permission",
                "waiting_input",
                "stalled",
            )
            placeholders = ",".join("?" for _ in active_states)
            for row in con.execute(
                f"SELECT id, session_id, target_id, executor, state, pid, created_at, updated_at "
                f"FROM dispatches WHERE state IN ({placeholders})",
                active_states,
            ):
                result["active_dispatches"] += 1
                did = row["id"]
                live_running_dispatch_ids.add(did)
                if row["session_id"]:
                    live_running_turn_sessions.add(row["session_id"])
                age_min = _parse_iso_age_minutes(row["updated_at"] or row["created_at"], now_dt)
                pid = row["pid"]
                is_local = (row["target_id"] or "local") == "local"
                pid_dead = is_local and isinstance(pid, int) and pid > 1 and not _pid_is_alive(pid)
                if pid_dead or (age_min is not None and age_min >= 30.0):
                    result["stuck_or_zombie_dispatches"].append(
                        {
                            "id": did,
                            "session_id": row["session_id"],
                            "target_id": row["target_id"],
                            "executor": row["executor"],
                            "state": row["state"],
                            "pid": pid,
                            "pid_dead": pid_dead,
                            "age_minutes": age_min,
                        }
                    )

            # Open blocking attentions (permission prompts / worker asks)
            for row in con.execute(
                "SELECT id, session_id, dispatch_id, kind, title, created_at "
                "FROM attentions WHERE state = 'open'"
            ):
                result["open_attentions_count"] += 1
                age_min = _parse_iso_age_minutes(row["created_at"], now_dt)
                sid = row["session_id"] or ""
                did = row["dispatch_id"] or ""
                orphaned = bool(
                    result["uds_reachable"]
                    and (sid or did)
                    and (sid not in live_running_turn_sessions)
                    and (did not in live_running_dispatch_ids)
                )
                if orphaned or (age_min is not None and age_min >= 10.0):
                    result["stale_or_orphaned_attentions"].append(
                        {
                            "id": row["id"],
                            "session_id": sid or None,
                            "dispatch_id": did or None,
                            "kind": row["kind"],
                            "title": (row["title"] or "")[:120],
                            "age_minutes": age_min,
                            "orphaned": orphaned,
                        }
                    )

            # Stuck cron jobs & cron runs
            for row in con.execute(
                "SELECT id, name, agent_id, last_status, last_run_at, updated_at "
                "FROM cron_jobs WHERE lower(coalesce(last_status, '')) = 'running'"
            ):
                age_min = _parse_iso_age_minutes(row["last_run_at"] or row["updated_at"], now_dt)
                if age_min is None or age_min >= 20.0:
                    result["stuck_cron_jobs"].append(
                        {
                            "id": row["id"],
                            "name": row["name"],
                            "agent_id": row["agent_id"] or "assistant",
                            "age_minutes": age_min,
                        }
                    )

            for row in con.execute(
                "SELECT id, job_id, session_id, attempt, started_at "
                "FROM cron_runs WHERE lower(coalesce(status, '')) = 'running'"
            ):
                age_min = _parse_iso_age_minutes(row["started_at"], now_dt)
                sid = row["session_id"] or ""
                orphaned = bool(
                    result["uds_reachable"]
                    and sid
                    and sid not in live_running_turn_sessions
                )
                if orphaned or (age_min is not None and age_min >= 20.0):
                    result["stuck_cron_runs"].append(
                        {
                            "run_id": row["id"],
                            "job_id": row["job_id"],
                            "session_id": sid or None,
                            "attempt": row["attempt"],
                            "age_minutes": age_min,
                            "orphaned": orphaned,
                        }
                    )

            # Enabled channels currently in error state
            for row in con.execute(
                "SELECT id, name, kind, agent_id, status FROM channels "
                "WHERE enabled = 1 AND lower(coalesce(status, '')) LIKE '%error%'"
            ):
                result["error_channels"].append(
                    {
                        "id": row["id"],
                        "name": row["name"],
                        "kind": row["kind"],
                        "agent_id": row["agent_id"] or "assistant",
                        "status": (row["status"] or "")[:160],
                    }
                )
        except sqlite3.Error as exc:
            result["sqlite_error"] = str(exc)[:200]
        finally:
            if con is not None:
                try:
                    con.close()
                except Exception:
                    pass

    return result


def collect_lifecycle_and_ui_contracts():
    """Zero-token cross-layer static contract audit catching stop/cancel asymmetry,
    missing process-group cleanup, uncleared external streaming UI, and AppKit
    scroll-view `.onTapGesture` click-swallowing regressions."""

    def read_rel(rel_path):
        p = repo_root / rel_path
        return p.read_text(encoding="utf-8", errors="ignore") if p.is_file() else ""

    violations = []

    broker_rs = read_rel("AdeckDaemon/crates/adeck-daemon-runtime/src/broker.rs")
    state_rs = read_rel("AdeckDaemon/crates/adeck-daemon/src/state.rs")
    api_rs = read_rel("AdeckDaemon/crates/adeck-daemon/src/api.rs")
    remote_rs = read_rel("AdeckDaemon/crates/adeck-daemon/src/remote_host.rs")
    channels_rs = read_rel("AdeckDaemon/crates/adeck-daemon/src/channels/mod.rs")

    # 1. Broker-owned cancellation + Unix process-group cleanup + Cron cancel no-retry
    if "register_session_turn_cancel" not in broker_rs or "session_turn_cancels" not in broker_rs:
        violations.append(
            {
                "id": "daemon-turn-cancel-not-centralized",
                "severity": "P0",
                "file": "AdeckDaemon/crates/adeck-daemon-runtime/src/broker.rs",
                "detail": "ExecutionBroker::run_coordinator_turn_streaming must register per-session cancellation internally so Cron/Channel/Remote/HTTP turns are all stoppable.",
            }
        )
    if broker_rs.count("process_group(0)") < 2 or "terminate_process_group" not in broker_rs:
        violations.append(
            {
                "id": "daemon-missing-process-group-kill",
                "severity": "P1",
                "file": "AdeckDaemon/crates/adeck-daemon-runtime/src/broker.rs",
                "detail": "Both Coordinator CLI and headless Dispatch spawns must set Unix process_group(0) and terminate the process group on stop/timeout/drop.",
            }
        )
    if "is_coordinator_turn_canceled" not in broker_rs:
        violations.append(
            {
                "id": "daemon-cron-retries-canceled-turn",
                "severity": "P1",
                "file": "AdeckDaemon/crates/adeck-daemon-runtime/src/broker.rs",
                "detail": "execute_cron_job must detect CoordinatorTurnCanceledError and exit the retry loop with canceled status.",
            }
        )

    # 2. All daemon stop entry points must route through unified stop_session_execution
    if "pub async fn stop_session_execution" not in state_rs:
        violations.append(
            {
                "id": "daemon-missing-unified-stop-helper",
                "severity": "P0",
                "file": "AdeckDaemon/crates/adeck-daemon/src/state.rs",
                "detail": "Missing canonical stop_session_execution helper that stops turns, dispatches, and open attentions atomically.",
            }
        )
    for rel_path, content, label in (
        ("AdeckDaemon/crates/adeck-daemon/src/api.rs", api_rs, "HTTP /turns/stop and /cron/{id}/stop"),
        ("AdeckDaemon/crates/adeck-daemon/src/remote_host.rs", remote_rs, "RemoteHost bots.runs.cancel"),
        ("AdeckDaemon/crates/adeck-daemon/src/channels/mod.rs", channels_rs, "Channel /stop /cancel command"),
    ):
        if content and "stop_session_execution" not in content:
            violations.append(
                {
                    "id": f"daemon-stop-bypass-{Path(rel_path).stem}",
                    "severity": "P1",
                    "file": rel_path,
                    "detail": f"{label} does not call stop_session_execution (may leave dispatches or blocking permission attentions stuck).",
                }
            )
    if api_rs and '"/v1/cron/{id}/stop"' not in api_rs:
        violations.append(
            {
                "id": "daemon-missing-cron-stop-route",
                "severity": "P1",
                "file": "AdeckDaemon/crates/adeck-daemon/src/api.rs",
                "detail": "Missing POST /v1/cron/{id}/stop route for stopping active scheduled tasks.",
            }
        )

    # 3. macOS external-turn stop cleanup symmetry
    runtime_swift = read_rel("Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonRuntime.swift")
    store_swift = read_rel("Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonStore.swift")
    sched_swift = read_rel("Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonScheduledTasksView.swift")
    debug_swift = read_rel("Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonDebugPanelView.swift")

    if runtime_swift and "external-\\(conversationID)" not in runtime_swift:
        violations.append(
            {
                "id": "macos-stop-misses-external-stream",
                "severity": "P1",
                "file": "Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonRuntime.swift",
                "detail": "AdeckDaemonRuntime.stop(conversationID:) must clear external-<id> streamingBuffer slots for Cron/Channel/Mobile turns.",
            }
        )
    if store_swift:
        cancel_idx = store_swift.find("func cancelConversationRun(")
        next_func_idx = store_swift.find("\n    func ", cancel_idx + 1) if cancel_idx >= 0 else -1
        if cancel_idx >= 0:
            cancel_slice = (
                store_swift[cancel_idx:next_func_idx]
                if next_func_idx > cancel_idx
                else store_swift[cancel_idx : cancel_idx + 2500]
            )
        else:
            cancel_slice = ""
        if (
            "refreshAttentions()" not in cancel_slice
            or "refreshDispatches()" not in cancel_slice
            or "refreshCronJobs()" not in cancel_slice
        ):
            violations.append(
                {
                    "id": "macos-cancel-misses-state-refresh",
                    "severity": "P1",
                    "file": "Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonStore.swift",
                    "detail": "cancelConversationRun must refresh attentions, dispatches, and cronJobs after stopping a session.",
                }
            )
    if sched_swift and "stopCronJob(" not in sched_swift:
        violations.append(
            {
                "id": "macos-scheduled-tasks-missing-stop",
                "severity": "P1",
                "file": "Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonScheduledTasksView.swift",
                "detail": "Scheduled Tasks UI should expose a Stop control for running scheduled tasks.",
            }
        )
    if debug_swift and "cancelConversationRun(" not in debug_swift:
        violations.append(
            {
                "id": "macos-debug-panel-missing-stop",
                "severity": "P1",
                "file": "Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonDebugPanelView.swift",
                "detail": "Debug Panel active coordinator turn cards should expose a Stop action.",
            }
        )

    # 4. AppKit NSScrollView-hosted SwiftUI rail click-swallowing anti-pattern check
    rail_swift = read_rel("Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonRailSectionView.swift")
    if rail_swift:
        tap_lines = []
        for idx, line in enumerate(rail_swift.splitlines(), start=1):
            code_part = line.split("//", 1)[0]
            if ".onTapGesture" in code_part:
                tap_lines.append(idx)
        if tap_lines:
            violations.append(
                {
                    "id": "macos-rail-ontapgesture-click-risk",
                    "severity": "P1",
                    "file": f"Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonRailSectionView.swift:{tap_lines[0]}",
                    "detail": "Found .onTapGesture in AppKit NSScrollView-hosted rail; prefer dedicated sibling SwiftUI Buttons with .buttonStyle(.plain) so left-clicks are never swallowed.",
                }
            )

    return {
        "ok": len(violations) == 0,
        "violation_count": len(violations),
        "violations": violations,
    }


def find_previous_artifacts():
    snaps = sorted(
        p for p in (repo_root / "tmp" / "health-check" / "snapshots").glob("*.json")
        if p.name != f"{report_date}.json"
    )
    reps = sorted(
        p for p in (repo_root / "tmp" / "health-check" / "reports").glob("*.md")
        if p.name != f"{report_date}.md"
    )
    known = repo_root / "tmp" / "health-check" / "known-issues.json"
    return {
        "prev_snapshot_path": str(snaps[-1]) if snaps else None,
        "prev_report_path": str(reps[-1]) if reps else None,
        "recent_snapshot_count": len(snaps),
        "known_issues_path": str(known) if known.is_file() else None,
    }


dt = datetime.date.fromisoformat(report_date)
weekday_name, deep_dive_topic = DEEP_DIVE_BY_WEEKDAY[dt.weekday()]

git_info = collect_git()
gates = collect_gates()
hygiene = collect_static_hygiene(git_info["changed_files"])
agent_clis = collect_agent_clis()
encapsulation_audit = collect_agent_encapsulation_audit()
hooks = collect_hooks_status()
crashes = collect_crashes_24h()
runtime = collect_runtime_resources()
daemon_live_health = collect_daemon_live_health()
lifecycle_and_ui_contracts = collect_lifecycle_and_ui_contracts()
dependencies = collect_dependencies()
history = find_previous_artifacts()

payload = {
    "schema_version": 2,
    "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
    "date": report_date,
    "weekday": weekday_name,
    "deep_dive_topic": deep_dive_topic,
    "repo_root": str(repo_root),
    "history": history,
    "git_24h": git_info,
    "gates": gates,
    "static_hygiene_24h": hygiene,
    "agent_clis": agent_clis,
    "agent_encapsulation_audit": encapsulation_audit,
    "hooks_status": hooks,
    "crashes_24h": crashes,
    "runtime_resources": runtime,
    "daemon_live_health": daemon_live_health,
    "lifecycle_and_ui_contracts": lifecycle_and_ui_contracts,
    "dependencies": dependencies,
}

snapshot_path.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

all_gates_ok = all(v.get("ok", False) for v in gates.values())
installed_primary = [
    k for k in ("claude", "codex", "cursor", "traecli", "agy", "gemini", "opencode")
    if agent_clis.get(k, {}).get("installed")
]
gate_summary = ", ".join(
    f"{k}={'ok' if v.get('ok') else 'FAIL'}" for k, v in gates.items()
)
hooks_summary = (
    f"ok (warnings={hooks.get('warning_count', 0)})"
    if hooks.get("available")
    else "unavailable"
)
encap_scores = ", ".join(
    f"{k}={encapsulation_audit['primary_agents'][k]['score']}"
    for k in ("claude", "codex", "cursor", "traecli", "agy", "gemini", "opencode")
)
print(f"[health-collect] Snapshot written: {snapshot_path}")
print(f"  date/weekday : {report_date} ({weekday_name}) | deep dive: {deep_dive_topic}")
print(f"  git          : {git_info['branch']}@{git_info['head']} | commits({since_window}): {git_info['commits_count']} | changed_files: {git_info['changed_files_count']} | dirty: {git_info['dirty_count']}")
print(f"  gates        : {'PASS' if all_gates_ok else 'FAIL'} ({gate_summary})")
print(f"  crashes(24h) : total={crashes['count']} (release={crashes['release_count']}, debug={crashes['debug_count']})")
print(f"  runtime      : prod_procs={len(runtime['production_processes'])}, debug_or_orphan_procs={len(runtime['debug_or_orphan_processes'])}, storage={runtime['storage_total_mb']} MB, wal={runtime['wal_total_mb']} MB")
stuck_total = (
    len(daemon_live_health["stuck_or_zombie_turns"])
    + len(daemon_live_health["stuck_or_zombie_dispatches"])
    + len(daemon_live_health["stale_or_orphaned_attentions"])
    + len(daemon_live_health["stuck_cron_jobs"])
    + len(daemon_live_health["stuck_cron_runs"])
    + len(daemon_live_health["error_channels"])
)
print(
    f"  daemon_live  : uds={'ok' if daemon_live_health['uds_reachable'] else 'offline'}, "
    f"active_turns={daemon_live_health['active_coordinator_turns']}, "
    f"active_dispatches={daemon_live_health['active_dispatches']}, "
    f"open_attentions={daemon_live_health['open_attentions_count']}, "
    f"anomalies={stuck_total}"
)
print(
    f"  contracts    : {'PASS' if lifecycle_and_ui_contracts['ok'] else 'FAIL'} "
    f"(violations={lifecycle_and_ui_contracts['violation_count']})"
)
print(f"  primary CLIs : {', '.join(installed_primary) or 'none'}")
print(f"  encapsulation: {encap_scores} (tier1_drift={len(encapsulation_audit['tier1_drift'])})")
print(f"  hooks        : {hooks_summary}")
PY
