#!/usr/bin/env bash
#
# agent-tty-notify.sh — emit a structured "agent-tty" desktop notification.
#
# This is the high-fidelity integration for agent-tty (the Ghostty fork). It
# emits an OSC 777 desktop notification whose body ends with a structured
# `agent-tty:` marker. agent-tty parses that marker to classify the event
# (needs-confirmation / completed / error), to know which agent produced it,
# and to label it with the project name. Other terminals simply show the
# title and message (the marker is harmless trailing text).
#
# Usage:
#   agent-tty-notify.sh <event> <agent> [message]
#
#   <event>    needs_confirmation | turn_complete | error | info
#   <agent>    claude | codex | cursor | gemini | aider | agy  (free-form is okay)
#   [message]  optional human-readable text. If omitted, JSON is read from
#              stdin and a "message" / "last-assistant-message" field is used
#              when present (this is how Claude Code & Cursor pass context).
#
# The project label defaults to the basename of $AGENT_TTY_PROJECT,
# $CLAUDE_PROJECT_DIR, or $PWD (in that order).
#
# Works inside tmux via the DCS passthrough (requires `set -g
# allow-passthrough on` in your tmux.conf).

set -u

event="${1:-info}"
agent="${2:-unknown}"
message="${3:-}"

# If no message was passed and stdin is a pipe (e.g. a Claude/Cursor hook),
# try to pull a human message out of the JSON payload.
if [ -z "$message" ] && [ ! -t 0 ]; then
  stdin_json="$(cat 2>/dev/null || true)"
  if [ -n "$stdin_json" ] && command -v python3 >/dev/null 2>&1; then
    message="$(printf '%s' "$stdin_json" | python3 -c '
import sys, json
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for k in ("message", "last-assistant-message", "last_assistant_message", "body", "text"):
    v = d.get(k) if isinstance(d, dict) else None
    if v:
        print(str(v).splitlines()[0][:200])
        break
' 2>/dev/null || true)"
  fi
fi

# Resolve a short project label.
project_dir="${AGENT_TTY_PROJECT:-${CLAUDE_PROJECT_DIR:-$PWD}}"
project="$(basename "$project_dir" 2>/dev/null || echo "")"

# A friendly agent display name for terminals that don't understand the marker.
case "$agent" in
  claude) agent_name="Claude" ;;
  codex)  agent_name="Codex" ;;
  cursor) agent_name="Cursor" ;;
  gemini) agent_name="Gemini" ;;
  aider)  agent_name="Aider" ;;
  agy|antigravity|google-antigravity) agent_name="Antigravity" ;;
  *)      agent_name="$agent" ;;
esac

title="$agent_name"
if [ -n "$project" ]; then
  title="$agent_name ($project)"
fi

# Default message per event when none could be determined.
if [ -z "$message" ]; then
  case "$event" in
    needs_confirmation) message="Waiting for your input" ;;
    turn_complete)      message="Finished" ;;
    error)              message="Something went wrong" ;;
    *)                  message="Update" ;;
  esac
fi

# Strip characters that would break the OSC framing.
sanitize() { printf '%s' "$1" | tr -d '\000-\010\013\014\016-\037' | tr ';' ',' ; }
title="$(sanitize "$title")"
safe_message="$(sanitize "$message")"

marker="agent-tty:event=${event};agent=${agent};project=${project}"
body="${safe_message} ${marker}"

emit() {
  # $1 = target file (tty)
  if [ -n "${TMUX:-}" ]; then
    # tmux DCS passthrough: inner ESC bytes must be doubled.
    printf '\033Ptmux;\033\033]777;notify;%s;%s\a\033\\' "$title" "$body" > "$1" 2>/dev/null
  else
    printf '\033]777;notify;%s;%s\a' "$title" "$body" > "$1" 2>/dev/null
  fi
}

# Prefer the tmux pane tty, then the controlling tty, then stdout.
if [ -n "${TMUX:-}" ] && command -v tmux >/dev/null 2>&1; then
  pane_tty="$(tmux display-message -p '#{pane_tty}' 2>/dev/null || true)"
  if [ -n "$pane_tty" ] && emit "$pane_tty"; then
    exit 0
  fi
fi

if emit /dev/tty; then
  exit 0
fi

# Last resort: write to stdout (works for Codex `notify`, which has the
# terminal as its stdout).
if [ -n "${TMUX:-}" ]; then
  printf '\033Ptmux;\033\033]777;notify;%s;%s\a\033\\' "$title" "$body"
else
  printf '\033]777;notify;%s;%s\a' "$title" "$body"
fi
exit 0
