<p align="left">
  <a href="../README.md">← Adeck README</a> · <a href="../README.zh-CN.md">简体中文</a> · <a href="./adeck-feature-guide.md">功能指南</a>
</p>

# Adeck Agent Capability Matrix & Integration Checklist

This document summarizes every integration point that makes up an AI Agent's full
experience in Adeck — from basic process detection and session resume to rich
sidebar rendering, model/mode switching, remote mobile control, and AdeckDaemon/Bots
orchestration.

Use this checklist whenever:
- Adding a new CLI Agent to Adeck, or
- Extending an existing Agent's model catalog, composer controls, transcript
  parsing, or lifecycle capabilities.

Update the support matrix below in the same commit whenever an Agent's
capabilities change so the table stays accurate.

---

## 1. Capability Elements (8 Domains)

### 1.1 Identity, Normalization & Branding
| Element | What it covers | Source locations |
|---|---|---|
| Canonical ID & aliases | Normalize CLI names, hook `source` values, and launcher `Kind` values (e.g. `agy` / `antigravity-cli` / `google-antigravity`) | `Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json`, `Desktop/Mac/AdeckKit/Sources/AdeckCore/SessionSnapshot.swift`, `Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonUsageProfile.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentDrawerComposerView.swift` |
| Display name & theme color | Consistent labels and accent colors in header, history sidebar, and Token Usage dashboard | `Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json`, `Desktop/Mac/Sources/Features/Terminal/AgentSessionSupport.swift` |
| Brand icon & mascot animation | Sidebar/drawer brand icon and AdeckHUD notch/status-bar mascot | `Desktop/Mac/AdeckKit/Sources/AdeckHUD/AgentBrandIcon.swift`, `Desktop/Mac/AdeckKit/Sources/AdeckHUD/MascotView.swift` |

### 1.2 Process Detection & Live Lifecycle (AdeckHUD / Hooks)
| Element | What it covers | Source locations |
|---|---|---|
| Terminal process detection | Match foreground/descendant CLI process names (`tokens`) to bind a terminal surface to an Agent | `Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json`, `Desktop/Mac/AdeckKit/Sources/AdeckHUD/AppState.swift`, `Desktop/Mac/AdeckKit/Sources/AdeckCore/Models.swift` |
| Automated hook installation & repair | Inject hook configuration (JSON / TOML / plugin) into the CLI's config file so events report to `HookServer` | `Desktop/Mac/AdeckKit/Sources/AdeckHUD/ConfigInstaller.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json` |
| Event field & state mapping | Map CLI hook payloads to `idle` / `processing` / `running` / `waitingApproval` / `waitingQuestion` / `errored` (first-class turn failure status with `lastErrorMessage`) and interactive approval prompts; keep `EventNormalizer.swift`, `hook_bridge.rs`, and `adeck-remote-hook.py` in strict parity | `Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json`, `Desktop/Mac/AdeckKit/Sources/AdeckCore/EventNormalizer.swift`, `AdeckDaemon/crates/adeck-daemon/src/hook_bridge.rs`, `Desktop/Mac/AdeckKit/Sources/AdeckHUD/HookServer.swift` |
| Lifecycle policy & turn completion | Configure `reliableStopHook`, `allowDiskRevive`, `Ctrl+C`/`Esc` stuck-spinner convergence (`noteSurfaceInterruptKey`), and canonical Rust transcript turn-completion / interruption detection (`/v1/agent-core/turn/*`, preventing stuck "Running" / "Thinking" spinners on normal end or `Esc`/`Ctrl+C` interrupt) | `AdeckDaemon/crates/adeck-agent-core/src/turn_state.rs`, `AdeckDaemon/crates/adeck-agent-core/src/session_store.rs`, `AdeckDaemon/crates/adeck-daemon/src/agent_api.rs`, `Desktop/Mac/AdeckKit/Sources/AdeckCore/AgentLifecyclePolicy.swift`, `Desktop/Mac/AdeckKit/Sources/AdeckCore/TurnCompletion.swift` |
| Hook diagnostics & policy checks | Expose `adeck +ctl hooks status [--source <src>] [--installed-only] [--json]` and `adeck +ctl hooks repair` to inspect detected CLI versions, hook install state, recent event timestamps, and policy conflicts (`disableAllHooks`, `allowManagedHooksOnly`, Codex `hooks = false`, malformed JSON) | `Desktop/Mac/AdeckKit/Sources/AdeckHUD/ConfigInstaller.swift`, `Desktop/Mac/Sources/Features/AgentControl/AgentControlServer.swift`, `Desktop/Vendor/ghostty/src/cli/ctl.zig` |
| Live transcript tailing & title sync | Stream recent messages, live titles, and turn/interrupt events from `adeck-daemon` (`/v1/agent-core/transcript/tail-stream`, `/v1/agent-core/store/*`) | `AdeckDaemon/crates/adeck-agent-core/src/turn_state.rs`, `AdeckDaemon/crates/adeck-daemon/src/agent_api.rs`, `Desktop/Mac/AdeckKit/Sources/AdeckCore/JSONLTailer.swift`, `Desktop/Mac/AdeckKit/Sources/AdeckHUD/AppState+TranscriptTailer.swift`, `Desktop/Mac/AdeckKit/Sources/AdeckHUD/SessionTitleStore.swift` |
| Remote SSH host hook bridge | Install/clean hook forwarding over SSH for remote Linux sessions | `Desktop/Mac/AdeckKit/Sources/AdeckHUD/RemoteInstaller.swift` |

