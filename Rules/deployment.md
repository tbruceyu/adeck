# Deployment Rules

Use `.agents/skills/deploy/SKILL.md` for every deployment, release, and
publication. This open-source repository directly owns the `macos`, `ios`, and
`all` targets; `server` and `website` targets are owned by the private
`tbruceyu/adeck-cloud` repository (delegated automatically when checked out
locally at gitignored `Private/Cloud/`).

## macOS app artifacts

- All compiled macOS app artifacts that users or release tooling consume belong
  under the repository-root `out/mac/` directory.
- `out/mac/Adeck.app` is the canonical runnable app bundle.
- `out/mac/Adeck.dmg` is the canonical local Release DMG path.
- `Desktop/Vendor/ghostty/zig-out/` and `Desktop/Mac/build/` are internal staging paths only. Do not
  publish, hand off, or verify final user-facing artifacts from those locations.
- Build native current-arch packages by default. Use
  `-Dxcframework-target=universal` only when the user explicitly asks for a
  universal Apple+Intel package.

## macOS local release and publication

- By default, "publish", "release", "ship", or "发布 X.Y.Z" means a native macOS
  DMG built locally (Official edition with `Private/Cloud/`), signed with
  **Developer ID Application**, notarized by Apple, stapled, and published to
  `tbruceyu/adeck` (public repository Releases) for direct download **together
  with the two standalone static Linux `adeck-daemon` release archives**
  (`x86_64-unknown-linux-musl` and `aarch64-unknown-linux-musl`, built via
  `AdeckDaemon/scripts/build-linux.sh`) and a combined `SHA256SUMS` file — **and
  syncing the homepage (`Private/Cloud/Website/index.html` in `adeck-cloud` +
  live `https://adeck.dev`) download URL, version badge, size, and SHA-256 to
  the newly published `vX.Y.Z` DMG**. Standalone edition releases (built without
  `Private/Cloud/`) publish separately to `tbruceyu/adeck-standalone` (renamed
  from the legacy `tbruceyu/adeck-releases` repo) so Official and Standalone
  Sparkle feeds remain strictly isolated.
  This is distribution outside the Mac App Store, not an App Store submission.
- Apple notarization is a security check for direct downloads, not App Store
  publishing. Do not switch to Apple Distribution signing, App Store submission,
  TestFlight, or an unnotarized package unless the user explicitly requests that
  different workflow. A valid Apple Distribution signature alone does not satisfy
  Gatekeeper for a public download.
- A publish request authorizes syncing the static homepage download metadata
  (`Private/Cloud/Website/index.html` in `adeck-cloud` -> `https://adeck.dev`
  via `deploy.sh website`) to the newly published `vX.Y.Z` release, but does not
  authorize installing or restarting the local app, restarting or deploying the
  backend Server API or iOS, or changing online Sparkle update configuration.
  Keep those operations separate and obey global production and remote-state
  safety rules. Local-only Release upgrades (`upgrade_local_release.sh` without
  a public GitHub release) must not change the homepage download URL.
- A Release build, DMG package, `/Applications` install, notarization, or GitHub
  publication requires an explicit current user request.
- A request to upgrade the local Release app (e.g. "升级 Release") or to install,
  replace, or update `/Applications/Adeck.app` counts as explicit
  authorization to compile a fresh Developer ID-signed Release build and upgrade
  through the **local Sparkle update flow** via
  `Desktop/Mac/dist/upgrade_local_release.sh` (auto-bumped `CFBundleVersion`,
  EdDSA-signed `Adeck.zip`, loopback `127.0.0.1` appcast, live Sparkle
  in-app update popup + session handover). **Consider the upgrade succeeded as
  soon as the running app fetches `appcast.xml` and pops up the Sparkle update
  dialog** — do not keep the session waiting for the user to click Install.
  `upgrade_local_release.sh` hands off the loopback HTTP server to a detached
  self-cleaning background reaper and exits `0` immediately after popup
  confirmation (keeping the local feed alive until installed, dismissed, or
  expired; pass `--wait` only when a caller explicitly needs foreground
  completion). Fall back to direct bundle replacement (without creating a
  backup copy of the previous bundle, and without quitting/relaunching a
  running instance) **only** when `/Applications/Adeck.app` is not running or
  its binary genuinely predates the live loopback trigger (one-time bootstrap);
  never silently overwrite a running Sparkle-capable app. Never copy an existing
  Debug bundle unless the user explicitly asks for Debug. Create a DMG only when
  requested or needed for a packaging or publication task.
- **Mandatory Release signing identity**: Every macOS Release build
  (`dev.adeck.mac`) — including local Release packaging, `/Applications/Adeck.app`
  installs, and public GitHub/Sparkle releases — MUST be signed with
  `Developer ID Application: Chongqing Youyou Sugar Technology Co., Ltd (7836NQDV3Q)`
  (Team ID `7836NQDV3Q`), hardened runtime, secure timestamp, and
  `Desktop/Mac/Adeck.entitlements`. Do not sign Release builds with
  `Apple Distribution` or ad-hoc `-` unless the user explicitly asks for an
  App Store / TestFlight workflow: switching identities breaks macOS TCC
  permissions against the installed Release app and fails Gatekeeper for direct
  downloads. Both `.agents/skills/build-macos-app/build.sh` and
  `.agents/skills/release/release.sh` enforce this identity by default.
- For publication, build with `-Doptimize=ReleaseFast` and stamp the output
  bundle's version and build before its final Developer ID signature.
