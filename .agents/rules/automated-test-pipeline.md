# Automated User-Simulation Test Pipeline & Case Maintenance Rule

Adeck maintains a local, deterministic two-layer automated test pipeline under
`Testing/pipeline/` (`./Testing/pipeline/run.sh`) with a single canonical case
registry at `Testing/pipeline/cases.json`.

**Every feature or bug-fix change in a tracked Agent, Terminal, Composer,
AdeckDaemon/Bots, Sub-Project, or Session Restore area MUST keep
`Testing/pipeline/cases.json` and the matching L1/L2 automated test scenarios up
to date in the SAME commit.**

---

## 1. Single Source of Truth

- **Case Registry**: `Testing/pipeline/cases.json`
- **Sync & Boundary Gates**: `Testing/pipeline/check-case-sync.py` (`S-GATE-CASE-SYNC`), `.agents/scripts/check-rules-sync.py` (`S-GATE-RULE-SYNC`), and `.agents/scripts/check-code-boundaries.py` (`S-GATE-CODE-BOUNDARIES`) — all three run automatically in L1 `--stage fast` and `--diff`
- **Pipeline Harness Unit Tests**: `Testing/pipeline/tests/test_pipeline.py` (runs in L1 `--stage fast`)
- **Mock Agent Harness**: `Testing/pipeline/mock-agents/` (`launcher.c`, `mock_agent_engine.py`, `build-mock-bin.sh`)
- **L1 Headless Unit Suites**: EN/zh-Hans i18n, AdeckKit `swift test`, and focused headless `AdeckTests` (`S-UNIT-AGENT-LIFECYCLE`, `S-UNIT-AGENT-DETAIL-AND-WORKSPACE`, `S-UNIT-ADECK-DAEMON`)
- **L2 Isolated Live-App Scenarios**: `Testing/pipeline/scenarios/agent_e2e.py` (all 7 primary agents, interrupt, allow/deny approval, close/resume, concurrency, runtime controls, `+ctl` config & subproject CRUD)
- **Pipeline Runner**: `./Testing/pipeline/run.sh`

Never maintain parallel, undocumented test lists outside `Testing/pipeline/cases.json`.

---

## 2. Mandatory Update Triggers (Same-Commit Requirement)

Whenever a commit touches any of the following, update the corresponding tests
and `Testing/pipeline/cases.json` **before committing**:

| Change Type | Required Test & Registry Update |
| --- | --- |
| **Add or rename a CLI Agent** (`AgentCapabilities.json`, `ALAgentCatalog.swift`, `cli-adapters.toml`) | 1. Add the agent to `primary_agents` and `S-AGENT-MATRIX.agents` in `cases.json`.<br>2. Add alias/source/resume support in `mock_agent_engine.py`, clone binary name in `build-mock-bin.sh`, and cover headless mode in `Testing/pipeline/tests/test_pipeline.py`.<br>3. Run `./Testing/pipeline/run.sh --stage fast` and `./Testing/pipeline/run.sh --stage agent --agents <new-agent>`. |
| **Change Agent sidebar, detail drawer, composer, diff review, or sub-projects** (`AgentHistorySidebar.swift`, `AgentSessionDetail.swift`, `AgentDrawerComposerView.swift`, `ChangesSidebar*.swift`, `DiffReview*.swift`, `WorkspaceSubProjects*.swift`) | 1. Add or update deterministic headless unit tests in `S-UNIT-AGENT-LIFECYCLE` / `S-UNIT-AGENT-DETAIL-AND-WORKSPACE`.<br>2. Update `S-AGENT-CONTROLS` or `S-CTL-CONFIG-AND-SUBPROJECT` if runtime controls or `+ctl` behavior changed.<br>3. Keep `feature_globs` in `cases.json` accurate. |
| **Change Agent close, hibernation, resume, or session restore** (`SessionPersistence.swift`, `AgentAutoResumeScheduler.swift`, `AgentHibernationController.swift`, `AgentSessionActions.swift`, `UpdateHandoverCoordinator.swift`) | 1. Update focused unit tests in `S-UNIT-AGENT-LIFECYCLE`.<br>2. Keep `S-AGENT-CLOSE-RESTORE` (L2) aligned with the updated resume/non-auto-resume contract. |
| **Change AdeckDaemon notifications, hub status, rail workspace, split layout, or WeChat/channel binding** (`Desktop/Mac/Sources/Features/AdeckDaemon/**`, `AdeckDaemonSplitLayout.swift`) | 1. Add or update unit tests in `S-UNIT-ADECK-DAEMON` (`AdeckDaemonHubStatusTests`, `AdeckDaemonDebugPanelTests`, `AdeckDaemonRailWorkspaceTests`, `AdeckDaemonSplitLayoutTests`, `AdeckDaemonWeChatQRTests`) and `AdeckKit` (`AgentStatusPresentationPolicyTests`). |
| **Change `+ctl`, Settings registry, or HookServer protocol** (`AgentControlServer.swift`, `ctl.zig`, `HookServer.swift`, `HookTransport.swift`, `AdeckSettingsRegistry.swift`) | 1. Update `mock_agent_engine.py` and `Testing/pipeline/tests/test_pipeline.py` if hook envelope or event schemas changed.<br>2. Update affected L2 scenarios in `agent_e2e.py` and `cases.json`. |
| **Fix a user-reported regression bug in Agent/Control/Restore/AdeckDaemon flows** | Add a regression assertion or new `S-<DOMAIN>-<NAME>` scenario covering the exact repro path so the bug cannot recur silently. |

