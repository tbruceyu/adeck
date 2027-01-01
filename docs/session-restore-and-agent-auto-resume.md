<p align="left">
  <a href="../README.md">← Adeck README</a> · <a href="../README.zh-CN.md">简体中文</a> · <a href="./agent-capabilities.md">Agent Capabilities</a>
</p>

# Session Restore & Agent Auto-Resume Specification

This document specifies when Adeck restores terminal sessions and when it is
allowed to **automatically resume** previously running CLI Coding Agents.

> **Core Invariant:** Automatic Agent resume (`AgentAutoResumeScheduler` command
> injection and eager background tab materialization) MUST ONLY run for **app
> upgrade relaunches** (Sparkle update or local Release upgrade) and **explicit
> idle-hibernated tab wake-ups**. Closing a terminal window, quitting Adeck
> normally, crashing/force-quitting, switching language, or reopening from the
> Dock MUST NEVER automatically launch or resume an Agent.

---

## 1. Scenario Decision Matrix

| Scenario | Trigger / Signal | Restore Windows & Scrollback | Eagerly Materialize Background Live-Agent Tabs | Auto-Resume Coding Agent (`AgentAutoResumeScheduler`) | Manual Resume UX (`↪ resume:` + Quick Recall + Context Menu) |
| --- | --- | :---: | :---: | :---: | :---: |
| **Sparkle upgrade relaunch** | `relaunch-handover.json` with `reason = sparkle_update` (within 15 min TTL) | Forced one-shot (`forceRestoreOnNextLaunch = true`) | Yes (up to 12 tabs, staggered) | **Yes** (if `wasAgentRunningAtSave == true` and safety guards pass) | Preserved |
| **Local Release upgrade relaunch** | `relaunch-intent.json` → `relaunch-handover.json` with `reason = local_release_relaunch` (within 15 min TTL) | Forced one-shot (`forceRestoreOnNextLaunch = true`) | Yes (up to 12 tabs, staggered) | **Yes** (if `wasAgentRunningAtSave == true` and safety guards pass) | Preserved |
| **Wake hibernated tab** | User selects or wakes a tab put to sleep by `AgentHibernationController` (`hibernateForMemorySavings()`) | Restores hibernated payload in place | N/A (wakes on demand) | **Yes** (explicitly passes `allowAutoResumeAgents: true`) | Preserved |
| **Language-change restart** | `relaunch-handover.json` with `reason = language_change` | Forced one-shot (`forceRestoreOnNextLaunch = true`) | **No** (background tabs stay lazy) | **No** (`isUpgradeRelaunch == false`) | Preserved |
| **Close terminal window / Close All Windows, then reopen (Dock click or Menu Bar "Open Terminal")** | `SessionPersistence.performWindowClose` → `applicationShouldHandleReopen` / `presentPreferredTerminal` | Follows `session-restore` & `window-save-state` | **No** (background tabs stay lazy) | **No** (`allowAutoResumeAgents: false`) | Preserved |
| **Normal app quit (`⌘Q`) & relaunch** | `terminationReason == .normalQuit` (clears any stale `relaunch-handover.json`) | Follows `session-restore` & `window-save-state` | **No** (background tabs stay lazy) | **No** (`allowAutoResumeAgents: false`) | Preserved |
| **Crash / force-quit & relaunch** | Autosaved `session-state.json`, no upgrade handover file | Follows `session-restore` & `window-save-state` | **No** (background tabs stay lazy) | **No** (`allowAutoResumeAgents: false`) | Preserved |
| **Undo Close Window / Tab (`⌘Z`)** | `TerminalController.restore(_:from:activate:)` | Restores closed window/tab | **No** | **No** (`allowAutoResumeAgents: false`) | Preserved |
| **Launch at login (background-only)** | `SMAppService.mainApp` (`keyAELaunchedAsLogInItem` / `keyAELaunchedAsServiceItem` / login session restore) | **No** (stays in accessory mode; only AdeckDaemon, AgenticLauncher, and status-bar/channel services start) | **No** | **No** | Preserved for later reopen |
| **Wake from background login mode (Dock / Spotlight / Menu Bar "Open Terminal")** | `applicationShouldHandleReopen` or `presentPreferredTerminal` (`StatusItemController` / Agent Status empty state) → `restorePersistedSessionOrCreateWindow()` | Follows `session-restore` & `window-save-state` | **No** (background tabs stay lazy) | **No** (`allowAutoResumeAgents: false`) | Preserved |
| **Post-upgrade later close & Dock reopen (same app run)** | Upgrade happened at launch, then user later closes windows and clicks Dock icon | Follows `session-restore` & `window-save-state` | **No** | **No** (auto-resume permission is scoped per restore call, never global) | Preserved |