- For packaging without installation, use the canonical build wrapper followed
  by `Desktop/Mac/dist/sign_developer_id.sh`, `package_dmg.sh`, and
  `notarize_dmg.sh`. The local `release.sh` installs even with `--no-open`; do
  not use it for a packaging-only publish request.
- Prefer an existing `notarytool` Keychain profile; the standard local profile
  name is `adeck-notary`. Verify authentication with `notarytool history` before
  submitting. Do not assume a documented example profile name was previously
  configured or that missing local credentials mean earlier packages were not
  notarized. Team API keys require an Issuer ID; Individual API keys must omit it.
  Apple ID with an app-specific password is another supported authentication
  method. Never request private keys or passwords in chat; use secure local
  configuration or interactive `notarytool store-credentials` prompts.
- For a new direct-download release, first verify that its release and tag are
  absent, build the two standalone Linux `adeck-daemon` static musl archives with
  `AdeckDaemon/scripts/build-linux.sh` (`out/adeck-daemon/linux/adeck-daemon-vX.Y.Z-x86_64-unknown-linux-musl.tar.gz`
  and `out/adeck-daemon/linux/adeck-daemon-vX.Y.Z-aarch64-unknown-linux-musl.tar.gz`)
  alongside a combined `SHA256SUMS` covering the DMG and both Linux archives,
  then use `gh release create vX.Y.Z <versioned-dmg> <linux-x86_64-tgz> <linux-aarch64-tgz> SHA256SUMS --repo tbruceyu/adeck --target main --latest=false --notes-file <notes>`
  (for Official/Cloud releases; pass `--repo tbruceyu/adeck-standalone` for
  Standalone releases).
  For an existing release, upload new uniquely named assets without `--clobber`.
  Replacing existing assets requires explicit authorization and must be permitted
  by global remote-state safety rules; verify the new public package first.
- Sparkle publication is a separate explicitly requested workflow, subject to
  global safety rules. Do not call `publish_sparkle_release.sh` for ordinary
  DMG publication: it can overwrite existing assets and rewrites the online
  appcast. Preserve Latest and the online appcast unless changes are explicitly
  requested and permitted. When publishing a stable Sparkle appcast item via
  `Desktop/Mac/dist/update_appcast_tag.py`, pass concise HTML release highlights
  through `ADECK_RELEASE_NOTES_HTML` or `ADECK_RELEASE_NOTES_HTML_FILE` so the
  in-app Update Adeck dialog displays key changes directly inside the release
  notes card instead of a bare GitHub link.
- Do not push a source repository `vX.Y.Z` tag for local-only publication; source
  tags can trigger GitHub Actions remote builds. Publish the locally produced
  artifacts directly to the release repository instead.
- Stable builds must use a clean Zig version string such as
  `-Dversion-string=X.Y.Z`. A pre-release suffix makes the running app select
  the nightly/tip update channel.
- **Mandatory homepage download sync on every public release**: After a new
  Official `vX.Y.Z` DMG is published and verified on `tbruceyu/adeck`, update
  `Private/Cloud/Website/index.html` in the private `adeck-cloud` repository
  (`#hero-download-btn` href, `#hero-version-chip`, `#dl-version-badge`,
  `#dl-size-badge`, `#card-download-btn` href, `#dl-sha-code`, and the SHA-256
  copy button `data-copy`) to match the exact published `Adeck-X.Y.Z.dmg` URL,
  version, size, and SHA-256, commit and push `adeck-cloud` to `origin/main`,
  sync the live static site via `.agents/skills/deploy/scripts/deploy.sh website`
  (delegating to `Private/Cloud/deploy/scripts/deploy.sh website`), and verify
  `https://adeck.dev` serves the updated `vX.Y.Z` download link and checksum.
- Verify direct-download releases end to end before reporting success: public
  DMG size and SHA-256, matching app bundle version/build, `adeck +version`,
  native binary architecture, app and DMG codesign verification, Apple `Accepted`
  status, app and DMG stapling validation, Gatekeeper assessment, plus public
  download checksum verification (`SHA256SUMS`), ELF64 static architecture
  checks for both Linux `adeck-daemon` archives (`x86_64` and `aarch64`), and live
  `https://adeck.dev` homepage download URL and SHA-256 verification. A failed
  notarization or Gatekeeper assessment stops the default public release.
  Verify public ZIP and appcast version/build/enclosure metadata additionally
  only when that separate Sparkle workflow was requested and permitted.

## Cloud server and website

Production backend (`Server/`), Web Console (`Web/`), public marketing/download
site (`Website/`), systemd/Nginx configs, and server deployment runbooks live in
the private repository `tbruceyu/adeck-cloud` (optionally checked out locally at
the gitignored `Private/Cloud/` directory). Consult
`Private/Cloud/deploy/README.md` before running `server` or `website` targets.

The open-source `AdeckDaemon/crates/adeck-gateway` crate provides the
event-driven Rust WebSocket gateway binary cross-compiled locally by the
private cloud deploy script when deploying the server.

## Safeguards

- Deploy only a committed `main` revision that has been pushed to `origin`.
- Stage only files changed by the current task. Leave unrelated or untracked
  user files untouched.
- Run the target's local validation before deploying. A failed validation stops
  deployment.
- When backend or `adeck-gateway` protocol changes require a production server
  rollout, follow the server deployment safeguards in
  `Private/Cloud/deploy/README.md`.
- A deployment report must include target, commit, artifact or service state,
  verification result, public URL, and any skipped unrelated files.
