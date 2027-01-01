# Build the Adeck macOS App

Build the Adeck macOS app and guarantee `out/mac/Adeck.app` is the fresh
bundle. Always build through the wrapper script — never a bare `zig build`
(the system Zig is 0.16.x and the Xcode SDK can't link Zig's `aarch64-macos`
target; the wrapper pins Zig 0.15.2 and applies the macOS SDK shim):

```bash
.agents/skills/build-macos-app/build.sh
```

Pass any extra `zig build` flags through as arguments (e.g.
`-Doptimize=ReleaseFast`). Every build must regenerate the `.app`.

The script verifies the inner binary `Contents/MacOS/adeck` is fresh and
prints the `open` command. The full rationale lives in the `build-macos-app`
skill (`.agents/skills/build-macos-app/SKILL.md`) and the always-on rule
`.cursor/rules/macos-build-output.mdc`.
