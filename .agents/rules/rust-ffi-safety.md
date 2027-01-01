# Rust & C-FFI Safety Standards

All Rust crates in `AdeckDaemon/`, `Desktop/AdeckDeskCore/`, and
`Desktop/Vendor/winc-embed/` MUST uphold strict memory, FFI, and security
safety invariants.

## Mandatory Requirements

- **No production `.unwrap()` / `.expect()`**: Handle all fallible I/O, JSON,
  UTF-8, SQLite, network, and parsing paths with `Result` / `Option` (`thiserror`
  in libraries, `anyhow` at binary boundaries). Do not swallow critical errors
  with bare `let _ = ...`.
- **Strict `unsafe` & FFI discipline**:
  - Every `unsafe` block MUST carry an inline `// SAFETY:` justification.
  - Every `pub unsafe fn` MUST document preconditions in a `# Safety` rustdoc
    section.
  - Validate raw pointers (non-null, length, UTF-8) at every `extern "C"` entry
    point, never allow Rust panics to unwind across FFI, and pair every
    FFI-allocated buffer with an explicit free function.
- **Bounded async & resources**: Never block Tokio worker threads with heavy
  synchronous I/O; use bounded channels/caches and explicit timeouts on all
  network, SSH, and IPC calls.
- **Cryptography & trust boundaries**: Use `zeroize` for key material,
  `subtle::ConstantTimeEq` for secret/token comparisons, never log credentials,
  and validate paths/tokens on all reverse-SSH RPC and loopback/UDS endpoints.
- **Clippy & correctness**: Fix all `clippy::correctness` errors immediately;
  keep `Desktop/AdeckDeskCore/` zero-warning under
  `cargo clippy --all-targets -- -D warnings`, and introduce zero new Clippy
  warnings in `AdeckDaemon/`.

## Deep-Dive Guide

For detailed ownership, FFI, and security audit checklists, load
`.agents/skills/rust-ffi-craft/SKILL.md`.
