---
name: systematic-debugging
description: Root-cause debugging and tiered evidence-based verification workflow for Adeck. Use whenever diagnosing a bug, regression, flaky test, crash, hang, blank screen, or protocol desync, and before claiming any non-trivial code fix is complete. Combines structured 4-phase root-cause analysis with fast L0/L1/L2 verification tiers so everyday iterations stay fast (5–30s) without sacrificing rigor.
---

# Systematic Debugging & Tiered Verification

Never guess-and-patch. Never claim a fix works without fresh post-edit command
evidence scoped honestly to what changed.

## Part 1: Four-Phase Root-Cause Loop

1. **Reproduce & Pin the Symptom**
   - Capture exact failure evidence first: failing test, stack trace, log line,
     HTTP/JSON payload, or screenshot.
   - Confirm whether the failure is in `AdeckDaemon` (sole Agent protocol/session
     source), `Desktop/AdeckDeskCore`, `Desktop/Mac`, `Mobile/iOS`, or Ghostty/Winc.
   - Never add speculative retries, sleep delays, or fallback patches before
     naming the exact failing invariant.

2. **Form a Falsifiable Hypothesis**
   - State the suspected cause and predict what a targeted probe (read, log, or
     minimal unit test) will show.
   - Check recent git history (`git log -n 10 --oneline -- <path>`) when a bug
     looks like a regression.
   - If the first hypothesis is disproved, revert any diagnostic edits and form
     a new hypothesis — never stack Band-Aids on top of failed attempts.

3. **Isolate Root Cause & Write Minimal Regression Test**
   - Fix the problem at the owning layer (e.g., Agent parsing/session bugs MUST
     be fixed in `AdeckDaemon/`, never patched around in Swift).
   - Write the smallest deterministic unit test that fails before your fix and
     passes after it.

4. **Verify With Fresh Post-Edit Evidence (Tiered)**
   - Run the smallest sufficient verification tier **after your final edit**,
     combining independent checks into one shell command to avoid extra turns.

## Part 2: Adeck Tiered Verification (Fast by Default)

Choose the matching tier based on blast radius — never waste minutes on a full
`.app` build for ordinary code edits unless the user explicitly requested a build:

| Tier | When to Use | Exact Commands | Typical Time |
| --- | --- | --- | --- |
| **L0 · Hygiene** | Docs, rules, copy-only edits | `python3 .agents/scripts/check-sensitive-leaks.py && python3 .agents/scripts/check-rules-sync.py --diff origin/main` (+ `.agents/scripts/check-localizations.sh` if UI strings changed) | **1–3s** |
| **L1 · Focused (Default)** | Ordinary bug fixes & single-module features | Run only the impacted crate/test filter + L0 gates:<br>- Rust: `cargo test --manifest-path AdeckDaemon/Cargo.toml -p <crate> <filter>` or `cargo test --manifest-path Desktop/AdeckDeskCore/Cargo.toml --workspace`<br>- SwiftPM: `ADECK_OPEN_SOURCE_BUILD=1 swift test --package-path Desktop/Mac/AdeckKit --filter <Test>`<br>- Zig: `(cd Desktop/Vendor/ghostty && zig build test -Dtest-filter=<name>)`<br>- Appcast: `python3 Desktop/Mac/dist/test_appcast.py` | **5–30s** |
| **L2 · End-to-End (On Demand)** | Cross-layer protocol changes, visual/window refactors, or pre-release | Delegate visual/anti-blank checks to `macos-verifier` (`verify.sh fast` / `verify.sh ui`) or run `./Testing/pipeline/run.sh --diff origin/main` / `--stage agent` | **1–5 min** |

## Honest Completion Contract

Before reporting completion:
1. Every claimed passing check MUST have executed **after** the final file edit.
2. Quote exact verified scope (e.g., crate/filter/test count) and explicitly
   state anything intentionally not run (e.g., full macOS `.app` bundle not
   rebuilt per repo rule).
3. If any check fails, fix the root cause before reporting — never bury warnings
   or re-run hoping a flake turns green.
