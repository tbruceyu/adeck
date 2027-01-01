---
name: deploy
description: Deploy Adeck by selectable target. Use when asked to deploy, publish, release, restart, or sync the macOS app, the iOS app, or (when the private adeck-cloud checkout is present) Adeck Cloud Server/Website. Supports macos, ios, all, server, and website, plus dry-run and explicit server restart handling.
---

# Deploy Adeck

Use `scripts/deploy.sh` for deterministic target operations. Read
`Rules/deployment.md` and `Rules/desktop-app.md` before running it. This is the
canonical rule entry for macOS, iOS, and formal GitHub/Sparkle publication.
Production Cloud Server and Website deployment runbooks live in the private
`tbruceyu/adeck-cloud` repository (`Private/Cloud/deploy/README.md` when checked
out locally).

## Targets

- `macos`: build and publish `out/mac/Adeck.app` with the canonical app
  wrapper.
- `ios`: regenerate the Xcode project and build the iOS Simulator target. It
  does not upload to TestFlight because signing and App Store credentials are
  not stored in this repository.
- `all`: run `macos` and `ios`.
- `server` (delegated): owned by the private `tbruceyu/adeck-cloud` repository.
  When checked out locally at `Private/Cloud/`, `scripts/deploy.sh server`
  delegates to `Private/Cloud/deploy/scripts/deploy.sh server` (with
  `ADECK_CLIENT_REPO` set to this repo for `adeck-gateway` cross-compilation).
  Server restart requires `--restart`.
- `website` (delegated): owned by the private `tbruceyu/adeck-cloud` repository.
  When checked out locally at `Private/Cloud/`, `scripts/deploy.sh website`
  delegates to `Private/Cloud/deploy/scripts/deploy.sh website`.

## macOS Build And Release

- **Mandatory Release signing identity**: Every macOS Release build
  (`dev.adeck.mac`) — local packaging, `/Applications/Adeck.app` installs,
  and public releases — MUST be signed with
  `Developer ID Application: Chongqing Youyou Sugar Technology Co., Ltd (7836NQDV3Q)`
  (enforced by default in `.agents/skills/build-macos-app/build.sh` and
  `.agents/skills/release/release.sh`). Never sign Release builds with
  `Apple Distribution` unless explicitly asked for App Store/TestFlight.
- Default meaning of "publish", "release", "ship", or "发布 X.Y.Z": locally build
  a native macOS DMG, sign the app and DMG with **Developer ID Application**,
  notarize and staple them, also build the two standalone static Linux
  `adeck-daemon` archives (`x86_64-unknown-linux-musl` and
  `aarch64-unknown-linux-musl`) via `AdeckDaemon/scripts/build-linux.sh` plus a
  combined `SHA256SUMS`, publish all Official (Cloud) assets to `tbruceyu/adeck`
  (or Standalone assets to `tbruceyu/adeck-standalone`), and
  **sync the homepage download URL, version, size, and SHA-256 in the private
  `adeck-cloud` repo (`Private/Cloud/Website/index.html`) and live
  `https://adeck.dev` via `deploy.sh website`**. This is direct GitHub
  distribution, **not App Store submission**. Apple notarization is not App
  Store publishing. Use Apple Distribution-only signing, skip notarization, or
  submit to App Store/TestFlight only when explicitly asked.
- Publication authorizes syncing the static homepage (`Website/index.html` in
  `adeck-cloud` -> `https://adeck.dev` via `deploy.sh website`), but does not
  imply local installation/relaunch, backend Server API restart or iOS
  deployment, or permission to change online Sparkle update configuration. Obey
  global safety rules. Local-only Release upgrades (`upgrade_local_release.sh`)
  do not change the homepage download URL.
- Debug build: `.agents/skills/build-macos-app/build.sh`. It produces
  `out/mac/Adeck.app`; `Desktop/Vendor/ghostty/zig-out/` and `Desktop/Mac/build/`
  are internal staging only.
- Explicit local Release installation: `.agents/skills/release/release.sh`.
  It installs even with `--no-open`, which only suppresses launching. Replace
  `/Applications/Adeck.app` directly without creating a backup of the old
  bundle, and keep the running instance open unless restart is requested.
