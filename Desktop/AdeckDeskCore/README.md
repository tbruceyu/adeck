<p align="left">
  <a href="../../README.md">← Adeck README</a> · <a href="../../README.zh-CN.md">简体中文</a> · <a href="../Mac/README.md">macOS App</a> · <a href="../../AdeckDaemon/README.md">AdeckDaemon</a>
</p>

# AdeckDeskCore

Cross-platform Rust desktop core (`Desktop/AdeckDeskCore`) shared across Adeck desktop frontends — consumed by macOS Swift today via a thin C99 static library (`libadeck_desk_core.a`), and designed to power future Linux and Windows desktop clients directly via Rust or C ABI.

## Workspace Layout

| Path | Responsibility |
| --- | --- |
| `crates/adeck-desk-core/src/protocol.rs` | Length-prefixed binary RPC framing, image magic-byte validation, 20 MiB single / 50 MiB batch limits, safe ASCII filenames, POSIX path quoting |
| `crates/adeck-desk-core/src/helper_script.rs` | Canonical zero-install Python 3 remote RPC helper (`REMOTE_SSH_HELPER_PY`) |
| `crates/adeck-desk-core/src/peer_verify.rs` | OS kernel peer verification (macOS `LOCAL_PEERPID` + `getpeereid` + `proc_pidinfo`, Linux `SO_PEERCRED` + `/proc`) |
| `crates/adeck-desk-core/src/ssh_channel.rs` | `RemoteSshChannel` (in-memory 256-bit session token, chunked upload with progress & instant cancellation, allowlisted file/dir/search/write/git/CLI RPCs) & `RemoteSshChannelBroker` |
| `crates/adeck-desk-core/src/ssh_config.rs` | Read-only OpenSSH `~/.ssh/config` + recursive `Include` glob parser (cycle-guarded, first-match-wins) |
| `crates/adeck-desk-core/src/ssh_identity.rs` | OpenSSH argv & `+ssh` wrapper parser, non-interactive transport filter, remote shell prompt directory extractor, and interactive SSH clone-command builder |
| `crates/adeck-desk-core/src/remote_workspace.rs` | Remote POSIX path normalization, NUL-delimited directory/session/CLI list parsers, and deterministic SHA-256 local cache path layout |
| `crates/adeck-desk-core/src/daemon_paths.rs` | Canonical `AdeckDaemon` path resolution and live loopback `http.endpoint` discovery/validation |
| `crates/adeck-desk-core/src/daemon_client.rs` | Unified `AdeckDaemonClient` HTTP/1.1 (authenticated loopback TCP + UDS fallback, ETag, structured errors, port-rotation retry) and SSE (`text/event-stream`) client with cooperative cancellation |
| `crates/adeck-desk-core-ffi/` | Thin C99 static library (`libadeck_desk_core.a`) exposing `adeck_desk_*` functions declared in `include/adeck_desk_core.h` |
| `build.sh` | Builds and stages `libadeck_desk_core.a` into `Desktop/Mac/Vendor/AdeckDeskCore/` for Xcode |

## Commands

Run from the repository root (or inside `Desktop/AdeckDeskCore/`):

```bash
# Run cross-platform Rust unit & end-to-end tests
cargo test --manifest-path Desktop/AdeckDeskCore/Cargo.toml --workspace

# Strict zero-warning Clippy gate (matches CI)
cargo clippy --manifest-path Desktop/AdeckDeskCore/Cargo.toml --all-targets -- -D warnings

# Build and stage the macOS static library for Xcode
Desktop/AdeckDeskCore/build.sh --release --native
```
