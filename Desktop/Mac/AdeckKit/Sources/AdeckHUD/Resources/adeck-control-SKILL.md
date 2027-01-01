---
name: adeck-control
description: Route @<bot> / @<name> mentions (such as @assistant, @coder, @devops, @tester, or any custom @bot handle) to Adeck Bots via `adeck +ctl bot send`, control the running Adeck terminal app, manage Git worktrees and orchestrate parallel AI Agents across isolated worktrees via `adeck +ctl worktree`, query/message/launch/manage other open AI Agents across terminals, and coordinate with AdeckDaemon. ALWAYS trigger this skill whenever the user's message starts with or contains @<bot> / @<name> (even a short message like "@assistant hi") or asks to talk to a Bot/机器人 — forward the message via `adeck +ctl bot send` instead of replying yourself. Also use to open tabs/splits/windows, create/open/clean Git worktrees for parallel multi-Agent work, inspect another terminal, talk to or manage another open Agent, launch a helper Agent, or interact with AdeckDaemon.
---
<!-- managed-by: adeck -->
<!-- adeck-skill-version: 3 -->
# Adeck Control (`adeck +ctl`)

Run `adeck +ctl <command>` (if `adeck` is not on `PATH`, use `"${GHOSTTY_BIN:-/Applications/Adeck.app/Contents/MacOS/adeck}" +ctl <command>`).

When `--surface <id>` or `<target>` is omitted, `+ctl` automatically targets `$GHOSTTY_SURFACE_ID` (your current terminal surface).

## 1. Terminal Control

- `adeck +ctl list` — list open terminal surfaces (`id`, `title`, `pwd`, `cols`, `rows`, `total`)
- `adeck +ctl details [--surface <id>]` — get `title`, `pwd`, `pid`, `tty`
- `adeck +ctl read [--surface <id>] [--offset <n>] [--rows <n>] [--plain] [--html]` — read visible screen or scrollback window
- `adeck +ctl new-tab [--surface <id>]` — open a new tab in the surface's window
- `adeck +ctl new-window [--surface <id>]` — open a new terminal window
- `adeck +ctl split [--surface <id>] [--direction right|down|left|up]` — split a terminal (default `right`)
- `adeck +ctl goto-tab [--surface <id>] <index>` — switch to a 1-based tab index
- `adeck +ctl focus [--surface <id>]` — bring a terminal to the foreground
- `adeck +ctl send [--surface <id>] <text...>` — type text into a terminal without pressing Enter
- `adeck +ctl run [--surface <id>] <command...>` — run a command in a terminal (prompts user in-app for approval)
- `adeck +ctl close [--surface <id>]` — close a terminal surface (prompts user in-app for approval)

## 2. Inter-Agent Query, Communication & Management

- `adeck +ctl agent list [--workspace <path>] [--source <src>] [--status <status>]` — list all open Agents (`session_id`, `surface_id`, `source`, `display_name`, `workspace`, `status`, `last_message_preview`, `open_prompt_ids`, `is_self`)
- `adeck +ctl agent read [<target>]` — inspect an Agent's full status, `last_user_prompt`, `last_assistant_message`, `recent_turns` (last conversation turns from `adeck-daemon`), `open_prompts`, and `terminal_tail` (`<target>` accepts `session_id`, `surface_id`, or unique name)
- `adeck +ctl agent send <target> [--wait] [--timeout <sec>] [--force] <message...>` — send a message to another open Agent. Pass `--wait` to block until the peer finishes its turn and returns its `reply`; omit `--wait` for async handoff and poll later with `agent read`. Refuses busy targets unless `--force` is passed.
- `adeck +ctl agent launch --agent <id> [--cwd <path>] [--model <id>] [--mode default|plan|chat] [--resume <session_id>] [--effort <level>] [--task <text>]` — open a new interactive Agent tab (defaults `--cwd` to your current terminal directory)
- `adeck +ctl agent interrupt <target>` — send Ctrl-C to interrupt a busy Agent
- `adeck +ctl agent close <target>` — close a live Agent session (prompts user in-app for approval)
- `adeck +ctl agent resolve-prompt <prompt_id> --decision allow|always|deny|answer [--answer <text>]` — resolve an open approval/question prompt when explicitly authorized by the user
- `adeck +ctl agent sessions [--workspace <path>] [--query <text>] [--agent <id>] [--limit <n>]` — search recent/resumable local Agent sessions
- `adeck +ctl agent catalog` — list installed Agent engines and available models