---

## 2. Lifecycle & Data Flow Invariants

### 2.1 Relaunch Reason Classification (`UpdateHandoverCoordinator`)

`RelaunchHandoverMetadata.Reason` separates **forced session restore** from
**automatic Agent resume**:

- `isPlannedUpdateRelaunch` (`forceRestoreOnNextLaunch`): `true` for
  `.sparkleUpdate`, `.localReleaseRelaunch`, and `.languageChange`; `false` for
  `.normalQuit`.
- `isUpgradeRelaunch`: `true` **only** for `.sparkleUpdate` and
  `.localReleaseRelaunch`; `false` for `.languageChange` and `.normalQuit`.

On shutdown (`AppDelegate.applicationWillTerminate`):
- When `forceRestoreOnNextLaunch == true`, Adeck writes
  `relaunch-handover.json` atomically with `reason`, timestamp, and active work
  counts, and keeps the local `adeck-daemon` running across the planned app
  restart for zero-downtime handover / SHA-256 drain.
- Otherwise (normal quit), Adeck calls
  `UpdateHandoverCoordinator.shared.clearRelaunchMetadata()` so no stale
  handover file can leak into a future launch, and calls
  `AdeckDaemonSupervisor.shared.terminateLocalDaemonForAppExit()` to shut down
  the app's local `adeck-daemon` background process cleanly (respecting
  Debug/Release channel isolation and external LaunchAgent installations).

On startup (`AppDelegate.applicationDidFinishLaunching`):
- `UpdateHandoverCoordinator.shared.consumeRelaunchMetadata()` reads and
  immediately deletes `relaunch-handover.json` (single-use consumption) and
  rejects any handover older than `handoverForceRestoreTTL` (15 minutes).
- `allowAutoResumeAgents` is `launchHandover?.reason.isUpgradeRelaunch == true`.
- Login-item launches are detected in `applicationDidFinishLaunching` (where
  AppKit has populated `NSAppleEventManager.shared().currentAppleEvent`) and
  stay in background-only accessory mode without restoring or creating terminal
  windows until the user explicitly opens the terminal app.

### 2.2 Per-Restore Permission Scoping (Never Global State)

Automatic resume permission MUST be passed explicitly down the restoration call
chain rather than read from a process-global flag:

1. `AppDelegate.applicationDidFinishLaunching` passes
   `allowAutoResumeAgents: allowAutoResumeAgents` to
   `SessionPersistence.restore(_:allowAutoResumeAgents:)` on foreground
   launches (and skips restoration on background login-item launches).
2. `AppDelegate.applicationShouldHandleReopen` and
   `AppDelegate.presentPreferredTerminal` (triggered by the menu-bar
   "Open Terminal" menu item and Agent Status empty-state button) route through
   `AppDelegate.restorePersistedSessionOrCreateWindow()`, which calls
   `SessionPersistence.restore(ghostty)` with the default
   `allowAutoResumeAgents: false`. While `SessionPersistence.hasPendingRestore`
   is `true`, `SessionPersistence.save(...)` refuses to overwrite the on-disk
   snapshot before deferred windows finish assembling.
3. `SessionPersistence.restoreWindows` passes `allowAutoResumeAgents` into each
   tab's `TerminalController.configurePendingRestoration(_:cachedTitle:allowAutoResumeAgents:)`.
4. `TerminalController` stores `pendingRestorationAllowsAutoResumeAgents`,
   passes `allowAutoResume` into
   `Ghostty.SurfaceView(_:restoring:allowAutoResume:)` during foreground or
   background materialization, and resets it to `false` once materialized or
   closed.