### 1.3 Launch, Resume, Fork & Auto-Restore Handover
| Element | What it covers | Source locations |
|---|---|---|
| Launcher catalog & binary discovery | Register `ALAgent.Kind`, binary resolution, interactive launch args, and launch-time model options | `Desktop/Mac/Sources/Features/AgenticLauncher/ALAgentCatalog.swift` |
| Headless / Ask-AI stream parser | Spawn one-shot or multi-turn headless invocations, apply CLI prompt-passing & flag-ordering guards (`--` / `-p=` / `--sandbox` before `resume`), and parse JSONL/StreamJSON output | `Desktop/Mac/Sources/Features/AgenticLauncher/ALAgentProcess.swift`, `Desktop/Mac/Sources/Features/AgenticLauncher/ALAgentCatalog.swift` |
| Declarative CLI invocation contract & unified protocol core | Single-source-of-truth `agent-manifest.json` (`cliContract`, `driverCapabilities`) + per-agent `AgentDriver` / `StreamDecoder` / `TranscriptParser` traits in `adeck-agent-core`, owned exclusively by the local `adeck-daemon` process and served to macOS over authenticated loopback TCP/IP (`127.0.0.1` `/v1/agent-core/*`) with minimal-payload `fields` / pagination / batching | `AdeckDaemon/assets/agent-manifest.json`, `AdeckDaemon/crates/adeck-agent-core/`, `AdeckDaemon/crates/adeck-daemon/src/agent_api.rs`, `AdeckDaemon/crates/adeck-daemon-core/src/adapters.rs`, `AdeckDaemon/crates/adeck-daemon-runtime/src/broker.rs`, `Desktop/Mac/Sources/Features/Terminal/AdeckDaemonAgentClient.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentCapabilityConfig.swift` |
| Session resume | `resumeSessionCommand` template (e.g. `claude --resume {{sessionId}}`) for current-terminal, new-terminal, visual-tab (`VisualAgentSessionLauncher.resumeInNewVisualTab`), batch, and mobile resume | `Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json`, `Desktop/Mac/Sources/Features/Terminal/AgentSessionActions.swift`, `Desktop/Mac/Sources/Features/Terminal/VisualAgentSessionSupport.swift` |
| Session fork | `forkSessionCommand` template (`AgentResumeCommand.buildForkCommand`) for branching a new conversation in current/new terminal or visual mode (`VisualAgentSessionLauncher.forkInNewVisualTab`) while preserving permissions and safe launch flags | `Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json`, `Desktop/Mac/Sources/Features/Terminal/AgentCapabilityConfig.swift`, `Desktop/Mac/Sources/Features/Terminal/VisualAgentSessionSupport.swift` |
| Launch flag & permission preservation | Extract and persist user CLI flags and live permission modes (e.g. `--model`, bypass/sandbox/plan flags) in `state.sqlite` (`session_meta` via `AgentSessionLaunchProfileStore`) across historical resume, fork, copied resume commands, hibernation, and update relaunches | `Desktop/Mac/Sources/Features/Terminal/AgentLaunchFlagsExtractor.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentSessionTitleStore.swift`, `Desktop/Mac/Sources/Helpers/AdeckStorage.swift` |
| Idle hibernation & post-update auto-restore | Automatically snapshot and restore running Agent sessions using `resumeSessionCommand` + preserved flags + bound `sessionId` **only** after app upgrade relaunches (Sparkle / local Release) or when waking explicitly hibernated tabs — never on normal terminal close, quit, or Dock reopen (see `docs/session-restore-and-agent-auto-resume.md`) | `Desktop/Mac/Sources/Features/Terminal/AgentHibernationController.swift`, `Desktop/Mac/Sources/Features/Update/UpdateHandoverCoordinator.swift`, `Desktop/Mac/Sources/Features/Terminal/SessionPersistence.swift` |

