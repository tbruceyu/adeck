---
name: macos-verifier
description: >-
  Launch the dedicated Adeck macOS and UI verification subagent (`macos-verifier`)
  to run isolated fast unit/i18n checks, CLI XCUITests, `adeck +ctl` flows,
  Peekaboo/screencapture visual inspection, and anti-blank-screen checks without
  touching `/Applications/Adeck.app`. Works across Claude Code, Codex, TraeCli,
  Cursor, Antigravity (`agy`), Gemini CLI, and OpenCode.
---

# Adeck macOS & UI Verification Subagent (`macos-verifier`)

Use this skill whenever the user asks to verify macOS/UI changes, test a bug fix,
run automated visual checks, or delegate QA to the dedicated verification subagent.

## Canonical Subagent Source & Multi-Agent Bindings

Single source of truth: `.agents/agents/macos-verifier.md`

Every supported Agent discovers `macos-verifier` natively:
- **Claude Code (`claude`)**: `.claude/agents/macos-verifier.md` (via `.claude -> .agents`) — delegate to `macos-verifier`.
- **Codex (`codex`)**: `.codex/agents/macos-verifier.toml` — spawn subagent `macos-verifier`.
- **TraeCli (`traecli` / `traex`)**: `.trae/agents/macos-verifier.toml` — spawn subagent `macos-verifier`.
- **Cursor (`cursor` / `agent`)**: `.cursor/agents/macos-verifier.md` (and `/verify-macos` command).
- **Gemini CLI (`gemini`)**: `.gemini/agents/macos-verifier.md` — delegate to `macos-verifier`.
- **OpenCode (`opencode`)**: `.opencode/agents/macos-verifier.md` — delegate via `@macos-verifier`.
- **Antigravity (`agy`)**: Define and invoke a dedicated subagent using the instructions below.
- **AdeckDaemon / CLI fallback**: Run `.agents/skills/macos-verifier/scripts/launch-verifier.sh [--agent <name>] "<scope>"`.

## How to Launch in Antigravity (`agy`)

When running inside Antigravity (`agy`), spawn a dedicated subagent rather than
cluttering the main conversation context:

1. Read `.agents/agents/macos-verifier.md` (strip YAML frontmatter).
2. Call `define_subagent` with:
   - `Name`: `macos-verifier`
   - `Description`: `Dedicated macOS and UI verification subagent for Adeck.`
   - `EnableWriteTools`: `true` (needed to run `verify.sh`, `xcodebuild`, `peekaboo`, `screencapture`, and clean up temp runs)
   - `SystemPrompt`: full body of `.agents/agents/macos-verifier.md`
3. Call `invoke_subagent` with:
   - `TypeName`: `macos-verifier`
   - `Role`: `macOS UI Verifier`
   - `Prompt`: exact files/features to verify, which layers to run (Layer 1 fast / Layer 2 XCUITest / Layer 3 live isolated visual check), and whether a fresh `out/mac/Adeck.app` is available.

## Verification Toolkit Quick Reference

All commands run from the repository root:

```bash
# 1. Check toolchain readiness (Xcode, Peekaboo, Debug app freshness, agent sync)
.agents/skills/macos-verifier/scripts/verify.sh doctor

# 2. Layer 1: Fast headless checks (no focus steal, no full app rebuild)
.agents/skills/macos-verifier/scripts/verify.sh fast --i18n --adeckkit --filter DiffReviewWindowTests

# 3. Layer 2: Deterministic XCUITest from CLI (exports screenshots)
.agents/skills/macos-verifier/scripts/verify.sh ui GhosttyCommandPaletteTests

# 4. Layer 3: Isolated live Debug instance + screenshot & blank-screen check
eval "$(.agents/skills/macos-verifier/scripts/verify.sh launch-isolated --fixture-git)"
.agents/skills/macos-verifier/scripts/verify.sh capture --pid "$PID" --out "$RUN_DIR/window.png"
.agents/skills/macos-verifier/scripts/verify.sh stop-isolated "$RUN_DIR"

# 5. Re-sync all 7 Agent bindings after editing .agents/agents/macos-verifier.md
.agents/skills/macos-verifier/scripts/sync-agent-configs.sh
```
