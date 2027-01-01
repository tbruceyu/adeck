# Development Rules

## Repository ownership

- `Desktop/` owns the desktop applications (`Desktop/Mac/Adeck.xcodeproj`),
  embedded Winc bridge (`Desktop/Vendor/winc-embed/`), and vendored desktop engines
  (`Desktop/Vendor/ghostty/` and `Desktop/Vendor/winc/`).
- `AdeckDaemon/` owns the headless Rust daemon, agent-core engine, protocol
  crates, and WebSocket gateway (`adeck-gateway`), and is the **sole** allowed
  layer for CLI Agent session discovery, identity resolution, and transcript
  parsing (upper layers in `Desktop/`, `Mobile/iOS/`, `Web/`, and `Server/` are
  strictly forbidden from parsing or reverse-resolving Agent sessions; follow
  `AdeckDaemon/AGENTS.md` and `.agents/rules/adeck-daemon-sole-agent-source.md`).
- `Mobile/iOS/` owns the remote-control user experience and terminal rendering.
- Cloud services (`Server/`, `Web/`, `Website/`) and non-open-source Adeck Cloud
  client extensions (`Client/rust/`, `Client/swift/` — Cloud login, sync v2,
  upload, E2EE Secrets Vault, and Cloud UI panels) live in the separate private
  repository `tbruceyu/adeck-cloud` (optionally checked out locally under the
  gitignored `Private/Cloud/` directory). Public crates, `AdeckKit`, and
  `Mobile/iOS/` (`Packages/AdeckMobileCloudBridge`) MUST NEVER hard-reference
  `Private/` paths in committed Xcode projects: use the open-source
  `CloudExtension` (Rust), `CloudExtensionProvider` / `CloudAccountExtensionService`
  (macOS Swift), and `MobileCloudAccountService` (iOS Swift) SPIs with
  compile-time optional detection (override via `ADECK_OPEN_SOURCE_BUILD=1` to
  verify pure open-source builds).
- Share behavior through the documented HTTP, WebSocket, signaling, and frame
  contracts. Do not import source code across subprojects.

## Change discipline

- Keep changes within the requested feature and preserve unrelated worktree
  changes. Stage explicit files; never use `git add .` or `git add -A` in a
  dirty worktree.
- All commits in this repository must use a project-local `.gitconfig` at the
  repository root (gitignored; copy from `.gitconfig.example`) and must never
  fall back to system or global Git `user.name` / `user.email`. In a fresh
  clone, create `.gitconfig` with your own `[user]` `name` and `email`, run
  `.agents/scripts/check-git-identity.sh --init` to block global identity
  fallback and link `include.path = ../.gitconfig`, and run
  `.agents/scripts/check-git-identity.sh` before committing (never override
  global `core.hookspath`).
- Write code comments in English. Translate a touched Chinese code comment into
  English.
- Keep all user-visible copy localized in English and Simplified Chinese,
  following `.agents/rules/localize-all-strings.md` for domain terminology,
  context-checked translation quality, and compact UI length discipline.
- Keep credentials, real personal names, real/personal device names or hardware
  UDIDs (e.g. personal iPhone/iPad/MacBook names), phone numbers, personal
  data, and employer/internal environment details out of Git. Store
  machine-local overrides in gitignored local config files (such as
  `Mobile/iOS/Config/LocalDevice.env`, `Mobile/iOS/Config/LocalSigning.xcconfig`,
  `.adeck/`, and `.gitconfig`) with committed `.example` templates, use
  synthetic placeholders (`My iPhone`, `MacBook Pro`, `devbox`, `dev.user`,
  `alice`, `/Users/dev`) in all scripts/tests/fixtures/docs, keep secrets in
  environment variables or platform secure storage, and run
  `python3 .agents/scripts/check-sensitive-leaks.py` before committing. Follow
  `.agents/rules/open-source-sanitization.md`.
- Keep `Mobile/iOS/project.yml` and the generated iOS Xcode project
  synchronized.
- Evaluate performance impact before implementing any feature or architectural
  change. Explicitly assess memory footprint (heap, GPU/`IOSurface`, caches,
  per-tab multipliers), CPU/wakeups (timers, display links, background polling),
  view-hierarchy/layout cost, and resource teardown when windows/tabs close or
  go idle; prefer bounded, lazy, and reclaimable designs over unbounded
  always-resident state.