## 3. Adeck Bots Management & Execution (`bot` / `bots`, plus `daemon` / `dm`)

Manage Adeck Bots end-to-end from the CLI — create, inspect, update, enable/disable, delete, chat, manage conversations, bind channels, and run/delete schedules without touching raw sockets or SQLite:

- `adeck +ctl bot list [--all]` — list configured Bots (`--all` includes disabled Bots)
- `adeck +ctl bot show <bot>` — inspect a Bot's full profile (`system_prompt`, `soul`, defaults, enabled state)
- `adeck +ctl bot create <name> [--title <text>] [--description <text>] [--system-prompt <text> | --system-prompt-file <path>] [--soul <text>] [--target <id>] [--executor <cli>] [--model <id>] [--effort <level>] [--permission-mode <mode>] [--workspace <path>] [--disabled]` — create a new Bot
- `adeck +ctl bot update <bot> [--title <text>] [--description <text>] [--system-prompt <text> | --system-prompt-file <path>] [--soul <text>] [--target <id>] [--executor <cli>] [--model <id>] [--effort <level>] [--permission-mode <mode>] [--workspace <path>] [--enable | --disable] [--clear-executor] [--clear-model] [--clear-effort] [--clear-permission-mode] [--clear-workspace]` — partially update an existing Bot (only specified fields change)
- `adeck +ctl bot delete <bot>` — delete a custom Bot (reassigns any bound schedules to `@assistant`; built-in `@assistant` cannot be deleted)
- `adeck +ctl bot send <bot> [--conversation <id>] [--new] [--title <text>] [--wait] [--timeout <sec>] <message...>` — send a prompt/task to a Bot (pass `--wait` for final `reply`; omit `--wait` for async handoff; pass `--new` for a fresh conversation)
- `adeck +ctl bot conversations [<bot>] [--limit <n>]` — list conversations for a Bot (or all Bots)
- `adeck +ctl bot read [<bot>] [--conversation <id>] [--limit <n>]` — read recent messages, actions, and supervised children of a Bot conversation
- `adeck +ctl bot stop [<bot>] [--conversation <id>]` — cancel an active run for a Bot or conversation
- `adeck +ctl bot rename-conversation <conversation_id> <title...>` — rename a Bot conversation
- `adeck +ctl bot delete-conversation <conversation_id>` — delete a Bot conversation
- `adeck +ctl bot channels [<bot>]` — list messaging channels (optionally filtered to a Bot)
- `adeck +ctl bot bind-channel <channel_id> (<bot> | --unbind)` — bind or unbind a messaging channel to a Bot
- `adeck +ctl bot schedules [<bot>]` — list scheduled tasks (optionally filtered to a Bot)
- `adeck +ctl bot run-schedule <job_id>` — trigger a scheduled task immediately
- `adeck +ctl bot delete-schedule <job_id>` — delete a scheduled task

Daemon status & legacy `daemon` aliases (`adeck +ctl daemon ...`):

- `adeck +ctl daemon status` — show AdeckDaemon active run, driver engine/model, and supervised children
- `adeck +ctl daemon bots` — list all enabled Adeck Bots (`id`, `name`, `title`, `description`, `mention`)
- `adeck +ctl daemon list [--bot <id|name>] [--limit <n>]` — list Bot conversations
- `adeck +ctl daemon read [--bot <id|name>] [--conversation <id>] [--limit <n>]` — read a Bot conversation
- `adeck +ctl daemon send [--bot <id|name>] [--conversation <id>] [--new] [--title <text>] [--wait] [--timeout <sec>] <message...>` — send a prompt/task to a Bot conversation
- `adeck +ctl daemon stop [--bot <id|name>] [--conversation <id>]` — cancel an active AdeckDaemon run

