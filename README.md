<p align="center">
  <img src="./Desktop/Mac/Assets.xcassets/AppIconImage.imageset/macOS-AppIcon-256px-128pt@2x.png" alt="Adeck" width="116" height="116" />
</p>

<h1 align="center">Adeck</h1>

<p align="center">
  Built for an Agent-empowered terminal workflow — more than a terminal, a lightweight native Agent Workspace for macOS, iOS, and Linux.
</p>

<p align="center">
  English | <a href="./README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <a href="https://adeck.dev"><img alt="Website" src="https://img.shields.io/badge/Website-adeck.dev-111111" /></a>
  <a href="https://github.com/tbruceyu/adeck/releases/latest"><img alt="Release" src="https://img.shields.io/github/v/release/tbruceyu/adeck?color=2485A8&label=Release" /></a>
  <a href="https://github.com/tbruceyu/adeck/releases/latest"><img alt="macOS DMG Size" src="https://img.shields.io/badge/macOS%20DMG-23.7%20MB-2485A8" /></a>
  <img alt="No Electron" src="https://img.shields.io/badge/Runtime-No%20Electron%20%C2%B7%20No%20Chromium-16a34a" />
  <a href="https://github.com/tbruceyu/adeck/actions/workflows/ci.yml"><img alt="CI" src="https://img.shields.io/github/actions/workflow/status/tbruceyu/adeck/ci.yml?label=CI" /></a>
  <a href="./LICENSE"><img alt="License" src="https://img.shields.io/badge/License-Apache%202.0-2485A8" /></a>
  <br />
  <img alt="Stack" src="https://img.shields.io/badge/Built%20with-Swift%206%20%C2%B7%20Rust%202024%20%C2%B7%20Zig-b7410e" />
  <img alt="Platforms" src="https://img.shields.io/badge/Platforms-macOS%2014%2B%20%7C%20iOS%2018%2B%20%7C%20Linux%20Daemon%20(6.0%20MB)-555555" />
</p>

<p align="center">
  <a href="https://github.com/tbruceyu/adeck/releases/latest"><img alt="Download Adeck" src="./.github/assets/download-en.svg" /></a>
</p>

## Overview

Adeck is built around an **Agent-empowered terminal workflow** — yet **more than a terminal**: it is a **lightweight, pure-native Agent Workspace** with **zero Electron, zero Chromium, and zero Node.js runtime bloat**, and zero vendor lock-in. Crafted natively in **Swift 6, Rust 2024, and Zig**, the complete signed and Apple-notarized macOS app ships in just a **23.7 MB DMG** (Official) / **23.3 MB DMG** (Standalone) — a fraction of typical 150–400 MB Electron-based AI IDEs and terminals — delivering instant cold startup and a low memory footprint.

Inside that compact native bundle, Adeck brings together a **Ghostty + Metal terminal**, a native Rust-backed code/diff/merge engine, a single-binary Rust **`AdeckDaemon`** protocol and Bot engine (also available as a **6.0 MB** static Linux musl archive), a cross-platform **`AdeckDeskCore`** SSH/RPC core, and a native **iOS 18+ companion** over end-to-end encrypted remote access.

## Features

| Area | Capabilities |
| --- | --- |
| **Terminal** | Ghostty + Metal GPU rendering with Agent-focused enhancements: bordered & borderless table detection with cell/Markdown/TSV copy, clickable attachment chips, command block navigation, semantic notifications, clipboard image path attachments, and disciplined session restoration |
| **Visual Agent** | Switch any live session between the raw terminal and a structured Visual Agent view featuring inline per-turn task checklists, context window meters, collapsible subagent trees, per-turn unified diffs, image lightboxes, and an optimistic composer with busy follow-up & Steer routing |
| **Code & Diff** | Native Rust-backed editor & diff engine for file trees, syntax-highlighted code preview (Word Wrap, Sticky Scroll, Minimap, Inline Git Blame), side-by-side & unified diffs, three-way merge, and Markdown rendering with adaptive light/dark themes |
| **HUD & Launcher** | Always-visible **AdeckHUD** notch/menu bar status pill with one-click tool approvals, alternating Memory/CPU & quota titlebar capsule, 3-tier Keep Awake, and **AgenticLauncher / QuickPalette** |
| **Daemon & Bots** | Headless Rust **`AdeckDaemon`** (`adeck-agent-core`) acting as the sole canonical source for session discovery, incremental transcript/tool/diff/checklist parsing (including Antigravity `transcript_full.jsonl` recovery), local Adeck Hub assets (Skills, Rules, MCP, Hooks), Bots (`⌘@` / `@bot` / `adeck +ctl bot`), Feishu & WeChat Claw channels, FTS5 long-term memory, and Cron v2 schedules |
| **SSH & Remote** | Cross-platform **`AdeckDeskCore`** with host-shared `ControlMaster` / `ControlPersist=60` multiplexing, VPN transition pause & auto-reconnect, `adeck +ssh --doctor`, SSH Inject 2.0 hook forwarding, and token-authenticated reverse-SSH RPC |
| **iOS & E2EE v2** | Native SwiftUI iOS 18+ companion (`Mobile/iOS/`) with WebGL `xterm.js` terminal and desktop-parity Agent composer over WebRTC P2P or a zero-knowledge opaque splice relay (`adeck-gateway --standalone`) secured by dual-DH X25519 + AES-256-GCM + TOFU key pinning |
| **Interface** | Adaptive Light & Dark macOS/iOS themes, full English and Simplified Chinese localization, complete keyboard shortcut tooltips, and offscreen GPU & editor resource reclamation |

