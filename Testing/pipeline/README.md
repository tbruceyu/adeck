<p align="left">
  <a href="../../README.md">← Adeck README</a> · <a href="../../README.zh-CN.md">简体中文</a> · <a href="../../CONTRIBUTING.md">Contributing</a>
</p>

# Adeck Automated User-Simulation Test Pipeline (L1 + L2)

Local, deterministic, two-layer testing pipeline for regressing Adeck's core
workflows — with comprehensive headless L1 coverage (**case-sync gate**, **mock
harness unit tests**, **i18n + AdeckKit**, **Agent lifecycle/composer/detail/diff/sub-projects**,
and **AdeckDaemon**) and isolated live-app L2 coverage (**all 7 primary CLI agents**,
**busy interrupt**, **allow/deny tool approvals**, **close & session resume**,
**multi-agent concurrency**, **runtime `/model`/`/effort`/`/permissions`/`/compact` controls**,
and **`+ctl config`/`subproject`/`split` contracts**).

> **Isolation Guarantee:**
> - **L1 (`--stage fast`)** is 100% headless (`.accessory` unit test host, zero windows, zero focus steal).
> - **L2 (`--stage agent`)** launches an isolated Debug `Adeck.app` with its own short `TMPDIR`, Unix control sockets, `UserDefaults` suite, temporary `config.ghostty`, isolated `ADECK_DAEMON_DATA_DIR` / `ADECK_DAEMON_CONTROL_SOCKET` / `ADECK_DAEMON_HOOK_SOCKET_PATH`, fixture Git repository, and isolated Mock Agent state directory. It **never** touches `/Applications/Adeck.app`, the live `~/.adeck/daemon` daemon, or real `~/.claude` / `~/.codex` / `~/.trae` configs.

---

## Quick Start

Run from the repository root:

```bash
# List all registered test cases
./Testing/pipeline/run.sh --list

# L1 (headless, 0 focus steal): case-sync, harness unit tests, i18n, AdeckKit, focused AdeckTests
./Testing/pipeline/run.sh --stage fast

# L1 without xcodebuild AdeckTests (fastest ~10s gate)
./Testing/pipeline/run.sh --stage fast --skip-macos-unit

# L2: Isolated live-app multi-agent & +ctl E2E (all 7 primary agents + 7 E2E scenarios)
./Testing/pipeline/run.sh --stage agent

# L2 with a subset of agents (faster local iteration)
./Testing/pipeline/run.sh --stage agent --agents claude,codex,traecli

# Full pipeline (L1 -> L2) + JSON/Markdown/HTML report
./Testing/pipeline/run.sh --stage all

# Run specific scenarios only
./Testing/pipeline/run.sh --scenario S-GATE-CASE-SYNC,S-UNIT-PIPELINE-HARNESS,S-AGENT-CLOSE-RESTORE

# Check which scenarios are impacted by your current git changes
./Testing/pipeline/run.sh --diff origin/main
./Testing/pipeline/run.sh --diff origin/main --strict-sync
```

Reports and screenshots are written to `tmp/pipeline-runs/<timestamp>/` with a
convenience symlink at `tmp/pipeline-runs/latest/` (`report.md`, `report.html`,
`report.json`, per-scenario logs, and L2 screenshots).

> **Build policy:** By default, `run.sh` reuses the freshest Debug (`*.debug`)
> `Adeck.app` bundle (and warns if Swift sources are newer). Pass `--build` only
> when you explicitly want to rebuild the Debug `out/mac/Adeck.app` bundle first.

---

## Architecture

```
Testing/pipeline/
├── run.sh                       # Main local CLI orchestrator (L1 -> L2 -> Report)
├── cases.json                   # Canonical single-source-of-truth case registry (16 scenarios)
├── check-case-sync.py           # Automated parity, target & diff-impact maintenance gate
├── report.py                    # Generates report.json, report.md, report.html
├── tests/
│   └── test_pipeline.py         # L1 headless Python unit tests for mock engine, gate & report
├── mock-agents/
│   ├── launcher.c               # Native Mach-O wrapper (preserves proc_pidpath & pgrp)
│   ├── mock_agent_engine.py     # Multi-agent simulator (hooks, transcripts, resume, approval, interrupt)
│   └── build-mock-bin.sh        # Compiles once and APFS-clones per CLI agent binary name
└── scenarios/
    └── agent_e2e.py             # L2 isolated live-app user-simulation runner (+ctl + Mock Agents)
```