### 1.4 History Discovery & Indexing
| Element | What it covers | Source locations |
|---|---|---|
| Canonical Daemon session catalog (`SessionProvider` facade) | Discover session files/databases across all 7 primary CLIs exclusively inside `AdeckDaemon` (`/v1/agent-core/sessions/catalog`, `/v1/agent-core/sessions/scan-rollouts`, `/v1/agent-core/store/*`, `/v1/agent-core/remote/scan-script`) and project into thin `AgentSessionRecord` facades with zero upper-layer SQLite or CLI path hardcoding | `AdeckDaemon/crates/adeck-agent-core/src/project_catalog.rs`, `AdeckDaemon/crates/adeck-agent-core/src/session_store.rs`, `AdeckDaemon/crates/adeck-daemon/src/agent_api.rs`, `Desktop/Mac/Sources/Features/Terminal/AgentSessionSupport.swift`, `Desktop/Mac/AdeckKit/Sources/AdeckCore/AdeckDaemonStoreClient.swift` |
| SQLite catalog indexing & empty-session filtering | Index daemon-discovered sessions in Adeck's own UI `index.sqlite` for instant sidebar startup and full-text search | `Desktop/Mac/Sources/Features/Terminal/AgentSessionSupport.swift`, `Desktop/Mac/Sources/Helpers/AdeckStorage.swift` |
| Bot execution history isolation | Exclude AdeckDaemon Bot Coordinator turns and worker dispatch CLI runs from all interactive Agent History Sessions, resume pickers, remote SSH scans, caches, and common project directory rankings (filtering before `limit` in `AdeckDaemon` with matching defensive filters on macOS and iOS) while keeping dedicated Bots UI, Bot token usage, and explicit by-ID lookups intact (see `.agents/rules/bot-execution-history-isolation.md`) | `AdeckDaemon/crates/adeck-agent-core/src/project_catalog.rs`, `AdeckDaemon/crates/adeck-daemon-core/src/store.rs`, `AdeckDaemon/crates/adeck-daemon/src/agent_api.rs`, `AdeckDaemon/crates/adeck-daemon/src/api.rs`, `AdeckDaemon/crates/adeck-daemon/src/remote_host.rs`, `AdeckDaemon/crates/adeck-daemon/src/session_search.rs`, `Desktop/Mac/Sources/Features/Terminal/AgentSessionSupport.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentHistorySidebar.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentSessionHistory.swift`, `Mobile/iOS/AdeckMobile/Models/AgentModels.swift`, `Mobile/iOS/AdeckMobile/Networking/MobileAgentObserver.swift` |

### 1.5 Right Sidebar Conversation Detail & Rich Media
| Element | What it covers | Source locations |
|---|---|---|
| Canonical multi-turn conversation, attachments & turn timings | Parse user prompts, assistant replies, user image/video attachments (`TranscriptAttachment`), and Codex/TraeCli `turn_timings` (`TurnTiming`) exclusively inside `adeck-agent-core` for all 7 primary CLIs (`/v1/agent-core/session/query` `fields: ["messages", "turn_timings"]`), mapping cleanly to `ConversationMessage` & `ConversationImageAttachment` on macOS and iOS | `AdeckDaemon/crates/adeck-agent-core/src/ir.rs`, `AdeckDaemon/crates/adeck-agent-core/src/drivers/`, `AdeckDaemon/crates/adeck-agent-core/src/incremental.rs`, `AdeckDaemon/crates/adeck-daemon/src/agent_api.rs`, `Desktop/Mac/Sources/Features/Terminal/AdeckDaemonAgentClient.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentSessionDetail.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentPromptImageSupport.swift` |
| Tool-use step parsing | Extract command/read/search/edit tool calls, inputs, outputs, and statuses | `AdeckDaemon/crates/adeck-agent-core/src/tools.rs`, `Desktop/Mac/Sources/Features/Terminal/AgentSessionDetail.swift` (`AgentToolUseParser`) |
| Live task / steps checklist | Reduce per-agent checklist/plan/todo mutations (`update_steps`, `TodoWrite`, `TaskCreate`/`TaskUpdate`, `update_plan` + `event_msg/plan_update`, `updateTodosToolCall`/`todo_write`, `write_todos`, `todowrite` + OpenCode SQLite `todo` table, and Antigravity `transcript_full.jsonl` truncation recovery) exclusively inside `adeck-agent-core`, serve via `adeck-daemon` (`/v1/agent-core/session/query`, `/v1/agent-core/session/stream`, `/v1/agent-core/checklist/reduce`), and render a collapsible checklist dock above the composer on macOS (Agent & Bot visual sessions) and an inline scrollable checklist entry attached to its owning task turn on iOS, plus compact `.plan` tool-card summaries | `AdeckDaemon/crates/adeck-agent-core/src/checklist.rs`, `AdeckDaemon/crates/adeck-agent-core/src/tools.rs`, `AdeckDaemon/crates/adeck-agent-core/src/incremental.rs`, `AdeckDaemon/crates/adeck-daemon/src/agent_api.rs`, `Desktop/Mac/Sources/Features/Terminal/AgentSessionChecklistView.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentSessionDetail.swift`, `Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonInlineSessionView.swift`, `Desktop/Mac/Sources/Features/RemoteAccess/RemoteAgentDetailService.swift`, `Mobile/iOS/AdeckMobile/Models/AgentThreadTimelineReconciler.swift`, `Mobile/iOS/AdeckMobile/Features/AgentExecutionViews.swift` |
| Code diff parsing | Extract per-turn and session-wide unified patches and `+`/`-` line counts | `AdeckDaemon/crates/adeck-agent-core/src/diffs.rs`, `Desktop/Mac/Sources/Features/Terminal/AgentSessionDetail.swift` (`AgentTranscriptDiffParser`) |
| Token usage & Bot usage aggregation | Parse per-session and timestamped per-turn token counts (input/cached/output/model) and Bot coordinator usage strictly via `AdeckDaemon` (`/v1/agent-core/session/query`, `/v1/agent-core/usage/bot-sessions`) with zero direct SQLite reads in upper layers | `AdeckDaemon/crates/adeck-daemon-core/src/store.rs`, `AdeckDaemon/crates/adeck-daemon/src/agent_api.rs`, `Desktop/Mac/Sources/Features/Terminal/AgentTokenUsage.swift`, `Desktop/Mac/Sources/Features/Terminal/TokenUsageAggregator.swift` |
| Subagent tree & live watching | Discover child subagents, count active workers, open subagent transcripts, and watch canonical daemon-resolved directories via FSEvents | `AdeckDaemon/crates/adeck-agent-core/src/subagents.rs`, `Desktop/Mac/Sources/Features/Terminal/AgentSubagentSupport.swift` |

