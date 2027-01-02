# Adeck Rules

These files are the repository-wide source of truth for implementation and
deployment decisions. More specific `AGENTS.md` files still apply inside each
subproject.

- `development.md` covers ownership, localization, secrets, validation, and
  generated files.
- `desktop-app.md` covers the macOS app build wrapper, repository-root
  `out/mac/` artifact location, Release gating, localization, and desktop UI
  behavior rules.
- `remote-access.md` defines the cross-project remote terminal contract.
- `deployment.md` defines deploy targets, macOS local release/publication,
  production topology, and safeguards.

When rules conflict, use the most specific applicable rule. Never weaken an
authentication, ownership, or transport invariant in one client to work around
a mismatch in another component; update the shared contract instead.

## Canonical Rule Index

<!-- BEGIN:AUTO-RULES-INDEX -->
<!-- Auto-generated from `.agents/rules/registry.json` via `python3 .agents/scripts/check-rules-sync.py --sync-index`. Do not edit this block manually. -->

### Repository Rules (`Rules/`)

| ID | Rule | File | Primary Update Triggers |
| --- | --- | --- | --- |
| `R-DEVELOPMENT` | Monorepo Development & Change Discipline | `Rules/development.md` | Subproject ownership boundaries, Rust/Swift modularization limits, or cross-project contract rules change; Validation commands, performance discipline, or commit/push workflow changes |
| `R-DESKTOP-APP` | macOS Desktop Build, Release & Architecture Rules | `Rules/desktop-app.md` | macOS build wrapper, Zig/SDK pinning, or out/mac/Adeck.app delivery contract changes; Release signing identity, local Sparkle upgrade flow, or AdeckDaemon protocol boundary changes |
| `R-REMOTE-ACCESS` | Cross-Project Remote Terminal Contract | `Rules/remote-access.md` | Remote-access HTTP/WebSocket/WebRTC signaling, E2EE, auth, or frame contracts change; Client-server ownership or session-routing invariants change |
| `R-DEPLOYMENT` | Deployment Targets, Release & Publication Safeguards | `Rules/deployment.md` | Deploy targets, server topology, notarization/stapling, or Sparkle appcast release steps change |

### Governance & Automation (`.agents/rules/`)

| ID | Rule | File | Primary Update Triggers |
| --- | --- | --- | --- |
| `R-RULE-MAINTENANCE` | Automatic Rule Maintenance & Post-Change Sync | `.agents/rules/rule-maintenance-and-auto-sync.md` | A rule file is added, renamed, removed, or re-scoped; Rule-sync script flags, registry schema, or post-change sync workflow changes |
| `R-TEST-PIPELINE` | Automated Test Pipeline & Case Maintenance | `.agents/rules/automated-test-pipeline.md` | Test pipeline stages, L1/L2 runners, mock agent engine, or cases.json schema change; Tracked feature areas or pre-commit verification commands change |
| `R-OPEN-SOURCE-SANITIZATION` | Open-Source Privacy, Secret Hygiene & Sanitization | `.agents/rules/open-source-sanitization.md` | Ignored secret/local file patterns, placeholder allowlists, or check-sensitive-leaks.py rules change |

### Desktop UI & Interaction Rules (`.agents/rules/`)

| ID | Rule | File | Primary Update Triggers |
| --- | --- | --- | --- |
| `R-INTERACTIONS` | Complete Feature Interactions, Shortcut Hints & Title Disambiguation | `.agents/rules/complete-feature-interactions.md` | A new UI surface, toolbar action, context menu pattern, or picker interaction standard is introduced; Keyboard shortcut tooltip formatting (`ShortcutTooltipFormatter`) or session title sanitization (`AgentSessionTitleStore`) rules evolve; Terminal table detection, double/triple-click selection, or table context menu copy semantics change |
| `R-DESKTOP-PARADIGM` | macOS Desktop Interaction Paradigm | `.agents/rules/desktop-interaction-paradigm.md` | Native macOS window archetypes, titlebar chrome, focus acquisition/restoration, or shortcut hint standards change |
| `R-WINDOW-SCOPE` | Window Ownership Scope & Tab Layering | `.agents/rules/window-scope-and-tab-layering.md` | App-wide vs single-tab window attachment, floating level yielding, or full-screen Space behavior changes |
| `R-WINDOW-THEME` | Adaptive Window & Surface Theme Support | `.agents/rules/window-theme-support.md` | Theme propagation, light/dark adaptive palette tokens, or search-input auto-focus mechanisms change |
| `R-BRAND-HIGHLIGHT` | Canonical Crisp Sky-Cyan Brand Highlight Color (AdeckHighlight) | `.agents/rules/brand-highlight-color.md` | Canonical brand highlight sRGB/hex tokens, AdeckHighlight API, or cross-surface accent palettes change; Highlight contrast requirements or carve-out rules evolve across macOS, iOS, Winc, or Web |
| `R-WINC-RENDERING` | Winc Embedded Engine for Text, Code, Diff & Markdown Rendering | `.agents/rules/winc-text-rendering.md` | Winc embed C-ABI/FFI surface, WincEditorView/WincEditorController usage, or supported preview/diff/merge modes change |
| `R-SECONDARY-ESCAPE` | Layered Escape Dismissal for Secondary Windows & Panels | `.agents/rules/secondary-window-escape.md` | Layered Escape dismissal precedence or terminal Escape passthrough contracts change |
| `R-SELECTABLE-COPY` | Selectable Text Cmd+C Copy Fidelity | `.agents/rules/selectable-text-copy.md` | StandardTextEditingShortcuts routing or Edit menu text-input shortcut synchronization changes |
| `R-LOCALIZATION` | English & Simplified Chinese Localization Discipline | `.agents/rules/localize-all-strings.md` | New localization catalogs, terminology conventions, or check-localizations.sh rules are added |
| `R-DESIGN-SYSTEM` | Adeck Visual Design System & Native UI Craft | `docs/DESIGN.md` | Visual design tokens, spatial rhythm, concentric corner radii, Liquid Glass usage boundaries, or motion physics guidelines evolve |

