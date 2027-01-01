#!/usr/bin/env python3
"""
Static code-boundary and concurrency/logging regression gate for Adeck's macOS
and AdeckKit Swift sources.

Enforces a baseline-frozen ratchet (existing legacy hits may shrink, never grow)
against:
1. `upper-layer-sqlite`: direct `sqlite3_open*` calls outside approved local
   app caches (`AdeckStorage.swift`, `WarpPaneResolver.swift`).
2. `upper-layer-transcript-path`: hardcoded CLI Agent session/transcript store
   paths inside executable Swift lines (ignoring comments and hook installers).
3. `sync-semaphore-wait`: `DispatchSemaphore(` blocking waits in production
   Swift sources.
4. `raw-print-nslog`: bare `print(` or `NSLog(` calls in production Swift
   sources instead of `OSLog.Logger`.

Usage:
  python3 .agents/scripts/check-code-boundaries.py
  python3 .agents/scripts/check-code-boundaries.py --update-baseline
  python3 .agents/scripts/check-code-boundaries.py --json
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Any


REPO_ROOT = Path(__file__).resolve().parents[2]
BASELINE_PATH = REPO_ROOT / ".agents/scripts/code-boundary-baseline.json"

SCAN_ROOTS = (
    "Desktop/Mac/Sources",
    "Desktop/Mac/AdeckKit/Sources",
)

# iOS sources scanned for upper-layer Agent data boundary violations
# (`upper-layer-sqlite` and `upper-layer-transcript-path`).
IOS_BOUNDARY_SCAN_ROOTS = (
    "Mobile/iOS/AdeckMobile",
)

# Legitimate local SQLite uses that are NOT CLI Agent or AdeckDaemon DB reads:
# - AdeckStorage.swift: Adeck's own UI state/index SQLite cache.
# - WarpPaneResolver.swift: Warp terminal emulator pane-focus DB (not an AI CLI).
# - MobileSessionCache.swift: iOS app's own local offline session snapshot cache.
SQLITE_EXEMPT_FILES = {
    "Desktop/Mac/Sources/Helpers/AdeckStorage.swift",
    "Desktop/Mac/AdeckKit/Sources/AdeckCore/WarpPaneResolver.swift",
    "Mobile/iOS/AdeckMobile/Models/MobileSessionCache.swift",
}

# Legitimate CLI config/hook installers & diagnostics exporters (non-transcript).
TRANSCRIPT_PATH_EXEMPT_FILES = {
    "Desktop/Mac/AdeckKit/Sources/AdeckHUD/ConfigInstaller.swift",
    "Desktop/Mac/AdeckKit/Sources/AdeckHUD/DiagnosticsExporter.swift",
}

# Files containing embedded Python helper scripts where `print(` is Python code,
# not Swift `Swift.print(`.
EMBEDDED_SCRIPT_PRINT_EXEMPT_FILES = {
    "Desktop/Mac/Sources/Helpers/WorkspaceTarget.swift",
    "Desktop/Mac/AdeckKit/Sources/AdeckHUD/RemoteInstaller.swift",
}

SQLITE_OPEN_RE = re.compile(r"\bsqlite3_open(?:_v2|16)?\s*\(")
TRANSCRIPT_PATH_RE = re.compile(
    r"(?:\.claude/projects|\.codex/sessions|conversation_summaries\.db|opencode\.db|\.cursor/chats|\.gemini/antigravity-cli/brain|\.gemini/tmp|\.cursor/projects|\.trae/cli/sessions|state_5\.sqlite|session_index\.jsonl|adeck/daemon/state\.db)"
)
SEMAPHORE_RE = re.compile(r"\bDispatchSemaphore\s*\(")
# Match standalone Swift `print(` or `NSLog(` calls (not `foo.print(` or `func print(`).
RAW_PRINT_RE = re.compile(r"(?:^|[;\s{(])(?:Swift\.)?(?:print|NSLog)\s*\(")
# Cloud Sync titlebar / popover / whitelist UI MUST live inside Private/Cloud
# (`AdeckCloudMacUI`) behind `CloudSyncExtensionSPI`, never back in public `Desktop/Mac/Sources`.
PUBLIC_CLOUD_SYNC_UI_RE = re.compile(
    r"\b(?:struct|class|enum)\s+(?:VaultSyncTitlebarButton|VaultSyncPanelController|VaultSyncPopoverView|VaultProjectWhitelistSection)\b"
)


def strip_swift_comment(
    line: str,
    block_comment_depth: int,
    in_multiline_string: bool,
) -> tuple[str, int, bool]:
    """Strip Swift `//` and nested `/* ... */` comments while preserving string and `\"\"\"` literals."""
    out: list[str] = []
    i = 0
    n = len(line)
    in_string = False
    while i < n:
        ch = line[i]
        nxt = line[i + 1] if i + 1 < n else ""
        if block_comment_depth > 0:
            if ch == "/" and nxt == "*":
                block_comment_depth += 1
                i += 2
            elif ch == "*" and nxt == "/":
                block_comment_depth -= 1
                i += 2
            else:
                i += 1
            continue
        if in_multiline_string:
            if ch == "\\" and i + 1 < n:
                out.append(ch)
                out.append(nxt)
                i += 2
                continue
            if line[i : i + 3] == '"""':
                out.append('"""')
                in_multiline_string = False
                i += 3
                continue
            out.append(ch)
            i += 1
            continue
        if in_string:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(nxt)
                i += 2
                continue
            if ch == '"':
                in_string = False
            i += 1
            continue
        if line[i : i + 3] == '"""':
            out.append('"""')
            in_multiline_string = True
            i += 3
            continue
        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue
        if ch == "/" and nxt == "/":
            break
        if ch == "/" and nxt == "*":
            block_comment_depth += 1
            i += 2
            continue
        out.append(ch)
        i += 1
    return "".join(out), block_comment_depth, in_multiline_string


