# Adeck Monorepo Guide

Open-source native Agentic Development Environment (ADE) for macOS, iOS, and
headless Linux. Keep changes scoped to the owning subproject and respect the
nested `AGENTS.md` and `Rules/` files.

## Repository Layout

- `Desktop/Mac/` — Main macOS Xcode app (`Adeck.xcodeproj`, `AdeckKit` SwiftPM,
  `dist/`). Follow `Desktop/AGENTS.md` and `Desktop/Mac/AGENTS.md`.
- `Desktop/AdeckDeskCore/` — Cross-platform Rust desktop core + C99 FFI
  (`libadeck_desk_core.a`: SSH mux/reverse-RPC, remote cache, daemon client).
- `Desktop/Vendor/` — `ghostty/` (Zig terminal core), `winc/` (upstream Apache-2.0
  submodule), `winc-embed/` (Rust FFI bridge `libwinc_embed.a`).
- `AdeckDaemon/` — Rust workspace (`adeck-daemon`, `adeck-agent-core`,
  `adeck-gateway`, `adeck-protocol`). Follow `AdeckDaemon/AGENTS.md`.
- `Mobile/iOS/` — SwiftUI iOS 18+ app (`project.yml` -> XcodeGen ->
  `AdeckMobile.xcodeproj`). Follow `Mobile/iOS/AGENTS.md`.
- `Private/Cloud/` (gitignored, optional) — Separate private companion repo
  (`tbruceyu/adeck-cloud`: `Server/`, `Web/`, `Website/`, `Client/`). All public
  code MUST build cleanly with `ADECK_OPEN_SOURCE_BUILD=1`.

## Non-Negotiable Red Lines

1. **AdeckDaemon is the sole Agent session & protocol source**: Only `AdeckDaemon`
   (`adeck-daemon` + `adeck-agent-core`) may discover, resolve, or parse CLI
   Agent sessions, transcripts, turns, tools, diffs, checklists, subagents, or
   tokens. Upper layers (`Desktop/`, `Mobile/iOS/`, `Web/`, `Server/`) are
   strictly forbidden from parsing sessions or bouncing `agents.detail` back to
   `Adeck.app`. (`.agents/rules/adeck-daemon-sole-agent-source.md`)
2. **Immediate optimistic user input**: Every Agent/Bot composer (macOS, iOS,
   Web) must clear input and render optimistic state on frame 0 with non-blocking
   FIFO delivery and `force: true` Steer. (`.agents/rules/agent-input-optimistic-send.md`)
3. **Native macOS UI, Winc & `AdeckHighlight`**: Render all macOS code, diff,
   merge, and Markdown via embedded Winc (never hand-roll `NSTextView`); use
   `AdeckHighlight` crisp sky-cyan (never `Color.blue` / `#007AFF`); follow
   native window archetypes (never `addChildWindow` an app-wide dialog to one
   `TerminalWindow`), adaptive Dark/Light themes, complete context menus &
   `ShortcutTooltipFormatter` hints, and `docs/DESIGN.md`.
4. **Concurrency, Rust/FFI & resource bounds**: Never block the UI main thread
   with new `DispatchSemaphore`/sync I/O; use `OSLog.Logger`/`tracing` (no
   production `print`/`NSLog`); enforce Swift 6 isolation and Rust `// SAFETY:` /
   zero-`.unwrap()` FFI discipline; keep files modular (soft 1,500-line ceiling)
   and release offscreen GPU/Winc resources.
5. **Bilingual copy & English code comments**: Write all code comments in
   English; localize every user-visible string in English and Simplified Chinese
   (`.agents/scripts/check-localizations.sh`).
6. **Privacy & open-source hygiene**: Never commit secrets, `.env`, signing keys,
   real personal/employer/device names, UDIDs, phone numbers, or personal home
   paths; verify with `python3 .agents/scripts/check-sensitive-leaks.py`.
