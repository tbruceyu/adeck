<p align="left">
  <a href="./README.md">← Adeck README</a> · <a href="./README.zh-CN.md">简体中文</a> · <a href="./docs/agent-capabilities.md">Agent Capabilities</a> · <a href="./docs/personal-ai-platform-roadmap.md">Personal AI Platform</a>
</p>

# Adeck Roadmap

Adeck is a native Agentic Development Environment (ADE) for multi-agent software engineering: built on a **Ghostty + Metal GPU terminal**, embedded **Winc** editor/diff/three-way merge engine, cross-platform **`AdeckDeskCore`** Rust core, headless **`AdeckDaemon`** (`adeck-agent-core`) protocol & Bot engine, and native **iOS SwiftUI** companion app.

This document tracks shipped milestones and upcoming priorities across the open-source repository ([`Desktop/`](Desktop/Mac/README.md), [`AdeckDaemon/`](AdeckDaemon/README.md), [`Mobile/iOS/`](Mobile/iOS/README.md)). For the long-term Personal AI Asset Platform plan, see [`docs/personal-ai-platform-roadmap.md`](docs/personal-ai-platform-roadmap.md).

---

## Shipped Milestones

### v0.3.0 — Visual Agent, Bot Workflow, AdeckDeskCore & Unified Daemon (2026-12)
- **Visual Agent & Busy Steer**: Experimental split-pane Visual Agent view switching alongside native Ghostty terminal panes, plus direct busy follow-up terminal routing with 4-layer guards and per-agent Steer controls.
- **Revamped SSH & Cross-Platform `AdeckDeskCore`**: Host-shared `ControlMaster` / `ControlPersist=60` multiplexing, VPN transition pause & auto-reconnect, `adeck +ssh --doctor`, and token-authenticated reverse-SSH RPC for remote image upload and workspace operations.
- **Unified `adeck-daemon` & Adeck Hub**: Single-source Agent session discovery & incremental transcript/tool/diff/checklist parsing (`adeck-agent-core`), single-instance `flock` protection, supplemental ACP driver, custom Agent registry, warm pool, directory-grouped session sync, and local Adeck Hub asset management (Skills, Rules, MCP, Hooks, snapshots).
- **Bot Workflow & `adeck +ctl` CLI**: Cursor-anchored `Cmd+@` Bot mention picker, deterministic `@bot` routing with caller session context handoff, Bot right sidebar, AgenticLauncher Bot selection, scheduled Cron automations, and full `adeck +ctl bot` lifecycle CLI.
- **Memory & Editor Craft**: Offscreen Winc buffer and terminal `IOSurface` reclamation, default Word Wrap / Sticky Scroll / Minimap / Inline Git Blame in Winc preview, inline task checklists inside the scrollable conversation timeline, progressive cancellable file search, 3-tier Keep Awake, and alternating Memory/CPU titlebar capsule.
- **E2EE v2 Remote Access & Self-Hosted Gateway**: WebRTC P2P + zero-knowledge opaque splice relay (`adeck-gateway --standalone`), dual-DH + AES-256-GCM + TOFU pinning, and native iOS 18 companion (`Mobile/iOS/`) with WebGL xterm.js terminal and desktop-parity composer.
- **Distribution & Licensing**: Apache License 2.0 (`Apache-2.0`), Developer ID signing + Apple notarization + Sparkle auto-updates, static Linux `x86_64` & `aarch64` `adeck-daemon` musl binaries, and clean Official/Standalone edition isolation.

### v0.1.0 – v0.2.6 — Foundation, Multi-Agent HUD, Winc & Cross-Device Control (2026-06 – 2026-12)
- Native Ghostty Metal terminal enhancements for AI Agents (smart bordered/borderless table selection & Markdown copy, command block navigation, semantic notifications, clipboard image attachments, and session persistence with disciplined update/hibernation handover).
- Native **AdeckHUD** (notch/menu bar live status & one-click approvals), **AgenticLauncher / QuickPalette**, bilingual English & Simplified Chinese UI, Winc-powered file tree/preview/Git diff/commit graph, token usage & cost ledger, and 7 primary CLI Agent integrations (Claude Code, Codex, Cursor, Gemini CLI, Antigravity, TraeCli, OpenCode).

---

## Upcoming Priorities

### P0 · Core Agent Workflow & Stability
- [ ] **Git Worktree First-Class Workspaces**: Native worktree creation, switching, diff review, merge, and cleanup directly in the sidebar so parallel Coding Agents work in isolated checkouts without file collisions.
- [ ] **Agent Capability Matrix Parity**: Close remaining gaps in [`docs/agent-capabilities.md`](docs/agent-capabilities.md) across Gemini CLI, OpenCode, and emerging Tier-2/Tier-3 CLIs (structured turn completion, image attachments, subagent trees, live model/effort controls).
- [ ] **Session Handoff & Context Compaction**: One-click structured handoff bundles (goal, diff summary, open questions, key files) to continue work in a fresh session or transfer across Agents (e.g., Claude ↔ Codex ↔ Cursor).
- [ ] **Unified Permission Policies & Turn Checkpoints**: Cross-agent command/path guardrails (allowlist / ask / deny) and lightweight per-turn Git/file checkpoints for one-click rollback.

### P1 · Remote Development, Bots & Cross-Platform Expansion
- [ ] **First-Class Remote SSH Workspace**: Extend Winc file tree, code preview, Git diff, and inline annotations cleanly over SSH workspaces with resilient weak-network reconnection.
- [ ] **Linux & Windows Desktop Foundation**: Continue expanding the shared Rust `Desktop/AdeckDeskCore/` crate toward cross-platform desktop clients.
- [ ] **Adeck MCP Server & Automation Templates**: Expose Adeck's workspace, diff review, terminal, and session orchestration capabilities via MCP and reusable Bot/Cron workflow templates.
- [ ] **iOS Companion Polish**: iPad split-view & external keyboard ergonomics, enhanced media streaming, and offline transcript browsing.