### 1.6 Right Sidebar & Mobile Composer Controls (Live Session — Codex Desktop / iOS Parity)
| Element | What it covers | Source locations |
|---|---|---|
| Send / queue / steer / interrupt / close | IME-safe multiline input, manifest-driven direct-to-terminal busy queueing & native Steer (`interactiveInput`: AGY `Enter`/`Alt+M`, Codex & TraeCli `Tab`/`Enter`, Claude `Enter`/no-⚡, others `host_queue`/no-⚡) shared by macOS and iOS so iOS survives backgrounding/disconnects, 4-layer viewport guard (`TerminalInputGuard` + `HostAgentInputQueueStore` with explicit **Close Overlay & Send** confirmation for `/tasks` etc.), `↑`/`↓` prompt history recall, per-session draft persistence, Stop interrupt, and close | `AdeckDaemon/assets/agent-manifest.json`, `Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json`, `Desktop/Mac/AdeckKit/Sources/AdeckCore/TerminalInputGuard.swift`, `Desktop/Mac/AdeckKit/Sources/AdeckHUD/Channels/HostAgentInputQueue.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentComposerCore.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentDrawerComposerView.swift`, `Mobile/iOS/AdeckMobile/Features/CodexComposerEngine.swift`, `Mobile/iOS/AdeckMobile/Features/CodexComposerView.swift` |
| Multi-attachments, paste, drag & drop, camera | Multi-file/multi-image attachment trays, `⌘V` / iOS clipboard image paste, Finder drag & drop, iOS multi-photo picker & camera capture, and pin annotation | `Desktop/Mac/Sources/Features/Terminal/AgentComposerCore.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentDrawerComposerView.swift`, `Mobile/iOS/AdeckMobile/Features/CodexComposerView.swift`, `Desktop/Mac/Sources/Features/RemoteAccess/RemoteAccessController.swift`, Cloud remote API (`adeck-cloud`) |
| Inline `@` / `/` / `$` autocomplete | Inline keyboard- and tap-driven autocomplete for Adeck Bots (`@`, ranked ahead of workspace files across macOS Bot/Agent visual composers and iOS active-thread, new-thread, and Bot chat composers via `CodexMobileBotMention` / `CodexMobileMentionCompletionBuilder` with grouped `Bots` / `Workspace Files` trays, paired with the native macOS terminal `⌘@` (`Cmd+Shift+@`) pane-anchored Bot mention picker, self-dismissing bottom-right `@` onboarding hint pill, and `adeck +ctl daemon bots` / `daemon send --bot <id\|name>` via `adeck-control` skill for terminal `@<bot>` mentions), workspace files (`@`), slash commands (`/`), and agent skills (`/` or `$`), with ranked prefix/fuzzy matching, deduplication, and `ScrollViewReader` keyboard scroll tracking | `Desktop/Mac/Sources/Features/Terminal/AgentComposerCore.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentDrawerComposerView.swift`, `Desktop/Mac/Sources/Features/Terminal/TerminalBotMentionPicker.swift`, `Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonInlineSessionView.swift`, `Desktop/Mac/Sources/Features/AgentControl/AgentControlServer.swift`, `Desktop/Vendor/ghostty/src/cli/ctl.zig`, `Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/adeck-control-SKILL.md`, `Mobile/iOS/AdeckMobile/Features/CodexComposerEngine.swift`, `Mobile/iOS/AdeckMobile/Features/CodexComposerView.swift`, `Mobile/iOS/AdeckMobile/Features/CodexWorkspaceShellView.swift`, `Mobile/iOS/AdeckMobile/Features/BotChatSheet.swift`, `Mobile/iOS/AdeckMobile/Features/BotComposerChips.swift` |
| Built-in slash commands & TUI control parity | Single-source-of-truth `builtInSlashCommands` declared in `AdeckDaemon/assets/agent-manifest.json` (with cold-start parity in `AgentCapabilities.json`), served via `AdeckDaemon` to macOS (`AgentComposerCore`) and pushed in `catalog.agents[].slash_commands` to iOS (`CodexComposerEngine`), plus accurate classification of bare non-conversational TUI commands (`AgentOptimisticTurnReconciler.nonConversationalBareCommands`) | `AdeckDaemon/assets/agent-manifest.json`, `AdeckDaemon/crates/adeck-agent-core/src/manifest.rs`, `Desktop/Mac/Sources/Features/Terminal/AgentCapabilityConfig.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentComposerCore.swift`, `Desktop/Mac/AdeckKit/Sources/AdeckHUD/Channels/ChannelCoordinator.swift`, `Mobile/iOS/AdeckMobile/Features/CodexComposerEngine.swift`, `Mobile/iOS/AdeckMobile/Features/CodexWorkspaceShellView.swift` |
| Live model catalog & switching | Searchable catalog switching + custom model input on both macOS & iOS vs. `/model` terminal picker fallback vs. unsupported, plus live `model` snapshot propagation | `Desktop/Mac/Sources/Features/Terminal/AgentDrawerComposerView.swift`, `Mobile/iOS/AdeckMobile/Features/CodexWorkspaceShellView.swift`, `Desktop/Mac/AdeckKit/Sources/AdeckHUD/Channels/ChannelCoordinator.swift` |
| Reasoning effort & permission/plan mode switching | Direct effort command or model reasoning flag + `Shift+Tab` cycle, Codex Plan/Permissions, or direct permission mode commands across macOS AgentSession, Bot composers (`AdeckDaemonComposerView` + `adeck-daemon` coordinator argv/hook enforcement), and iOS (`switch_permission_mode` remote action with slash-command fallback, plus New Thread launch effort and live session Thinking Depth & Permission Mode chips, including Antigravity `agy` `/effort` + `Shift+Tab` mode cycling) | `Desktop/Mac/Sources/Features/Terminal/AgentDrawerComposerView.swift`, `Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonInlineSessionView.swift`, `Desktop/Mac/AdeckKit/Sources/AdeckHUD/Channels/ChannelCoordinator.swift`, `Desktop/Mac/Sources/App/AppDelegate.swift`, `AdeckDaemon/crates/adeck-gateway/src/standalone_api.rs`, `AdeckDaemon/crates/adeck-agent-core/src/argv.rs`, `AdeckDaemon/crates/adeck-daemon-runtime/src/broker.rs`, `Mobile/iOS/AdeckMobile/Features/CodexComposerEngine.swift`, `Mobile/iOS/AdeckMobile/Features/CodexWorkspaceShellView.swift` |
| Context window ring & popover | Shared pure-ring context occupancy indicator (`lastTurnInputTokens / contextWindowLimit`), session token breakdown, copy summary, and capability-gated `/compact` across both standard Agent and Bot composers | `Desktop/Mac/Sources/Features/Terminal/AgentContextRingView.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentTokenUsage.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentModelPricing.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentDrawerComposerView.swift`, `Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonInlineSessionView.swift` |
| Interactive prompts, canonical `pending_question` & Bot attentions | Reduce untruncated pending interactive questions (`ask_question`, `AskUserQuestion`, `AskQuestion`, `request_user_input`, `ask_user`, OpenCode `question`) canonically inside `AdeckDaemon` (`question.rs`, emitted in `agents.detail` & `/v1/agent-core/session/query`), prefer native protocol resolution in `AdeckHUD` (`AppState.answerPendingQuestionForSession`: OpenCode HTTP plugin, Codex app-server JSON-RPC, blocking Claude hook) before verified PTY replay (`AgentTerminalPromptParser` + `AgentSessionActions.submitTerminalQuestionAnswersDetailed` supporting Claude, Antigravity, Codex/TraeCLI, Cursor unnumbered checkboxes, and Gemini with structured `question_terminal_required` fallback guidance when unsupported), render interactive single/multi-select + pure-text + custom reply cards (`CodexPendingQuestionCard`) on iOS, and surface/resolve Bot `open_attentions` (`BotInlineAttentionCard` + `bots.attentions.resolve`) in iOS Bot chats | `AdeckDaemon/crates/adeck-agent-core/src/question.rs`, `AdeckDaemon/crates/adeck-agent-core/src/tools.rs`, `AdeckDaemon/crates/adeck-agent-core/src/drivers/cursor.rs`, `AdeckDaemon/crates/adeck-agent-core/src/session_detail.rs`, `AdeckDaemon/crates/adeck-daemon/src/remote_host.rs`, `Desktop/Mac/Sources/Features/Terminal/AgentDrawerComposerView.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentSessionActions.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentSessionDetail.swift`, `Desktop/Mac/AdeckKit/Sources/AdeckHUD/AppState.swift`, `Desktop/Mac/AdeckKit/Sources/AdeckHUD/Channels/ChannelCoordinator.swift`, `Mobile/iOS/AdeckMobile/Features/AgentExecutionViews.swift`, `Mobile/iOS/AdeckMobile/Features/CodexWorkspaceShellView.swift`, `Mobile/iOS/AdeckMobile/Features/BotChatSheet.swift` |