## Supported CLI Agents

<p align="center">
  <img src="./Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/claude.png" alt="Claude Code" width="28" />
  &nbsp;
  <img src="./Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/codex.png" alt="Codex CLI" width="28" />
  &nbsp;
  <img src="./Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/cursor.png" alt="Cursor Agent" width="28" />
  &nbsp;
  <img src="./Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/trae.png" alt="TraeCli" width="28" />
  &nbsp;
  <img src="./Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/antigravity.png" alt="Antigravity" width="28" />
  &nbsp;
  <img src="./Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/gemini.png" alt="Gemini CLI" width="28" />
  &nbsp;
  <img src="./Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/opencode.png" alt="OpenCode" width="28" />
</p>

Adeck automatically detects installed CLI Agents and ships deep protocol, hook, model/effort composer, and session support across **7 primary CLIs**, **12+ extended CLIs**, and **ACP (Agent Client Protocol)** custom agents:

| Primary CLI Agent | Highlights |
| --- | --- |
| **Claude Code** (`claude`) | Hooks, transcript/diff/subagent/checklist parsing, live model/effort/mode composer, busy queue, fork & resume |
| **Codex CLI** (`codex`) | App-server & rollout integration, live composer controls, turn diffs, approvals, Steer & resume |
| **Cursor Agent** (`cursor-agent` / `agent`) | Hooks, transcript & SQLite store inspection, subagent lineage, diffs, model & mode controls |
| **Gemini CLI** (`gemini`) | Session discovery, tool/diff/checklist extraction, hooks & approvals |
| **Antigravity** (`agy`) | Full-log (`transcript_full.jsonl`) message/thinking/tool/diff/checklist recovery, subagents, borderless table copy, `⌥M` Steer & model/effort controls |
| **TraeCli** (`traecli` / `traex`) | Session discovery, transcript parsing, approvals, Steer & composer integration |
| **OpenCode** (`opencode`) | SQLite session & todo integration, tool & diff inspection |

See the full feature-by-feature matrix in [`docs/agent-capabilities.md`](docs/agent-capabilities.md).

## Platforms & Installation

| Target | Requirements | Distribution |
| --- | --- | --- |
| **macOS Desktop** | macOS 14+ · Apple Silicon (`arm64`) · No Electron/Chromium | Developer ID-signed, Apple-notarized DMG (**23.7 MB** Official / **23.3 MB** Standalone) + Sparkle auto-updates |
| **Linux Headless Daemon** | Linux `x86_64` or `aarch64` (zero runtime dependencies) | Static musl `adeck-daemon` binary (**6.0 MB** `.tar.gz`) |
| **Self-Hosted Relay** | macOS / Linux / Docker (`adeck-gateway --standalone`) | Single Rust binary or Docker Compose |
| **iOS Companion** | iOS 18.0+ · iPhone | Build from [`Mobile/iOS/`](Mobile/iOS/README.md) with Xcode |

### macOS Desktop App

