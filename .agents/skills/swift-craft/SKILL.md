---
name: swift-craft
description: Expert Swift 6, SwiftUI, AppKit, and Swift Testing engineering standards for Adeck macOS (Desktop/Mac, AdeckKit) and iOS (Mobile/iOS). Use when writing or refactoring Swift views, stores, concurrency/Task pipelines, or unit tests to enforce strict concurrency, @Observable ergonomics, bounded memory/GPU usage, and zero main-thread blocking.
---

# Swift 6, SwiftUI & Apple Platform Craft (`swift-craft`)

Apply these practices whenever creating or refactoring Swift code in
`Desktop/Mac/`, `Desktop/Mac/AdeckKit/`, or `Mobile/iOS/`.

## 1. Swift 6 Concurrency & Actor Isolation

- **Explicit isolation boundaries**: Annotate UI stores, view models, and AppKit
  window/view controllers with `@MainActor`. Keep pure parsing, networking, and
  file I/O off the main actor.
- **Zero new `Sendable` / concurrency warnings**: Never capture mutable `var`
  state across `@Sendable` closures; use immutable snapshots, actors, or
  explicit locks (`OSAllocatedUnfairLock` / `NSLock`) when synchronizing shared
  state.
- **Structured Task lifecycle**: Every long-lived or debounced `Task` started by
  a view or controller MUST be stored and cancelled in `deinit`, `onDisappear`,
  `windowWillClose`, or superseded before starting a replacement. Never spawn
  untracked `Task.detached` loops without an explicit cancellation owner.
- **Non-blocking main thread**: Never add `DispatchSemaphore.wait()`, synchronous
  subprocess `waitUntilExit()`, or blocking disk/network calls on `@MainActor`
  (enforced by `.agents/scripts/check-code-boundaries.py`).

## 2. SwiftUI Performance & Modular View Architecture

- **Modern state ownership**: Prefer `@Observable` (macOS 14+ / iOS 18+) for new
  observable models; avoid unnecessary `ObservableObject` / `@Published` churn
  that invalidates entire view subtrees.
- **Stable view identity**: Never use `UUID()` or array indices as `ForEach` IDs
  for mutable collections; derive stable domain IDs so animations, focus, and
  scroll positions survive updates.
- **Keep views cohesive and modular**: Stay well below the 1,500-line soft file
  ceiling. Extract subviews, formatters, and pure state reducers into separate
  files rather than nesting 300-line `body` closures.
- **Bounded memory & GPU resources**: Release heavy hosted views (such as
  `WincEditorView`, image caches, or preview windows) when closed or hidden, and
  guard against blank screens when reclaiming offscreen buffers.
- **Respect the AdeckDaemon boundary**: Never parse CLI transcripts, JSONL logs,
  or external CLI SQLite files in Swift. Consume typed payloads from
  `adeck-daemon` (`/v1/agent-core/*`) asynchronously with bounded caches.

## 3. Safety, Security & Logging Hygiene

- **No blind force unwraps (`!`)** in production paths (including `as!`, `try!`,
  or unguarded array subscripts). Handle optional/error paths explicitly.
- **Keychain for secrets**: Store OAuth tokens, relay keys, and credentials in
  Keychain (or daemon secure storage) — never in `UserDefaults`, `AppStorage`,
  or plaintext logs.
- **Structured logging**: Use `OSLog.Logger` with explicit privacy annotations;
  never add `print(...)` or `NSLog(...)` in production code.
- **Bilingual copy**: Every user-visible string MUST ship with English and
  Simplified Chinese localizations and pass `.agents/scripts/check-localizations.sh`.

## 4. Testing Standards

- Prefer **Swift Testing** (`import Testing`, `@Test`, `#expect`, `#require`)
  for new unit tests, isolating state via ephemeral `UserDefaults(suiteName:)`
  and `FileManager.default.temporaryDirectory` (always cleaned up with `defer`).
- Validate open-source builds with `ADECK_OPEN_SOURCE_BUILD=1 swift test --package-path Desktop/Mac/AdeckKit --filter <SuiteOrTest>`.
