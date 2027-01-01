#!/usr/bin/env python3
"""
Automated rule maintenance, integrity gate, diff-impact analyzer, and index
synchronizer for Adeck's repository rules.

Canonical registry: `.agents/rules/registry.json`

Capabilities:
1. Registry & File Integrity (always runs):
   - Schema validation of `.agents/rules/registry.json`.
   - Every `.agents/rules/*.md` and `Rules/*.md` (except `Rules/README.md`) is
     registered (no orphan rule files).
   - Every registered `path` and every `mirrors` path exists on disk.
   - Every `watched_globs` entry matches at least 1 real file in the repository
     (catches stale/dead globs) and does not exceed `MAX_GLOB_MATCH_COUNT`
     unless explicitly opted in via `"allow_broad_glob": true`.
   - Every `.agents/rules/*.md` is referenced by at least one entrypoint
     (`AGENTS.md`, `Desktop/AGENTS.md`, `Desktop/Mac/AGENTS.md`, `AdeckDaemon/AGENTS.md`,
     `Mobile/iOS/AGENTS.md`, `Rules/desktop-app.md`, `Rules/development.md`).
   - Every cross-file rule/spec/script reference inside entrypoints, `Rules/*.md`,
     `.agents/rules/*.md`, and `.cursor/rules/*.mdc` points to an existing file
     (zero broken links).
   - Guardrail anti-pattern check (forbids instructing `git add -A` in
     `.cursor/rules/*.mdc` command blocks).
2. Auto-Synced Index (`--sync-index` / `--check-index`):
   - Deterministically renders the rule catalog table inside `Rules/README.md`
     between `<!-- BEGIN:AUTO-RULES-INDEX -->` and `<!-- END:AUTO-RULES-INDEX -->`.
3. Diff-Driven Rule Impact Analyzer (`--diff [base_ref]`, optional `--strict`, `--json`):
   - Maps changed git files against each rule's `watched_globs`.
   - Lists every impacted rule, whether it (or a mirror) was already updated,
     matched source files, and concrete `update_triggers` so agents update
     relevant rules after every completed change.
"""

from __future__ import annotations

import argparse
from functools import lru_cache
import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Any


REPO_ROOT = Path(__file__).resolve().parents[2]
REGISTRY_PATH = REPO_ROOT / ".agents/rules/registry.json"
RULES_README_PATH = REPO_ROOT / "Rules/README.md"
BEGIN_MARKER = "<!-- BEGIN:AUTO-RULES-INDEX -->"
END_MARKER = "<!-- END:AUTO-RULES-INDEX -->"

MAX_GLOB_MATCH_COUNT = 60

ENTRYPOINT_RELS = (
    "AGENTS.md",
    "Desktop/AGENTS.md",
    "Desktop/Mac/AGENTS.md",
    "AdeckDaemon/AGENTS.md",
    "Mobile/iOS/AGENTS.md",
    "Rules/desktop-app.md",
    "Rules/development.md",
)

CATEGORY_SECTIONS = [
    ("repository", "Repository Rules (`Rules/`)"),
    ("governance", "Governance & Automation (`.agents/rules/`)"),
    ("desktop-ui", "Desktop UI & Interaction Rules (`.agents/rules/`)"),
    ("architecture", "Architecture & Data Rules (`.agents/rules/`)"),
    ("mobile", "Mobile Verification Rules (`.agents/rules/`)"),
    ("living-spec", "Living Architecture Contracts (`docs/`)"),
]

LINK_REF_RE = re.compile(
    r"(?<![A-Za-z0-9_./-])(?:\.\./)*((?:\.agents/rules/[A-Za-z0-9._-]+\.md)|(?:Rules/[A-Za-z0-9._-]+\.md)|(?:docs/[A-Za-z0-9._-]+\.md)|(?:\.agents/scripts/[A-Za-z0-9._-]+\.(?:sh|py|json))|(?:\.agents/skills/[A-Za-z0-9._/-]+\.(?:md|sh)))"
)

