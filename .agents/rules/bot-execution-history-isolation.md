# Bot Execution Isolation from Interactive Agent History Sessions

**Product Functional Rule (Cross-Platform Invariant)**: CLI Agent runs spawned
by **AdeckDaemon Bots** (Bot Coordinator turns and Bot worker dispatches) belong
exclusively to the dedicated **Bots** UI surfaces and MUST NEVER appear inside
interactive **Agent History Sessions** across AdeckDaemon, macOS, iOS, Web, or
remote SSH workspaces.

---

## 1. Scope & Non-Exclusions

### Must Be Excluded From Interactive Agent History

Every interactive Agent history, resume, and project-ranking surface across the
monorepo MUST exclude AdeckDaemon Bot executions:

- **AdeckDaemon** (authoritative source of truth):
  - `agents.history` / `GET /v1/mounted-agents/history` (`load_local_history_index`)
  - `agents.sessions` / `agent_sessions_command` (`remote_host.rs`, `api.rs`)
  - `POST /v1/agent-core/sessions/catalog` (`query_sessions_catalog`)
  - `POST /v1/agent-core/sessions/scan-rollouts` (`scan_rollout_sessions`)
  - `POST /v1/agent-core/store/antigravity/summaries` when `include_all: true`
  - `POST /v1/agent-core/store/opencode/sessions` (`store_opencode_sessions`)
  - `GET /v1/sessions/unified-search` & `sessions.search` (`session_search.rs`, history bucket only)
  - `GET /v1/agent-core/remote/scan-script` (`REMOTE_SSH_SESSION_SCAN_SCRIPT`)
  - Project directory ranking (`rank_project_directories`)
- **macOS (`Desktop/Mac`)** (defensive filtering + stale `index.sqlite` / snapshot purge):
  - Right sidebar **"History Session"** (`AgentHistorySidebarModel`: `excludingRunningSessions`, `applyCachedDirectorySnapshot`, remote SSH scan)
  - Standalone **Agent Session History** window & Unified Search `.history` bucket (`AgentSessionHistoryFilter`, `AgentSessionHistoryModel`, `UnifiedSessionSearchEngine`)
  - Session discovery & local `index.sqlite` cache (`AgentSessionScanner`: `cachedSessions`, `cachedSessionHistory`, `sessions`, `allSessions`, `sessionHistory`; `AgySessionProvider`)
  - Common project directory rankings (`AgentCommonProjectDirectories.ranked`)
  - Remote session command & SSH listing (`RemoteAccessController.agentSessionsCommand`, `RemoteWorkspaceFS.listAgentSessions`)
- **iOS (`Mobile/iOS`)** (defensive filtering + stale cache purge):
  - `MobileAgentObserver` history index sync & saved session cache
  - `CodexHistoryDirectoryGrouper` sidebar grouping
  - `RemoteHistoryResumeSheet` workspace & session picker

### Must Remain Untouched (Explicit Non-Exclusions)

- **Dedicated Bots UI & RPCs**: macOS Zone 1 Bots Rail / Bot window, iOS Bots
  section, Web Bots panel, Unified Search `.bot` bucket, `/v1/sessions`,
  `bots.*` RPCs, and `bot_transcript.rs`.
- **Bot Token Usage Aggregation**: `/v1/agent-core/usage/bot-sessions` and
  `TokenUsageAggregator` (which loads Bot sessions separately and deduplicates
  their underlying CLI session IDs).
- **Explicit By-ID Lookups**: `/v1/agent-core/session/query`,
  `/v1/agent-core/transcript/locate`, and
  `/v1/agent-core/store/antigravity/summaries` with explicit `session_ids`
  (`include_all: false`).
- **Normal Interactive User Sessions**: User sessions in repositories whose name
  contains `"bot"` (for example, `/Users/dev/Projects/my-bot-app`) or in
  repositories where a Bot has also executed MUST remain visible.

---

## 2. Authoritative Matching Criteria (Parity Across Rust, macOS & iOS)

A CLI session record is classified as a Bot execution when **any** of the
following matches:

1. **Tracked Bot CLI Session ID (`AdeckDaemon` `state.db`)**:
   - `sessions.coordinator_cli_session_id` or `dispatches.cli_session_id`
     (`StateStore::list_bot_execution_cli_session_ids`).
   - Catches Bot runs even when they execute inside an ordinary user repository
     and even after the CLI generates an AI summary title.