### 1.7 Resource Directories (Skills / Rules / Memory / Commands / Plugins)
| Element | What it covers | Source locations |
|---|---|---|
| Workspace & global resource globs | Declare where the Agent stores skills, rules, memory, slash commands, and plugins | `Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json`, `Desktop/Mac/Sources/Features/AgenticLauncher/ALSkillCatalog.swift` |

### 1.8 Remote Mobile Control & AdeckDaemon Orchestration
| Element | What it covers | Source locations |
|---|---|---|
| Mobile remote access | Expose live Agent status, messages, approvals, launch/resume (including dedicated iOS historical session browser `RemoteHistoryResumeSheet`, one-tap saved-session resume with `allow_empty_task`, and launch/live thinking depth controls), image send, and full execution detail (`agent_detail_command`) to iOS | `Desktop/Mac/AdeckKit/Sources/AdeckHUD/Channels/ChannelCoordinator.swift`, `Desktop/Mac/Sources/Features/RemoteAccess/RemoteAccessController.swift`, `Desktop/Mac/Sources/Features/RemoteAccess/RemoteAgentDetailService.swift`, `Mobile/iOS/AdeckMobile/Features/RemoteHistoryResumeSheet.swift`, `Mobile/iOS/AdeckMobile/Features/CodexWorkspaceShellView.swift` |
| AdeckDaemon Coordinator & worker dispatch | Declarative non-interactive Coordinator turns, native session `--resume`, structured JSON/JSONL output parsing, headless/tmux worker dispatch, and supplemental **ACP (Agent Client Protocol)** JSON-RPC 2.0 stdio execution with bounded warm process pooling + workspace-scoped `fs/*` & `session/request_permission` handling | `AdeckDaemon/assets/agent-manifest.json`, `AdeckDaemon/crates/adeck-agent-core/src/drivers/acp.rs`, `AdeckDaemon/crates/adeck-daemon-runtime/src/acp_session.rs`, `AdeckDaemon/crates/adeck-daemon-runtime/src/broker.rs`, `AdeckDaemon/crates/adeck-daemon/src/acp_api.rs`, `Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonUsageProfile.swift` |
| AdeckDaemon RuntimeHome credential projection | Project read-only auth/config/rules/skills and scoped hooks into isolated per-session `RuntimeHome` directories (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `CURSOR_CONFIG_DIR`, `GEMINI_CLI_HOME`, `TRAE_HOME`, `XDG_CONFIG_HOME`, etc.) | `AdeckDaemon/assets/remote/adeck-daemon-installer.py` (`_project_isolated_state`) |

