<p align="left">
  <a href="./README.md">← Adeck README</a> · <a href="./README.zh-CN.md">简体中文</a> · <a href="./docs/DESIGN.md">Design System</a> · <a href="./Rules/README.md">Rules Index</a>
</p>

# Contributing to Adeck

Thank you for your interest in contributing to **Adeck**! This guide covers local setup, coding conventions, validation gates, and pull request expectations.

## Getting Started

1. Fork and clone the repository with submodules:
   ```bash
   git clone --recursive https://github.com/tbruceyu/adeck.git
   cd adeck
   ```
2. Configure your commit identity in a gitignored project-local `.gitconfig`:
   ```bash
   cp .gitconfig.example .gitconfig
   # Edit .gitconfig with your name and email, then initialize once:
   .agents/scripts/check-git-identity.sh --init
   ```
3. Verify your pure open-source toolchain works:
   ```bash
   cargo test --manifest-path AdeckDaemon/Cargo.toml --workspace
   ADECK_OPEN_SOURCE_BUILD=1 swift test --package-path Desktop/Mac/AdeckKit
   ```

## Prerequisites for Building the macOS App

- macOS 14+ on Apple Silicon (`arm64`)
- Xcode 26+
- Zig **0.17.0** (matching `Desktop/Vendor/ghostty/build.zig.zon`)
- A **MacOSX15.x SDK** (placed at `~/macos-sdks/MacOSX15.5.sdk` or specified via `GHOSTTY_MACOS_SDK`) so Zig 0.17.0 can link `aarch64-macos`
- Rust (`rustup` + `cargo`)

Run a local Debug build (ad-hoc signed, outputs to `out/mac/Adeck.app`):

```bash
ADECK_OPEN_SOURCE_BUILD=1 .agents/skills/build-macos-app/build.sh
```

For a local ad-hoc Release build without a Developer ID certificate:

```bash
ADECK_OPEN_SOURCE_BUILD=1 \
ADECK_ALLOW_NON_DEVELOPER_ID_RELEASE=1 \
ADECK_CODESIGN_IDENTITY=- \
  .agents/skills/build-macos-app/build.sh -Doptimize=ReleaseFast
```

## Architecture & Key Rules

Before making substantial changes, review [`AGENTS.md`](AGENTS.md), [`docs/DESIGN.md`](docs/DESIGN.md), and [`Rules/README.md`](Rules/README.md). A few non-negotiable boundaries:

- **Single Agent Protocol Source**: All CLI Agent session discovery, transcript parsing, tool/diff/checklist extraction, and token accounting MUST live in `AdeckDaemon/` (`adeck-agent-core` + `adeck-daemon`). Do not add CLI transcript parsers in Swift.
- **English Code Comments**: Write all code comments in English.
- **Bilingual User-Visible Strings**: Localize every user-visible string in both English and Simplified Chinese (`Desktop/Mac/Sources/Localizable.xcstrings`, `Desktop/Mac/AdeckKit/Sources/AdeckHUD/L10n.swift`, `Mobile/iOS/AdeckMobile/Resources/Localizable.xcstrings`).
- **Winc Text Rendering**: Use the embedded Winc engine (`WincEditorView` / `WincEditorController`) for macOS source code, diff, merge, and Markdown rendering.
- **Privacy & Sanitization**: Never commit secrets, real personal/device names, UDIDs, private IPs, or personal home paths (use synthetic placeholders such as `/Users/dev`, `alice`, `devbox`, `git.example.com`, `198.51.100.x`).
- **Pure Open-Source Boundary**: Keep all code in this repository compilable with `ADECK_OPEN_SOURCE_BUILD=1` and zero proprietary dependencies.

## Required Checks Before Opening a PR

Run the fast checks relevant to your changes:

```bash
# Privacy & secret hygiene
python3 .agents/scripts/check-sensitive-leaks.py

# Localization completeness (when changing macOS/iOS UI copy)
.agents/scripts/check-localizations.sh

# Concurrency & logging boundaries
python3 .agents/scripts/check-code-boundaries.py

# Rule registry & index sync
python3 .agents/scripts/check-rules-sync.py --check-index --diff origin/main

# Sparkle appcast tests (when changing dist scripts)
python3 Desktop/Mac/dist/test_appcast.py

# Rust workspaces & Clippy gates (matches CI)
cargo clippy --manifest-path Desktop/AdeckDeskCore/Cargo.toml --all-targets -- -D warnings
cargo clippy --manifest-path AdeckDaemon/Cargo.toml --workspace --all-targets -- -D clippy::correctness
cargo test --manifest-path AdeckDaemon/Cargo.toml --workspace
cargo test --manifest-path Desktop/AdeckDeskCore/Cargo.toml --workspace

# AdeckKit SwiftPM tests (pure open-source mode)
ADECK_OPEN_SOURCE_BUILD=1 swift test --package-path Desktop/Mac/AdeckKit
```

## Pull Request Process

1. Keep PRs focused and well-scoped to a single bug fix or feature.
2. Include unit tests for new logic or bug fixes.
3. Update relevant documentation (for example, [`docs/agent-capabilities.md`](docs/agent-capabilities.md) when extending CLI Agent support).
4. Fill out the pull request template clearly and mention which validation checks you ran.

## AI-Assisted Contributions Policy

AI coding tools are welcome for contributing to Adeck, provided every submission meets the same engineering bar as human-written code:

- **Human understanding & ownership**: You must understand every line of your diff and be able to explain the design choices and edge cases directly during review. Unvetted or low-effort AI-generated PRs will be closed.
- **No autonomous PR or comment spam**: Do not allow autonomous agents to open issues, open PRs, or reply to review threads on your behalf without your direct review.
- **Fresh local verification**: Verify your changes locally against the required checks above after your final edit before submitting.

## License

By contributing to Adeck, you agree that your original contributions are licensed under the repository's [`LICENSE`](LICENSE) (`Apache-2.0`), while modifications to upstream/vendored components remain under their respective upstream licenses (see [`NOTICE`](NOTICE) and [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)).