5. `TerminalController.hibernateForMemorySavings()` is the sole non-upgrade
   caller that explicitly passes `allowAutoResumeAgents: true` so waking an
   idle-hibernated Agent tab resumes seamlessly.

### 2.3 Stripping Stale `wasAgentRunningAtSave` on Non-Upgrade Restores

When `TerminalController.configurePendingRestoration` receives
`allowAutoResumeAgents == false`, it strips `wasAgentRunningAtSave` from every
pane in the deferred tab payload via
`SessionPersistence.PersistedTabState.clearingLiveRunningAgentFlags()` while
preserving manual resume fields (`resumeAgentID`, `resumeSessionID`,
`resumeLaunchArguments`, `resumeExecutableOverride`, `resumePermissionMode`).

Why this is required:
- Prevents an unselected background tab from a previous close/quit from
  carrying a stale `wasAgentRunningAtSave: true` forward into a later app
  upgrade and falsely auto-resuming an Agent that was never running before the
  upgrade.

### 2.4 Background Tab Materialization Policy

In `SessionPersistence.restoreWindows`:
- Unselected background tabs stay deferred (zero PTYs, zero shell processes)
  until selected.
- Eager staggered background materialization (capped at 12 tabs) runs **only**
  when all three hold:
  1. `allowAutoResumeAgents == true` (upgrade relaunch),
  2. `RecoveryCrashLoopGuard.shared.isAutoResumeAgentsEnabled == true`, and
  3. `RecoveryCrashLoopGuard.shared.allowAutoContinue == true`.

### 2.5 Surface Auto-Resume Gate & Non-Upgrade Manual UX

In `Ghostty.SurfaceView.shouldAutoResumeRestoredAgent(...)`, all five conditions
must be `true` to arm `AgentAutoResumeScheduler` and set
`ADECK_AUTO_RESUME_CMD`:

1. `hasRestoredSession` (`TerminalRestoredAgentSession` built a valid resume command),
   which MUST reject internal synthetic routing keys (`osc7501:`, `live-surface:`,
   `live:`, `codexapp:`) via `SessionSnapshot.isSyntheticSessionId(_:)` — enforced
   at `RestoredAgentSession.init?`, `TerminalRestoredAgentSession.init?`, and
   `AgentResumeCommand` so no synthetic key can ever leak into `--resume`,
   `--fork`, launch profiles, handover counts, or hibernation eligibility.
2. `wasAgentRunningAtSave` (foreground Agent was live at snapshot time),
3. `allowAutoResume` (explicitly granted by an upgrade relaunch or hibernation wake),
4. `RecoveryCrashLoopGuard.shared.isAutoResumeAgentsEnabled`, and
5. `RecoveryCrashLoopGuard.shared.allowAutoContinue` (not tripped by repeated startup crashes).

When auto-resume is **not** active (`shouldAutoResume == false`), a restored tab
with saved Agent metadata MUST still provide non-intrusive manual recovery:
- Replays saved VT scrollback with the static `↪ resume: <command>` banner
  (instead of `↪ auto-resuming: <command>`),
- Arms `RestoredResumeQuickRecall` so pressing `↑` / `Ctrl+P` on an empty shell
  prompt can optionally stage the resume command,
- Exposes **Resume Last Session** in the tab context menu when the shell is
  idle.

When auto-resume **is** active (`shouldAutoResume == true`):
- Waits for `AppLaunchReadinessGate` and the shell's first empty prompt (with a
  safe plain-shell fallback timeout),
- Cancels immediately if the user types or pastes ahead (`cancelForUserInput()`),
- Suppresses the injected command from shell history and app command history.

### 2.6 Honest Pre-Upgrade Capability Inspection & `adeck-daemon` Zero-Downtime / Drain Policy

Before presenting restart notices in Update dialogs (`UpdateHandoverCoordinator`),
Adeck inspects actual recoverability rather than blindly counting live processes:

- **Terminal Coding Agents** are classified into three buckets using the same
  prerequisites as `SurfaceView.shouldAutoResumeRestoredAgent` +
  `TerminalRestoredAgentSession`:
  1. **Idle & auto-resumable**: valid `sessionID`, CLI `resumeSessionCommand`,
     auto-resume enabled, crash-loop guard clear -> reopens session after restart.
  2. **Busy / in-flight & resumable**: warns honestly that restart interrupts
     the current turn and only reopens session history via `--resume` (in-flight
     turns do **not** auto-continue).
  3. **Manual-only**: warns honestly why auto-resume will not run (Setting
     disabled, crash-loop guard active, unsupported CLI, or missing `sessionID`).
- **Bot / `adeck-daemon` Tasks**:
  - Pre-upgrade totals include live `adeck-daemon` `/v1/health` counts
    (`active_coordinator_turns` + `active_dispatches`, covering Mac, Feishu,
    WeChat, Cron, and CLI Bot sessions) in addition to Mac UI state.
  - Streaming Mac Bot turns pass `detach_on_disconnect: true` so quitting the
    macOS app for an upgrade does not abort an executing turn inside
    `adeck-daemon` (explicit user Stop calls `POST /v1/sessions/{id}/turns/stop`).
  - On startup after an upgrade, `AdeckDaemonSupervisor` compares the running
    daemon's `binary_sha256` (from `/v1/health`) against the bundled
    `adeck-daemon` SHA-256:
    - **Identical SHA-256**: skips restart completely (zero interruption even
      when repackaging updated file mtime).
    - **Upgraded SHA-256 + active Bot work > 0**: adopts the running daemon and
      defers restart until `active_coordinator_turns + active_dispatches == 0`
      (draining gracefully, with an explicit **Restart Now** override in UI).
    - **Upgraded SHA-256 + idle**: restarts immediately into the new binary.
  - **Interrupted Bot Turn Recovery**: if `adeck-daemon` is restarted or crashes
    mid-turn, `ExecutionBroker.reconcile_interrupted_coordinator_turns()`
    persists a single terminal `turn.stopped` event (preventing duplicate alerts
    on later restarts), emits `turn.interrupted_by_restart`, notifies enabled
    Feishu/WeChat channels with `/continue`, and surfaces an explicit
    **Continue / Dismiss** banner in the Mac Bot UI.

---

## 3. Source-of-Truth Implementation & Tests

| Responsibility | Files |
| --- | --- |
| Upgrade handover metadata & honest capability/Bot classification | `Desktop/Mac/Sources/Features/Update/UpdateHandoverCoordinator.swift` |
| Crash-loop guard & auto-resume preference | `Desktop/Mac/Sources/Features/Update/RecoveryCrashLoopGuard.swift` |
| `adeck-daemon` SHA-256 fingerprint, deferred drain & interrupted Bot recovery | `Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonSupervisor.swift`, `Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonStore.swift`, `AdeckDaemon/crates/adeck-daemon/src/api.rs`, `AdeckDaemon/crates/adeck-daemon-runtime/src/broker.rs`, `AdeckDaemon/crates/adeck-daemon/src/channels/mod.rs` |
| Launch/reopen/termination wiring | `Desktop/Mac/Sources/App/AppDelegate.swift` |
| Snapshot persistence, flag stripping, background materialization | `Desktop/Mac/Sources/Features/Terminal/SessionPersistence.swift` |
| Deferred tab restoration & hibernation wake | `Desktop/Mac/Sources/Features/Terminal/TerminalController.swift` |
| Surface restore decision, banner, and quick recall | `Desktop/Mac/Sources/Ghostty/Surface View/SurfaceView_AppKit.swift` |
| Prompt-aware command injection & type-ahead cancellation | `Desktop/Mac/Sources/Features/Terminal/AgentAutoResumeScheduler.swift` |
| Unit tests | `Desktop/Mac/Tests/Update/UpdateHandoverCoordinatorTests.swift`, `Desktop/Mac/Tests/AdeckDaemon/AdeckDaemonHubStatusTests.swift`, `Desktop/Mac/Tests/Terminal/TerminalRestorationPreparationTests.swift`, `Desktop/Mac/Tests/Terminal/AgentAutoResumeSchedulerTests.swift` |