---

## 3. Case Lifecycle: Add, Update, Quarantine, Retire

1. **Adding a Scenario**:
   - Choose an ID matching `S-<DOMAIN>-<NAME>` (e.g. `S-AGENT-FORK`, `S-UNIT-DIFF-REVIEW`).
   - Implement the test in the lowest reliable layer (L1 for headless unit/protocol/harness logic; L2 for isolated live multi-agent & `+ctl` flows).
   - Register it in `Testing/pipeline/cases.json` with accurate `layer`, `runner`, `entry`, `agents`, `feature_globs`, and `description`, and bump `updated_at`.
   - Run `python3 Testing/pipeline/check-case-sync.py` to confirm zero schema, parity, or target errors.
2. **Updating a Scenario**:
   - Update `feature_globs` whenever owning source files move or split.
   - Update `cases.json` `updated_at` whenever scenario coverage changes.
   - Never weaken an assertion or delete a check just to make a failing test pass; fix the underlying product or mock contract bug instead.
3. **Flakiness & Quarantine**:
   - Never use blind `sleep()` when a deterministic signal exists (`events.jsonl`, `+ctl agent list/read`, file or socket readiness).
   - If an L2 scenario becomes flaky, fix the synchronization first; if temporary quarantine is unavoidable, document the root cause and tracking issue in `cases.json` and resolve it before the next Release.
4. **Retiring a Scenario**:
   - Only remove a scenario when the corresponding product feature is intentionally removed. Delete both the test code and its `cases.json` entry in the same commit.

---

## 4. Automated Enforcement & Required Local Verification

1. **Case-Sync Gate (Always runs in L1)**:
   ```bash
   python3 Testing/pipeline/check-case-sync.py
   ```
   Fails immediately if any `cliContract` agent in `AgentCapabilities.json` is missing from `cases.json` or the Mock Agent harness, or if any scenario points to a missing test target or unregistered L2 dispatcher.
2. **Diff-Impact Check (Run before committing any Agent/Control/AdeckDaemon/Restore change)**:
   ```bash
   ./Testing/pipeline/run.sh --diff origin/main
   # Strict mode (non-zero exit if tracked feature files changed with no test update):
   ./Testing/pipeline/run.sh --diff origin/main --strict-sync
   ```
   Prints every scenario whose `feature_globs` match your modified files and outputs the exact `./Testing/pipeline/run.sh --scenario ...` command to run.
3. **Local Verification Cadence**:
   - **After ordinary code changes (zero focus steal, headless)**: `./Testing/pipeline/run.sh --stage fast`.
   - **After Agent/Hook/`+ctl`/Restore changes**: `./Testing/pipeline/run.sh --stage agent` (or impacted `--scenario ...`).
   - **Before local Release upgrade (`upgrade_local_release.sh`)**: `./Testing/pipeline/run.sh --stage all` (L1 + L2 against a fresh Debug `out/mac/Adeck.app`).