# Backticked exact repository file paths for key source/project roots.
CODE_PATH_REF_RE = re.compile(
    r"`((?:Desktop/Mac/Sources|Desktop/Mac/AdeckKit/Sources|Desktop/Mac/dist|Desktop/Vendor/winc-embed|Desktop/Vendor/ghostty/src|AdeckDaemon/crates|AdeckDaemon/scripts|Mobile/iOS/AdeckMobile)/[A-Za-z0-9._/\- ]+\.(?:swift|rs|sh|toml|json|xcstrings|yml|zig))`"
)

FORBIDDEN_CURSOR_GIT_ADD_ALL_RE = re.compile(r"(?m)^\s*git\s+add\s+(?:-A|--all|\.)\s*$")


def load_json(path: Path) -> Any:
    return json.loads(path.read_text(encoding="utf-8"))


@lru_cache(maxsize=512)
def _compile_glob(pattern: str) -> re.Pattern[str]:
    """Compile a repository-relative POSIX glob supporting `*`, `?`, and `**/` (0+ dirs)."""
    # Convert glob to regex cleanly so `*` never crosses `/` and `**/` matches 0+ dirs.
    i = 0
    n = len(pattern)
    parts: list[str] = ["^"]
    while i < n:
        if pattern[i : i + 3] == "**/":
            parts.append("(?:.*/)?")
            i += 3
        elif pattern[i : i + 2] == "**":
            parts.append(".*")
            i += 2
        elif pattern[i] == "*":
            parts.append("[^/]*")
            i += 1
        elif pattern[i] == "?":
            parts.append("[^/]")
            i += 1
        else:
            parts.append(re.escape(pattern[i]))
            i += 1
    parts.append("$")
    return re.compile("".join(parts))


def glob_matches(file_path: str, pattern: str) -> bool:
    """Match repository-relative POSIX paths supporting `*`, `?`, and `**/` (0+ dirs)."""
    return _compile_glob(pattern).match(file_path) is not None