- Packaging-only publication: use the canonical build wrapper with
  `-Doptimize=ReleaseFast -Dversion-string=X.Y.Z` and
  `ADECK_CODESIGN_IDENTITY` set to the existing Developer ID Application
  identity. Stamp the output bundle's version/build, then use
  `Desktop/Mac/dist/sign_developer_id.sh`, `package_dmg.sh`, and
  `notarize_dmg.sh`. Do not use the install script for packaging-only
  publication.
- Prefer existing local notarization credentials, normally the `adeck-notary`
  Keychain profile. Check `notarytool history` first. Team API keys require
  `--issuer`; Individual API keys must omit it. Apple ID with an app-specific
  password is also supported. Do not request secrets in chat; use secure local
  configuration or interactive `notarytool store-credentials` prompts.
- Default direct-download publication: verify a new release/tag is absent,
  build the two standalone Linux `adeck-daemon` archives via
  `AdeckDaemon/scripts/build-linux.sh`, generate a combined `SHA256SUMS`
  covering the DMG and both Linux archives, then use `gh release create vX.Y.Z
  <versioned-dmg> <linux-x86_64-tgz> <linux-aarch64-tgz> SHA256SUMS --repo
  tbruceyu/adeck --target main --latest=false --notes-file <notes>` (use
  `--repo tbruceyu/adeck-standalone` for Standalone releases).
  For an existing release, add uniquely named assets without `--clobber`.
  Replacement requires explicit authorization, global safety compliance, and
  verification of the new public package first.
- Do not run `publish_sparkle_release.sh` for ordinary DMG publication. It can
  clobber assets and changes the online appcast. Sparkle/Latest changes are
  separate operations requiring an explicit request and global safety
  compliance.
- Do not rely on GitHub Actions when the user asks for local-only publication.
  Public Official Sparkle/GitHub release assets live in `tbruceyu/adeck`, and
  Standalone Sparkle/GitHub release assets live in `tbruceyu/adeck-standalone`.
- Default macOS builds are native current-arch, which keeps package size small.
  Add `-Dxcframework-target=universal` only when the user explicitly asks for a
  universal Apple+Intel package.
- A stable published build must use a clean Zig version string such as
  `-Dversion-string=X.Y.Z`; pre-release suffixes select the nightly/tip update
  channel.
- **Homepage download sync**: After publishing and verifying Official `vX.Y.Z` on
  `tbruceyu/adeck`, update `Private/Cloud/Website/index.html` in the
  private `adeck-cloud` repo (`#hero-download-btn`, `#hero-version-chip`,
  `#dl-version-badge`, `#dl-size-badge`, `#card-download-btn`, `#dl-sha-code`,
  and the SHA-256 `data-copy` attribute) with the published `Adeck-X.Y.Z.dmg`
  URL, size, and SHA-256, commit and push `adeck-cloud` to `origin/main`, run
  `.agents/skills/deploy/scripts/deploy.sh website` (or
  `Private/Cloud/deploy/scripts/deploy.sh website`), and verify
  `https://adeck.dev/` reflects the new download URL and SHA-256.
- Verify direct-download release artifacts before reporting success: public DMG
  size and SHA-256, `CFBundleShortVersionString`, `CFBundleVersion`,
  `adeck +version`, binary architecture, app and DMG codesign verification,
  Apple notarization `Accepted` status, `xcrun stapler validate` for app and
  DMG, `spctl --assess` for app and DMG, public download checksum verification
  (`SHA256SUMS`), static ELF64 verification for both Linux `adeck-daemon`
  archives (`x86_64` and `aarch64`), and live `https://adeck.dev` homepage
  download URL/checksum verification. Failed notarization or Gatekeeper
  assessment stops the default public release. Verify public ZIP and appcast
  metadata additionally only for a requested and permitted Sparkle publication.

## Workflow

1. Run `git fetch origin main` and compare `main...origin/main`. Rebase before
   deployment if behind. Do not hide conflicts with reset.
2. Inspect `git status --short`. Identify files changed in the current task,
   files outside the target, and unrelated existing changes. Stage only
   explicit current-task paths. Never use `git add .`, `git add -A`, or amend.
3. Commit and push current-task files if necessary. If the target code is
   already committed, confirm `HEAD == origin/main`.
4. Run `.agents/skills/deploy/scripts/deploy.sh <target> [--dry-run] [--restart]`.
   `--dry-run` performs checks and prints operations without changing the
   target.
5. Report the deployed commit, validations, service/artifact state, public
   endpoint or release URL, and all skipped unrelated changes.
