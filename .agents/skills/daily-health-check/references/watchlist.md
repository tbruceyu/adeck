# Daily Health Check Reference & Watchlist

> Terminology convention: This is an open-source repository. Always refer to
> peer Agent consoles and related tools as **Similar Apps** (Chinese:
> **类似应用**) or **Peer Apps**.

---

## 1. Similar Apps Watchlist (类似应用)

### Tier A — Primary Peer Agent Consoles (Check Every Daily Run)
| App | Repository / Site | Focus Areas Relevant to Adeck |
|---|---|---|
| **Orca** | `stablyai/orca` (`orca.dev`) | Terminal-first ADE desktop app, Git worktree isolation for parallel coding agents, side-by-side panes, built-in browser, diff annotator |
| **Multica** | `multica-ai/multica` | Issue/kanban-centric multi-agent workspace, local/remote runtime daemon, recurring background checks, multi-CLI orchestration (`claude`, `codex`, `agy`, `cursor`, `opencode`) |
| **Paseo** | `getpaseo/paseo` (`paseo.sh`) | Multi-device (desktop/web/mobile/CLI) agent console, local daemon + relay architecture, Git worktree isolation, voice input, cross-agent handoff, plugin ecosystem |

### Tier B — Adjacent Peer Consoles & Terminal Workspaces (Scan High-Signal Releases)
| App | Repository / Site | Focus Areas Relevant to Adeck |
|---|---|---|
| **Ghostty** | `ghostty-org/ghostty` | Core terminal upstream + macOS native UX benchmark |
| **cmux** | community / GitHub | macOS Ghostty-based agent multiplexer, notifications, pane orchestration |
| **Conductor** | `conductor.build` | Parallel coding agent worktrees, PR/diff review flow |
| **Superset / Paradev** | `superset.sh` / `paradev.com` | Multi-agent worktree workspace, built-in browser/diff viewer & task-to-PR flow |
| **Vibe Kanban** | `BloopAI/vibe-kanban` | Task-board orchestration for coding agents |
| **Claude Squad** | `smtg-ai/claude-squad` | Lightweight tmux + Git worktree TUI orchestrator for parallel coding agents |
| **Happy (Happy Coder)** | `happy.engineering` | E2EE multi-agent desktop + mobile remote control harness |
| **Omnara / VibeTunnel** | `omnara` / `vibetunnel` | CLI session relays & low-friction Mac terminal tunneling to mobile/web |
| **Zed Agent Panel** | `zed-industries/zed` | Fast native editor + agent thread/diff/context UX |
| **Codex Desktop / Claude Code Desktop** | OpenAI / Anthropic | First-party Composer, approval UX, worktrees, checkpoints, skills/MCP |
| **Warp / Wave Terminal** | `warp.dev` / `wavetermdev/waveterm` | AI-native terminal blocks, remote workspace UX |
| **Ecosystem Index** | `andyrewlee/awesome-agent-orchestrators` | Emerging open-source agent consoles & orchestrators |

When reporting updates from Similar Apps:
- Restrict to releases/changes from the **last 72 hours** (or since the previous
  health report).
- Map every notable item directly to `Roadmap.md` (e.g., Agent Sync, Git
  Worktrees, Session Handoff, Unified Permissions & Checkpoints, Remote SSH,
  SuperAgent Automation, iOS Mobile Control).

---

## 2. Supported AI Agent CLIs Watchlist

### Primary Agents (Full Matrix in `docs/agent-capabilities.md`)
1. **Claude Code (`claude`)** — Anthropic (`@anthropic-ai/claude-code` / `anthropics/claude-code`)
   - Watch: new Claude models/effort flags, built-in slash commands (macOS & iOS parity), hook events, `--resume`/`--fork-session`, transcript JSONL schema, permission modes.
2. **Codex (`codex`)** — OpenAI (`openai/codex`, `@openai/codex`)
   - Watch: `exec` / `resume` / `--sandbox` flag invariants, built-in slash commands (macOS & iOS parity), `hooks.json` schema, reasoning effort/model presets, JSONL item schema.
3. **Cursor Agent (`cursor-agent` / `agent`)** — Cursor
   - Watch: `--trust`, `--output-format stream-json`, `--resume`, built-in slash commands, live model/effort/mode switching, hooks schema.