---

## 2. Current Support Matrix

Legend: `✅` Supported · `🟡` Partial / fallback · `❌` Not supported yet

| Capability | Claude | Codex | Cursor | TraeCli | Antigravity (`agy`) | Gemini | OpenCode |
|---|:---:|:---:|:---:|:---:|:---:|:---:|:---:|
| Brand icon & mascot | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Process detection & hooks | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Transcript turn-completion check | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ | ❌ |
| Launcher (`ALAgentCatalog`) | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Session resume | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Session fork | ✅ | ✅ | ❌ | ✅ | ❌ | ❌ | ❌ |
| Launch flag preservation / auto-restore | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| History discovery (`SessionProvider`) | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Multi-turn conversation parsing | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| User image attachments in sidebar | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Tool-use cards | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Live task / steps checklist (pinned dock & tool summary) | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Code diff extraction | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Token usage & dashboard | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Subagent tree & watching | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ | ❌ |
| Composer live model switching | ✅ Catalog | ✅ Catalog | 🟡 `/model` | ✅ Catalog | 🟡 `/model` | ❌ | ❌ |
| Composer effort switching | ✅ | ✅ | 🟡 (Launch) | ✅ | 🟡 (iOS ✅ / macOS launch) | ❌ | ❌ |
| Composer mode / permission switching | ✅ | ✅ | ❌ | ✅ | ✅ | ❌ | ❌ |
| Composer skill prefix | `/` | `$` | `/` | `/` | `/` | ❌ | ❌ |
| Composer built-in slash commands (macOS / iOS) | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Resource globs (Skills/Rules/etc.) | ✅ | ✅ | ✅ | ❌ | ✅ | ❌ | ✅ |
| Remote mobile control | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| AdeckDaemon Coordinator & native resume | ✅ | ✅ | ✅ | ✅ | ✅ | 🟡 (stream-json, no resume) | ✅ |
| AdeckDaemon RuntimeHome credential projection | ✅ | ✅ | ✅ | ✅ | 🟡 (uses default CLI auth) | ✅ | ✅ |

