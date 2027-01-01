---
name: rust-ffi-craft
description: Production-grade Rust, C-FFI, async Tokio, and security-audit engineering standards for AdeckDaemon, Desktop/AdeckDeskCore, and Desktop/Vendor/winc-embed. Use when writing, refactoring, or reviewing Rust crates, FFI boundaries, E2EE/SSH/RPC protocols, or security-sensitive code.
---

# Rust, FFI & Security Craft (`rust-ffi-craft`)

Apply these standards across `AdeckDaemon/`, `Desktop/AdeckDeskCore/`, and
`Desktop/Vendor/winc-embed/`.

## 1. Idiomatic Ownership & Error Handling

- **Design before `.clone()`**: When the borrow checker rejects code, rethink
  ownership/borrowing (`&str`, `Cow`, `Arc`, slicing) before reaching for
  `.clone()` in hot paths (transcript streaming, terminal frames, SSE dispatch).
- **Zero production `.unwrap()` / `.expect()`**: Never panic on untrusted input,
  disk I/O, UTF-8 decoding, JSON parsing, SQLite queries, or lock acquisition in
  library/daemon code. Reserve `.unwrap()` / `.expect()` strictly for tests or
  provably impossible invariants documented inline.
- **Structured error types**: Use `thiserror` for typed library errors
  (`adeck-agent-core`, `adeck-protocol`, `adeck-desk-core`) and `anyhow` at top-
  level binary/CLI boundaries (`adeck-daemon`, `adeck-gateway`).
- **Fail loudly, never swallow errors**: Avoid silent `let _ = ...` on fallible
  I/O, state persistence, or security checks; log with `tracing::warn!` or
  propagate explicitly.
- **Minimal visibility**: Start private -> `pub(crate)` -> `pub` only for
  intentional cross-crate APIs.

## 2. `unsafe` & C-FFI Boundary Discipline

Applies especially to `adeck-desk-core-ffi`, `adeck-remote-core-ffi`, and
`winc-embed`:

- **Mandatory `// SAFETY:` comments**: Every `unsafe { ... }` block MUST have an
  immediately preceding `// SAFETY:` comment explaining why every precondition
  (non-null, alignment, lifetime, aliasing, valid UTF-8/slice length) holds.
- **Mandatory `# Safety` docs**: Every `pub unsafe fn` MUST document caller
  preconditions in a `# Safety` rustdoc section (enforced by Clippy).
- **Defensive C boundary validation**: Validate every raw pointer for null,
  length bounds, and UTF-8 validity before creating slices or `&str`.
- **Never unwind across `extern "C"`**: Catch or prevent panics at every FFI
  entry point and map errors to explicit C status codes / nullable error buffers.
- **Explicit ownership pairs**: Every heap allocation returned across FFI MUST
  have a matching `*_free` function with documented allocator symmetry.

## 3. Async Tokio & Resource Bounds

- **Never block the Tokio executor**: Offload heavy SQLite/filesystem scans or
  synchronous subprocess calls via `tokio::task::spawn_blocking` or async APIs.
- **Bounded queues and caches**: Use bounded channels (`mpsc::channel(N)`),
  bounded caches/ring buffers, and explicit timeouts on all network/SSH/HTTP
  operations so slow peers cannot cause unbounded RSS growth.
- **Structured logging only**: Use `tracing` (`debug!`, `info!`, `warn!`,
  `error!`); never use `println!` / `eprintln!` in daemon/library paths (except
  intentional CLI stdout/stderr output).

## 4. Security Audit Checklist (E2EE, SSH RPC, Daemon IPC)

Whenever touching `adeck-protocol`, `adeck-gateway`, `adeck-daemon`, or
`adeck-desk-core`:
- **Cryptography**: Verify nonces are never reused, secrets are wrapped with
  `zeroize`, MAC/token comparisons use `subtle::ConstantTimeEq`, and no plaintext
  secrets/tokens are logged.
- **IPC / Network Trust Boundaries**: Keep credential/session endpoints strictly
  on peer-verified UDS (`SO_PEERCRED` / `LOCAL_PEERPID`) or authenticated
  loopback; validate all reverse-SSH RPC tokens and remote paths against path
  traversal (`..` / symlink escapes).
- **Supply Chain**: Only add permissive dependencies compatible with
  `Apache-2.0` (`MIT`, `Apache-2.0`, `BSD`, `ISC`, `Zlib`); never introduce
  GPL/AGPL or statically linked LGPL crates.

## 5. Fast Verification

Run focused checks after edits:
```bash
cargo test --manifest-path AdeckDaemon/Cargo.toml -p <crate>
cargo clippy --manifest-path Desktop/AdeckDeskCore/Cargo.toml --all-targets -- -D warnings
```