### How the Native-Wrapped Mock Agent Works

On macOS, `proc_pidpath(pid)` for a plain `#!/usr/bin/env python3` script returns
the Python binary path instead of the agent name. To exercise Adeck's real
`CLIProcessResolver`, `HookServer`, and `AgentSessionActions.liveSessionMatch`
without real LLM calls or API cost:

1. `build-mock-bin.sh` compiles `launcher.c` and APFS-clones it into
   `tmp/pipeline-cache/mock-bin/{claude,codex,cursor-agent,agent,traecli,traex,agy,gemini,opencode}`.
2. Prepending `mock-bin` to `PATH` makes `ALAgentCatalog.resolveBinary` and
   terminal shells resolve every Agent CLI to its native Mach-O mock binary.
3. Each mock binary keeps its own PID as the foreground process group leader and
   runs `mock_agent_engine.py`, which sends authentic `ADECK-HOOK/1` frames to
   `ADECK_HOOK_SOCKET_PATH`, writes isolated JSONL transcripts to
   `$ADECK_MOCK_STATE_DIR/transcripts/`, and logs structured audit events to
   `$ADECK_MOCK_STATE_DIR/events.jsonl`.

#### Mock Agent Deterministic Commands

| Prompt / Input | Simulated Behavior |
| --- | --- |
| `WRITE_FILE <path> <text>` | Emits `UserPromptSubmit` → `PreToolUse(Write)` → writes file in workspace → `PostToolUse` → `Stop` |
| `SLOW_TASK [sec]` | Enters busy state (`PreToolUse(Bash)`), switches stdin to cbreak mode, waits for `Esc` / `Ctrl-C` / `SIGINT`, cleanly interrupts and emits `Stop` |
| `APPROVAL_TASK [cmd]` | Emits `PermissionRequest` hook to `HookServer`, waits for Adeck `allow`/`deny` response, prints `APPROVAL_RESULT=<decision>` |
| `/model <m>`, `/effort <e>`, `/permissions <mode>`, `/compact`, `Shift+Tab` | Updates active model/effort/permission mode, records audit events, and redraws footer banner |
| `exit` / `/exit` / `Ctrl-D` | Emits `SessionEnd` and exits cleanly |
| `<agent> --resume <id>` / `codex resume <id>` / `opencode --session <id>` | Reloads saved turns from `$ADECK_MOCK_STATE_DIR/sessions/` and emits `SessionStart(resumed=true)` |

---

## Test Case Maintenance Workflow (Must Keep Updated!)

Full mandatory rules live in `.agents/rules/automated-test-pipeline.md`.

1. **Single Source of Truth**: Every scenario MUST be registered in `Testing/pipeline/cases.json` with `id`, `layer`, `runner`, `entry`, `agents`, `feature_globs`, and `description`.
2. **Update in the Same Commit**:
   - Added/changed an Agent? Update `cases.json` (`primary_agents` + `S-AGENT-MATRIX`), `mock_agent_engine.py`, `build-mock-bin.sh`, and `tests/test_pipeline.py`.
   - Changed Agent sidebar/detail/composer/diff/sub-projects? Update unit suites in `S-UNIT-AGENT-LIFECYCLE` / `S-UNIT-AGENT-DETAIL-AND-WORKSPACE` and L2 `S-AGENT-CONTROLS` / `S-CTL-CONFIG-AND-SUBPROJECT`.
   - Changed close/hibernation/resume logic? Update `S-UNIT-AGENT-LIFECYCLE` and `S-AGENT-CLOSE-RESTORE`.
   - Changed AdeckDaemon/Bots notifications/rail/debug? Update `S-UNIT-ADECK-DAEMON` and `AdeckKit` tests.
   - Fixed a user-facing regression? Add a deterministic assertion or new `S-<DOMAIN>-<NAME>` case.
3. **Run the Diff Gate Before Pushing**:
   ```bash
   ./Testing/pipeline/run.sh --diff origin/main
   ./Testing/pipeline/run.sh --diff origin/main --strict-sync
   ```
   Run the impacted scenarios printed by `--diff` and confirm `check-case-sync.py` passes cleanly.
