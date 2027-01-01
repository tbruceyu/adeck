# Swift 6 Concurrency, Memory & Safety Standards

All Swift code across `Desktop/Mac/`, `Desktop/Mac/AdeckKit/`, and
`Mobile/iOS/` MUST stay clean under Swift 6 strict concurrency and bounded
desktop/mobile memory rules.

## Mandatory Requirements

- **Explicit actor isolation**: Mark UI stores, view models, and AppKit/UIKit
  controllers `@MainActor`; keep heavy parsing, disk I/O, and network work off
  the main thread. Never introduce new `Sendable` or data-race warnings.
- **Cancelled, owned `Task` lifecycles**: Every background or debounced `Task`
  owned by a view or controller MUST be cancelled on close, disappear,
  deinit, or supersession — never leak orphaned polling or streaming tasks.
- **Modern SwiftUI state & identity**: Prefer `@Observable` for new models, use
  stable domain IDs in `ForEach`, and avoid monolithic views (soft 1,500-line
  file ceiling).
- **No blind force unwraps or plaintext secrets**: Avoid `!` / `try!` / `as!`
  in production paths; store tokens and secrets in Keychain (never
  `UserDefaults` or logs).
- **Resource reclamation**: Release offscreen Winc views, GPU surfaces, and
  preview controllers when closed or hidden, while guarding against blank-view
  reappearance bugs.

## Deep-Dive Guide

For detailed Swift 6 concurrency, view refactoring, and Swift Testing patterns,
load `.agents/skills/swift-craft/SKILL.md`.