def scan_repository(repo_root: Path = REPO_ROOT) -> dict[str, dict[str, list[int]]]:
    """Return `{rule_id: {rel_path: [1-based line numbers]}}` across scanned Swift roots."""
    findings: dict[str, dict[str, list[int]]] = {
        "upper-layer-sqlite": {},
        "upper-layer-transcript-path": {},
        "sync-semaphore-wait": {},
        "raw-print-nslog": {},
        "public-cloud-sync-ui": {},
    }

    swift_files: list[tuple[Path, bool]] = []
    for rel_root in SCAN_ROOTS:
        root_dir = repo_root / rel_root
        if root_dir.is_dir():
            swift_files.extend((p, True) for p in sorted(root_dir.rglob("*.swift")))
    for rel_root in IOS_BOUNDARY_SCAN_ROOTS:
        root_dir = repo_root / rel_root
        if root_dir.is_dir():
            swift_files.extend((p, False) for p in sorted(root_dir.rglob("*.swift")))

    for path, check_mac_hygiene in swift_files:
        rel = path.relative_to(repo_root).as_posix()
        # Skip test files or resource scripts if any appear under Sources.
        if "/Tests/" in rel or "/Resources/" in rel:
            continue
        try:
            lines = path.read_text(encoding="utf-8", errors="ignore").splitlines()
        except OSError:
            continue

        block_depth = 0
        in_multiline = False
        for lineno, raw_line in enumerate(lines, start=1):
            code, block_depth, in_multiline = strip_swift_comment(raw_line, block_depth, in_multiline)
            stripped = code.strip()
            if not stripped:
                continue

            if rel not in SQLITE_EXEMPT_FILES and SQLITE_OPEN_RE.search(code):
                findings["upper-layer-sqlite"].setdefault(rel, []).append(lineno)

            if rel not in TRANSCRIPT_PATH_EXEMPT_FILES and TRANSCRIPT_PATH_RE.search(code):
                findings["upper-layer-transcript-path"].setdefault(rel, []).append(lineno)

            if check_mac_hygiene:
                if SEMAPHORE_RE.search(code):
                    findings["sync-semaphore-wait"].setdefault(rel, []).append(lineno)

                if rel not in EMBEDDED_SCRIPT_PRINT_EXEMPT_FILES and RAW_PRINT_RE.search(code):
                    # Ignore method declarations like `func print(...)` and `#selector(print:)`.
                    if not re.search(r"\bfunc\s+print\b", code):
                        findings["raw-print-nslog"].setdefault(rel, []).append(lineno)

                if PUBLIC_CLOUD_SYNC_UI_RE.search(code):
                    findings["public-cloud-sync-ui"].setdefault(rel, []).append(lineno)

    return findings


