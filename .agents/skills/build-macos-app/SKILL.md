---
name: build-macos-app
description: >-
  Compiles the Adeck macOS app (.app) on this machine. Activates whenever
  the user asks to build, compile, or rebuild the app/project, regenerate
  Adeck.app, or run a build. Handles the pinned Zig 0.17.0 toolchain and the
  macOS SDK workaround that a plain `zig build` gets wrong here.
---

# Build the Adeck macOS App

Before every build/compile, sync with remote first so the app is built from the
latest node:

```bash
git fetch origin && git pull --ff-only origin $(git branch --show-current)
```

If local changes, conflicts, or a detached HEAD prevent the pull, stop and
resolve that first; never intentionally build from a stale checkout.

Always build through the wrapper script — it publishes the runnable bundle to
the repository-root `out/mac/Adeck.app` and verifies freshness. A normal
build does not create a DMG; it removes any stale `out/mac/Adeck.dmg` left by
an earlier release. `Desktop/Vendor/ghostty/zig-out/` and `Desktop/Mac/build/`
are internal staging only:

```bash
.agents/skills/build-macos-app/build.sh
```

Forward extra `zig build` flags as arguments, e.g. a release build:

```bash
.agents/skills/build-macos-app/build.sh -Doptimize=ReleaseFast
```

By default the wrapper builds a **native** (current-arch, e.g. arm64-only)
app — about half the size of a universal build, which is all that's needed
for local dev. To produce a distributable universal binary, override it:

```bash
.agents/skills/build-macos-app/build.sh -Dxcframework-target=universal
```

**Every build must produce the `.app`** — it is the bundle the user actually
runs. Build through the wrapper above; do not skip the macOS app bundle.

## Why a wrapper is required

A plain `zig build` fails on this machine for two reasons:

1. **Zig version** — the system `zig` is 0.16.x, but the project pins **0.17.0**
   (`build.zig.zon`). `build.zig` itself will not compile under 0.16.
2. **macOS SDK** — the installed Xcode SDK is `MacOSX26.x`, whose `libSystem.tbd`
   only exposes the `arm64e-macos` slice, not plain `arm64-macos`. Zig 0.17.0
   (target `aarch64-macos`) therefore cannot link libSystem against it, failing
   with `undefined symbol: _clock_gettime`, `_malloc_size`, etc. — even for the
   build runner.

The script fixes both:

- Uses a pinned **Zig 0.17.0** toolchain (`GHOSTTY_ZIG`, else
  `~/zig-toolchain/...` or `~/.cache/ghostty-zig/...`).
- Points Zig's native SDK detection at a **MacOSX15.x SDK** (`GHOSTTY_MACOS_SDK`,
  else `~/macos-sdks/MacOSX15.5.sdk`) via a tiny `xcrun` shim on `PATH`. The shim
  only rewrites `--show-sdk-path`/`--show-sdk-version`; **xcodebuild/Swift keep
  using Xcode's own SDK** and are unaffected, so the app links and runs.

Do **not** pass `--sysroot` to `zig build` yourself: `build.zig` already adds
`-L <sdk>/usr/lib`, and a top-level `--sysroot` makes Zig resolve that path
relative to the sysroot, producing a doubled `<sdk>/<sdk>/usr/lib` and a
`FileNotFound`. The shim is the correct mechanism.

## After building

The wrapper builds `Desktop/Vendor/winc-embed`, builds `GhosttyKit.xcframework` +
resources in `Desktop/Vendor/ghostty/zig-out/`, compiles `Desktop/Mac/Adeck.xcodeproj`
into `Desktop/Mac/build/<config>/Adeck.app`, embeds `adeck-daemon`, and
publishes the bundle to `out/mac/Adeck.app`. The script confirms the published
inner Mach-O binary (`Contents/MacOS/adeck`, lowercase) is fresh. macOS reuses a
running instance, so fully quit any running Adeck (`Cmd+Q`) before:

```bash
open out/mac/Adeck.app
```

See also the always-on rule `.cursor/rules/macos-build-output.mdc`, which
requires `out/mac/Adeck.app` to reflect the latest build.
