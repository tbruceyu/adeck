#!/usr/bin/env bash
#
# Launch the `macos-verifier` verification subagent using any supported CLI Agent
# (Claude Code, Codex, TraeCli, Cursor, Antigravity, Gemini CLI, or OpenCode).
#
# Usage:
#   launch-verifier.sh [--agent auto|claude|codex|traecli|cursor|agy|gemini|opencode] "<verification scope>"
#
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../../../.." && pwd)"
canonical_md="$repo_root/.agents/agents/macos-verifier.md"

agent="auto"
while [ $# -gt 0 ]; do
  case "$1" in
    --agent)
      shift
      [ $# -gt 0 ] || { echo "Missing value for --agent" >&2; exit 1; }
      agent="$1"
      shift
      ;;
    -h|--help)
      cat <<'EOF'
Usage: launch-verifier.sh [--agent auto|claude|codex|traecli|cursor|agy|gemini|opencode] "<verification task>"

Runs the Adeck macOS verification subagent using the selected (or auto-detected)
supported CLI Agent, injecting the canonical macos-verifier instructions.
EOF
      exit 0
      ;;
    *)
      break
      ;;
  esac
done

task_prompt="${*:-Verify the recent macOS changes using fast checks and, if UI changed, isolated UI and screenshot blank-screen verification.}"

if [ "$agent" = "auto" ]; then
  for candidate in claude codex traecli traex agent agy gemini opencode; do
    if command -v "$candidate" >/dev/null 2>&1; then
      case "$candidate" in
        traex) agent="traecli" ;;
        agent) agent="cursor" ;;
        *) agent="$candidate" ;;
      esac
      break
    fi
  done
fi

[ "$agent" != "auto" ] || { echo "No supported CLI Agent found in PATH." >&2; exit 1; }

# Strip YAML frontmatter to obtain the raw system instructions.
instructions="$(python3 - "$canonical_md" <<'PY'
import sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    text = f.read()
if text.startswith("---\n"):
    _, _, body = text.split("---\n", 2)
    print(body.lstrip("\n"), end="")
else:
    print(text, end="")
PY
)"

full_prompt="$(printf '%s\n\n---\n## Verification Request\n%s\n' "$instructions" "$task_prompt")"

cd "$repo_root"
case "$agent" in
  claude)
    exec claude -p --agent macos-verifier "$task_prompt"
    ;;
  codex)
    exec codex exec "$full_prompt"
    ;;
  traecli|traex)
    if command -v traecli >/dev/null 2>&1; then
      exec traecli exec "$full_prompt"
    else
      exec traex exec "$full_prompt"
    fi
    ;;
  cursor)
    exec agent -p "$full_prompt"
    ;;
  agy)
    exec agy -p "$full_prompt"
    ;;
  gemini)
    exec gemini -p "$full_prompt"
    ;;
  opencode)
    exec opencode run --agent macos-verifier "$task_prompt"
    ;;
  *)
    echo "Unsupported agent: $agent (expected: claude|codex|traecli|cursor|agy|gemini|opencode)" >&2
    exit 1
    ;;
esac