4. **TraeCli (`traecli` / `traex`)** — ByteDance Trae
   - Watch: `exec` / `resume` / `fork` flags, `--profile` (`-p`) invariants, built-in slash commands (macOS & iOS parity), model catalog, `resources` globs, hooks TOML schema.
5. **Antigravity (`agy`)** — Google Antigravity
   - Watch: `-p=` flag-ordering invariant, `--output-format`, built-in slash commands (`/grill-me`, `/goal`, `/effort`, `/usage`, `/context`, `/boost`, `/teamwork`, `/swarm`, `/browser`, `/schedule`, `/learn`, `/btw`, `/fork`, etc. — macOS & iOS parity), hooks (`~/.gemini/config/hooks.json`), interactive `ask_question` prompts, live model/effort/mode switching, session fork, model catalog.
6. **Gemini CLI (`gemini`)** — Google (`google-gemini/gemini-cli`)
   - Watch: native session resume support, built-in slash commands, turn-completion markers, subagent support, live model/effort/mode switching, `resources` globs (currently `❌`/`🟡` in `docs/agent-capabilities.md`).
7. **OpenCode (`opencode`)** — Anomaly / OpenCode (`anomalyco/opencode` / `opencode-ai`)
   - Watch: `run --format json`, `--session`, built-in slash commands, turn-completion markers, subagents, explicit macOS & iOS composer capabilities / model / mode control (currently `❌`/`🟡` in `docs/agent-capabilities.md`).

### 2.1 Per-Agent Encapsulation Completeness Checklist (Per `docs/agent-capabilities.md`)
Every primary Agent MUST be audited against `agent_encapsulation_audit` in the
snapshot across all encapsulation layers:

| Encapsulation Layer | Canonical Source Files | What Completeness Means |
|---|---|---|
| **Declarative capabilities & resources** | `Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json` | Valid entry, `resumeSessionCommand`, `forkSessionCommand` (when CLI supports fork), `cliContract`, `adapter` mappings, `resources` globs |
| **Daemon manifest & headless adapter** | `AdeckDaemon/assets/agent-manifest.json`, `AdeckDaemon/assets/cli-adapters.toml`, `AdeckDaemon/assets/remote/adeck-daemon-installer.py` | Accurate `prompt_mode`, dash-prompt guard, resume syntax, output parser, and `RuntimeHome` projection |
| **Identity, hooks & launcher** | `AgentBrandIcon.swift`, `ConfigInstaller.swift`, `ALAgentCatalog.swift`, `AgentLaunchFlagsExtractor.swift` | Dedicated brand icon, automated hook install/repair probe, launcher catalog, and launch-flag/permission preservation |
| **History & transcript intelligence** | `AgentSessionSupport.swift`, `AgentSessionDetail.swift`, `AgentTokenUsage.swift`, `AgentSubagentSupport.swift` | `SessionProvider`, multi-turn + image parsing, tool cards, diffs, token usage, subagent tree, turn-completion detection |
| **macOS & iOS Composer controls** | `AgentDrawerComposerView.swift`, `CodexComposerEngine.swift`, `CodexWorkspaceShellView.swift` | Explicit `forAgent` branch (no unintended `default` fallback), live model/effort/mode switching, skill prefix, `/compact` |
| **Built-in slash commands & TUI classification** | `AgentComposerCore.swift` (`defaults(for:)`), `CodexComposerEngine.swift` (`defaultSlashCommands(for:)`), `AgentSessionDetail.swift` (`nonConversationalBareCommands`) | Dedicated per-agent slash command list matching upstream CLI TUI commands on BOTH macOS & iOS (no generic fallback, no fake commands); bare panel commands excluded from optimistic bubbles while prompt commands create them |
| **Tests & capability matrix** | `Testing/pipeline/cases.json`, `docs/agent-capabilities.md` | Included in `primary_agents`, L2 scenario coverage, and zero drift between code reality and the support matrix |

### Tier 1 Hook / Headless Agents (Watch for Major Releases)
- GitHub Copilot CLI (`copilot`), Kimi Code (`kimi`), Qwen Code (`qwen`), Kiro CLI (`kiro`), Hermes (`hermes`), Pi / Oh My Pi (`pi` / `omp`), Goose (`goose`), Amp (`amp`), Crush (`crush`), Factory Droid (`droid`), Auggie (`auggie`), Windsurf Cascade, Aider (`aider`).