- **File size & modularization discipline**: Treat **1,500 lines** as the soft
  ceiling for a single source file. When adding new views, parsers, stores, or
  coordinators to an area whose existing file already exceeds 1,500 lines,
  extract the new cohesive unit into its own file or `Type+Feature.swift`
  extension rather than growing monolithic files further.
- **Concurrency & structured logging**: Never add new main-thread
  `DispatchSemaphore` waits or bare `print` / `NSLog` calls in production app
  code; follow `.agents/rules/concurrency-and-logging.md` (enforced by
  `.agents/scripts/check-code-boundaries.py`).
- Maintain a single source of truth and unified calculation methodology for all
  shared metrics and live state across UI surfaces (for example,
  `GlobalStatusStore.shared.resourceMonitor` for all CPU/memory/process views),
  following `.agents/rules/single-source-of-truth-metrics.md`. Never create
  parallel samplers or divergent per-view metric formulas.
- **Licensing & open-source software compliance**: Adeck's original work is
  licensed under the Apache License, Version 2.0 (`Apache-2.0`; see root
  `LICENSE`, `NOTICE`, and `THIRD_PARTY_NOTICES.md`). Never strip or replace
  upstream licenses/notices (`Desktop/Vendor/ghostty/` remains MIT;
  `Desktop/Vendor/winc/` and `Desktop/Vendor/winc-embed/` remain Apache-2.0;
  bundled iOS fonts remain SIL OFL 1.1). Only add permissive open-source
  dependencies compatible with `Apache-2.0` (`MIT`, `Apache-2.0`,
  `BSD-2/3-Clause`, `ISC`, `Zlib`, `BSL-1.0`, `OFL-1.1` for fonts); **never**
  introduce GPL/AGPL or statically linked LGPL code. Update `NOTICE` and
  `THIRD_PARTY_NOTICES.md` whenever third-party components or major dependencies
  change. New Adeck-original crates under `AdeckDaemon/` and
  `Desktop/AdeckDeskCore/` must inherit `license.workspace = true`
  (`Apache-2.0`). Both macOS (`Adeck.xcodeproj`) and iOS
  (`Mobile/iOS/project.yml`) bundle `Licenses/` via
  `Desktop/Mac/dist/copy_licenses.sh`, and `Desktop/Mac/dist/package_dmg.sh`
  enforces their presence in Release DMGs.

## Validation

- Private Cloud changes (when `Private/Cloud/` is checked out): run
  `Private/Cloud/Server/.venv/bin/pytest -q` and `cd Private/Cloud/Web && npm run typecheck && npm run test`.
- iOS changes: run `xcodegen generate`, then compile-check the modified files/target
  (do not automatically build a full packaged app unless explicitly requested).
- macOS changes: do **not** automatically build the full `Adeck.app` bundle
  unless the user explicitly asks to build/compile/package/upgrade the app. For
  ordinary code changes, compile or type-check only the modified files/modules to
  verify there are no compilation errors (plus focused tests where relevant).
  When a full macOS app build *is* explicitly requested, run
  `.agents/skills/build-macos-app/build.sh` and publish the fresh bundle to
  `out/mac/Adeck.app` (`Desktop/Vendor/ghostty/zig-out/` and `Desktop/Mac/build/`
  are internal staging).
- User-visible macOS text: run `.agents/scripts/check-localizations.sh`.
- Rule, boundary, leak & spec synchronization (after every completed change):
  run `python3 .agents/scripts/check-rules-sync.py --check-index --diff origin/main`,
  `python3 .agents/scripts/check-code-boundaries.py`, and
  `python3 .agents/scripts/check-sensitive-leaks.py`
  (also run automatically by `./Testing/pipeline/run.sh --stage fast` /
  `--diff origin/main`), review all impacted rules against their triggers, and
  update relevant rule files in the same commit per
  `.agents/rules/rule-maintenance-and-auto-sync.md`.
- Agent, AdeckDaemon/Bots, `+ctl`/HookServer, Sub-Projects, or session close/resume
  changes: run `./Testing/pipeline/run.sh --diff origin/main`, update
  `Testing/pipeline/cases.json` and impacted L1/L2 scenarios in the same commit
  per `.agents/rules/automated-test-pipeline.md`, and run
  `./Testing/pipeline/run.sh --stage fast` (plus impacted L2 scenarios).
- After validation passes, commit and push the current task's files per
  `Rules/desktop-app.md`.
