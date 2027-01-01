#!/usr/bin/env python3
"""
Static privacy, secret, and open-source sanitization gate for Adeck.

Scans tracked files (or `--staged` files) to catch accidental leaks BEFORE
they are committed:
1. Private keys and common API/cloud/bot secret tokens.
2. Personal messenger/chat container attachment paths.
3. Non-synthetic `/Users/<name>` or `/home/<name>` usernames (enforcing an
   explicit allowlist of generic placeholder names such as `dev`, `test`,
   `alice`, `jane.doe`, `user`).
4. Non-example `git@<host>` remote hosts outside public forges and RFC 2606
   example domains.
5. Non-documentation private `10.x.x.x` IPv4 addresses outside `10.0.0.x`.
6. Possessive personal CJK/English iOS/Mac device names (e.g.
   `<PersonalName>的iPhone` or `<PersonalName>'s iPhone`), Apple hardware UDIDs,
   and standalone 11-digit mainland mobile numbers in non-lockfile sources.
7. Optional machine-local extra patterns from `.sensitive-patterns.local`
   (gitignored at the repository root, one regex per line).

Usage:
  python3 .agents/scripts/check-sensitive-leaks.py
  python3 .agents/scripts/check-sensitive-leaks.py --staged
  python3 .agents/scripts/check-sensitive-leaks.py --json
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Any


REPO_ROOT = Path(__file__).resolve().parents[2]
LOCAL_PATTERNS_PATH = REPO_ROOT / ".sensitive-patterns.local"

SKIP_PREFIXES = (
    "Desktop/Vendor/winc/",
    "Desktop/Vendor/ghostty/",
)

# Files under Desktop/Vendor/ghostty/ that Adeck actively maintains and should
# still be scanned.
INCLUDED_GHOSTTY_FILES = {
    "Desktop/Vendor/ghostty/src/wrapped_link.zig",
}

SKIP_FILES = {
    ".agents/scripts/check-sensitive-leaks.py",
    ".agents/rules/open-source-sanitization.md",
    ".cursor/rules/open-source-sanitization.mdc",
}

BINARY_EXTENSIONS = {
    ".png", ".jpg", ".jpeg", ".gif", ".webp", ".icns", ".ico", ".pdf",
    ".woff", ".woff2", ".ttf", ".otf", ".a", ".dylib", ".so", ".o",
    ".xcarchive", ".dmg", ".zip", ".gz", ".xz", ".mp4", ".mov", ".wav",
    ".mp3", ".sqlite", ".db", ".car", ".nib", ".plist",
}

ALLOWED_USERNAMES = {
    "dev",
    "test",
    "tester",
    "alice",
    "bob",
    "charlie",
    "example",
    "user",
    "u",
    "t",
    "me",
    "foo",
    "bar",
    "demo",
    "other",
    "admin",
    "runner",
    "root",
    "jane.doe",
    "john.doe",
    "local.user",
    "someone.else",
    "mitchellh",
    "username",
    "yourname",
    "...",
}

ALLOWED_GIT_HOSTS = {
    "github.com",
    "gitlab.com",
    "bitbucket.org",
    "example.com",
    "example.org",
    "git.example.com",
    "git.example.org",
    "localhost",
}

SECRET_RULES: list[tuple[str, re.Pattern[str]]] = [
    ("private-key", re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----")),
    ("github-token", re.compile(r"\b(?:ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|gho_[A-Za-z0-9]{20,})\b")),
    ("openai-or-anthropic-key", re.compile(r"\bsk-(?:proj-|ant-)?[A-Za-z0-9_-]{24,}\b")),
    ("google-api-key", re.compile(r"\bAIza[0-9A-Za-z_-]{35}\b")),
    ("aws-access-key", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
    ("slack-token", re.compile(r"\bxox[baprs]-[0-9A-Za-z-]{10,}\b")),
    ("personal-messenger-path", re.compile(r"(?:com\.tencent\.xinWeChat|xwechat_files|Library/Messages/Attachments)", re.IGNORECASE)),
]

HOME_PATH_RE = re.compile(r"(?:^|[\s\"'`(:=])/(?:Users|home)/([A-Za-z0-9._-]+)")
GIT_SSH_HOST_RE = re.compile(r"\bgit@([A-Za-z0-9.-]+\.[A-Za-z]{2,})\b")
PRIVATE_10_IP_RE = re.compile(r"\b10\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})\b")
PERSONAL_CJK_DEVICE_RE = re.compile(r"([\u4e00-\u9fff]{2,4})的\s*(?:iPhone|iPad|MacBook|iMac)")
GENERIC_CJK_DEVICE_OWNERS = {
    "你的", "我的", "您的", "它的", "本地", "远程", "当前", "默认", "指定", "连接",
    "在线", "真实", "测试", "模拟", "目标", "对应", "唯一", "可用", "自己", "用户",
    "其他", "新的", "旧的", "多个", "单个", "物理", "独立", "注册", "选择", "登录",
}
PERSONAL_EN_DEVICE_RE = re.compile(
    r"\b([A-Z][a-zA-Z]{1,20})(?:'s|’s)\s+(?:iPhone|iPad|MacBook|iMac|Mac\s+(?:Pro|Studio|mini))\b"
)
ALLOWED_EN_DEVICE_OWNERS = {
    "alice", "bob", "charlie", "dev", "developer", "user", "test", "tester",
    "example", "demo", "someone", "owner", "apple", "system", "host", "client",
    "team", "member",
}
APPLE_HARDWARE_UDID_RE = re.compile(r"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}\b")
CN_MOBILE_PHONE_RE = re.compile(r"(?<![A-Za-z0-9_])(1[3-9]\d{9})(?![A-Za-z0-9_])")
SKIP_PHONE_CHECK_SUFFIXES = (".lock", ".resolved", ".js")


def load_local_patterns() -> list[tuple[str, re.Pattern[str]]]:
    if not LOCAL_PATTERNS_PATH.is_file():
        return []
    rules: list[tuple[str, re.Pattern[str]]] = []
    for idx, raw in enumerate(LOCAL_PATTERNS_PATH.read_text(encoding="utf-8").splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        try:
            rules.append((f"local-pattern:{idx}", re.compile(line, re.IGNORECASE)))
        except re.error as exc:
            print(f"[sensitive-leaks] WARNING: invalid regex in {LOCAL_PATTERNS_PATH.name}:{idx}: {exc}", file=sys.stderr)
    return rules


def list_target_files(staged_only: bool) -> list[str]:
    if staged_only:
        cmd = ["git", "diff", "--cached", "--name-only", "--diff-filter=ACMR"]
    else:
        cmd = ["git", "ls-files"]
    out = subprocess.check_output(cmd, cwd=REPO_ROOT, text=True)
    return [line.strip() for line in out.splitlines() if line.strip()]


def should_scan(rel_path: str) -> bool:
    if rel_path in SKIP_FILES:
        return False
    if rel_path in INCLUDED_GHOSTTY_FILES:
        return True
    if any(rel_path.startswith(prefix) for prefix in SKIP_PREFIXES):
        return False
    if Path(rel_path).suffix.lower() in BINARY_EXTENSIONS:
        return False
    return True


def scan_file(rel_path: str, local_rules: list[tuple[str, re.Pattern[str]]]) -> list[dict[str, Any]]:
    full_path = REPO_ROOT / rel_path
    if not full_path.is_file():
        return []
    try:
        raw = full_path.read_bytes()
    except OSError:
        return []
    if b"\x00" in raw[:4096]:
        return []
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return []

    findings: list[dict[str, Any]] = []
    for lineno, line in enumerate(text.splitlines(), start=1):
        for rule_name, pattern in SECRET_RULES:
            m = pattern.search(line)
            if m:
                findings.append({
                    "file": rel_path,
                    "line": lineno,
                    "rule": rule_name,
                    "match": m.group(0)[:80],
                })

        for m in HOME_PATH_RE.finditer(line):
            username = m.group(1)
            # Ignore placeholder templates like /Users/<user> or /Users/$USER or /Users/a
            if username.lower() in ALLOWED_USERNAMES or len(username) == 1:
                continue
            if username.startswith(("$", "<", "{", "%", "(")):
                continue
            findings.append({
                "file": rel_path,
                "line": lineno,
                "rule": "non-synthetic-home-username",
                "match": m.group(0).strip(),
            })

        for m in GIT_SSH_HOST_RE.finditer(line):
            host = m.group(1).lower()
            if host not in ALLOWED_GIT_HOSTS:
                findings.append({
                    "file": rel_path,
                    "line": lineno,
                    "rule": "non-example-git-ssh-host",
                    "match": m.group(0),
                })

        for m in PRIVATE_10_IP_RE.finditer(line):
            b, c, d = int(m.group(1)), int(m.group(2)), int(m.group(3))
            if b > 255 or c > 255 or d > 255:
                continue
            # Allow minimal synthetic 10.0.0.x or 10.0.1.x examples; flag other 10.x.y.z subnets.
            if b == 0 and c in (0, 1):
                continue
            findings.append({
                "file": rel_path,
                "line": lineno,
                "rule": "non-documentation-private-ip",
                "match": m.group(0),
            })

        for m in PERSONAL_CJK_DEVICE_RE.finditer(line):
            owner_prefix = m.group(1)
            if any(token in owner_prefix for token in GENERIC_CJK_DEVICE_OWNERS):
                continue
            findings.append({
                "file": rel_path,
                "line": lineno,
                "rule": "personal-device-name",
                "match": m.group(0),
            })

        for m in PERSONAL_EN_DEVICE_RE.finditer(line):
            if m.group(1).lower() in ALLOWED_EN_DEVICE_OWNERS:
                continue
            findings.append({
                "file": rel_path,
                "line": lineno,
                "rule": "personal-device-name",
                "match": m.group(0),
            })

        for m in APPLE_HARDWARE_UDID_RE.finditer(line):
            findings.append({
                "file": rel_path,
                "line": lineno,
                "rule": "apple-hardware-udid",
                "match": m.group(0),
            })

        if not rel_path.endswith(SKIP_PHONE_CHECK_SUFFIXES):
            for m in CN_MOBILE_PHONE_RE.finditer(line):
                findings.append({
                    "file": rel_path,
                    "line": lineno,
                    "rule": "personal-mobile-number",
                    "match": m.group(1),
                })

        for rule_name, pattern in local_rules:
            m = pattern.search(line)
            if m:
                findings.append({
                    "file": rel_path,
                    "line": lineno,
                    "rule": rule_name,
                    "match": m.group(0)[:80],
                })

    return findings


def main() -> int:
    parser = argparse.ArgumentParser(description="Check repository files for sensitive or personal leaks.")
    parser.add_argument("--staged", action="store_true", help="Scan only staged Git files.")
    parser.add_argument("--json", action="store_true", help="Output machine-readable JSON.")
    args = parser.parse_args()

    local_rules = load_local_patterns()
    files = [f for f in list_target_files(args.staged) if should_scan(f)]
    findings: list[dict[str, Any]] = []
    for rel_path in files:
        findings.extend(scan_file(rel_path, local_rules))

    if args.json:
        print(json.dumps({
            "scanned_files": len(files),
            "local_pattern_count": len(local_rules),
            "findings": findings,
        }, indent=2))
    elif findings:
        print(f"[sensitive-leaks] FAIL: {len(findings)} potential leak(s) found across {len(files)} scanned files:", file=sys.stderr)
        for item in findings[:50]:
            print(f"  - {item['file']}:{item['line']} [{item['rule']}] {item['match']}", file=sys.stderr)
        if len(findings) > 50:
            print(f"  ... and {len(findings) - 50} more.", file=sys.stderr)
        print(
            "Use synthetic placeholders per .agents/rules/open-source-sanitization.md "
            "(e.g. /Users/dev, alice, git.example.com, 198.51.100.x).",
            file=sys.stderr,
        )
    else:
        print(f"[sensitive-leaks] PASS: zero leaks across {len(files)} scanned files.")

    return 1 if findings else 0


if __name__ == "__main__":
    raise SystemExit(main())