> Note: In addition to the 7 primary agents above, Adeck provides **Tier 1 live lifecycle support** (automated hook/plugin installation, real-time Swift & Rust event normalization, process detection, session resume commands, brand icons, and `+ctl hooks status/repair` diagnostics) for:
> - **Hook/plugin-native agents**: **Windsurf (Cascade)** (`~/.codeium/windsurf/hooks.json`, IDE host), **Amp** (`~/.config/amp/plugins/adeck.ts`), **Auggie** (`~/.augment/settings.json`), **Goose** (`~/.agents/plugins/adeck/hooks/hooks.json`), **Crush** (`~/.config/crush/crush.json`), **GitHub Copilot CLI** (`~/.copilot/hooks/adeck.json`), **Factory Droid** (`~/.factory/settings.json`), **Kiro CLI** (`~/.kiro/agents/adeck.json`), **Qwen Code** (`~/.qwen/settings.json`), **Kimi Code** (`~/.kimi/config.toml`), **Pi / Oh My Pi** (`~/.pi/agent/extensions/adeck.ts`, `~/.omp/agent/extensions/adeck.ts`), and **Hermes** (`~/.hermes/config.yaml`).
> - **Process-detection agents**: **Aider** (`aider`, process detection + `aider --restore-chat-history`), **Xcode** (`xcodebuild`), and manual hook support for **Cline**.
> `AdeckDaemon/assets/cli-adapters.toml` additionally declares headless CLI contracts for `copilot`, `hermes`, `codebuddy`, and `qoder` (all using `prompt_mode = "flag"`, `prompt_flag = "-p"` so flags always precede `-p <prompt>`).

### 2.1 Headless & Coordinator CLI Invocation Profile

Every CLI has strict flag-ordering and prompt-quoting invariants in non-interactive mode. Violating these causes silent hangs or immediate exit-code-2 argument errors (for example, placing `--model` after a value-taking `-p`, placing `--sandbox` after `exec resume`, omitting `--trust` / `--skip-git-repo-check`, or passing a dash-prefixed prompt without `--` / `-p=`). Keep `AdeckDaemon/assets/agent-manifest.json`, `AdeckDaemon/assets/cli-adapters.toml`, `Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json` (`cliContract`), and `ALAgentCatalog.swift` / `ALAgentProcess.swift` aligned with this table:

| Agent | Prompt Mode | Dash-Prompt Guard | Required Non-Interactive Flags | Resume Syntax (Headless) | Coordinator Output Format & Session ID Field | RuntimeHome Env |
|---|---|---|---|---|---|---|
| **Claude Code** (`claude`) | `positional` (`-p` is boolean) | `-- <prompt>` | `-p`, `--output-format json\|stream-json` (`--verbose` for `stream-json`) | `--resume <id>` | `claude_json` (`result`, `session_id`) | `CLAUDE_CONFIG_DIR` |
| **Codex** (`codex`) | `positional` | `-- <prompt>` | `exec`, `--json`, `--skip-git-repo-check` (`--sandbox <mode>` MUST precede `resume`) | `exec [opts] resume <id>` | `codex_jsonl` (`item.completed` `agent_message`, `thread_id`) | `CODEX_HOME` |
| **Cursor** (`cursor-agent` / `agent`) | `positional` (`-p` is boolean) | `-- <prompt>` | `-p`, `--output-format json\|stream-json`, `--trust` (prevents untrusted-workspace hang) | `--resume <id>` | `cursor_stream_json` (`tool_call`, `thinking`, `assistant`, `result`, `session_id`) | `CURSOR_CONFIG_DIR` |
| **TraeCli** (`traecli` / `traex`) | `positional` (`-p` is `--profile`, NOT prompt) | `-- <prompt>` | `exec`, `--json`, `--skip-git-repo-check` (`--sandbox <mode>` MUST precede `resume`) | `exec [opts] resume <id>` | `codex_jsonl` (`item.completed` `agent_message`, `thread_id`) | `TRAE_HOME` |
| **Antigravity** (`agy`) | `flag_equals` (`-p=<prompt>`) | `-p=<prompt>` (all flags MUST precede `-p=`) | `--output-format json\|stream-json` | `--resume <id>` | `antigravity_json` (`step_update`, `usage`, `response`, `conversation_id`) | `AGY_HOME` |
| **OpenCode** (`opencode`) | `positional` | `-- <prompt>` | `run`, `--format json` | `--session <id>` | `opencode_jsonl` (`text`, `reasoning`, `tool_use`, `step_finish`, `sessionID`) | `XDG_CONFIG_HOME` |
| **Gemini CLI** (`gemini`) | `flag` (`-p <prompt>`) | flags MUST precede `-p <prompt>` | `--output-format stream-json` | N/A (`supports_resume = false`) | `gemini_stream_json` (`message`, `thought`, `tool_use`, `result`) | `GEMINI_CLI_HOME` |
| **Hermes / CodeBuddy / Qoder** | `flag` (`-p <prompt>`) | flags MUST precede `-p <prompt>` | per-CLI bypass/model flags before `-p` | N/A (`supports_resume = false`) | `plain_text` | `HERMES_HOME` / `CODEBUDDY_CONFIG_DIR` / `QODER_CONFIG_DIR` |
| **Supplemental ACP Agents** (`copilot`, `goose`, `kimi`, `kiro`, `qwen`, + custom via `POST /v1/acp/agents`) | Bidirectional ACP JSON-RPC 2.0 over stdio | N/A (structured JSON-RPC `session/prompt`) | `copilot --acp --stdio`, `goose acp`, `kimi acp`, `kiro-cli acp`, `qwen --acp` (or custom command/args) | Warm pooled process reuse + `session/load` (with `session/new` fallback) | `acp_json_rpc` (`agent_message_chunk`, `agent_thought_chunk`, `tool_call`, `tool_call_update`, `plan`, `usage`, `sessionId`) | `COPILOT_HOME` / `GOOSE_HOME` / `KIMI_HOME` / `KIRO_HOME` / `QWEN_HOME` / custom |

