# Adeck Desktop App Development Guide

A file for [guiding coding agents](https://agents.md/).

The repository-root rules are the source of truth for this desktop subproject:

- `../AGENTS.md` defines the monorepo layout and command entry points.
- `../Rules/desktop-app.md` defines macOS build output, Release gating,
  localization, commit/push, and desktop UI behavior rules.
- `../Rules/deployment.md` and `../.agents/skills/deploy/SKILL.md` define local
  Release, notarization, and GitHub/Sparkle publication rules.
- `../docs/agent-capabilities.md` is the capability checklist and support matrix
  to follow and update whenever adding a new Agent or extending an Agent's
  model/composer/transcript/lifecycle capabilities.
- `../docs/session-restore-and-agent-auto-resume.md` specifies terminal session
  restoration and upgrade-only automatic Agent resume semantics.

Keep `Desktop/Vendor/ghostty/zig-out/` and `Desktop/Mac/build/` as staging paths
only. The canonical macOS app artifact is repository-root `out/mac/Adeck.app`.

## Commands

- Build: `../.agents/skills/build-macos-app/build.sh`
- Cross-platform desktop core tests (from `Desktop/AdeckDeskCore/`): `cargo test --workspace` (rebuild staticlib: `./build.sh --release --native`).
- Zig tests (from `Desktop/Vendor/ghostty/`): `zig build test`, preferably with `-Dtest-filter=<test name>`.
- libghostty-vt (from `Desktop/Vendor/ghostty/`): `zig build test-lib-vt -Dtest-filter=<filter>`.
- Swift lint/format (from `Desktop/`): `swiftlint lint --strict --fix`.
- Other formatting: `prettier -w .`.

## Directory Structure

- `Mac/` — main Adeck macOS Xcode project (`Adeck.xcodeproj`, `Sources/`,
  `Tests/`, `AdeckUITests/`, `AdeckKit/`, `Resources/`, `dist/`).
- `AdeckDeskCore/` — cross-platform Rust workspace (`adeck-desk-core` pure
  desktop core + `adeck-desk-core-ffi` C99 staticlib `libadeck_desk_core.a`
  staged under `Mac/Vendor/AdeckDeskCore/`). Owns shared desktop primitives
  (token-authenticated reverse-SSH RPC channel, kernel peer verification, image
  upload framing/validation, OpenSSH config/identity/prompt/clone parsing,
  remote workspace parsers/SHA-256 cache layout, and unified `AdeckDaemon`
  HTTP/1.1 + SSE loopback/UDS client) so macOS and future Linux/Windows desktop
  clients share one implementation.
- `Vendor/winc-embed/` — Rust FFI bridge compiling `Vendor/winc` into `libwinc_embed.a`
  staged under `Mac/Vendor/WincEmbed/`.
- `Vendor/ghostty/` — vendored Ghostty terminal core (Zig `src/`, `include/`,
  `build.zig`), building `GhosttyKit.xcframework` and terminal resources into
  `Vendor/ghostty/zig-out/`.
- `Vendor/winc/` — pristine upstream Winc git submodule.

Adeck's AI-agent modules (grouped by responsibility):

- `Vendor/ghostty/src/agentic_launcher/` (Zig) + `Vendor/ghostty/include/ghostty.h`
  — QuickPalette backing store and the `al_*` C ABI (apps / search / clipboard /
  snippets / ai-commands), compiled into `GhosttyKit.xcframework`.
- `Mac/Sources/Features/AgenticLauncher/` (Swift) — QuickPalette panel UI
  (`ALViewModel`) and "Ask AI": `ALAgentCatalog` (which system-installed CLI
  agents can be driven headlessly, their models, and where their binaries live),
  `ALAgentProcess` (spawns one turn and parses its stdout), and `ALAgentRunner`
  (conversation state). No agent is bundled — Ask AI runs the agent the user
  selected, chosen with Tab on the Ask AI row.
- `Mac/AdeckKit/` (Swift package) — the AdeckHUD notch / dynamic-island
  that shows agent session status (including background "Ask AI" task status).
- `Mac/Sources/App/AppDelegate.swift` — app wiring:
  `onAgenticLauncherRunAgent`, plus startup of AdeckHUD + AgenticLauncher.

## Desktop UI & Architecture Rules

Use the root rule files instead of duplicating local copies:

- `../.agents/rules/adeck-daemon-sole-agent-source.md`
- `../.agents/rules/bot-execution-history-isolation.md`
- `../.agents/rules/concurrency-and-logging.md`
- `../.agents/rules/cli-configurable-settings.md`
- `../.agents/rules/automated-test-pipeline.md`
- `../.agents/rules/desktop-interaction-paradigm.md`
- `../.agents/rules/localize-all-strings.md`
- `../.agents/rules/selectable-text-copy.md`
- `../.agents/rules/secondary-window-escape.md`
- `../.agents/rules/single-source-of-truth-metrics.md`
- `../.agents/rules/winc-text-rendering.md`
- `../.agents/rules/complete-feature-interactions.md`
- `../.agents/rules/window-theme-support.md`
- `../.agents/rules/brand-highlight-color.md`
- `../.agents/rules/window-scope-and-tab-layering.md`
- `../.agents/rules/agent-input-optimistic-send.md`
- `../.agents/rules/rule-maintenance-and-auto-sync.md`

## Issue and PR Guidelines

- Never create an issue.
- Never create a PR.
