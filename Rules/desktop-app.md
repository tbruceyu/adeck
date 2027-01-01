# Desktop App Rules

These rules govern the `Desktop/` macOS desktop application (`Desktop/Mac/`),
its cross-platform Rust core (`Desktop/AdeckDeskCore/`), its embedded Winc
bridge (`Desktop/Vendor/winc-embed/`), and vendored Ghostty core
(`Desktop/Vendor/ghostty/`). They are repository-wide so agents launched from
the monorepo root still receive the same desktop build, release, localization,
and commit rules.

## Commands

- **No automatic full app builds**: Do **not** automatically build the full
  `Adeck.app` bundle (`.agents/skills/build-macos-app/build.sh` or full app
  packaging) unless the user explicitly asks to build, compile, rebuild,
  package, or upgrade the app. For ordinary code edits, compile or type-check
  only the modified files/modules (e.g., `swift build` for `AdeckKit`,
  targeted `swiftc`/compiler checks, or focused `zig build test -Dtest-filter=…`)
  to verify there are no compilation errors.
- Before every explicit full app build or release compile, sync with remote first:
  `git fetch origin && git pull --ff-only origin $(git branch --show-current)`.
  If local changes, conflicts, or a detached HEAD prevent the pull, resolve that
  before compiling. Do not intentionally build from a stale checkout.
- When an explicit full macOS app build is requested, build from the repository
  root with `.agents/skills/build-macos-app/build.sh`.
- The build wrapper is mandatory on this machine. A bare `zig build` uses the
  wrong Zig version and the Xcode 26.x SDK cannot link Zig's `aarch64-macos`
  target. The wrapper pins Zig 0.17.0 and applies the macOS SDK shim.
- Zig tests run from `Desktop/Vendor/ghostty/`: `zig build test`, preferably
  with `-Dtest-filter=<test name>` for focused validation.
- Swift formatting and linting use `swiftlint lint --strict --fix` from
  `Desktop/`.

## macOS Build Output

- Every macOS build must leave the runnable bundle at the repository-root
  `out/mac/Adeck.app`.
- `Desktop/Vendor/ghostty/zig-out/` and `Desktop/Mac/build/<configuration>/Adeck.app`
  are internal staging paths only. Do not hand those paths to the user as the
  delivered app.
- After any direct `xcodebuild` invocation, publish the built bundle yourself:
  `mkdir -p ../../out/mac && rm -rf ../../out/mac/Adeck.app && ditto build/Debug/Adeck.app ../../out/mac/Adeck.app`
  when running from `Desktop/Mac/`.
- Verify freshness by checking the inner binary, not the `.app` directory mtime:
  `stat -f "%Sm  %N" out/mac/Adeck.app/Contents/MacOS/adeck` and
  `file out/mac/Adeck.app/Contents/MacOS/adeck`.
- macOS reuses an already-running instance. A fresh bundle takes effect only
  after the running Adeck is fully quit and reopened:
  `open out/mac/Adeck.app`.

## Release Gate

- **Mandatory Release signing identity**: Every macOS Release build
  (`dev.adeck.mac`), whether packaged locally, installed to
  `/Applications/Adeck.app`, or published externally, MUST be signed with
  `Developer ID Application: Chongqing Youyou Sugar Technology Co., Ltd (7836NQDV3Q)`
  (hardened runtime + secure timestamp via `Desktop/Mac/dist/sign_developer_id.sh`).
  Never sign macOS Release builds with `Apple Distribution` or ad-hoc `-` unless
  explicitly requested for App Store / TestFlight.
- An unspecified macOS publish/release/ship request means **Developer ID
  Application signing + Apple notarization + stapling + GitHub DMG publication**.
  It does not mean App Store submission or Apple Distribution-only signing.
  Use those alternatives only when explicitly requested. Notarization does not
  submit an app to the App Store. Follow `Rules/deployment.md` for the workflow.