7. **Disciplined build, verification & Git workflow**:
   - Work directly on `main` (`origin`: `git@github.com:tbruceyu/adeck.git`);
     never force-push; leave unrelated working-tree changes untouched.
   - Use project-local `.gitconfig` verified via `.agents/scripts/check-git-identity.sh`.
   - **Never auto-build the full `out/mac/Adeck.app` bundle** for ordinary code
     edits unless explicitly requested; run focused L0/L1 checks on modified
     modules instead.
   - After every completed change: run required validation +
     `python3 .agents/scripts/check-rules-sync.py --diff origin/main` (+
     `./Testing/pipeline/run.sh --diff origin/main` when Agent/UI/`+ctl`/restore
     changes), update impacted rules/cases in the same commit, commit only
     current-task files, and push to `origin/main`.

## Rules, Specs & Skills Index (Read On Demand)

Full index: `Rules/README.md` (auto-synced from `.agents/rules/registry.json` via
`python3 .agents/scripts/check-rules-sync.py --sync-index`).

| Area | Canonical Rule / Spec | On-Demand Skill |
| --- | --- | --- |
| Development & modularity | `Rules/development.md` | `.agents/skills/systematic-debugging/SKILL.md` |
| macOS build, release & Sparkle | `Rules/desktop-app.md`, `Rules/deployment.md` | `build-macos-app`, `deploy`, `release` |
| Remote access & E2EE contract | `Rules/remote-access.md` | — |
| Visual design & macOS/iOS craft | `docs/DESIGN.md`, `.agents/rules/desktop-interaction-paradigm.md`, `brand-highlight-color.md`, `complete-feature-interactions.md`, `window-scope-and-tab-layering.md`, `window-theme-support.md`, `winc-text-rendering.md`, `secondary-window-escape.md`, `selectable-text-copy.md` | `.agents/skills/macos-ui-craft/SKILL.md` |
| Swift 6 concurrency & safety | `.agents/rules/swift-concurrency-safety.md`, `concurrency-and-logging.md`, `single-source-of-truth-metrics.md`, `cli-configurable-settings.md` | `.agents/skills/swift-craft/SKILL.md` |
| Rust & C-FFI safety | `.agents/rules/rust-ffi-safety.md`, `adeck-daemon-sole-agent-source.md`, `bot-execution-history-isolation.md` | `.agents/skills/rust-ffi-craft/SKILL.md` |
| CLI Agents & session restore | `docs/agent-capabilities.md`, `docs/session-restore-and-agent-auto-resume.md` | — |
| Privacy, i18n, tests & rules | `.agents/rules/open-source-sanitization.md`, `localize-all-strings.md`, `automated-test-pipeline.md`, `ios-isolated-verification.md`, `rule-maintenance-and-auto-sync.md` | `macos-verifier`, `daily-health-check` |

## Common Commands

```bash
# Fast L0/L1 validation gates (default for ordinary edits)
python3 .agents/scripts/check-sensitive-leaks.py
python3 .agents/scripts/check-code-boundaries.py
python3 .agents/scripts/check-rules-sync.py --diff origin/main
.agents/scripts/check-localizations.sh
cargo test --manifest-path AdeckDaemon/Cargo.toml -p <crate>
cargo test --manifest-path Desktop/AdeckDeskCore/Cargo.toml --workspace
ADECK_OPEN_SOURCE_BUILD=1 swift test --package-path Desktop/Mac/AdeckKit --filter <Test>

# Deterministic test pipeline & isolated macOS verification
./Testing/pipeline/run.sh --diff origin/main      # or --stage fast | agent | all
.agents/skills/macos-verifier/scripts/verify.sh fast --i18n --adeckkit

# Explicit macOS full build / local Release Sparkle upgrade (only when requested)
.agents/skills/build-macos-app/build.sh           # publishes to out/mac/Adeck.app
Desktop/Mac/dist/upgrade_local_release.sh         # upgrades /Applications/Adeck.app

# iOS (from Mobile/iOS/)
xcodegen generate && xcodebuild -project AdeckMobile.xcodeproj -scheme AdeckMobile \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```
