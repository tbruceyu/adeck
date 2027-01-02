# AdeckDaemon Rust Workspace Guide

This file governs `AdeckDaemon/`. The repository-root `../AGENTS.md`,
`../Rules/development.md`, `../Rules/remote-access.md`, and
`../.agents/rules/adeck-daemon-sole-agent-source.md` also apply.

## Crate Architecture & Dependency Boundaries

`AdeckDaemon` is a Rust 2024 workspace with six crates:

- `crates/adeck-agent-core` — Pure CLI Agent manifest, identity normalization,
  launch-flag parsing, transcript/store parsers, incremental session state,
  turn/tool/diff/checklist/usage/subagent/signal extractors, and streaming
  decoders. **Must stay independent of daemon runtime, HTTP servers, and UI.**
- `crates/adeck-protocol` — Shared wire types, E2EE v2 cryptographic primitives,
  and device/relay envelopes shared across daemon and gateway.
- `crates/adeck-daemon-core` — Domain models, configuration, and persistent
  SQLite storage (`state.db`) for bots, conversations, schedules, and cloud sync.
- `crates/adeck-daemon-runtime` — Bot execution engine, provider drivers, and
  channel connectors (Feishu, WeChat, Telegram, etc.).
- `crates/adeck-daemon` — Headless daemon binary exposing the authenticated
  loopback HTTP/SSE API (`/v1/agent-core/*`, `/v1/*`), local provider attach
  WebSocket (`/v1/providers/attach`), and remote `device_e2ee_v2` host runtime.
- `crates/adeck-gateway` — Standalone / cloud WebSocket & opaque E2EE splice
  relay server (`--standalone` mode with embedded SQLite).

Keep dependency arrows acyclic (`adeck-agent-core` and `adeck-protocol` at the
bottom; `adeck-daemon` and `adeck-gateway` at the top).

## Engineering Invariants

- **Sole owner of Agent session & transcript logic**: Implement every CLI Agent
  session discovery, `--resume`/`--continue`/PID resolution, transcript parser,
  checklist reducer, and `agents.detail`/`agents.sessions` fix here — never in
  upper layers (`../.agents/rules/adeck-daemon-sole-agent-source.md`). Always
  exclude Bot Coordinator and worker dispatch CLI sessions from interactive
  Agent History listings before applying `limit`
  (`../.agents/rules/bot-execution-history-isolation.md`).
- **Do not block Tokio worker threads**: Wrap synchronous SQLite queries
  (`rusqlite`), filesystem scans, and large transcript reads in
  `tokio::task::spawn_blocking` (or bounded worker pools) so HTTP, SSE, and
  WebSocket heartbeats remain responsive.
- **SQLite WAL & forward-compatible schemas**: Keep SQLite databases in WAL
  mode with idempotent additive migrations (`ALTER TABLE` / `CREATE TABLE IF NOT
  EXISTS`). Upper-layer clients MUST access daemon state strictly via `/v1/*`
  HTTP/WS endpoints — never by opening `state.db` directly.
- **Minimal-payload & bounded-memory APIs**: Support field selectors (`fields`),
  pagination (`limit`/`offset`/`tail`/`before_turn_index`), `ETag`/`304`, and
  bounded caches (`IncrementalSessionState`) on `/v1/agent-core/*` endpoints.
  Keep JSON wire contracts backward-compatible with older desktop/mobile clients.
- **Structured logging & privacy**: Use `tracing` (`info!`, `warn!`, `debug!`,
  `error!`) exclusively; never log passwords, Bearer tokens, raw user prompts,
  clipboard contents, or full transcript bodies
  (`../.agents/rules/concurrency-and-logging.md`).

## Commands

Run from `AdeckDaemon/`:

```bash
cargo test --workspace
cargo clippy --workspace --all-targets -- -D warnings
```

Standalone static Linux musl release archives (built as part of public macOS
releases per `../Rules/deployment.md`):

```bash
./scripts/build-linux.sh
```
