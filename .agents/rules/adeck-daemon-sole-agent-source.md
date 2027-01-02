# AdeckDaemon Is the Sole Agent Session & Protocol Source (Strict Red Line)

**Hard Architectural Red Line**: `AdeckDaemon` (`AdeckDaemon/crates/adeck-daemon` +
`AdeckDaemon/crates/adeck-agent-core`) is the **SOLE** owner of all CLI Agent
session discovery, identity resolution, transcript parsing, and session detail
serving across the entire Adeck ecosystem (macOS, iOS, Web, and Cloud).

**Upper layers (`Desktop/Mac/`, `Desktop/Mac/AdeckKit/`, `Mobile/iOS/`,
`Private/Cloud/Web/`, `Private/Cloud/Server/`) are STRICTLY FORBIDDEN from
parsing, scanning, resolving, or reconstructing Agent sessions or transcripts.**

---

## 1. Strictly Forbidden in Upper Layers

Never implement or extend any of the following outside `AdeckDaemon/`:

- **No Agent session / transcript parsing**: Never read or parse CLI JSONL
  transcripts, external CLI SQLite stores (Cursor `store.db`, Antigravity
  `conversation_summaries.db` / `conversations/<id>.db`, OpenCode `opencode.db`,
  Codex/TraeCli `state_5.sqlite` / `session_index.jsonl`),
  **or AdeckDaemon's own `~/.adeck/daemon/state.db`** via `sqlite3_open*`,
  Gemini `.json` chats, Codex/TraeCli rollout files, or Claude project JSONL in
  Swift, TypeScript, or Python. Upper layers MUST consume daemon data strictly
  over `/v1/*` HTTP/WS endpoints — **zero** `upper-layer-sqlite` and **zero**
  `upper-layer-transcript-path` violations are permitted across macOS,
  `AdeckKit`, and iOS.
- **No Agent session identity reverse-lookup**: Never resolve `--resume <id>`,
  `--continue`, `restoredAgentSession`, process `argv` (`KERN_PROCARGS2`), or
  directory session matching in upper-layer services (such as
  `RemoteAgentDetailService.swift`, `BaseTerminalController.swift`,
  `AgentHistorySidebar.swift`, or iOS/Web views) to locate or load transcripts.
- **No turn/tool/diff/usage/signal reconstruction**: Never duplicate turn
  grouping, tool-call extraction, thinking/diff extraction, token-usage
  aggregation, subagent lineage discovery, model catalog discovery, or turn
  completion/interruption inference outside `adeck-agent-core`.
- **No daemon-to-app-to-daemon bounce**: Never bounce local Agent detail,
  history, or session-list RPCs (`agents.detail`, `agents.sessions`, etc.) from
  `adeck-daemon` up to `Adeck.app` only for `Adeck.app` to call back into
  `adeck-daemon`. Local sessions MUST be resolved and served directly inside
  `adeck-daemon` via `adeck-agent-core`.
- **No staticlib FFI bypass**: Never link `adeck-agent-core` directly into
  `Adeck.app` via staticlib FFI to bypass the `adeck-daemon` boundary.

---

## 2. Mandatory Ownership Split

