---
name: daily-health-check
description: >-
  Run Adeck's daily health check across 8 dimensions: interaction & functional
  regressions, performance & crash telemetry, supported AI Agent CLIs, hooks &
  per-Agent encapsulation completeness, upstream/downstream dependencies,
  similar Agent console apps (Orca, Multica, Paseo, etc.), docs & rules
  freshness, code hygiene, and multi-device/daemon contracts. Activates when
  asked to run a daily health check, terminal health audit, daily
  patrol/inspection, 每日健康检查, 终端健康检查, 每日巡检, or scheduled health
  review.
---

# Adeck Daily Health Check (`daily-health-check`)

Run a structured, evidence-first daily health audit of Adeck without mutating
tracked files or disturbing a running `/Applications/Adeck.app`.

This skill follows a **3-layer architecture**:
1. **Deterministic Collector (`scripts/collect.sh`)** gathers objective repo,
   gate, hook, crash, resource, CLI, and dependency telemetry into
   `tmp/health-check/snapshots/<DATE>.json` at zero LLM token cost.
2. **Scoped Analysis & External Radar** audits the past 24h changes, checks
   supported Agent CLIs, upstream dependencies, and **Similar Apps** (peer Agent
   consoles such as **Orca**, **Multica**, and **Paseo**), plus one rotating
   deep-dive dimension by weekday.
3. **Delta-First Reporting** compares against the previous report and
   `tmp/health-check/known-issues.json` to suppress repeat noise and highlight
   `[NEW]`, `[REGRESSED]`, and `[RESOLVED]` findings with ready-to-run fix
   prompts.

> **Open-source terminology rule**: Always refer to Orca, Multica, Paseo, and
> peer Agent consoles as **Similar Apps** (Chinese: **类似应用**) or **Peer
> Agent Consoles** in all reports and notes.

---

## Safety & Execution Guardrails (Mandatory)

1. **Read-only on tracked files**: Never modify git-tracked files, and never
   run `git commit` or `git push` during a health check unless the user
   explicitly asks to fix something afterward.
2. **Never touch production runtime**: Never kill, restart, or overwrite
   `/Applications/Adeck.app` or live `~/.adeck/daemon` state. Read-only queries
   such as `adeck +ctl hooks status --installed-only --json` and `ps` are
   allowed.
3. **Never trigger full app builds**: Do not run
   `.agents/skills/build-macos-app/build.sh` or `upgrade_local_release.sh`.
4. **Isolated UI checks only**: If running UI or L2 checks (e.g., Tuesday deep
   dive), always use `macos-verifier` (`verify.sh launch-isolated` /
   `Testing/pipeline/run.sh --stage agent`) which runs in an isolated sandbox.
5. **Artifact isolation**: Write all outputs exclusively under the gitignored
   `tmp/health-check/` directory (`snapshots/`, `reports/`, `known-issues.json`,
   `latest.md`).

---

## Quick Usage

Run from the repository root:

```bash
# Default fast deterministic snapshot (governance gates, 24h diff, hooks, crashes, RSS/WAL, CLIs, deps)
.agents/skills/daily-health-check/scripts/collect.sh

# Include L1 headless unit tests (pipeline harness + AdeckKit swift test)
.agents/skills/daily-health-check/scripts/collect.sh --with-l1

# Include full L1 suite (also runs xcodebuild AdeckTests)
.agents/skills/daily-health-check/scripts/collect.sh --full-l1
```

Optional overrides when invoked by a user or scheduled task:
- Focus on a single dimension (e.g., "只查支持的 Agent 和类似应用" or "deep dive performance").
- Skip web lookups when offline (`offline` / "离线模式").
- Choose output language: match the user's prompt language (Simplified Chinese
  by default when invoked in Chinese; English when invoked in English).

---

## Step-by-Step Audit Workflow

### Step 1: Collect Deterministic Telemetry
Run `.agents/skills/daily-health-check/scripts/collect.sh` (add `--with-l1` for
standard daily scheduled runs when time allows, or keep default for a <10s fast
check). Read the generated `tmp/health-check/snapshots/<DATE>.json`.

Also read (if they exist):
- The previous report at `prev_report_path` (reported in the snapshot JSON)
- `tmp/health-check/known-issues.json` (persistent tracked/muted issues)
- `.agents/skills/daily-health-check/references/watchlist.md` (canonical lists of
  Similar Apps, Agent CLIs, upstream dependencies, weekday deep-dive schedule,
  and report template)

