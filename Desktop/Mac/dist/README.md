<p align="left">
  <a href="../../../README.md">← Adeck README</a> · <a href="../../../README.zh-CN.md">简体中文</a> · <a href="../README.md">macOS App</a>
</p>

# Adeck Sparkle updates (macOS)

Adeck uses [Sparkle](https://sparkle-project.org/) with edition-isolated public
feeds hosted on GitHub Releases so Official (Cloud) and Standalone builds never
cross-update unintentionally:

- **Official (Cloud)**: `tbruceyu/adeck` (public open-source repository Releases)
- **Standalone**: `tbruceyu/adeck-standalone` (renamed from the legacy
  `tbruceyu/adeck-releases` repository so existing users automatically follow
  GitHub's redirect onto Standalone)

## Feeds

| Edition | Channel (`auto-update-channel`) | Appcast URL |
| --- | --- | --- |
| Official (Cloud) | `stable` | `https://github.com/tbruceyu/adeck/releases/download/appcast/appcast.xml` |
| Official (Cloud) | `tip` | `https://github.com/tbruceyu/adeck/releases/download/nightly/appcast.xml` |
| Standalone | `stable` | `https://github.com/tbruceyu/adeck-standalone/releases/download/appcast/appcast.xml` |
| Standalone | `tip` | `https://github.com/tbruceyu/adeck-standalone/releases/download/nightly/appcast.xml` |

Tip enclosures are `Adeck-nightly.zip` on the rolling `nightly` release.
Stable enclosures are `Adeck.zip` on tagged `vX.Y.Z` releases; the rolling
`appcast` release only hosts `appcast.xml`. The ZIP files remain the Sparkle
update payloads.

Standalone users running an officially Developer ID-signed Release build can
also explicitly choose **Upgrade to Official (Cloud)** from About or Settings
to perform a one-shot in-place Sparkle switch onto `tbruceyu/adeck` while
preserving local settings, TCC permissions, and active terminal sessions.

Each user-facing release also includes a drag-to-install DMG:

- Nightly: `Adeck-nightly.dmg`
- Stable: `Adeck-X.Y.Z.dmg`

The DMG contains `Adeck.app` and an `/Applications` shortcut. With the secrets
below configured, new stable releases are Developer ID signed, notarized, and
stapled. Nightly releases use the same Developer ID and notarization chain so
Sparkle always replaces the app with code signed by the same team.

By default, Adeck checks the selected channel once per week and asks before
downloading or installing an available update. Set `auto-update = off` to
disable automatic checks, or `auto-update = download` to opt into background
downloads.
Homebrew-managed installations leave updates to Homebrew.

Both `tbruceyu/adeck` and `tbruceyu/adeck-standalone` must be **public**
repositories so unauthenticated Sparkle clients and direct website downloads
do not receive HTTP 404.

## Developer ID and notarization

The App Store Connect app record and the Developer ID distribution identity are
separate. The `dev.adeck.mac` record is useful for App Store distribution, but
a DMG downloaded from GitHub needs a **Developer ID Application** certificate
and Apple notarization. It does not need a Mac App Store provisioning profile.

### 1. Create and export the Developer ID certificate

The Apple Developer team Account Holder creates **Developer ID Application**
under Certificates, Identifiers & Profiles. Install the downloaded certificate
on the Mac that created its certificate signing request, then export the
certificate **with its private key** from Keychain Access as a password-protected
`.p12`.

Confirm that the identity is usable:

```bash
security find-identity -v -p codesigning \
  | grep "Developer ID Application"
```

### 2. Create notarization credentials

In App Store Connect, create a **Team API key** under Users and Access →
Integrations. Download its `.p8` file once and retain its Key ID and Issuer ID.
Individual API keys do not support `notarytool`.

For local releases, store the credentials in Keychain:

```bash
xcrun notarytool store-credentials adeck-notary \
  --key ~/Downloads/AuthKey_KEYID.p8 \
  --key-id KEYID \
  --issuer ISSUER_UUID
```

Then build, sign, notarize, staple, and install locally:

```bash
.agents/skills/release/release.sh --no-open \
  --developer-id="Developer ID Application: Your Name (TEAMID)" \
  --notary-profile=adeck-notary
```

### 3. Configure GitHub Actions

Add these repository secrets:

| Secret | Value |
| --- | --- |
| `DEVELOPER_ID_APPLICATION_P12_BASE64` | `base64 -i DeveloperIDApplication.p12 | pbcopy` |
| `DEVELOPER_ID_APPLICATION_P12_PASSWORD` | Password used when exporting the `.p12` |
| `APPLE_NOTARY_KEY_P8_BASE64` | `base64 -i AuthKey_KEYID.p8 | pbcopy` |
| `APPLE_NOTARY_KEY_ID` | App Store Connect API Key ID |
| `APPLE_NOTARY_ISSUER_ID` | App Store Connect API Issuer ID |

Example with GitHub CLI:

```bash
base64 -i DeveloperIDApplication.p12 \
  | gh secret set DEVELOPER_ID_APPLICATION_P12_BASE64
printf '%s' 'YOUR_P12_PASSWORD' \
  | gh secret set DEVELOPER_ID_APPLICATION_P12_PASSWORD
base64 -i AuthKey_KEYID.p8 \
  | gh secret set APPLE_NOTARY_KEY_P8_BASE64
printf '%s' 'KEYID' | gh secret set APPLE_NOTARY_KEY_ID
printf '%s' 'ISSUER_UUID' | gh secret set APPLE_NOTARY_ISSUER_ID
```

`SPARKLE_PRIVATE_KEY` remains required for the ZIP update feed. The stable
workflow fails closed when Developer ID or notarization secrets are missing;
it never silently publishes an unnotarized stable DMG.

For publishing Standalone releases from CI, store `ADECK_RELEASES_TOKEN` as a
fine-grained personal access token scoped to `tbruceyu/adeck-standalone` with
repository **Contents: Read and write** permission. Official releases publish
directly to `tbruceyu/adeck`.

## EdDSA keys

Public key is in `Desktop/Mac/Adeck-Info.plist` as `SUPublicEDKey`.

Private key **must not** be committed.

### Local

```bash
# Already generated under Keychain account "adeck". Re-export if needed:
SPARKLE_BIN="$(find ~/Library/Developer/Xcode/DerivedData -path '*/artifacts/sparkle/Sparkle/bin/generate_keys' | head -1 | xargs dirname)"
"$SPARKLE_BIN/generate_keys" --account adeck -x ~/.config/adeck/sparkle_ed_private_key
chmod 600 ~/.config/adeck/sparkle_ed_private_key
```

Default local path for scripts: `~/.config/adeck/sparkle_ed_private_key`.
Override with `SPARKLE_PRIVATE_KEY_FILE` or set `SPARKLE_PRIVATE_KEY` to the
file contents.

### GitHub Actions

Add repository secret **`SPARKLE_PRIVATE_KEY`** with the exact contents of the
private key file (single line, base64). Nightly and stable publish workflows
fail if the secret is missing.

## Scripts

| Script | Purpose |
| --- | --- |
| `sign_developer_id.sh` | Sign nested code and the app with hardened runtime |
| `package_dmg.sh` | Package a signed `Adeck.app` with an Applications shortcut |
| `notarize_dmg.sh` | Sign, submit, staple, and validate a DMG (90-minute default wait) |
| `sign_and_appcast.sh` | Sign a ZIP and emit `appcast_new.xml` (tip or stable) |
| `publish_sparkle_release.sh` | Package ZIP + DMG, sign the ZIP, then publish |
| `update_appcast_tip.py` | Append tip item (expects `sign_update.txt` + `appcast.xml`) |
| `update_appcast_tag.py` | Append stable item |
| `symbolicate_report.sh` | Symbolicate stripped Release hang samples (`sample-*.txt`), HangDiagnostics folders, or `.ips` crash reports |
| `appcast_tip_seed.xml` / `appcast_stable_seed.xml` | Empty channel templates |

## Release Binary Stripping & dSYM Symbolication

Release builds produced via `.agents/skills/build-macos-app/build.sh` archive
the matching `Adeck.app.dSYM` before stripping the published executable
(`out/mac/Adeck.app/Contents/MacOS/adeck`):

- `out/mac/Adeck.app.dSYM.zip` is emitted alongside `out/mac/Adeck.app`.
- A persistent copy is archived automatically to
  `${ADECK_DSYM_ARCHIVE_DIR:-~/.local/share/adeck/dsyms}/Adeck-<version>-build<build>-<short-commit>-<UUID>.dSYM.zip`.
- Debug builds remain unstripped.

To symbolicate a user's `HangDiagnostics` directory, `sample-*.txt`, or macOS
`.ips` crash report with full function names and `File.swift:line` locations:

```bash
Desktop/Mac/dist/symbolicate_report.sh ~/Library/Logs/Adeck/Hangs/<timestamp>-pid-<pid>
Desktop/Mac/dist/symbolicate_report.sh /path/to/Adeck-2026-12-26.ips --stdout
```

Package a local app without publishing:

```bash
Desktop/Mac/dist/package_dmg.sh \
  --app out/mac/Adeck.app \
  --output out/mac/Adeck.dmg
```

Example (tip, after building `Adeck.app`):

```bash
Desktop/Mac/dist/publish_sparkle_release.sh tip \
  --app out/mac/Adeck.app \
  --dmg out/mac/Adeck.dmg \
  --private-key ~/.config/adeck/sparkle_ed_private_key
```

Example (stable `v1.2.3`, Official -> `tbruceyu/adeck`):

```bash
Desktop/Mac/dist/publish_sparkle_release.sh stable \
  --edition official \
  --app out/mac/Adeck.app \
  --version 1.2.3 \
  --dmg out/mac/Adeck.dmg \
  --private-key ~/.config/adeck/sparkle_ed_private_key
```

Example (stable `v1.2.3`, Standalone -> `tbruceyu/adeck-standalone`):

```bash
Desktop/Mac/dist/publish_sparkle_release.sh stable \
  --edition standalone \
  --app out/mac/Adeck.app \
  --version 1.2.3 \
  --dmg out/mac/Adeck.dmg \
  --private-key ~/.config/adeck/sparkle_ed_private_key
```
