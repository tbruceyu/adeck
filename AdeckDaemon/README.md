<p align="left">
  <a href="../README.md">← Adeck README</a> · <a href="../README.zh-CN.md">简体中文</a> · <a href="../docs/self-hosted-relay.md">Self-Hosted Relay</a> · <a href="../docs/agent-capabilities.md">Agent Capabilities</a>
</p>

# AdeckDaemon

Standalone, ultra-lightweight Rust workspace (**edition 2024**, single `~4.6 MB` release binary) serving as Adeck's **sole canonical CLI Agent session/protocol engine**, headless orchestration daemon, Bot/Cron runtime, and zero-knowledge E2EE v2 remote relay.

## Workspace Crates

| Crate | Responsibility |
| --- | --- |
| `adeck-agent-core` | Canonical CLI Agent manifest & drivers (7 primary CLIs + ACP), incremental byte-offset transcript parsing, Antigravity `transcript_full.jsonl` untruncated recovery, tool/thinking/diff/checklist/usage/subagent extraction |
| `adeck-protocol` | Cross-device wire protocol & `device_e2ee_v2` cryptography (dual-DH X25519 + HKDF-SHA256 + AES-256-GCM + TOFU fingerprinting) |
| `adeck-remote-core-ffi` | C99 static library (`libadeck_remote_core.a`) providing E2EE v2 and remote transport primitives to iOS and native clients |
| `adeck-gateway` | Single-binary WebRTC signaling & zero-knowledge opaque WebSocket splice relay (`--standalone` with embedded SQLite; see [`docs/self-hosted-relay.md`](../docs/self-hosted-relay.md)) |
| `adeck-daemon-core` | SQLite WAL + FTS5 storage, logical agent profiles, long-term memories, SSH target inventory, portable config assets, and Cron v2 models |
| `adeck-daemon-runtime` | Execution broker, SSH Inject 2.0 reverse tunnel, headless & `tmux` supervision, 30s Watchdog, and Feishu / WeChat Claw / Webhook adapters |
| `adeck-daemon` | Single-binary CLI + authenticated loopback HTTP/UDS/SSE API (`/v1/agent-core/*`, `/v1/sessions/*`, `/v1/bots/*`, `/v1/sync/*`) |

## Highlights

- **Single Binary & Zero Bloat**: Rust + bundled SQLite WAL + embedded stdlib Python remote scripts (`~4.6 MB` stripped release binary).
- **SSH Inject 2.0 (Scoped + Host-Wide)**:
  - Reuses system OpenSSH (`ControlMaster` pool, `~/.ssh/config`, `ProxyJump`, `SSH_AUTH_SOCK`, login-shell PATH).
  - Multiplexes 11+ CLI Hook events, blocking permission/question approvals, `ping` tunnel health checks, and worker contracts over a single `-R` reverse Unix socket tunnel.
  - Supports **Scoped** per-session isolation (safe auth projection + isolated hooks with zero mutation of global remote CLI configs) AND **Host-Wide** global hook injection for passive observation of manual CLI runs (with clean zero-residue uninstall).
- **Four-Dimensional Session Isolation**:
  1. Logical `SessionKey` routing (`mac:*`, `feishu:*:root:*`, `wechat:*`, `cron:*`).
  2. Isolated `RuntimeHome` directories per `(session_key, executor)` with safe credential/config projection (`.claude.json`, `auth.json`, `config.toml`, skills) and automatic TTL GC.
  3. Automatic Git `worktree` isolation (`auto | always | never`) locally and over SSH with `git diff --stat` capture.
  4. Per-dispatch short-lived Bearer Lease + read-only `turn-context.json`.
- **Resilient Execution & Supervision**:
  - Dual execution surfaces: `headless` structured streaming and detached `tmux` sessions (with automatic `tmux -> headless` fallback on hosts without `tmux`).
  - Startup reconciliation of dead processes, 30s Watchdog (`tmux` liveness + heartbeat staleness), and configurable permission policies (`ask | auto_allow_read | auto_allow_all`).
  - Native multi-turn Coordinator `--resume` for locally installed `claude` and `codex` CLIs via `adeck-daemon bridge <tool>`.