### Step 2: Audit the 8 Health Dimensions

Evaluate all 8 dimensions using objective snapshot evidence plus targeted file
reads and time-windowed web lookups.

1. **Interaction & Functional UX (交互与功能)**
   - Verify gate results (`check-localizations.sh`, L1 tests if run) and
     **`lifecycle_and_ui_contracts`** in the snapshot (cross-layer stop/cancel
     symmetry across Cron/Bot/Channel/Remote, external streaming cleanup, and
     AppKit-hosted SwiftUI rail `.onTapGesture` click-swallowing checks).
   - Audit files changed in the past 24h (`git_24h.changed_files`) against core
     desktop rules:
     - Window ownership & tab layering (`.agents/rules/window-scope-and-tab-layering.md`)
     - Adaptive light/dark themes & search auto-focus (`.agents/rules/window-theme-support.md`)
     - Brand highlight color `AdeckHighlight` (`.agents/rules/brand-highlight-color.md`)
     - Feature interaction completeness, shortcut tooltips, Escape handling,
       optimistic send (`.agents/rules/complete-feature-interactions.md`,
       `.agents/rules/agent-input-optimistic-send.md`)
     - Winc rendering boundary (`.agents/rules/winc-text-rendering.md`)
     - Settings parity with `AdeckSettingsRegistry` / `adeck +ctl config`
       (`.agents/rules/cli-configurable-settings.md`)

2. **Performance, Resources & Stability (性能与稳定性)**
   - Inspect past-24h crash/hang logs from `~/Library/Logs/DiagnosticReports/`.
   - Compare live `Adeck` / `adeck-daemon` RSS, CPU%, open FDs, and SQLite/WAL
     file sizes against the previous snapshot (or 7-day rolling snapshots under
     `tmp/health-check/snapshots/`). Flag >20% regressions or unbounded WAL
     growth.
   - Check 24h diff for unbounded caches, per-tab polling timers/watchers, or
     blocking main-thread I/O.

3. **Supported AI Agent Ecosystem & Encapsulation Completeness (支持的 Agent 与封装完整性)**
   - Inspect local `hooks_status` (`bridge_ready`, `socket_listening`, warnings,
     broken configs), installed CLI versions, and **`agent_encapsulation_audit`**
     in the snapshot.
   - **Mandatory Per-Agent Encapsulation Completeness Check (per `docs/agent-capabilities.md`)**:
     Audit **every** primary Agent (`claude`, `codex`, `cursor`, `traecli`,
     `agy`, `gemini`, `opencode`) — plus `tier1_drift` for Tier 1 Agents —
     across all encapsulation layers, NOT just breaking changes:
     - **Manifest & CLI contract**: `AgentCapabilities.json` (`detection`,
       `resumeSessionCommand`, `forkSessionCommand`, `cliContract`, `adapter`,
       `resources`), `AdeckDaemon/assets/agent-manifest.json`, and
       `AdeckDaemon/assets/cli-adapters.toml`.
     - **Lifecycle, hooks & transcripts**: `AgentBrandIcon.swift`,
       `ConfigInstaller.swift`, `ALAgentCatalog.swift`, `AgentSessionSupport.swift`
       (`SessionProvider`, transcript/tool/diff/token/subagent parsers), and
       `AgentLaunchFlagsExtractor.swift`.
     - **macOS & iOS Composer parity**: explicit `AgentComposerCapabilities.forAgent`
       and `CodexMobileAgentCapabilities.forAgent` (model switching, effort
       switching, permission/plan modes, skill prefix, `/compact`), **per-agent
       built-in slash commands** (`AgentComposerSlashCommand.defaults(for:)` and
       `CodexMobileAgentCapabilities.defaultSlashCommands(for:)` matching the
       upstream CLI's real TUI commands — e.g. `/grill-me`, `/goal`, `/effort`,
       `/usage`, `/review`, etc. — never silently falling back to generic defaults
       or listing commands the CLI lacks), accurate bare TUI command
       classification in `AgentOptimisticTurnReconciler.nonConversationalBareCommands`,
       and interactive prompt parsing.
     - **Tests & spec accuracy**: `Testing/pipeline/cases.json` coverage and
       strict parity between code reality and the matrix in
       `docs/agent-capabilities.md`.
   - Unless offline, search official release notes / changelogs / CLI command
     references (strictly within the **last 72 hours** or newer than locally
     tracked versions) for the 7 primary Agents and key Tier 1 Agents listed in
     `references/watchlist.md`.
   - Flag:
     - Breaking CLI flag/schema/hook changes (`P0`).
     - Missing upstream core slash commands, models/pricing, effort/mode flags,
       macOS↔iOS composer encapsulation gaps, or newly introduced generic
       fallbacks on any primary Agent (`P1`).
     - Upstream capabilities that unlock `❌` / `🟡` items in
       `docs/agent-capabilities.md` (`P1`).

