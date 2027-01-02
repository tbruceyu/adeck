# macOS Adeck Application

This file governs `Desktop/Mac/` (main Xcode project `Adeck.xcodeproj`). The
repository-root `../../AGENTS.md`, `../../Rules/desktop-app.md`, and
`../AGENTS.md` are the canonical sources of truth.

## Build, Lint & Test

- **No automatic full app builds**: Do not build `../../out/mac/Adeck.app`
  automatically after ordinary code edits unless the user explicitly requests a
  build/compile/package/upgrade. For routine changes, run focused unit tests or
  type-check only the modified modules.
- **Sync before every explicit full build/compile**: Run
  `git fetch origin && git pull --ff-only origin $(git branch --show-current)`
  before building. Resolve any local conflicts or detached HEAD first.
- **Canonical full build wrapper**: Run `../../.agents/skills/build-macos-app/build.sh`
  from the repository root (builds `Desktop/Vendor/winc-embed`, compiles vendored
  `GhosttyKit.xcframework` via Zig 0.17.0 + MacOSX15 SDK shim, builds
  `Desktop/Mac/Adeck.xcodeproj`, embeds `adeck-daemon`, and publishes to
  repository-root `out/mac/Adeck.app`). Do not run a bare `zig build` on this
  machine.
- Use `swiftlint` (from `Desktop/`) for formatting and linting Swift code.
- Run focused unit tests via `../../.agents/skills/macos-verifier/scripts/verify.sh fast --filter <SuiteName>` or `build.nu --action test`.
- Staging directories `../Vendor/ghostty/zig-out/` and `build/` are internal
  only; never hand them off as the delivered app.

## AppleScript

- The AppleScript scripting definition lives in `Adeck.sdef`.
- Guard AppleScript entry points and object accessors with the
  `macos-applescript` configuration (`NSApp.isAppleScriptEnabled` and
  `NSApp.validateScript(command:)` where applicable).
- In `Adeck.sdef`, keep top-level definitions in this order:
  1. Classes
  2. Records
  3. Enums
  4. Commands
- Test AppleScript support against the published `../../out/mac/Adeck.app`
  bundle using its absolute path (never by app name alone):
  1. Build with `../../.agents/skills/build-macos-app/build.sh`
  2. Launch via `osascript -e 'tell application "<absolute path to out/mac/Adeck.app>" to activate'`
  3. Wait for launch, run test scripts targeting that exact absolute path, then
     quit via `osascript -e 'tell application "<absolute path to out/mac/Adeck.app>" to quit'`.

## Canonical Desktop & Architecture Rules

Follow the repository-root rules rather than duplicating details here:

- `../../.agents/rules/adeck-daemon-sole-agent-source.md` (Red Line: zero upper-layer Agent session/transcript parsing or direct SQLite access)
- `../../.agents/rules/bot-execution-history-isolation.md` (exclude AdeckDaemon Bot executions from interactive Agent History Sessions, caches, and project rankings across macOS, iOS, and daemon)
- `../../.agents/rules/concurrency-and-logging.md` (no new main-thread `DispatchSemaphore` waits; use `OSLog.Logger`)
- `../../.agents/rules/localize-all-strings.md` (`Sources/Localizable.xcstrings` + `AdeckKit/Sources/AdeckHUD/L10n.swift`; verify with `../../.agents/scripts/check-localizations.sh`)
- `../../.agents/rules/desktop-interaction-paradigm.md` & `../../.agents/rules/window-scope-and-tab-layering.md`
- `../../.agents/rules/selectable-text-copy.md` & `../../.agents/rules/secondary-window-escape.md`
- `../../.agents/rules/brand-highlight-color.md`, `../../.agents/rules/winc-text-rendering.md`, & `../../.agents/rules/complete-feature-interactions.md`
