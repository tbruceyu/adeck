#!/usr/bin/env bash
#
# codex-notify.sh — Codex `notify` adapter for agent-tty.
#
# Codex invokes the `notify` program with a single JSON argument describing the
# event, e.g. {"type":"agent-turn-complete","last-assistant-message":"..."}.
# This maps Codex's event types onto agent-tty events and forwards them to
# agent-tty-notify.sh.
#
# Configure in ~/.codex/config.toml:
#
#   notify = ["/absolute/path/to/dist/agent-tty/codex-notify.sh"]
#
# (Optionally also enable the built-in OSC notifications, which agent-tty will
# classify heuristically:)
#
#   [tui]
#   notifications = ["agent-turn-complete", "approval-requested"]

set -u

payload="${1:-}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"

event="info"
message=""

if [ -n "$payload" ] && command -v python3 >/dev/null 2>&1; then
  mapping="$(printf '%s' "$payload" | python3 -c '
import sys, json
try:
    d = json.load(sys.stdin)
except Exception:
    print("info\t")
    sys.exit(0)
t = d.get("type", "") if isinstance(d, dict) else ""
m = ""
if isinstance(d, dict):
    m = d.get("last-assistant-message") or d.get("message") or ""
ev = {
    "agent-turn-complete": "turn_complete",
    "approval-requested": "needs_confirmation",
    "error": "error",
}.get(t, "info")
first = str(m).splitlines()[0][:200] if m else ""
print(ev + "\t" + first)
' 2>/dev/null || printf 'info\t')"
  event="${mapping%%	*}"
  message="${mapping#*	}"
fi

exec "$script_dir/agent-tty-notify.sh" "$event" codex "$message"