4. **Upstream & Downstream Dependencies (上下游依赖)**
   - Check pinned versions in the snapshot: Ghostty (`Desktop/Vendor/ghostty/build.zig.zon`),
     Winc submodule (`Desktop/Vendor/winc`), `AdeckDaemon/Cargo.toml` (plus `cargo audit`
     if available), `Desktop/Mac/AdeckKit/Package.swift` (Sparkle, Yams), and
     iOS `project.yml` vs `AdeckMobile.xcodeproj` sync.
   - Unless offline, check recent security advisories (CVEs) or high-impact
     upstream releases in Ghostty, Winc (`DEEIX-AI/Winc`), Sparkle, and
     security-critical Rust crates (`webrtc`, `axum`, `tokio-tungstenite`,
     `aes-gcm`, `x25519-dalek`, `rusqlite`).
   - Check macOS signing/notarization certificate expiry when inspectable.

5. **Similar Apps & Ecosystem Radar (类似应用动态)**
   - Unless offline, check recent releases, changelogs, and major features
     (strictly within the **last 72 hours** or since the previous report) across
     the **Similar Apps** watchlist in `references/watchlist.md`:
     - **Primary peer Agent consoles**: **Orca** (`stablyai/orca`), **Multica**
       (`multica-ai/multica`), **Paseo** (`getpaseo/paseo`).
     - **Adjacent peer consoles & terminal workspaces**: Ghostty, cmux,
       Conductor, Superset, Vibe Kanban, Zed Agent Panel, Codex Desktop, Claude
       Code Desktop, Warp, Wave Terminal.
   - **Mandatory synthesis**: Do not dump raw news headlines. Map every notable
     update back to `Roadmap.md` (e.g., Agent Sync, Git Worktrees, Session
     Handoff, Checkpoints/Guardrails, Remote SSH, Mobile/Daemon orchestration)
     and explain concrete UX or architectural takeaways for Adeck. If nothing
     notable shipped in the window, say so explicitly.

6. **Docs, Rules & Agent Config Freshness (文档与规则实效性)**
   - Inspect deterministic gates: `check-rules-sync.py`, `check-case-sync.py`,
     `sync-agent-configs.sh --check`.
   - Cross-check 24h commits against `AGENTS.md`, `Rules/*.md`,
     `docs/agent-capabilities.md`, `docs/session-restore-and-agent-auto-resume.md`,
     and `Roadmap.md` for stale file paths, renamed symbols, outdated
     capability matrix entries, or completed roadmap items not checked off.

7. **Codebase & Repo Hygiene (代码与工程卫生)**
   - Review `static_hygiene_24h` hits from the snapshot (CJK code comments,
     raw `Color.blue`/`NSColor.systemBlue`, direct `NSTextView`, `addChildWindow`,
     new `TODO`/`FIXME`/`HACK`, potential secrets).
   - Check `check-git-identity.sh`, overly large modified files, and stray
     untracked/temp artifacts.

8. **Multi-Device, Daemon & Remote Contracts (多端与远控链路)**
   - Inspect **`daemon_live_health`** in the snapshot (read-only probe of live
     `~/.adeck/daemon/control.sock` + `state.db`): flag stuck/zombie `running`
     coordinator turns, dispatches, or cron jobs/runs (dead PID or exceeding
     runtime threshold), orphaned/stale blocking `open` permission attentions,
     and enabled Bot channels stuck in `error` status.
   - Check `adeck-daemon` health, `/v1/agent-core/*` protocol parity across
     `AdeckDaemon/`, `Desktop/`, and `Mobile/iOS/`, and `Mobile/iOS/project.yml` vs
     `AdeckMobile.xcodeproj` freshness.
   - If `Private/Cloud/` is present locally, note whether remote-access
     contract changes touched only one side without updating the counterpart.

