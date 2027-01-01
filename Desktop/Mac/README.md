<p align="left">
  <a href="../../README.md">← Adeck README</a> · <a href="../../README.zh-CN.md">简体中文</a> · <a href="./dist/README.md">Release &amp; Sparkle</a> · <a href="../../docs/DESIGN.md">Design System</a>
</p>

# Adeck for macOS (`Desktop/Mac`)

Native macOS 14+ (Apple Silicon) desktop application built with Swift 6, SwiftUI, AppKit, Ghostty Metal GPU terminal rendering, embedded Winc (`libwinc_embed.a`), and the local `AdeckKit` SwiftPM package (`AdeckCore` + `AdeckHUD`).

## Module Layout

| Path | Responsibility |
| --- | --- |
| `Adeck.xcodeproj` | Main Xcode workspace (`Adeck`, `DockTilePlugin`, `AdeckTests`, `AdeckUITests`) |
| `Sources/Features/Terminal/` | Ghostty terminal surfaces, vertical workspace tabs, Visual Agent drawer/inline views, optimistic composer, subagents, session persistence & hibernation |
| `Sources/Features/AdeckDaemon/` | Bots UI, Adeck Hub asset management, Cron schedules, and `AdeckDaemon` process supervision |
| `Sources/Features/AgenticLauncher/` | QuickPalette / AgenticLauncher command & session launcher |
| `Sources/Features/RemoteAccess/` | Host remote-access UI, WebRTC/relay signaling integration, and device session management |
| `AdeckKit/` | Local SwiftPM package containing `AdeckCore` (session models, terminal input guards, lifecycle policies) and `AdeckHUD` (notch/menu bar HUD, hook server & installer, mascot, channel adapters) |
| `Vendor/` | Prebuilt/staged native static libraries (`GhosttyKit.xcframework`, `WincEmbed/libwinc_embed.a`, `AdeckDeskCore/libadeck_desk_core.a`) |
| `dist/` | Developer ID signing, Apple notarization, DMG packaging, Sparkle appcast publishing, and dSYM symbolication ([`dist/README.md`](dist/README.md)) |

## Prerequisites

- **macOS 14+** on Apple Silicon (`arm64`)
- **Xcode 26+** (macOS SDK and Swift 6 toolchain)
- **Zig 0.17.0** (pinned in [`Desktop/Vendor/ghostty/build.zig.zon`](../Vendor/ghostty/build.zig.zon))
- **MacOSX15.x SDK** at `~/macos-sdks/MacOSX15.5.sdk` (or `GHOSTTY_MACOS_SDK=/path/to/MacOSX15.5.sdk`)
- **Rust 1.85+** (`rustup` + `cargo`, for `AdeckDaemon`, `AdeckDeskCore`, and `winc-embed`)

## Build & Test

All commands run from the **repository root**:

```bash
# Pure open-source SwiftPM tests (AdeckKit: AdeckCore + AdeckHUD)
ADECK_OPEN_SOURCE_BUILD=1 swift test --package-path Desktop/Mac/AdeckKit

# Localization parity check (English & Simplified Chinese)
.agents/scripts/check-localizations.sh

# Focused macOS unit tests (headless, never touches /Applications/Adeck.app)
.agents/skills/macos-verifier/scripts/verify.sh fast --i18n --adeckkit
.agents/skills/macos-verifier/scripts/verify.sh fast --filter AgentSessionDetailTests

# Full Debug app bundle (ad-hoc signed, outputs to out/mac/Adeck.app)
ADECK_OPEN_SOURCE_BUILD=1 .agents/skills/build-macos-app/build.sh

# Local ad-hoc Release app bundle (no Developer ID required)
ADECK_OPEN_SOURCE_BUILD=1 \
ADECK_ALLOW_NON_DEVELOPER_ID_RELEASE=1 \
ADECK_CODESIGN_IDENTITY=- \
  .agents/skills/build-macos-app/build.sh -Doptimize=ReleaseFast
```

## Architecture & Packaging

- **Single Agent Protocol Source**: All CLI Agent session discovery and transcript/tool/diff/checklist parsing belongs in [`AdeckDaemon/`](../../AdeckDaemon/README.md); macOS consumes typed `/v1/agent-core/*` APIs via `AdeckDaemonAgentClient`.
- **Visual Language**: Follows [`docs/DESIGN.md`](../../docs/DESIGN.md) (`AdeckHighlight` sky-cyan tokens, adaptive Light/Dark themes, and Winc-native code/diff/Markdown rendering).
- **Release, Signing & Sparkle**: See [`Desktop/Mac/dist/README.md`](dist/README.md).