- **Pure Headless Backend Engine (Zero Browser UI Bloat)**:
  - Designed strictly as a background orchestration engine controlled via the `adeck-daemon` CLI and visually configured exclusively inside the **Adeck Mac** client over `~/.adeck/daemon/control.sock` (plus Bot channels for mobile/chat workflows).
  - Supports portable, versioned AI asset snapshots (`GET /v1/sync/snapshot`, `POST /v1/sync/import`, `adeck-daemon sync export|import`) for backing up and syncing Logical Agents, Long-Term Memories, Targets, Channels, and Cron schedules across devices and cloud storage.
- **General Agent Assistant Capabilities (P0)**:
  - **Cron v2 & Reminders**: Standard 5-field cron expressions (`m h dom mon dow`) with timezone support, fixed intervals, one-shot `run_at` reminders (`delete_after_run`), retry attempts, `cron_runs` execution history, and automatic result delivery to Feishu / WeChat / Webhook channels.
  - **Long-Term Memory & Cross-Session Search**: Local SQLite FTS5 (`memories_fts` + `messages_fts`) with CJK fallback, automatic memory recall injected into Coordinator turns, and Bridge tools (`memory_add`, `memory_search`, `memory_remove`, `session_search`).
  - **Logical Agents (Multi-Role Profiles)**: Pre-seeded `assistant`, `coder`, and `devops` profiles plus custom CRUD, bindable to Channels, Sessions, and Cron jobs with persona/soul/model/workspace defaults.
  - **Unified Proactive `bot send`**: Send outbound messages via Feishu CLI (`lark-cli`), WeChat Claw, or Webhook from REST API, CLI (`adeck-daemon bot send`), Coordinator Bridge (`bot_send`), or Cron delivery.
- **Multi-Entry Control Surface**:
  - Private local Unix Socket (`~/.adeck/daemon/control.sock`, `0o600`) for **Adeck Mac** and the `adeck-daemon` CLI (optional TCP HTTP/SSE via `--http-bind` only when explicitly enabled).
  - Built-in **WeChat Claw (iLink)** fresh QR binding, long-polling, and proactive approval/completion push.
  - Built-in **Feishu CLI (`lark-cli`)** fresh profile adapter with automatic topic-scoped session isolation, `OnIt`/`DONE` reactions, and proactive thread notifications.

## Quick Start