Download the latest signed and notarized DMG (**23.7 MB** Official on [GitHub Releases](https://github.com/tbruceyu/adeck/releases/latest) / [adeck.dev](https://adeck.dev), or **23.3 MB** pure open-source Standalone on [`tbruceyu/adeck-standalone`](https://github.com/tbruceyu/adeck-standalone/releases/latest) — zero Electron, Chromium, or Node.js bundled):

1. Open `Adeck-0.3.0.dmg` (**23.7 MB**) and drag **Adeck.app** into `/Applications`.
2. Launch **Adeck** — installed CLI Agents are detected automatically on first launch.

### Standalone Linux `adeck-daemon`

Install the zero-dependency static musl binary on Linux servers, SSH dev boxes, or containers:

```bash
# x86_64 (replace with aarch64-unknown-linux-musl on ARM64 Linux)
curl -fSLO https://github.com/tbruceyu/adeck/releases/download/v0.3.0/adeck-daemon-v0.1.1-x86_64-unknown-linux-musl.tar.gz
mkdir -p ~/.local/bin
tar -xzf adeck-daemon-v0.1.1-x86_64-unknown-linux-musl.tar.gz -C ~/.local/bin
chmod 0755 ~/.local/bin/adeck-daemon
~/.local/bin/adeck-daemon doctor
```

### Self-Hosted E2EE Relay (`adeck-gateway`)

Run your own zero-knowledge WebRTC signaling and opaque WebSocket splice relay with embedded SQLite and no external cloud dependency — see [`docs/self-hosted-relay.md`](docs/self-hosted-relay.md).

### Editions: Standalone vs. Official

- **Standalone (Default Source Build)**: Building directly from this repository produces the 100% self-contained **Standalone** edition with zero proprietary dependencies (`ADECK_OPEN_SOURCE_BUILD=1`). All desktop terminal, Visual Agent, code & diff viewer, AdeckHUD, local Adeck Hub, SSH, Bots, and self-hosted `adeck-gateway --standalone` features work completely offline or against your own server.
- **Official**: Prebuilt releases distributed from [adeck.dev](https://adeck.dev) optionally integrate managed relay and Personal AI Vault sync via compile-time extension points.

## Command Line

Adeck ships local automation and orchestration CLIs for both the desktop app and the headless daemon:

```bash
# Inspect and repair CLI Agent hooks, or control running Adeck agents and bots
adeck +ctl hooks status
adeck +ctl hooks repair
adeck +ctl bot send --bot coder "Summarize open diffs in this workspace"

# Diagnose SSH ControlMaster multiplexing and reverse-RPC tunnels
adeck +ssh --doctor

# Run and supervise headless AdeckDaemon sessions, memories, and cron jobs
adeck-daemon doctor
adeck-daemon serve --permission-policy auto_allow_read
adeck-daemon daemon
```

## Building from Source

### Prerequisites

- **macOS 14+** on Apple Silicon (`arm64`)
- **Xcode 26+** (macOS SDK and Swift 6 toolchain)
- **Zig 0.17.0** (pinned in [`Desktop/Vendor/ghostty/build.zig.zon`](Desktop/Vendor/ghostty/build.zig.zon))
- **MacOSX15.x SDK** (e.g., `~/macos-sdks/MacOSX15.5.sdk` or `GHOSTTY_MACOS_SDK=/path/to/MacOSX15.5.sdk`, required for Zig 0.17.0 linking `aarch64-macos`)
- **Rust 1.85+** (edition 2024, via `rustup`)
- **XcodeGen** (only when regenerating `Mobile/iOS/AdeckMobile.xcodeproj`)

### Clone & Build

```bash
git clone --recursive https://github.com/tbruceyu/adeck.git
cd adeck

# macOS Debug app (ad-hoc signed, outputs to out/mac/Adeck.app)
ADECK_OPEN_SOURCE_BUILD=1 .agents/skills/build-macos-app/build.sh

# macOS local ad-hoc Release app (no Developer ID required)
ADECK_OPEN_SOURCE_BUILD=1 \
ADECK_ALLOW_NON_DEVELOPER_ID_RELEASE=1 \
ADECK_CODESIGN_IDENTITY=- \
  .agents/skills/build-macos-app/build.sh -Doptimize=ReleaseFast
```

### Component Tests

```bash
# Rust workspaces (AdeckDaemon & cross-platform AdeckDeskCore)
cargo test --manifest-path AdeckDaemon/Cargo.toml --workspace
cargo test --manifest-path Desktop/AdeckDeskCore/Cargo.toml --workspace

# Pure open-source SwiftPM package (AdeckKit)
ADECK_OPEN_SOURCE_BUILD=1 swift test --package-path Desktop/Mac/AdeckKit

# Static Linux musl adeck-daemon cross-compilation (x86_64 & aarch64)
AdeckDaemon/scripts/build-linux.sh

# iOS Companion Simulator build
cd Mobile/iOS && xcodegen generate && xcodebuild -project AdeckMobile.xcodeproj \
  -scheme AdeckMobile -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build
```

For full per-component build instructions, see [`Desktop/Mac/README.md`](Desktop/Mac/README.md), [`AdeckDaemon/README.md`](AdeckDaemon/README.md), [`Desktop/AdeckDeskCore/README.md`](Desktop/AdeckDeskCore/README.md), and [`Mobile/iOS/README.md`](Mobile/iOS/README.md).

## Architecture & Project Map

| Module | Responsibility | Guide |
| --- | --- | --- |
| [`Desktop/Mac/`](Desktop/Mac/README.md) | Native macOS app (`Adeck.xcodeproj`, SwiftUI/AppKit, Ghostty Metal UI, Visual Agent, native code/diff panels, Sparkle) + `AdeckKit` SwiftPM (`AdeckCore`, `AdeckHUD`) | [macOS Guide](Desktop/Mac/README.md) · [Release & Sparkle](Desktop/Mac/dist/README.md) |
| [`Desktop/AdeckDeskCore/`](Desktop/AdeckDeskCore/README.md) | Cross-platform Rust desktop core + C99 FFI (`libadeck_desk_core.a`): SSH mux/config/reverse-RPC, remote cache, unified daemon HTTP/SSE client | [AdeckDeskCore Guide](Desktop/AdeckDeskCore/README.md) |
| [`Desktop/Vendor/`](Desktop/Vendor/) | Vendored native terminal & editor engine libraries and FFI bridges | — |
| [`AdeckDaemon/`](AdeckDaemon/README.md) | Headless Rust workspace (`adeck-daemon`, `adeck-agent-core`, `adeck-gateway`, `adeck-protocol`, `adeck-remote-core-ffi`): sole Agent session/transcript source, Bots, Cron, FTS5 memory, E2EE v2 relay | [AdeckDaemon Guide](AdeckDaemon/README.md) · [Self-Hosted Relay](docs/self-hosted-relay.md) |
| [`Mobile/iOS/`](Mobile/iOS/README.md) | Native SwiftUI iOS 18+ companion (`XcodeGen`, WebRTC, WebGL `xterm.js`, Rust `AdeckRemoteCore` E2EE v2) | [iOS Guide](Mobile/iOS/README.md) |
| [`Testing/pipeline/`](Testing/pipeline/README.md) | Deterministic two-layer (L1 headless + L2 isolated live-app mock-agent) automated regression pipeline (16 scenarios) | [Test Pipeline Guide](Testing/pipeline/README.md) |

## Documentation

| Document | Description |
| --- | --- |
| [简体中文 README](README.zh-CN.md) | Full Simplified Chinese homepage & quick start |
| [Feature & Architecture Guide (中文)](docs/adeck-feature-guide.md) | Deep-dive architecture, workflows & screenshots ([interactive HTML version](docs/adeck-feature-guide.html)) |
| [Agent Capability Matrix](docs/agent-capabilities.md) | Per-CLI integration matrix across 7 primary + 12+ extended Agents |
| [Self-Hosted E2EE Relay](docs/self-hosted-relay.md) | Deploying `adeck-gateway --standalone` via binary or Docker Compose |
| [Session Restore & Auto-Resume Spec](docs/session-restore-and-agent-auto-resume.md) | Strict invariants for session restoration, hibernation & update handover |
| [Design System (`DESIGN.md`)](docs/DESIGN.md) | Native macOS & iOS visual language, `AdeckHighlight` tokens & craft standards |
| [Roadmap](Roadmap.md) | Shipped milestones and upcoming priorities ([Personal AI Platform](docs/personal-ai-platform-roadmap.md)) |
| [Engineering Rules Index](Rules/README.md) | Canonical architecture, boundary, concurrency, privacy & verification rules |

## Contributing & Security

- Please read [`CONTRIBUTING.md`](CONTRIBUTING.md) before opening a pull request.
- To report a security vulnerability privately, see [`SECURITY.md`](SECURITY.md).
- Community participation is governed by our [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md).
- Website & support: [adeck.dev](https://adeck.dev) · Releases: [GitHub Releases](https://github.com/tbruceyu/adeck/releases)

## License & Third-Party Notices

Adeck's original source code, documentation, and assets are licensed under the **[Apache License, Version 2.0](LICENSE)** (`SPDX-License-Identifier: Apache-2.0`). See [`NOTICE`](NOTICE) and [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) for full attributions.

Upstream and third-party components retain their original licenses:

- **Ghostty** ([`Desktop/Vendor/ghostty/`](Desktop/Vendor/ghostty/)) — MIT License
- **Winc** ([`Desktop/Vendor/winc/`](Desktop/Vendor/winc/) & [`Desktop/Vendor/winc-embed/`](Desktop/Vendor/winc-embed/)) — Apache License 2.0
- **xterm.js** — MIT License · **Sparkle / Yams / Nuke** — MIT License · **WebRTC** — BSD 3-Clause · **Bundled Fonts** — SIL OFL-1.1