---

## 3. Upstream Dependencies Watchlist

| Component | Source / Manifest | What to Monitor |
|---|---|---|
| **Ghostty** | `Desktop/Vendor/ghostty/build.zig.zon` (`ghostty` version & Zig version) | Upstream security fixes, macOS Metal/rendering/VT fixes, dependency mirror health (`libxev`, `vaxis`, `z2d`) |
| **Winc** | `Desktop/Vendor/winc` (`DEEIX-AI/Winc`) & `Desktop/Vendor/winc-embed/Cargo.toml` | Commits ahead on upstream Winc, C-ABI/FFI changes, Markdown/diff/table rendering fixes |
| **AdeckDaemon Rust crates** | `AdeckDaemon/Cargo.toml` | CVEs (`cargo audit`), critical security/network crates: `webrtc`, `axum`, `tokio-tungstenite`, `rusqlite`, `aes-gcm`, `x25519-dalek`, `reqwest`, `tokio` |
| **SwiftPM & macOS** | `Desktop/Mac/AdeckKit/Package.swift` | `Sparkle` (`sparkle-project/Sparkle`, critical for update security), `Yams`, Xcode/macOS SDK changes |
| **iOS Mobile** | `Mobile/iOS/project.yml` & `AdeckMobile.xcodeproj` | XcodeGen sync, iOS SDK deprecations, xterm.js / WebGL terminal dependencies |

---

## 4. Rotating Daily Deep-Dive Schedule (Mon–Sun)

Run one focused deep dive each day in addition to the Daily Core check:

| Weekday | Deep-Dive Topic | Concrete Checks |
|---|---|---|
| **Monday** | Upstream Engines & Dependency Security | Compare `Desktop/Vendor/ghostty/build.zig.zon` & `Desktop/Vendor/winc` against upstream HEAD; review Rust/Swift CVEs and major dependency drift |
| **Tuesday** | Isolated UI & Multi-Agent Interaction Patrol | Delegate to `macos-verifier` or run `./Testing/pipeline/run.sh --stage agent --agents claude,codex,agy` + blank-screen visual check + verify Bot/Cron Stop & blocking-approval dismissal end-to-end (`daemon_live_health` & `lifecycle_and_ui_contracts` zero anomalies) |
| **Wednesday** | 7-Day Performance, Memory & Storage Trend | Compare last 7 snapshots under `tmp/health-check/snapshots/` for RSS, CPU, open FDs, SQLite/WAL growth, and crash frequency |
| **Thursday** | Supported Agent CLI Real-World Contract & Encapsulation Audit | Probe every installed primary CLI's live `--help`, built-in slash command catalog, flags, models, effort/permission modes, fork/resume, and hooks; diff against `agent_encapsulation_audit`, `AgentCapabilities.json`, `agent-manifest.json`, `cli-adapters.toml`, `AgentComposerCore.swift`, `AgentDrawerComposerView.swift`, `CodexComposerEngine.swift`, and `docs/agent-capabilities.md` to close missing encapsulation gaps |
| **Friday** | Docs, Rules & Roadmap Freshness Sweep | Full audit of `AGENTS.md`, `Rules/*.md`, `docs/*.md`, and `Roadmap.md` for stale symbols, outdated matrices, and completed items |
| **Saturday** | Similar Apps Deep Review & Roadmap Calibration | Deep dive into Orca, Multica, Paseo, and peer Agent consoles' notable UX/architecture patterns and calibrate `Roadmap.md` priorities |
| **Sunday** | Weekly Health Digest & Next-Week Backlog | Aggregate the week's daily reports into trend lines, resolved count, recurring hotspots, and a prioritized P0/P1 list for the coming week |

---

## 5. Known-Issues State Schema (`tmp/health-check/known-issues.json`)

Maintain a compact JSON file to prevent repeat alert fatigue:

```json
{
  "updated_at": "2026-12-26",
  "issues": [
    {
      "id": "agent-gemini-no-resume",
      "dimension": "supported_agents",
      "severity": "P2",
      "title": "Gemini CLI lacks headless resume support",
      "first_seen": "2026-12-26",
      "last_seen": "2026-12-26",
      "status": "open",
      "muted": false,
      "note": "Tracked in docs/agent-capabilities.md; resurface only if upstream adds native resume."
    }
  ]
}
```

Status rules:
- `open` + seen today + seen before -> tag `[CARRIED]` (collapse if `P2` and unchanged).
- `open` + `muted: true` -> suppress unless severity escalates to `P0`.
- Previously `open` + no longer detected today -> mark `resolved`, report under `[RESOLVED]`.

---

## 6. Minimal Push Message Template (User-Facing Reply / Notification)

Unless the user explicitly asks for the full report (`详细报告` / `--verbose`),
the reply pushed to the user MUST follow one of these two ultra-short formats
(match the user's language; hard cap: **≤ 10 lines**):

### Case A — Everything Healthy (0 new/regressed P0/P1)
```markdown
🟢 Adeck 每日健康 (<DATE>)：全部正常，无新增异常或重要外部更新。
报告：tmp/health-check/reports/<DATE>.md
```

### Case B — Actionable Items Found (P0/P1 or High-Signal External Update)
```markdown
🟡 Adeck 每日健康 (<DATE>)：P1 × 2
- [P1] Claude Code 发布 vX.Y 新增模型 `...`，需同步 Composer 目录（<URL>）
- [P1] `AdeckDaemon` SQLite WAL 增至 28MB（较 7 日均值 +45%）
报告：tmp/health-check/reports/<DATE>.md
```

Rules:
- Max 5 bullets, 1 line per bullet, P0 before P1.
- Never include passing dimensions, the 8-row table, P2 items, unchanged
  `[CARRIED]` items, JSON blocks, or raw logs in the pushed message.

---

## 7. Archived Report Template (`tmp/health-check/reports/<DATE>.md`)

Write the complete audit details to disk only, using this structure:

```markdown
# Adeck Daily Health Report · <DATE> (<WEEKDAY>)

> Status: 🟢 Healthy / 🟡 Attention Needed / 🔴 Blocker | New P0: X · P1: Y · P2: Z | Resolved: N | Deep Dive: <TOPIC>

## 1. Top 3 Actions Today
1. **[NEW][P0/P1] <Title>**
   - **Evidence**: `<file:line>` / `<command output>` / `<URL (YYYY-MM-DD)>`
   - **Impact**: <1 sentence>
   - **Fix Prompt**: `<1-2 line prompt ready to hand to a coding agent>`

## 2. 8-Dimension Health Dashboard
| Dimension | Status | Delta vs Prev | Summary |
|---|:---:|---|---|
| Interaction & UX | 🟢/🟡/🔴 | = / ↑ / ↓ | ... |
| Performance & Stability | ... | ... | ... |
| Supported AI Agents | ... | ... | ... |
| Upstream & Downstream Dependencies | ... | ... | ... |
| Similar Apps (Orca / Multica / Paseo / Peers) | ... | ... | ... |
| Docs, Rules & Config Freshness | ... | ... | ... |
| Codebase & Repo Hygiene | ... | ... | ... |
| Multi-Device, Daemon & Remote Contracts | ... | ... | ... |

## 3. Detailed Findings (NEW / REGRESSED / P0–P1)
### <Dimension Name>
- **[NEW][P1] <Title>**
  - Evidence: ...
  - Impact: ...
  - Suggested Action / Fix Prompt: ...

## 4. Today's Deep Dive: <TOPIC>
<Focused findings, measurements, or comparisons>

## 5. Metrics Snapshot (Trend Anchor)
```json
{
  "date": "<DATE>",
  "git_head": "<SHA>",
  "commits_24h": 0,
  "gates_passed": true,
  "crashes_24h": 0,
  "adeck_rss_mb": null,
  "daemon_rss_mb": null,
  "sqlite_total_mb": 0.0,
  "hooks_warnings": 0,
  "installed_primary_agents": [],
  "encapsulation_scores": {},
  "tier1_drift_count": 0
}
```

## 6. Resolved & Carried-Over Summary
- **Resolved Today**: ...
- **Carried-Over (unchanged)**: <count by severity, 1-line summary each or collapsed>
```