| Layer | Owns | Must NOT Own |
|---|---|---|
| **`AdeckDaemon` (`adeck-agent-core` + `adeck-daemon`)** | Canonical Agent manifest (`agent-manifest.json`, including `cliContract`, `driverCapabilities`, `interactiveInput`, and `builtInSlashCommands`) & ID normalization; supplemental ACP (Agent Client Protocol) driver, JSON-RPC 2.0 stdio runner, bounded warm process pool, and custom ACP agent registry (`/v1/acp/agents`); process/PID launch-flag & `--resume`/`--continue` session resolution; on-disk transcript location (`/v1/agent-core/transcript/locate`), canonical store paths & watch roots (`/v1/agent-core/store/paths`, `/v1/agent-core/store/antigravity/db-path`, `/v1/agent-core/store/watch-roots`, `/v1/agent-core/store/opencode/active-lookup`), unified 7-CLI session catalog (`/v1/agent-core/sessions/catalog`, `/v1/agent-core/sessions/scan-rollouts`), and bare-SSH remote discovery script (`/v1/agent-core/remote/scan-script`); incremental byte-offset transcript parsing (`IncrementalSessionState`); bounded file-tail scanning (`/v1/agent-core/transcript/tail-scan`); Cursor store path, freshness, messages, context usage, and `state.vscdb` auth token (`/v1/agent-core/cursor-store/query`); unified subagent counts & tree discovery (`/v1/agent-core/subagents/query` `quick_count`/`discover_tree`); contribution snapshot diffs (`/v1/agent-core/diff/contribution`); Codex rollout rate-limit fallback (`/v1/agent-core/signals/codex-rate-limits`); Antigravity full-log preference (`transcript_full.jsonl`), companion stat fingerprinting, and `AgyFullStepCursor` untruncated recovery; canonical conversation messages with structured user media attachments (`TranscriptAttachment`) and Codex/TraeCli `turn_timings` (`TurnTiming`) across all 7 primary CLIs; canonical pending interactive question reduction (`question.rs`, untruncated `pending_question` for `ask_question` / `AskUserQuestion` / `request_user_input`); Bot token usage aggregation (`/v1/agent-core/usage/bot-sessions`); tools, thinking, diffs, task/step checklists (`checklist.rs`, `SessionChecklist`, `ChecklistToolMeta`, `/v1/agent-core/checklist/reduce`), token usage, subagents, signals, turn-state, canonical Bot session transcript enrichment & open attentions (`bot_transcript.rs`, `bots.conversations.snapshot` `open_attentions`, `bots.attentions.resolve`), unified full-text session search spanning running Agents, Bots, and historical CLI transcripts (`search.rs`, `session_search.rs`, `GET /v1/sessions/unified-search`, E2EE `sessions.search`), and paginated `agents.detail` / `agents.sessions` responses over loopback HTTP (`/v1/agent-core/*`) and E2EE Device Channel (`device_e2ee_v2`). | Terminal UI rendering, Ghostty PTY lifecycle, window/view state. |
| **macOS `Adeck.app` & `AdeckHUD`** | Terminal/Ghostty PTY surfaces, Winc/SwiftUI presentation, user interaction, and forwarding lightweight runtime hints that only the terminal host knows (`surface_id`, `terminal_id`, `cli_pid`, `cwd`, `provider_session_id` if already reported by hooks, restored surface hint, remote SSH endpoint for non-local hosts, and live hook tail events). | Scanning CLI directories, parsing transcripts, resolving resumed session IDs from disk/argv, or building remote `agents.detail` payloads from local transcripts. |
| **iOS & Web Clients** | Consuming typed `adeck-daemon` snapshots, paginated `agents.detail` responses, and live E2EE updates; optimistic UI presentation and interaction. | Any provider-specific transcript format assumptions or client-side session file parsing. |

---

## 3. Handling Legacy Upper-Layer Code

Some historical Swift modules (`RemoteAgentDetailService.swift`,
`AgentSessionSupport.swift`, `AgentSessionDetail.swift`,
`AgentHistorySidebar.swift`, `BaseTerminalController.swift`) still contain
legacy session scanning/loading paths from before `adeck-agent-core` existed.

- **Never add new parsing or session-resolution patches to legacy upper-layer
  code.** Seeing existing Swift fallback code is NOT permission to extend it.
- **Every bug fix or feature** affecting Agent session discovery, missing/empty
  session history, resume/restore identity binding, pagination, tool/diff
  extraction, or new CLI support MUST be implemented inside `AdeckDaemon/`
  (`adeck-agent-core` + `adeck-daemon`), shrinking upper layers into thin
  consumers of daemon APIs.
- Only true **remote SSH sessions** whose transcript files do not exist on the
  local host filesystem may delegate remote file retrieval through the SSH
  transport owner.

---

## 4. Performance, Caching & Static Enforcement

- Request minimal payloads (`fields`, `limit`/`offset`/`tail`, `before_turn_index`,
  `if_none_match` ETag) and reuse `adeck-daemon`'s bounded
  `IncrementalSessionState` cache rather than re-reading full transcripts.
- Bounded read-only in-memory caches of daemon responses (such as
  `AdeckDaemonManifestCache`, `AdeckDaemonModelMetadataCache`, and
  `AdeckDaemonLaunchFlagsCache`) and zero-I/O empty-input short-circuits are
  explicitly encouraged so UI paths avoid redundant loopback round-trips.
- Call `adeck-daemon` asynchronously (`async`/`await`, bounded concurrency,
  cancellation-aware) and never block the UI main thread (see
  `.agents/rules/concurrency-and-logging.md`).
- Automated L1 boundary gate: `.agents/scripts/check-code-boundaries.py`
  enforces **zero** `upper-layer-sqlite` and **zero** `upper-layer-transcript-path`
  violations in `.agents/scripts/code-boundary-baseline.json` across macOS,
  `AdeckKit`, and iOS (`Mobile/iOS/AdeckMobile`) and fails immediately on any
  regression.