### Handling `@<bot>` Mentions in Prompts (Terminal & Visual)

When a user writes `@<bot>` / `@<name>` (for example `@assistant`, `@coder`, `@devops`, `@tester`, or any custom Bot name/title) in a terminal or visual Agent prompt — even for a short message like `@assistant hi` — **NEVER greet or answer on the Bot's behalf; ALWAYS forward the request to that Bot via `adeck +ctl bot send`**:

1. Run `adeck +ctl bot list` (or `adeck +ctl daemon bots`) if you need to confirm the exact Bot `id`/`name`.
2. Send the prompt directly to that Bot's conversation via:
   `adeck +ctl bot send <bot_id_or_name> --wait "<prompt with relevant workspace/task context>"`
   (Omit `--wait` if the user wants background/async execution; add `--new` when starting an unrelated fresh Bot session.)
   Adeck automatically attaches your calling Agent's `Session ID`, `Surface ID`, and `Workspace` from `$GHOSTTY_SURFACE_ID` inside a `[Caller Session Context]` header so the Bot can inspect this session's context directly.
3. Incorporate or relay the Bot's `reply` back to the user cleanly.

When you (as a Bot) receive a message containing `[Caller Session Context]` with a `Session ID` (or `Surface ID`), run `adeck +ctl agent read <session_id>` (or `adeck +ctl read --surface <surface_id>`) whenever you need the caller session's recent conversation turns and terminal output.

## 4. Settings & Configuration (`config` / `settings`)

Control any Adeck Settings option directly from the CLI with the exact same persistence, live reload, and restart-timing behavior as the Settings window:

- `adeck +ctl config list [--category <cat>] [--query <text>]` — list all configurable settings with `key`, `aliases`, `type`, `value`, `default`, `effect` (`instant` | `new_window` | `restart`), and `restart_required`
- `adeck +ctl config get <key>` — read a setting's current value, default, and effect timing (supports aliases such as `font-size`, `theme`, `language`, plus dynamic keys `file-preview.format.<ext>`, `terminal.keybind.<action>`, and `terminal.<ghostty-key>`)
- `adeck +ctl config set <key> <value...>` — validate and apply a setting immediately (prints a reminder on `stderr` and sets `"restart_required": true` / `"notice"` when a restart or new window is required)
- `adeck +ctl config reset <key>` — restore a setting to its canonical default value
- `adeck +ctl config reload` — reload terminal configuration from disk

## 5. Sub Projects (`subproject` / `subprojects` / `sub-project`)

Manage a workspace's `.adeck/sub_projects.conf` from the CLI and refresh all open Adeck sidebars, file trees, Git views, and the tab rail live:

- `adeck +ctl subproject list [--workspace <path>] [--surface <id>]` — list configured sub projects (`name`, `path`, `configured_path`, `relative_path`, `exists`, `is_git_repo`)
- `adeck +ctl subproject add <path> [--name <alias>] [--allow-missing] [--workspace <path>] [--surface <id>]` — add a directory to `.adeck/sub_projects.conf` (creates the config file if needed)
- `adeck +ctl subproject remove <target> [--workspace <path>] [--surface <id>]` — unlink a sub project by name/alias or path (never deletes the folder on disk)
- `adeck +ctl subproject rename <target> [<new-name...>] [--clear] [--workspace <path>] [--surface <id>]` — update or clear (`--clear`) a sub project's display alias

## 6. Agent Hooks Diagnostics & Repair (`hooks` / `hook`)

Inspect local hook installation status, detected CLI versions, recent hook activity, and policy conflicts (such as Claude `disableAllHooks` / `allowManagedHooksOnly`, Codex `hooks = false`, or malformed config JSON):

- `adeck +ctl hooks status [--source <src>] [--installed-only] [--json]` — print a diagnostic summary (or structured JSON with `--json`) of all built-in and custom Agent CLIs
- `adeck +ctl hooks repair` — verify and repair bridge binary, hook script, and hooks/plugins across all detected & enabled Agent CLIs