def findings_to_baseline(findings: dict[str, dict[str, list[int]]]) -> dict[str, Any]:
    rules_payload: dict[str, dict[str, int]] = {}
    for rule_id in sorted(findings.keys()):
        rules_payload[rule_id] = {
            rel: len(lines)
            for rel, lines in sorted(findings[rule_id].items())
            if lines
        }
    return {
        "schema_version": 1,
        "description": "Frozen legacy baseline for check-code-boundaries.py. Counts may only decrease as legacy call sites are migrated.",
        "rules": rules_payload,
    }


def evaluate_against_baseline(
    findings: dict[str, dict[str, list[int]]],
    baseline: dict[str, Any],
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    """Return `(regressions, improvements)` comparing live findings against baseline."""
    baseline_rules: dict[str, dict[str, int]] = baseline.get("rules", {})
    regressions: list[dict[str, Any]] = []
    improvements: list[dict[str, Any]] = []

    all_rules = sorted(set(findings.keys()) | set(baseline_rules.keys()))
    for rule_id in all_rules:
        current_map = findings.get(rule_id, {})
        base_map = baseline_rules.get(rule_id, {})
        all_files = sorted(set(current_map.keys()) | set(base_map.keys()))
        for rel in all_files:
            lines = current_map.get(rel, [])
            cur = len(lines)
            allowed = int(base_map.get(rel, 0))
            if cur > allowed:
                regressions.append(
                    {
                        "rule": rule_id,
                        "file": rel,
                        "current": cur,
                        "baseline": allowed,
                        "lines": lines,
                    }
                )
            elif cur < allowed:
                improvements.append(
                    {
                        "rule": rule_id,
                        "file": rel,
                        "current": cur,
                        "baseline": allowed,
                    }
                )

    return regressions, improvements


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Enforce Adeck's upper-layer Agent data boundary, concurrency, and logging baselines."
    )
    parser.add_argument(
        "--update-baseline",
        action="store_true",
        help="Write the current scan counts to .agents/scripts/code-boundary-baseline.json.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit machine-readable JSON output.",
    )
    args = parser.parse_args()

    findings = scan_repository(REPO_ROOT)

    if args.update_baseline:
        payload = findings_to_baseline(findings)
        BASELINE_PATH.write_text(
            json.dumps(payload, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
        if args.json:
            print(json.dumps(payload, indent=2, ensure_ascii=False))
        else:
            totals = {k: sum(v.values()) for k, v in payload["rules"].items()}
            print(f"[code-boundaries] Updated baseline at {BASELINE_PATH.relative_to(REPO_ROOT)}: {totals}")
        return 0

    if not BASELINE_PATH.is_file():
        print(
            f"[code-boundaries] FAILED: missing baseline file {BASELINE_PATH.relative_to(REPO_ROOT)} "
            "(run with --update-baseline to initialize).",
            file=sys.stderr,
        )
        return 1

    baseline = json.loads(BASELINE_PATH.read_text(encoding="utf-8"))
    regressions, improvements = evaluate_against_baseline(findings, baseline)

    if args.json:
        print(
            json.dumps(
                {
                    "passed": not regressions,
                    "regressions": regressions,
                    "improvements": improvements,
                },
                indent=2,
                ensure_ascii=False,
            )
        )
        return 1 if regressions else 0

    if regressions:
        print("[code-boundaries] FAILED: new boundary/concurrency/logging violation(s) detected:", file=sys.stderr)
        for item in regressions:
            line_list = ", ".join(str(n) for n in item["lines"][:8])
            print(
                f"  - [{item['rule']}] {item['file']}: {item['current']} hit(s) > baseline {item['baseline']} "
                f"(lines: {line_list})",
                file=sys.stderr,
            )
        print(
            "  Fix the new violation(s) per .agents/rules/adeck-daemon-sole-agent-source.md and "
            ".agents/rules/concurrency-and-logging.md (do NOT inflate baseline for new regressions).",
            file=sys.stderr,
        )
        return 1

    totals = {k: sum(len(v) for v in m.values()) for k, m in findings.items()}
    print(f"[code-boundaries] PASS: zero new violations (frozen baseline counts: {totals}).")
    if improvements:
        print(
            f"[code-boundaries] INFO: {len(improvements)} file(s) improved below baseline! "
            "Tighten the baseline with `python3 .agents/scripts/check-code-boundaries.py --update-baseline`:"
        )
        for item in improvements:
            print(
                f"  - [{item['rule']}] {item['file']}: {item['baseline']} -> {item['current']}"
            )
    return 0


if __name__ == "__main__":
    sys.exit(main())
