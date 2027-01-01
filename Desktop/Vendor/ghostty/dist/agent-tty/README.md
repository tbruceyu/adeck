# agent-tty integrations

agent-tty is a Ghostty fork that turns terminal **desktop notifications** into
**semantic, actionable agent events**. When an AI coding agent (Claude Code,
Codex, Cursor, …) needs your confirmation, finishes a turn, or errors out,
agent-tty shows a notification that:

- is **classified** as *needs-confirmation* / *completed* / *error*,
- is **labeled** with the agent and the project (the working directory),
- can be **clicked to jump straight to the exact split/tab** that needs you,
- and, for confirmation prompts, offers **Approve / Reject** quick actions.

This works out of the box with any agent that emits an OSC 9 / OSC 777 desktop
notification, using a text heuristic. The snippets here upgrade that to the
**high-fidelity path**: the agent tells agent-tty *exactly* what happened.

## How classification works

Every desktop notification flows through `agent.Classifier` in the core:

1. **Structured marker (preferred).** If the title or body contains

   ```
   agent-tty:event=<kind>;agent=<agent>;project=<project>
   ```

   it is parsed directly. `event` is one of `needs_confirmation`,
   `turn_complete`, `error`, `info`. The marker is stripped from the message
   that is displayed, so users only see the human-readable text. Put the marker
   **last** in the body.

2. **Text heuristic (fallback).** Otherwise the title/body are scanned for
   keywords ("waiting", "permission", "approve" → needs-confirmation;
   "complete", "finished", "done" → completed; "error", "failed" → error) and
   for the agent name.

The helper scripts in this directory emit the structured marker for you.

## Install the helper scripts

```sh
mkdir -p ~/.config/agent-tty
cp dist/agent-tty/agent-tty-notify.sh ~/.config/agent-tty/
cp dist/agent-tty/codex-notify.sh     ~/.config/agent-tty/
chmod +x ~/.config/agent-tty/*.sh
```

`agent-tty-notify.sh <event> <agent> [message]` emits one notification.
It resolves the project from `$AGENT_TTY_PROJECT`, `$CLAUDE_PROJECT_DIR`, or
`$PWD`, and writes the OSC sequence to the controlling terminal (with tmux
passthrough support).

## Claude Code

Add hooks to `~/.claude/settings.json`. The `Notification` hook fires when
Claude wants permission or has gone idle waiting on you; `Stop` fires when a
turn completes:

```json
{
  "hooks": {
    "Notification": [
      {
        "matcher": "*",
        "hooks": [
          {
            "type": "command",
            "command": "$HOME/.config/agent-tty/agent-tty-notify.sh needs_confirmation claude"
          }
        ]
      }
    ],
    "Stop": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "$HOME/.config/agent-tty/agent-tty-notify.sh turn_complete claude"
          }
        ]
      }
    ]
  }
}
```

Claude passes the hook payload as JSON on stdin, so the script will use the
real message when present.

## Codex

In `~/.codex/config.toml`:

```toml
# High-fidelity events via the notify program:
notify = ["$HOME/.config/agent-tty/codex-notify.sh"]

# (Optional) also enable Codex's built-in OSC notifications. agent-tty will
# classify these heuristically even without the notify program.
[tui]
notifications = ["agent-turn-complete", "approval-requested"]
```

`codex-notify.sh` maps Codex's `agent-turn-complete` → completed and
`approval-requested` → needs-confirmation.

## Cursor

Cursor supports project/user hooks. Add to `~/.cursor/hooks.json` (adjust the
event names to your Cursor version — newer builds use `stop` and
`beforeShellExecution`):

```json
{
  "version": 1,
  "hooks": {
    "stop": [
      { "command": "$HOME/.config/agent-tty/agent-tty-notify.sh turn_complete cursor" }
    ],
    "beforeShellExecution": [
      { "command": "$HOME/.config/agent-tty/agent-tty-notify.sh needs_confirmation cursor" }
    ]
  }
}
```

## Other agents

The scripts accept any agent name. For example, Gemini CLI or Aider can call:

```sh
~/.config/agent-tty/agent-tty-notify.sh turn_complete gemini "Done"
~/.config/agent-tty/agent-tty-notify.sh needs_confirmation aider
```

## tmux

tmux swallows passthrough escape sequences unless you enable:

```tmux
set -g allow-passthrough on
```

The scripts wrap the OSC in a tmux DCS passthrough automatically when `$TMUX`
is set.

## Caveats

- **Approve / Reject quick actions** send a best-effort keystroke to the
  session: Enter to approve (accept the default option) and Escape to reject.
  Different agents have different confirmation UIs, so this may not always do
  the right thing. The notification always focuses the session first so you can
  see the result. Use the **Show** action (or just click) if you prefer to
  decide in the terminal.
- Notifications require `desktop-notifications = true` (the default) in your
  Ghostty config, and macOS notification permission for agent-tty.
