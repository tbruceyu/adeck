#!/usr/bin/env bash
#
# Keep all multi-agent bindings for the `macos-verifier` subagent synchronized
# with the single canonical source `.agents/agents/macos-verifier.md`.
#
# Usage:
#   sync-agent-configs.sh          # regenerate Codex/Trae TOML & ensure symlinks
#   sync-agent-configs.sh --check  # verify everything is in sync (non-mutating)
#
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../../../.." && pwd)"
canonical_md="$repo_root/.agents/agents/macos-verifier.md"
codex_toml="$repo_root/.codex/agents/macos-verifier.toml"

check_only=0
if [ "${1:-}" = "--check" ]; then
  check_only=1
fi

[ -f "$canonical_md" ] || { echo "Missing canonical agent file: $canonical_md" >&2; exit 1; }

render_toml() {
  python3 - "$canonical_md" <<'PY'
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    text = f.read()

if not text.startswith("---\n"):
    raise SystemExit("Canonical markdown missing YAML frontmatter")

_, fm, body = text.split("---\n", 2)
meta = {}
for line in fm.splitlines():
    if ":" in line:
        k, v = line.split(":", 1)
        meta[k.strip()] = v.strip().strip('"').strip("'")

name = meta["name"]
desc = meta["description"]
body = body.lstrip("\n").rstrip() + "\n"

if '"""' in body:
    raise SystemExit("Canonical prompt must not contain triple double quotes")

def escape_basic(s: str) -> str:
    return s.replace("\\", "\\\\").replace('"', '\\"')

print("# AUTO-GENERATED from .agents/agents/macos-verifier.md — do not edit by hand.")
print("# Run .agents/skills/macos-verifier/scripts/sync-agent-configs.sh after edits.")
print(f'name = "{escape_basic(name)}"')
print(f'description = "{escape_basic(desc)}"')
print('sandbox_mode = "workspace-write"')
print('developer_instructions = """')
print(body, end="")
print('"""')
PY
}

expected_symlinks=(
  ".cursor/agents/macos-verifier.md:../../.agents/agents/macos-verifier.md"
  ".gemini/agents/macos-verifier.md:../../.agents/agents/macos-verifier.md"
  ".opencode/agents/macos-verifier.md:../../.agents/agents/macos-verifier.md"
  ".trae/agents/macos-verifier.toml:../../.codex/agents/macos-verifier.toml"
)

if [ "$check_only" -eq 1 ]; then
  tmp_toml="$(mktemp)"
  trap 'rm -f "$tmp_toml"' EXIT
  render_toml > "$tmp_toml"
  if [ ! -f "$codex_toml" ] || ! cmp -s "$tmp_toml" "$codex_toml"; then
    echo "Out of sync: $codex_toml" >&2
    exit 1
  fi
  for pair in "${expected_symlinks[@]}"; do
    rel="${pair%%:*}"
    target="${pair#*:}"
    full="$repo_root/$rel"
    if [ ! -L "$full" ] || [ "$(readlink "$full")" != "$target" ]; then
      echo "Symlink mismatch: $rel (expected -> $target)" >&2
      exit 1
    fi
  done
  if [ ! -e "$repo_root/.claude/agents/macos-verifier.md" ]; then
    echo "Missing .claude/agents/macos-verifier.md (expected via .claude -> .agents)" >&2
    exit 1
  fi
  echo "All macos-verifier agent bindings are in sync."
  exit 0
fi

mkdir -p "$(dirname "$codex_toml")"
render_toml > "$codex_toml"

for pair in "${expected_symlinks[@]}"; do
  rel="${pair%%:*}"
  target="${pair#*:}"
  full="$repo_root/$rel"
  mkdir -p "$(dirname "$full")"
  ln -sfn "$target" "$full"
done

echo "Synchronized macos-verifier bindings for Claude, Codex, TraeCli, Cursor, Antigravity, Gemini CLI, and OpenCode."