### Step 3: Execute Today's Rotating Deep Dive
Follow the Mon–Sun deep-dive schedule in `references/watchlist.md` (unless the
user requested a specific focus or `--quick` mode). Keep deep-dive execution
bounded (~2–5 minutes) and strictly read-only/isolated.

### Step 4: Grade, Deduplicate, and Write the Report
Apply the **Severity Rubric** strictly:
- **P0 (Blocker / Immediate)**: Failing core gates/tests, new crash/hang log,
  high/critical CVE, breaking Agent CLI change affecting Adeck parsing/launch,
  signing/TLS certificate expiring within 14 days, or `P0` violation in
  `lifecycle_and_ui_contracts`.
- **P1 (Important / Schedule This Week)**: >20% resource/WAL regression vs
  rolling baseline, stuck/zombie live `adeck-daemon` turns/dispatches/cron runs
  or orphaned blocking `open` permission attentions in `daemon_live_health`,
  `P1` cross-layer contract or rule/interaction violation in 24h diff, factual
  doc drift, important new model/flag/core slash command or macOS↔iOS
  encapsulation completeness gap on a primary Agent (per
  `docs/agent-capabilities.md`), high-relevance pattern shipped by
  Orca/Multica/Paseo or peer apps affecting Roadmap P0/P1.
- **P2 (Observe / Polish)**: Minor dependency updates, non-urgent hygiene
  cleanups, low-impact ecosystem updates.

Apply **Evidence & Anti-Noise Rules**:
- Every finding MUST include concrete evidence (`file:line`, command output,
  or release URL + date). Never invent findings to pad the report.
- Compare with the previous report and `tmp/health-check/known-issues.json`:
  tag items `[NEW]`, `[REGRESSED]`, `[RESOLVED]`, or `[CARRIED]`.
- Collapse unchanged `[CARRIED]` P2 items into a compact count/summary in the
  bottom section so the main report stays crisp.
- Attach a 1–2 line **Ready-to-run Fix Prompt** to every `P0` and `P1` finding.

Save the full Markdown report to disk for on-demand drill-down:
- `tmp/health-check/reports/<DATE>.md`
- Copy/update `tmp/health-check/latest.md`
- Update `tmp/health-check/known-issues.json` with newly discovered/resolved
  issue IDs (preserving any user-muted items).

---

## Minimal Push / Delivery Rules (Strict)

The user-facing reply (or scheduled notification/push) MUST be **as short and
simple as possible** — full tables, deep-dive prose, JSON metrics, and P2 notes
belong **only** in `tmp/health-check/reports/<DATE>.md`, NEVER in the pushed
message (unless the user explicitly asks for `详细报告` / `--verbose`).

Follow these strict rules for the final message sent to the user:

1. **All-clear = 2 lines max**:
   - When there are no `[NEW]` or `[REGRESSED]` P0/P1 items and no high-signal
     Agent CLI / Similar App updates, send ONLY:
     - Line 1: `🟢 Adeck 每日健康 (<DATE>)：全部正常，无新增异常或重要外部更新。`
     - Line 2: `报告：tmp/health-check/reports/<DATE>.md`
2. **Attention needed = 1-line summary + ≤5 one-line bullets**:
   - Line 1: Status icon (`🔴` if any P0, else `🟡`), date, and non-zero counts
     (e.g. `🟡 Adeck 每日健康 (<DATE>)：P1 × 2`).
   - Bullets: **At most 5 bullets**, ordered `P0` -> `P1`, each bullet **1 line**
     only: `- [P0/P1] <concise conclusion> (<short evidence or URL>)`.
   - Last line: Link to `tmp/health-check/reports/<DATE>.md` (plus `另有 N 项详见报告`
     only if >5 P0/P1 items exist).
3. **Strict exclusions from the pushed message**:
   - NO 8-dimension Markdown table.
   - NO listing healthy/passing dimensions or "no updates" fillers.
   - NO `P2` items or unchanged `[CARRIED]` issues.
   - NO JSON blocks, raw command logs, deep-dive paragraphs, or multi-line fix
     prompts.
4. **Hard budget**: Keep the entire pushed message **≤ 10 lines** (and roughly
   **≤ 250 Chinese characters / ≤ 150 English words**). See exact templates in
   `references/watchlist.md`.