## 7. Git Worktrees & Multi-Agent Parallel Orchestration (`worktree` / `worktrees` / `wt`)

Create, open, supervise, and clean up isolated Git worktrees for a repository (or any sub-project configured in `.adeck/sub_projects.conf`), so one coordinator Agent can run multiple worker Agents in parallel without file collisions — while keeping Adeck's GUI Worktrees drawer and tab rail in sync:

- `adeck +ctl worktree list [--repo <name|path>] [--workspace <path>] [--surface <id>]` — list Git worktrees along with `is_main`, `is_daemon_managed`, `open_tab_count`, and live `open_tabs` (`surface_id`, `tab_title`, `agent_session_id`, `agent_name`, `agent_status`). Omit `--repo` in a multi-subproject workspace to aggregate across all Git sub-projects.
- `adeck +ctl worktree create <branch> [--base <ref>] [--path <dir>] [--repo <name|path>] [--workspace <path>] [--open] [--agent <id>] [--model <id>] [--mode default|plan|chat] [--effort <level>] [--task <text>] [--run-setup] [--surface <id>]` — create a linked worktree (automatically escaping enclosing Git repositories/workspaces for nested sub-projects when `--path` is omitted). Pass `--agent <id>` (and optional `--task`) to launch a worker Agent inside the new worktree immediately and receive its `session_id`; pass `--run-setup` to execute `.adeck/worktree-setup.sh` first.
- `adeck +ctl worktree open <target> [--new-tab] [--agent <id>] [--model <id>] [--mode default|plan|chat] [--effort <level>] [--task <text>] [--run-setup] [--repo <name|path>] [--workspace <path>] [--surface <id>]` — match a worktree by path, folder name, or branch name; focuses an existing open tab by default, opens a fresh tab with `--new-tab`, or launches an Agent with `--agent`.
- `adeck +ctl worktree remove <target> [--force] [--close-tabs] [--delete-branch] [--repo <name|path>] [--workspace <path>] [--surface <id>]` — safely remove a linked worktree (refuses the main worktree, refuses open tabs unless `--close-tabs` is passed, and refuses dirty directories unless `--force` is passed). Pass `--delete-branch` to safely delete a merged local branch (`git branch -d`).
- `adeck +ctl worktree prune [--repo <name|path>] [--workspace <path>] [--surface <id>]` — prune stale Git worktree administrative metadata.

### Orchestrating Multiple Agents Across Isolated Worktrees

When acting as a coordinator Agent splitting parallel tasks on overlapping files or branches of a project:

1. Inspect existing worktrees and sub-projects: `adeck +ctl worktree list` (and `adeck +ctl subproject list` if targeting a sub-project by alias via `--repo <alias>`).
2. Spawn isolated worker Agents in separate worktrees in one command each:
   - `adeck +ctl worktree create feat/part-a --base main --agent claude --task "<scoped task A>"`
   - `adeck +ctl worktree create feat/part-b --base main --agent codex --task "<scoped task B>"`
   Record each returned `path` and `agent.session_id`.
3. Supervise workers without blocking the user: check progress with `adeck +ctl agent read <session_id>` (or `adeck +ctl agent list --workspace <worktree_path>`), and follow up or steer with `adeck +ctl agent send <session_id> [--wait] "<instruction>"`.
4. After verifying each worker's commits and merging into the target branch, clean up safely:
   - `adeck +ctl worktree remove feat/part-a --close-tabs --delete-branch`
   - `adeck +ctl worktree remove feat/part-b --close-tabs --delete-branch`

## Inter-Agent Collaboration Pattern

1. Run `adeck +ctl agent list` to discover peer Agents (ignore entries with `"is_self": true`).
2. Use `adeck +ctl agent send <session_id> --wait "<question or handoff>"` for direct request/reply, or omit `--wait` and check results later with `adeck +ctl agent read <session_id>`.
3. For multi-Agent orchestration, delegating across workspaces, or handling user `@<bot>` mentions, discover Bots with `adeck +ctl daemon bots` and hand off via `adeck +ctl daemon send --bot <id|name> --wait "<task>"`.
