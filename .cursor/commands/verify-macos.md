# Verify Adeck macOS & UI Changes

Delegate verification to the dedicated `macos-verifier` subagent defined in
`.agents/agents/macos-verifier.md` (also registered at `.cursor/agents/macos-verifier.md`).

Quick CLI entry points from the repository root:

```bash
# Check toolchain readiness (Xcode, Peekaboo, Debug app, subagent sync)
.agents/skills/macos-verifier/scripts/verify.sh doctor

# Fast headless verification (no focus steal, no full .app rebuild)
.agents/skills/macos-verifier/scripts/verify.sh fast --i18n --adeckkit

# CLI XCUITest with isolated config/sockets and screenshot artifacts
.agents/skills/macos-verifier/scripts/verify.sh ui
```

Never touch `/Applications/Adeck.app`; always use isolated Debug runs and tear
them down with `verify.sh stop-isolated <run-dir>`.