- Release builds, DMG packaging, `/Applications` installs, notarization, and
  GitHub publication require an explicit current user request such as "release",
  "ship", "install the official copy", or a named Release optimize level.
- Ordinary requests to build, rebuild, fix, verify, or make something work use
  the Debug build path, unless the request also includes installation or
  replacement of `/Applications/Adeck.app`.
- Requests to upgrade the local Release app (e.g. "升级 Release") or to install,
  replace, or update `/Applications/Adeck.app` are explicit authorization to
  compile a fresh Developer ID-signed Release build and upgrade via the **local
  Sparkle update flow**:
  `Desktop/Mac/dist/upgrade_local_release.sh` (builds Zig `ReleaseFast` + Xcode
  `ReleaseLocal`, bumps `CFBundleVersion` strictly above the installed copy,
  packages and EdDSA-signs `Adeck.zip`, serves a loopback `127.0.0.1`
  `appcast.xml`, and triggers Sparkle's in-app update dialog on the running
  `/Applications/Adeck.app`). Once the running app fetches `appcast.xml` and
  pops up the Sparkle update dialog, **report success immediately** — the script
  hands off the loopback feed to a detached self-cleaning background reaper and
  exits `0` without keeping the session blocked waiting for user confirmation
  (pass `--wait` only when a caller explicitly wants to block until install
  completes).
- Fall back to direct bundle replacement (without creating a backup copy of the
  old bundle, and without quitting/relaunching a running instance) **only** when
  `/Applications/Adeck.app` is not currently running or its running binary
  genuinely predates the live loopback Sparkle trigger (one-time bootstrap).
  Never silently overwrite a running app that already supports the live Sparkle
  trigger, and never substitute an existing Debug bundle unless the user
  explicitly requests Debug.
- Local release and official publication details live in `Rules/deployment.md`
  and `.agents/skills/deploy/SKILL.md`.

## Commit and Push After Validation

- After completing a code change and verifying there are no compilation/validation
  errors (or after an explicitly requested macOS build with a verified-fresh
  `out/mac/Adeck.app/Contents/MacOS/adeck`), commit and push the current
  task's source changes to `origin`.
- Stage only files that belong to the current task. Never use `git add .` or
  `git add -A` in a dirty worktree.
- Push only to `origin` (`git@github.com:tbruceyu/adeck.git`). Never push
  to `upstream` (`ghostty-org/ghostty`) and never rely on a bare `git push`.
- Configure project-local `.gitconfig` (from `.gitconfig.example`) and run
  `.agents/scripts/check-git-identity.sh` before committing; never fall back to
  global or system Git `user.name` / `user.email`.
- Do not create empty commits, issues, or pull requests.

## Localization

- Every user-visible macOS string must ship with English and Simplified Chinese
  in the same change.
- Main app strings belong in `Desktop/Mac/Sources/Localizable.xcstrings`.
- AdeckHUD strings belong in
  `Desktop/Mac/AdeckKit/Sources/AdeckHUD/L10n.swift`.
- Runtime, AppKit, model, tooltip, alert, accessibility, menu, notification,
  App Intent, Zig-backed UI, and embedded Web UI strings all count as visible
  text and must be localized.
- Run `.agents/scripts/check-localizations.sh` before finishing any UI-copy
  change.
- The full localization rule is `.agents/rules/localize-all-strings.md`.

## Text and Window Behavior

- Every macOS UI feature must adhere to industry-standard native macOS desktop
  interaction paradigms (window archetypes & app-wide vs. tab scope, focus
  discipline, keyboard-first ergonomics, multi-display/full-screen Spaces,
  non-blocking responsiveness, stale-while-revalidate state handling,
  single-place state display (no redundant duplicate loading/status indicators
  for the same state in one visual scope), and safe
  destructive-action separation). Full rule:
  `.agents/rules/desktop-interaction-paradigm.md` and
  `.agents/rules/window-scope-and-tab-layering.md`.