```bash
cd AdeckDaemon
cargo test --workspace
cargo clippy --workspace --all-targets -- -D clippy::correctness
cargo build --release

# Inspect local environment and installed CLIs
./target/release/adeck-daemon doctor

# Start the headless daemon (UDS + HTTP/SSE + Hook UDS + Bot channels + Cron v2 + Watchdog)
./target/release/adeck-daemon serve --permission-policy auto_allow_read

# Or install as a background service (macOS LaunchAgent / Linux systemd user unit)
./target/release/adeck-daemon daemon

# Inspect active runtime configuration
./target/release/adeck-daemon config show

# Manage logical agents & long-term FTS5 memories via CLI
./target/release/adeck-daemon agent list
./target/release/adeck-daemon agent show devops
./target/release/adeck-daemon memory add "Prefer concise Rust diffs" --layer preference
./target/release/adeck-daemon memory search "Rust"

# Register, probe, verify reverse tunnel, and inject a remote SSH host
./target/release/adeck-daemon target add devbox --host 198.51.100.42 --user alice --inject-mode both
./target/release/adeck-daemon target probe devbox
./target/release/adeck-daemon target connect devbox
./target/release/adeck-daemon target test-tunnel devbox
./target/release/adeck-daemon target inject devbox --global

# Start an isolated session and chat with local Coordinator CLI (auto --resume across turns)
./target/release/adeck-daemon session new --title "Backend work" --agent coder
./target/release/adeck-daemon session ask <session_id> "Check target status and run tests on devbox"
./target/release/adeck-daemon session messages <session_id>
./target/release/adeck-daemon session search "devbox"

# Bind fresh WeChat Claw, Feishu CLI, or Webhook channels & send proactive messages
./target/release/adeck-daemon channel add-feishu --name my-feishu --profile default --default-chat-id oc_xxx --agent assistant
./target/release/adeck-daemon channel login-wechat --name my-wechat --agent assistant
./target/release/adeck-daemon channel add-webhook --name alerts --url https://example.com/hook --agent devops
./target/release/adeck-daemon bot send --channel my-feishu --text "Deploy completed!"

# Schedule a 5-field Cron v2 job with automatic channel delivery & run history
./target/release/adeck-daemon cron add weekday-check --schedule-kind cron --cron-expr "0 9 * * 1-5" --timezone Asia/Shanghai --agent devops --target devbox --workspace /path/to/repo --deliver-channel my-feishu --deliver-target oc_xxx --prompt "Run smoke checks"
./target/release/adeck-daemon cron runs weekday-check

# Connect headless daemon to a self-hosted Standalone relay (`adeck-gateway --standalone`)
./target/release/adeck-daemon remote login --server https://relay.example.com --username <user>
./target/release/adeck-daemon remote status
./target/release/adeck-daemon remote logout

# Manage portable cross-agent rules / skills / MCP config assets
./target/release/adeck-daemon config-asset add --kind rule --slug english-comments --title "English Comments" --payload-json '{"markdown":"Write all code comments in English."}'
./target/release/adeck-daemon config-asset list

# Export / import portable AI assets (offline backup)
./target/release/adeck-daemon sync export --output adeck-daemon-snapshot.json
./target/release/adeck-daemon sync import adeck-daemon-snapshot.json
```

## Standalone Linux Cross-Compilation

`AdeckDaemon` uses `rustls` (no OpenSSL) and bundled SQLite (no system `libsqlite3.so`), so it cross-compiles cleanly from macOS to standalone static Linux binaries using `rustup` + `zig cc` (zero Docker required).

```bash
# Default lightweight standalone matrix: x86_64 + aarch64 static musl binaries
AdeckDaemon/scripts/build-linux.sh

# Build a single architecture or clean Cargo target caches after staging
AdeckDaemon/scripts/build-linux.sh --target x86_64 --clean-target
AdeckDaemon/scripts/build-linux.sh --target aarch64 --clean-target

# List all supported Linux ABI targets (also supports *-gnu with --glibc <ver>, armv7, riscv64, etc.)
AdeckDaemon/scripts/build-linux.sh --list-targets
```

Artifacts are written to `out/adeck-daemon/linux/` (gitignored):

- `out/adeck-daemon/linux/x86_64-unknown-linux-musl/adeck-daemon` (`~6.5 MB` static ELF64)
- `out/adeck-daemon/linux/aarch64-unknown-linux-musl/adeck-daemon` (`~5.8 MB` static ELF64)
- `out/adeck-daemon/linux/adeck-daemon-v<version>-<target>.tar.gz` (`~3 MB` compressed release archives)
- `out/adeck-daemon/linux/SHA256SUMS`

### Deploy on a Remote Linux Host

```bash
# Upload and install on a Linux x86_64 (or aarch64) machine
scp out/adeck-daemon/linux/adeck-daemon-v0.1.1-x86_64-unknown-linux-musl.tar.gz user@host:/tmp/
ssh user@host 'mkdir -p ~/.local/bin && tar -xzf /tmp/adeck-daemon-v0.1.1-x86_64-unknown-linux-musl.tar.gz -C ~/.local/bin && chmod 0755 ~/.local/bin/adeck-daemon'

# Verify and install systemd --user background service on the Linux host
ssh user@host '~/.local/bin/adeck-daemon doctor && ~/.local/bin/adeck-daemon daemon'
```
