# Single Source of Truth for Metrics and Shared State

Whenever the same metric, resource measurement, or live domain state is displayed across multiple UI surfaces (titlebar capsules, popovers, sidebars, hover detail cards, Tab Overview overlays, tooltips, AdeckHUD, settings, or remote clients), every surface MUST share **one canonical data source** and **one calculation methodology**.

## Core Architectural Principles

1. **One Canonical Data Source per Domain**
   - Never introduce a second independent sampler, poller, process-tree walker, or aggregation pipeline for a secondary view (such as a hover card, overview card, badge, or tooltip).
   - Secondary surfaces must subscribe to or project directly from the canonical store's published snapshot so all views observe the exact same point-in-time values.

2. **One Calculation Methodology (Consistent Definitions & Conservation)**
   - Every view displaying the same concept (memory footprint, CPU%, active process count, token count, quota %, session state) must compute it through the same builder and read the same snapshot fields.
   - Whenever a calculation definition evolves (for example, attributing per-tab GPU and terminal scrollback buffers while deducting them from the host main process, or adding `surfaceID`-based Agent matching and disjoint PID partitioning), update the single canonical builder once so all UI surfaces stay in lockstep automatically.
   - Enforce global invariants (disjoint partitioning, total conservation, foreign-instance exclusion, PID-reuse guards) inside the canonical builder and verify them with unit tests.

3. **Demand-Driven Shared Sampling & Bounded Resource Usage**
   - Instead of running per-view timers, register live UI demand on the shared monitor (for example, `GlobalResourceMonitor.setConsumer(_:mode:)`).
   - Keep idle background sampling lightweight (long interval, summary-only), elevate cadence/detail only while at least one live consumer is attached, coalesce overlapping explicit refreshes to at most one pending follow-up pass, and drop back to idle immediately when all consumers detach.

4. **Reactive Snapshot Consistency**
   - When observing Swift `@Published` snapshots via Combine (`$snapshot.sink { newSnapshot in ... }`), always consume the emitted `newSnapshot` parameter rather than re-reading `monitor.snapshot`, because `@Published` emits during `willSet` before the stored property updates.
   - Formatters may adapt visual density to fit constrained slots (for example, compact titlebar `1.2G` vs detail `1.20 GB`, or table `<1%` vs pill `0.4%`), but must always preserve the same underlying value, unit base (e.g., base-1024 MiB/GiB for memory), and semantics.

## Canonical Sources in Adeck

| Domain | Canonical Source of Truth | Consumers |
| --- | --- | --- |
| App / Agent / Tab CPU, Memory & Process Count | `GlobalStatusStore.shared.resourceMonitor` (`GlobalResourceMonitor` + `GlobalResourceTreeBuilder` + `GlobalResourceSnapshot`) | Titlebar capsule, Global Status Resources panel, left-rail tab hover detail card, Tab Overview overlays, native tab tooltips |
| Agent Quota & Keep Awake | `GlobalStatusStore.shared` & `KeepAwakeController` | Titlebar capsule, Global Status Quota tab, Keep Awake menu |
| Local Token Usage & Cost | `TokenUsageAggregator` & `AgentTokenLedger` (with Bot session usage sourced from `adeck-daemon` `GET/POST /v1/agent-core/usage/bot-sessions`, never direct SQLite reads) | Token Usage views, Global Status local quota fallbacks |
| Live Agent Session State | `AdeckHUDManager.shared` (`AdeckHUD` / `AdeckCore`) | AdeckHUD notch, sidebar badges, Agent Status cards, Global Status attribution |
| Adeck Cloud Project Whitelist & Sync Status | `adeck-daemon` `CloudSyncManager` (`/v1/cloud/status`, `/v1/cloud/projects`, `/v1/cloud/whitelist`, SSE `cloud.sync_state`) mirrored via `PersonalAIVaultService.shared` (gated behind `ExperimentalFeaturesSettings.personalAIVaultEnabled`, suspending daemon auto-sync and hiding titlebar UI when off) | Main terminal top-right `VaultSyncTitlebarButton` & `VaultSyncPanel`, `PersonalAIVaultView`, `AdeckDaemonSettingsView`, and `adeck-daemon cloud` CLI |

## Checklist Before Adding or Changing Any Metric

1. Search for an existing canonical monitor/store for that domain; extend it rather than building a parallel sampler.
2. When changing any calculation rule or attribution logic, verify every UI surface projects from the updated canonical snapshot and delete obsolete duplicate samplers.
3. Add or update unit tests proving parity between global summary rows and per-item detail projections, plus consumer attach/detach lifecycle cleanup.