- Any intentionally selectable text must copy the current selection with
  `Command+C`. Full rule: `.agents/rules/selectable-text-copy.md`.
- App-owned secondary windows, sheets, popovers, and transient panels must
  dismiss with plain `Escape`, while terminal surfaces must keep receiving
  terminal `Escape` input. Full rule:
  `.agents/rules/secondary-window-escape.md`.
- All macOS text, code, diff, three-way merge, and Markdown document rendering
  must use Winc (`Desktop/Vendor/winc-embed` + `WincEditorView` / `WincEditorController`),
  never ad-hoc `NSTextView` or custom Swift text renderers. Full rule:
  `.agents/rules/winc-text-rendering.md`.
- Shared metrics and live status shown in multiple UI surfaces (titlebar
  capsule, Resources panel, tab hover cards, Tab Overview, tooltips, AdeckHUD)
  must share one canonical data source and calculation methodology (for
  CPU/memory/processes, `GlobalStatusStore.shared.resourceMonitor`). Full rule:
  `.agents/rules/single-source-of-truth-metrics.md`.
- Every new or extended desktop UI surface (file preview, Diff/Git views, Agent
  status/resources/usage panels, sidebars, popovers, pickers, and lists) must
  ship complete core interactions — clear disambiguated titles/identities
  (filtering out shell `cd --`/CLI launch commands via
  `AgentSessionTitleStore.usableTitle(_:)`), right-click context menus,
  universal reference/navigation/lifecycle actions, honest filter scope, wired
  keyboard shortcuts displayed in every action's tooltip/hint via
  `ShortcutTooltipFormatter`, and working keyboard/focus handling. Full rule:
  `.agents/rules/complete-feature-interactions.md`.
- All UI highlights, active selections, focus borders, badges, and brand tints
  must use the canonical Right Sidebar crisp sky-cyan highlight palette via
  `AdeckHighlight` (`#47B8DB` / `#7AE0F5` dark, `#2485A8` / `#1B7B9E` light)
  rather than dark system blue (`Color.blue`, `#007AFF`) or bare
  `Color.accentColor` / `.indigo` overrides. Full rule:
  `.agents/rules/brand-highlight-color.md`.
- Every user-configurable setting added to Settings UI must also be registered
  in `AdeckSettingsRegistry` so `adeck +ctl config` controls it identically.
  Full rule: `.agents/rules/cli-configurable-settings.md`.
- Keep the UI main thread non-blocking (never introduce new `DispatchSemaphore`
  waits or synchronous I/O on main) and standardize logging on `OSLog.Logger`
  (no production `print`/`NSLog`). Full rule:
  `.agents/rules/concurrency-and-logging.md`.
- After every completed change, inspect impacted rules via
  `python3 .agents/scripts/check-rules-sync.py --diff origin/main` and update
  relevant rules in the same commit. Full rule:
  `.agents/rules/rule-maintenance-and-auto-sync.md`.

## Agent Data & Protocol Boundary (Hard Red Line)

Full rule: `.agents/rules/adeck-daemon-sole-agent-source.md`.

- `AdeckDaemon` (`adeck-daemon` + `adeck-agent-core`) is the **sole** owner of
  CLI Agent session discovery, resume/PID identity resolution, transcript
  parsing, token/tool/diff/subagent/signal extraction, and local `agents.detail`
  / `agents.sessions` serving over authenticated loopback TCP/IP (`127.0.0.1`
  `/v1/agent-core/*`).
- Never link `adeck-agent-core` via staticlib FFI, never parse CLI transcripts
  or open external CLI / daemon SQLite databases in Swift, and never bounce
  local `agents.detail` RPCs `adeck-daemon -> Adeck.app -> adeck-daemon`.
- Call daemon APIs asynchronously with minimal payloads (`fields`, pagination,
  `if_none_match` ETag) and reuse bounded read caches rather than blocking the
  main thread.