### Architecture & Data Rules (`.agents/rules/`)

| ID | Rule | File | Primary Update Triggers |
| --- | --- | --- | --- |
| `R-DAEMON-AGENT-SOURCE` | AdeckDaemon Sole Agent Session & Protocol Source (Red Line) | `.agents/rules/adeck-daemon-sole-agent-source.md` | Agent session discovery, resume/PID identity resolution, transcript location, or transcript/turn/tool/diff parsing ownership changes; A new Agent detail, session list, or transcript endpoint is added or migrated from upper layers down into adeck-daemon / adeck-agent-core |
| `R-BOT-HISTORY-ISOLATION` | Bot Execution Isolation from Interactive Agent History Sessions | `.agents/rules/bot-execution-history-isolation.md` | Bot Coordinator prompt preambles, managed daemon directories, or state.db Bot CLI session tracking columns change; A new CLI Agent history/session listing endpoint, cache, sidebar, resume picker, or remote scan path is added across AdeckDaemon, macOS, iOS, or Web |
| `R-CONCURRENCY-LOGGING` | Concurrency, Main-Thread Responsiveness & Logging Discipline | `.agents/rules/concurrency-and-logging.md` | Main-thread sync transport guardrails, DispatchSemaphore ban, OSLog/tracing logging discipline, or code-boundary static gate baseline changes |
| `R-METRICS-SSOT` | Single Source of Truth for Shared Metrics & Live State | `.agents/rules/single-source-of-truth-metrics.md` | A new shared metric domain or canonical store/aggregator is introduced or moved; Resource, token, quota, or session-count calculation methodology changes |
| `R-CLI-SETTINGS` | CLI-Configurable Settings Registry Parity | `.agents/rules/cli-configurable-settings.md` | Setting registration conventions, SettingEffectTiming semantics, or `adeck +ctl config` contract changes |
| `R-AGENT-INPUT` | Agent Input Immediate Optimistic Send & Non-Blocking Delivery | `.agents/rules/agent-input-optimistic-send.md` | Any user input surface (new-session launch, follow-up, steer, Bot chat, or future composer) submit flow, optimistic message reconciliation, draft restoration, or force-steer delivery contract changes |
| `R-RUST-FFI-SAFETY` | Rust & C-FFI Safety Standards | `.agents/rules/rust-ffi-safety.md` | Rust unsafe/FFI invariants, error-handling policies, Tokio resource limits, or Clippy CI gates change |
| `R-SWIFT-CONCURRENCY` | Swift 6 Concurrency, Memory & Safety Standards | `.agents/rules/swift-concurrency-safety.md` | Swift 6 strict concurrency boundaries, Task lifecycle cancellation, Keychain secret handling, or SwiftUI memory reclamation standards change |

### Mobile Verification Rules (`.agents/rules/`)

| ID | Rule | File | Primary Update Triggers |
| --- | --- | --- | --- |
| `R-IOS-ISOLATED` | Isolated iOS Build & Runtime Verification | `.agents/rules/ios-isolated-verification.md` | Isolated iOS simulator build, unit test, or Mac-paired remote verification workflow changes |

### Living Architecture Contracts (`docs/`)

| ID | Rule | File | Primary Update Triggers |
| --- | --- | --- | --- |
| `R-AGENT-CAPABILITIES` | CLI Agent Capabilities Matrix & Onboarding Checklist | `docs/agent-capabilities.md` | A CLI Agent is added, renamed, or gains/changes model catalog, effort, permission mode, built-in slash commands, composer parity, transcript parsing, or lifecycle capabilities |
| `R-SESSION-RESTORE` | Session Restoration & Upgrade-Only Agent Auto-Resume Contract | `docs/session-restore-and-agent-auto-resume.md` | Session restore eligibility, upgrade handover markers, hibernated tab wake-up, or non-auto-resume invariants change |

<!-- END:AUTO-RULES-INDEX -->