def list_repo_files(repo_root: Path = REPO_ROOT) -> list[str]:
    """List tracked + untracked non-ignored files in `repo_root` (falls back to walk for test fixtures)."""
    if (repo_root / ".git").exists():
        proc = subprocess.run(
            ["git", "-C", str(repo_root), "ls-files", "--cached", "--others", "--exclude-standard"],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0:
            return sorted({line.strip() for line in proc.stdout.splitlines() if line.strip()})
    results: list[str] = []
    for p in repo_root.rglob("*"):
        if p.is_file() and ".git" not in p.parts:
            results.append(p.relative_to(repo_root).as_posix())
    return sorted(results)


def check_registry_integrity(registry: dict[str, Any], repo_root: Path = REPO_ROOT) -> list[str]:
    errors: list[str] = []
    rules = registry.get("rules", [])
    if not isinstance(rules, list) or not rules:
        return ["Registry has no rules defined under 'rules'."]

    repo_files = list_repo_files(repo_root)
    seen_ids: set[str] = set()
    registered_paths: set[str] = set()
    valid_categories = {cat for cat, _ in CATEGORY_SECTIONS}

    for rule in rules:
        rid = rule.get("id", "")
        if not rid or not re.fullmatch(r"R-[A-Z0-9-]+", rid):
            errors.append(f"Invalid rule id: {rid!r} (expected R-<NAME>)")
        if rid in seen_ids:
            errors.append(f"Duplicate rule id: {rid}")
        seen_ids.add(rid)

        for field in ("title", "category", "path", "watched_globs", "update_triggers"):
            if not rule.get(field):
                errors.append(f"Rule {rid}: missing required field '{field}'")

        category = rule.get("category")
        if category not in valid_categories:
            errors.append(f"Rule {rid}: unknown category {category!r}")

        rel_path = str(rule.get("path", ""))
        if rel_path:
            registered_paths.add(rel_path)
            if not (repo_root / rel_path).is_file():
                errors.append(f"Rule {rid}: registered path does not exist: {rel_path}")

        mirrors = rule.get("mirrors", [])
        if not isinstance(mirrors, list):
            errors.append(f"Rule {rid}: 'mirrors' must be a list")
        else:
            for mirror in mirrors:
                if not (repo_root / str(mirror)).is_file():
                    errors.append(f"Rule {rid}: mirror path does not exist: {mirror}")

        allow_broad = bool(rule.get("allow_broad_glob", False))
        watched_globs = rule.get("watched_globs", [])
        if isinstance(watched_globs, list):
            for pat in watched_globs:
                matches = [f for f in repo_files if glob_matches(f, str(pat))]
                if not matches:
                    errors.append(
                        f"Rule {rid}: dead watched_glob matches 0 files: {pat!r}"
                    )
                elif len(matches) > MAX_GLOB_MATCH_COUNT and not allow_broad:
                    errors.append(
                        f"Rule {rid}: overly broad watched_glob matches {len(matches)} files "
                        f"(limit {MAX_GLOB_MATCH_COUNT}): {pat!r}"
                    )

    # Ensure every markdown rule file under `.agents/rules/` and `Rules/` (except README.md) is registered.
    agents_rules_dir = repo_root / ".agents/rules"
    if agents_rules_dir.is_dir():
        for md in sorted(agents_rules_dir.glob("*.md")):
            rel = md.relative_to(repo_root).as_posix()
            if rel not in registered_paths:
                errors.append(f"Unregistered rule file (add to .agents/rules/registry.json): {rel}")

    repo_rules_dir = repo_root / "Rules"
    if repo_rules_dir.is_dir():
        for md in sorted(repo_rules_dir.glob("*.md")):
            if md.name == "README.md":
                continue
            rel = md.relative_to(repo_root).as_posix()
            if rel not in registered_paths:
                errors.append(f"Unregistered rule file (add to .agents/rules/registry.json): {rel}")

    return errors


def check_entrypoint_coverage_and_links(
    registry: dict[str, Any],
    repo_root: Path = REPO_ROOT,
) -> list[str]:
    errors: list[str] = []

    entrypoint_texts = []
    for rel in ENTRYPOINT_RELS:
        p = repo_root / rel
        if p.is_file():
            entrypoint_texts.append(p.read_text(encoding="utf-8", errors="ignore"))
    combined_entrypoints = "\n".join(entrypoint_texts)

    for rule in registry.get("rules", []):
        rel_path = str(rule.get("path", ""))
        if rel_path.startswith(".agents/rules/"):
            if rel_path not in combined_entrypoints:
                errors.append(
                    f"Rule {rule['id']} ({rel_path}) is not linked from any canonical entrypoint "
                    f"({', '.join(ENTRYPOINT_RELS)})"
                )

    # Check all internal rule/doc/script links across rule documents and entrypoints.
    scan_files: list[Path] = []
    seen_scan: set[Path] = set()
    for fixed in ENTRYPOINT_RELS:
        p = repo_root / fixed
        if p.is_file() and p not in seen_scan:
            seen_scan.add(p)
            scan_files.append(p)
    for directory, pattern in (
        (".agents/rules", "*.md"),
        ("Rules", "*.md"),
        (".cursor/rules", "*.mdc"),
    ):
        d = repo_root / directory
        if d.is_dir():
            for p in sorted(d.glob(pattern)):
                if p not in seen_scan:
                    seen_scan.add(p)
                    scan_files.append(p)

    for doc_path in scan_files:
        text = doc_path.read_text(encoding="utf-8", errors="ignore")
        doc_rel = doc_path.relative_to(repo_root).as_posix()

        for match in LINK_REF_RE.finditer(text):
            target_rel = match.group(1)
            if "<" in target_rel or ">" in target_rel or "*" in target_rel:
                continue
            if not (repo_root / target_rel).exists():
                errors.append(f"Broken rule/script reference in {doc_rel}: {target_rel}")

        for match in CODE_PATH_REF_RE.finditer(text):
            target_rel = match.group(1)
            if "<" in target_rel or ">" in target_rel or "*" in target_rel:
                continue
            if not (repo_root / target_rel).exists():
                errors.append(f"Broken source path reference in {doc_rel}: {target_rel}")

        if doc_rel.startswith(".cursor/rules/"):
            if FORBIDDEN_CURSOR_GIT_ADD_ALL_RE.search(text):
                errors.append(
                    f"Forbidden 'git add -A/.' command found in {doc_rel} (conflicts with Rules/development.md)"
                )

    return errors


def render_rules_index(registry: dict[str, Any]) -> str:
    by_cat: dict[str, list[dict[str, Any]]] = {cat: [] for cat, _ in CATEGORY_SECTIONS}
    for rule in registry.get("rules", []):
        cat = rule.get("category")
        if cat in by_cat:
            by_cat[cat].append(rule)

    lines: list[str] = [
        BEGIN_MARKER,
        "<!-- Auto-generated from `.agents/rules/registry.json` via `python3 .agents/scripts/check-rules-sync.py --sync-index`. Do not edit this block manually. -->",
        "",
    ]

    for cat, heading in CATEGORY_SECTIONS:
        entries = by_cat.get(cat, [])
        if not entries:
            continue
        lines.append(f"### {heading}")
        lines.append("")
        lines.append("| ID | Rule | File | Primary Update Triggers |")
        lines.append("| --- | --- | --- | --- |")
        for rule in entries:
            triggers = "; ".join(rule.get("update_triggers", []))
            lines.append(
                f"| `{rule['id']}` | {rule['title']} | `{rule['path']}` | {triggers} |"
            )
        lines.append("")

    lines.append(END_MARKER)
    return "\n".join(lines)


def sync_or_check_index(
    registry: dict[str, Any],
    write: bool,
    readme_path: Path = RULES_README_PATH,
) -> list[str]:
    if not readme_path.is_file():
        return [f"Missing rules index file: {readme_path}"]
    content = readme_path.read_text(encoding="utf-8")
    rendered = render_rules_index(registry)

    if BEGIN_MARKER in content and END_MARKER in content:
        before, rest = content.split(BEGIN_MARKER, 1)
        _, after = rest.split(END_MARKER, 1)
        updated = f"{before}{rendered}{after}"
    else:
        if not write:
            return [
                f"{readme_path.relative_to(REPO_ROOT)} is missing {BEGIN_MARKER} / {END_MARKER} markers "
                "(run `python3 .agents/scripts/check-rules-sync.py --sync-index`)."
            ]
        updated = f"{content.rstrip()}\n\n## Canonical Rule Index\n\n{rendered}\n"

    if updated == content:
        return []

    if write:
        readme_path.write_text(updated, encoding="utf-8")
        return []

    return [
        f"{readme_path.relative_to(REPO_ROOT)} auto-generated rule index is out of date "
        "(run `python3 .agents/scripts/check-rules-sync.py --sync-index`)."
    ]


def git_changed_files(base_ref: str | None, repo_root: Path = REPO_ROOT) -> list[str]:
    files: set[str] = set()
    cmds = []
    if base_ref:
        cmds.append(["git", "-C", str(repo_root), "diff", "--name-only", f"{base_ref}...HEAD"])
    cmds.append(["git", "-C", str(repo_root), "diff", "--name-only"])
    cmds.append(["git", "-C", str(repo_root), "diff", "--name-only", "--cached"])
    cmds.append(["git", "-C", str(repo_root), "ls-files", "--others", "--exclude-standard"])

    for cmd in cmds:
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if proc.returncode == 0:
            for line in proc.stdout.splitlines():
                line = line.strip()
                if line:
                    files.add(line)
    return sorted(files)


def compute_diff_impact(
    registry: dict[str, Any],
    changed_files: list[str],
) -> list[dict[str, Any]]:
    changed_set = set(changed_files)
    impacted: list[dict[str, Any]] = []
    for rule in registry.get("rules", []):
        matched = [
            f
            for f in changed_files
            if any(glob_matches(f, pat) for pat in rule.get("watched_globs", []))
        ]
        if not matched:
            continue
        rule_and_mirrors = {rule["path"], *rule.get("mirrors", [])}
        updated_paths = sorted(rule_and_mirrors & changed_set)
        impacted.append(
            {
                "id": rule["id"],
                "title": rule["title"],
                "path": rule["path"],
                "mirrors": rule.get("mirrors", []),
                "matched_files": matched,
                "update_triggers": rule.get("update_triggers", []),
                "already_updated": bool(updated_paths),
                "updated_paths": updated_paths,
            }
        )
    return impacted


def run_diff_check(
    registry: dict[str, Any],
    base_ref: str | None,
    strict: bool,
    json_output: bool,
    repo_root: Path = REPO_ROOT,
) -> int:
    changed = git_changed_files(base_ref, repo_root=repo_root)
    impacted = compute_diff_impact(registry, changed)

    any_rule_touched = any(
        f in ENTRYPOINT_RELS
        or f.startswith(".agents/rules/")
        or f.startswith("Rules/")
        or f.startswith(".cursor/rules/")
        or f.startswith("docs/")
        for f in changed
    )

    if json_output:
        payload = {
            "changed_files_count": len(changed),
            "any_rule_touched": any_rule_touched,
            "impacted_rules": impacted,
        }
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        if strict and impacted and not any_rule_touched:
            return 2
        return 0

    if not changed:
        print("[rule-sync] No changed files detected.")
        return 0

    if not impacted:
        print("[rule-sync] Changed files do not match any tracked rule globs.")
        return 0

    pending = [item for item in impacted if not item["already_updated"]]
    print(f"[rule-sync] Impacted rules ({len(impacted)}; {len(impacted) - len(pending)} updated, {len(pending)} to review):")
    for item in impacted:
        status = "UPDATED" if item["already_updated"] else "REVIEW"
        print(f"  - [{status}] {item['id']} -> {item['path']} ({item['title']})")
        print(f"      matched : {', '.join(item['matched_files'][:4])}")
        if not item["already_updated"]:
            for trig in item["update_triggers"]:
                print(f"      trigger : {trig}")

    if pending and not any_rule_touched:
        msg = (
            "[rule-sync] Code in rule-governed areas changed without updating any rule/spec file. "
            "Review the triggers above and update relevant rules in the same commit if any invariant, "
            "UX convention, canonical helper, or contract changed."
        )
        if strict:
            print(msg, file=sys.stderr)
            return 2
        print(f"ACTION: {msg}")

    return 0


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Validate Adeck rule registry integrity, sync Rules/README.md index, and check diff impact."
    )
    parser.add_argument(
        "--sync-index",
        action="store_true",
        help="Regenerate the auto-managed rule index inside Rules/README.md from .agents/rules/registry.json.",
    )
    parser.add_argument(
        "--check-index",
        action="store_true",
        help="Fail if Rules/README.md is out of sync with .agents/rules/registry.json.",
    )
    parser.add_argument(
        "--diff",
        nargs="?",
        const="",
        default=None,
        help="Analyze changed git files (optionally relative to BASE_REF) against rule watched_globs.",
    )
    parser.add_argument(
        "--strict",
        action="store_true",
        help="Exit with code 2 when --diff finds impacted rules with zero rule/spec updates.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit diff-impact results as JSON (use with --diff).",
    )
    args = parser.parse_args()

    registry = load_json(REGISTRY_PATH)
    errors = []
    errors.extend(check_registry_integrity(registry))
    errors.extend(check_entrypoint_coverage_and_links(registry))

    if args.sync_index:
        errors.extend(sync_or_check_index(registry, write=True))
    elif args.check_index:
        errors.extend(sync_or_check_index(registry, write=False))

    if errors:
        print("[rule-sync] FAILED:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    if not args.json:
        suffix = " (index synced)" if args.sync_index else (" (index verified)" if args.check_index else "")
        print(f"[rule-sync] PASS: {len(registry.get('rules', []))} rules verified{suffix}.")

    if args.diff is not None:
        base_ref = args.diff if args.diff else None
        return run_diff_check(
            registry,
            base_ref=base_ref,
            strict=args.strict,
            json_output=args.json,
        )

    return 0


if __name__ == "__main__":
    sys.exit(main())
