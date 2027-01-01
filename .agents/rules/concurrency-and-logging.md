# Concurrency, Main-Thread Responsiveness & Logging Discipline

Every macOS, `AdeckKit`, iOS, and Rust runtime component MUST keep UI and async
event loops non-blocking and emit structured, privacy-safe logs.

---

## 1. Zero Main-Thread Blocking (macOS & iOS)

- **Never add new `DispatchSemaphore.wait` bridges in production app code** to
  wait synchronously on network/HTTP requests, `adeck-daemon` loopback IPC,
  disk I/O, SQLite queries, or subprocesses.
- **Prefer Swift Concurrency (`async`/`await`)**: Perform daemon RPCs, file
  reads, and process inspections asynchronously with task cancellation and
  bounded concurrency, publishing results back on `@MainActor`.
- **Legacy `*Sync` bridge guardrails**:
  - Existing `*Sync` helpers in `AdeckDaemonAgentClient` and
    `AdeckDaemonStoreClient` exist only for background worker threads and
    synchronous unit tests; do not introduce new `@MainActor` callers.
  - Pure deterministic lookups (manifest aliases, model presets, display names,
    launch-flag extraction/dedup) must use bounded in-memory caches with
    non-blocking background refresh on main-thread cold misses where safe.
  - Any remaining unavoidable main-thread loopback sync call in production is
    hard-capped (`<= 0.35s`, single attempt, structured warning via
    `AdeckDaemonLoopbackTransport.effectiveSyncTransportPolicy`) so a restarting
    or wedged daemon can never beachball the app.
- **Rust Tokio workers (`AdeckDaemon/`)**: Offload blocking `rusqlite`,
  directory walks, and heavy transcript parsing via `tokio::task::spawn_blocking`
  (see `AdeckDaemon/AGENTS.md`).

---

## 2. Structured Logging & Privacy

- **macOS / AdeckKit / iOS**: Use `OSLog.Logger` (`import OSLog`) with a clear
  `subsystem` (`Bundle.main.bundleIdentifier ?? "dev.adeck.mac"`) and module
  `category`. **Never add bare `print(` or `NSLog(` in production app targets.**
- **Rust (`AdeckDaemon/`)**: Use `tracing` macros (`debug!`, `info!`, `warn!`,
  `error!`) — never bare `println!` / `eprintln!` in daemon/gateway library or
  runtime paths (CLI stdout output for user commands excepted).
- **Privacy redaction**: Never log passwords, OAuth/Bearer tokens, API keys,
  user prompt text, clipboard contents, or raw terminal/transcript output. Log
  only IDs, states, counts, durations, error codes, and sanitized paths.

---

## 3. Automated Enforcement

`.agents/scripts/check-code-boundaries.py` (run in L1 `./Testing/pipeline/run.sh --stage fast`)
enforces a strict baseline against new `DispatchSemaphore(` waits and new
`print(` / `NSLog(` calls in `Desktop/Mac/Sources/` and
`Desktop/Mac/AdeckKit/Sources/`, as well as a zero-violation (`0`) ceiling on
`upper-layer-sqlite` and `upper-layer-transcript-path` across
`Desktop/Mac/Sources/`, `Desktop/Mac/AdeckKit/Sources/`, and
`Mobile/iOS/AdeckMobile/`. Existing baseline entries are frozen and may
only shrink as legacy call sites are migrated.
