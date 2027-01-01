---
name: release
description: >-
  Compatibility entry for the Adeck local macOS Release script. Canonical
  release and publication rules live under the repository root deploy rules.
---

# Release Adeck Locally

The canonical release rules live at `Rules/deployment.md` and
`.agents/skills/deploy/SKILL.md`.

Every macOS Release build (`dev.adeck.mac`) — both local Release packaging /
`/Applications/Adeck.app` installation and public distribution — MUST be signed
with `Developer ID Application: Chongqing Youyou Sugar Technology Co., Ltd (7836NQDV3Q)`
(enforced by default in `build.sh` and `release.sh`; never sign Release builds
with `Apple Distribution` unless explicitly asked for App Store/TestFlight).

A default publish/release/ship request means Developer ID Application signing,
Apple notarization and stapling, and GitHub DMG distribution, not App Store
submission or Apple Distribution-only signing. Follow the canonical deploy
workflow for that request; use alternatives only when explicitly requested.

For local Release upgrades of `/Applications/Adeck.app`, prefer the local
Sparkle update flow so upgrades go through EdDSA + Developer ID verification and
session-preserving relaunch:

```bash
Desktop/Mac/dist/upgrade_local_release.sh
```

It builds a Developer ID-signed Release app at repository-root
`out/mac/Adeck.app`, bumps `CFBundleVersion` above the installed copy, serves
an EdDSA-signed `Adeck.zip` + loopback `appcast.xml` on `127.0.0.1`, and
triggers Sparkle in-app upgrade on the running `/Applications/Adeck.app`
(falling back to direct replacement only when not running or bootstrapping from
an older build).

The legacy direct-install script below remains available when a local DMG or
non-Sparkle install is specifically requested (it installs even with
`--no-open`; do not use it for packaging-only publication):

```bash
.agents/skills/release/release.sh --no-open
```

Packaging-only GitHub publication is covered by the root deploy skill and
standalone helpers; online Sparkle publication is separate. Do not push source
release tags for local-only publication.