2. **AdeckDaemon-Managed Bot Directories (Strict Path Segments)**:
   - Workspace path or transcript path (stripping any `#<session_id>` suffix for
     SQLite-backed stores such as OpenCode) under `<data_dir>/{bot,runtime-homes,worktrees}`,
     `~/.adeck/{daemon,daemon-debug}/{bot,runtime-homes,worktrees}`, or
     `~/.adeck/adeck-daemon/runtime-homes`.
   - MUST compare strict lowercased path components — **never** substring-match
     `"bot"`.
3. **Bot Coordinator System Prompt Preamble**:
   - Session `title`, `defaultTitle`, Antigravity `preview` / `resolved_title`,
     or first non-meta / non-sidechain user message starts case-insensitively
     with `"You are AdeckDaemon Coordinator"`.
   - Checking first user message / Antigravity `preview` in addition to `title`
     ensures orphaned Bot sessions remain excluded even after Claude (`ai-title`
     / `summary`) or Antigravity generates an AI summary title.
   - Never match `"You are AdeckDaemon Coordinator"` inside assistant text or
     later turns so normal development conversations discussing `broker.rs` are
     never falsely filtered.
4. **Origin Metadata (Remote Agent Snapshots)**:
   - `origin` in `{"adeck_daemon", "bot", "bot_delegation", "cron"}` (enforced
     on iOS `RemoteAgent.isBotExecutionRecord`).

---

## 3. Mandatory Pagination & Cache Invariants

- **Filter BEFORE `limit` / `scan_cap` truncation**: Every daemon catalog,
  rollout scan, store listing, and remote SSH scan MUST exclude Bot execution
  records **before** counting toward `limit`. Otherwise, a workspace with many
  recent Bot runs (such as cron jobs) would crowd out interactive user sessions
  and return an empty list.
- **Filter on read from upper-layer caches**: Upper-layer caches (`index.sqlite`
  on macOS, SQLite/LZFSE cache on iOS, in-memory directory snapshots) MUST apply
  the same defensive predicate on read as well as before reconciliation so stale
  Bot records disappear immediately on frame 0 without waiting for manual cache
  clearing.

---

## 4. Canonical Implementations

| Layer | Canonical Symbols / Files |
|---|---|
| **`adeck-agent-core`** | `BotExecutionExclusionMatcher`, `has_adeck_bot_path_segments`, `is_bot_coordinator_prompt_text`, `scan_provider_sessions_filtered`, `scan_rollout_sessions_filtered`, `REMOTE_SSH_SESSION_SCAN_SCRIPT` in `AdeckDaemon/crates/adeck-agent-core/src/project_catalog.rs` |
| **`adeck-daemon-core`** | `StateStore::list_bot_execution_cli_session_ids` in `AdeckDaemon/crates/adeck-daemon-core/src/store.rs` |
| **`adeck-daemon`** | `BotExecutionExclusionFilter` in `AdeckDaemon/crates/adeck-daemon/src/agent_api.rs`; enforced in `agent_api.rs`, `api.rs`, `remote_host.rs`, and `session_search.rs` |
| **macOS (`Desktop/Mac`)** | `AgentBotExecutionFilter`, `AgentSessionRecord.isBotExecutionRecord`, `AgentSessionHistoryRecord.isBotExecutionRecord`, `AgentSessionScanner`, `AgySessionProvider`, `AgentCommonProjectDirectories` in `Desktop/Mac/Sources/Features/Terminal/AgentSessionSupport.swift`; `AgentHistorySidebar.swift`, `AgentSessionHistory.swift`, `UnifiedSessionSearch.swift`, `RemoteAccessController.swift`, `WorkspaceTarget.swift` |
| **iOS (`Mobile/iOS`)** | `RemoteAgent.isBotExecutionRecord`, `RemoteHistorySessionSummary.isBotExecutionRecord`, `RemoteAgentSession.isBotExecutionRecord(cwd:)` in `Mobile/iOS/AdeckMobile/Models/AgentModels.swift`; `MobileAgentObserver.swift`, `CodexWorkspaceShellView.swift`, `RemoteHistoryResumeSheet.swift` |