> **Native-first + ACP-supplemental policy**: The 7 primary agents (`claude`, `codex`, `cursor`, `traecli`, `antigravity`, `gemini`, `opencode`) remain on their dedicated native CLI drivers and cannot be shadowed by custom ACP registrations (`POST /v1/acp/agents` rejects native ID collisions). ACP serves as an additional supplemental protocol for native-ACP CLIs and user-registered external ACP executables (`GET`/`POST`/`DELETE /v1/acp/agents`).

---

## 3. Recommended Phased Rollout for New Agents

1. **Tier 1 — Detect, Launch, CLI Contract & Auto-Restore (MVP)**
   - Add entry in `AgentCapabilities.json` (id, display name, color, process tokens, `resumeSessionCommand`, `cliContract`, hook adapter).
   - Add declarative adapter entry in `AdeckDaemon/assets/cli-adapters.toml` (`prompt_mode`, `prompt_flag`, `prompt_separator`, `resume_style`, `headless_args`, `coordinator_args`, `coordinator_output_format`) and RuntimeHome credential projection in `AdeckDaemon/assets/remote/adeck-daemon-installer.py`.
   - Register brand icon (`AgentBrandIcon.swift`), launcher entry (`ALAgentCatalog.swift`), hook installer (`ConfigInstaller.swift`), launch flag extractor (`AgentLaunchFlagsExtractor.swift`), and ID normalization (`SessionSnapshot.swift`, `AdeckDaemonUsageProfile.swift`).
   - Add unit tests in `AdeckDaemon/crates/adeck-daemon-runtime/src/broker.rs` and `Desktop/Mac/Tests/AgenticLauncher/ALAgentTranscriptParserTests.swift` covering `--model`, `--resume`, and dash-prefixed prompts (`--...` / `- ...`).
2. **Tier 2 — History, Right Sidebar Detail & Mobile Detail**
   - Implement `SessionProvider`, `TranscriptParser` (including user image attachments), `AgentToolUseParser`, `AgentTranscriptDiffParser`, `AgentTokenUsage.parse*`, and `AgentLifecyclePolicy` / `TurnCompletion`.
3. **Tier 3 — Full Live Interactive Experience**
   - Add `AgentSubagentSupport` (subagent tree + FSEvents directory watching), `AgentDrawerComposerView` (model catalog/presets, effort, permission/plan modes, skill prefix, compact command), per-agent built-in slash commands (`AgentComposerSlashCommand.defaults(for:)` on macOS + `CodexMobileAgentCapabilities.defaultSlashCommands(for:)` on iOS + `AgentOptimisticTurnReconciler.nonConversationalBareCommands` classification), and `resources` paths in `AgentCapabilities.json`.

---

## 4. Ongoing Encapsulation Completeness Audit

Every supported Agent MUST be audited regularly for encapsulation completeness
across all 8 domains above (not only when an upstream CLI introduces a breaking
change). This audit is enforced by `.agents/skills/daily-health-check/`:

- `.agents/skills/daily-health-check/scripts/collect.sh` emits a deterministic
  `agent_encapsulation_audit` section for every primary Agent (`claude`,
  `codex`, `cursor`, `traecli`, `agy`, `gemini`, `opencode`) and Tier 1 Agent,
  checking registration and parity across `AgentCapabilities.json`,
  `AdeckDaemon/assets/agent-manifest.json`, `AdeckDaemon/assets/cli-adapters.toml`,
  `AgentBrandIcon.swift`, `ConfigInstaller.swift`, `ALAgentCatalog.swift`,
  `AgentSessionSupport.swift`, `AgentDrawerComposerView.swift`,
  `AgentComposerCore.swift`, `CodexComposerEngine.swift`,
  `Testing/pipeline/cases.json`, and the `docs/agent-capabilities.md` matrix.
- During daily health checks (Dimension 3) and the Thursday real-world CLI
  deep dive, compare each upstream CLI's live `--help`, slash command catalog,
  flags, models, effort levels, permission modes, hooks, and fork/resume
  capabilities against Adeck's encapsulation and flag missing or drifted
  surfaces as actionable `P1` (or `P0` if launch/resume/hook parsing breaks).
