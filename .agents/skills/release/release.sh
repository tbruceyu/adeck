#!/usr/bin/env bash
#
# Build a Release Adeck.app, package a DMG, and install it for local use.
#
# WHAT IT DOES
#   1. Builds a Release-optimized bundle via the build-macos-app wrapper
#      (`-Doptimize=ReleaseFast`, which builds the Swift app in the
#      "ReleaseLocal" xcodebuild configuration) -> repository-root
#      out/mac/Adeck.app.
#   2. Packages repository-root out/mac/Adeck.dmg with Adeck.app + an
#      Applications link.
#   3. Installs it to /Applications/Adeck.app (replacing any prior copy).
#   4. Launches it if Adeck isn't already running; otherwise tells you to
#      quit & relaunch so the new version takes effect.
#
# USAGE
#   .agents/skills/release/release.sh [options] [extra `zig build` args...]
#
# OPTIONS
#   --relaunch        Quit a running Adeck and reopen the installed copy.
#                     (Do NOT use this from inside the Adeck you want to
#                     keep — it will close that window/session.)
#   --no-open         Install only; never launch.
#   --no-dmg          Skip creating the DMG.
#   --dest=<dir>      Install directory (default: /Applications).
#   --dmg-output=<p>  DMG output path (default: repository-root
#                     out/mac/Adeck.dmg).
#   --developer-id=<identity>
#                     Developer ID Application signing identity. Defaults to
#                     "Developer ID Application: Chongqing Youyou Sugar Technology Co., Ltd (7836NQDV3Q)".
#   --notary-profile=<name>
#                     Submit and staple the DMG using a notarytool Keychain
#                     profile.
#   --optimize=<lvl>  Zig optimize level (default: ReleaseFast).
#   Extra args are forwarded to `zig build`, e.g.
#   `-Dxcframework-target=universal` for a universal (Intel+Apple) build.
#
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
workspace_root="$(cd "$script_dir/../../.." && pwd)"
mac_root="$workspace_root/Desktop/Mac"
cd "$workspace_root"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# --- parse our flags; forward everything else to the build wrapper ----------
OPTIMIZE="ReleaseFast"
DEST_DIR="/Applications"
RELAUNCH=0
DO_OPEN=1
CREATE_DMG=1
DMG_OUTPUT="$workspace_root/out/mac/Adeck.dmg"
DEFAULT_DEVELOPER_ID="Developer ID Application: Chongqing Youyou Sugar Technology Co., Ltd (7836NQDV3Q)"
DEVELOPER_ID="${ADECK_CODESIGN_IDENTITY:-$DEFAULT_DEVELOPER_ID}"
NOTARY_PROFILE=""
build_args=()
for arg in "$@"; do
  case "$arg" in
    --relaunch)   RELAUNCH=1 ;;
    --no-open)    DO_OPEN=0 ;;
    --no-dmg)     CREATE_DMG=0 ;;
    --dest=*)     DEST_DIR="${arg#*=}" ;;
    --dmg-output=*) DMG_OUTPUT="${arg#*=}" ;;
    --developer-id=*) DEVELOPER_ID="${arg#*=}" ;;
    --notary-profile=*) NOTARY_PROFILE="${arg#*=}" ;;
    --optimize=*) OPTIMIZE="${arg#*=}" ;;
    *)            build_args+=("$arg") ;;
  esac
done
if [[ "$DEVELOPER_ID" != "Developer ID Application:"* ]] \
    && [ "${ADECK_ALLOW_NON_DEVELOPER_ID_RELEASE:-0}" != "1" ]; then
  die "Release builds must be signed with a Developer ID Application identity (got '$DEVELOPER_ID')"
fi
if [ "$CREATE_DMG" -eq 0 ] && [ -n "$NOTARY_PROFILE" ]; then
  die "--notary-profile cannot be used with --no-dmg"
fi

builder="$workspace_root/.agents/skills/build-macos-app/build.sh"
[ -x "$builder" ] || die "build wrapper not found at $builder"

# --- 1. build and Developer ID-sign the Release bundle (out/mac/Adeck.app) ---
log "building Release ($OPTIMIZE) Adeck.app…"
export ADECK_CODESIGN_IDENTITY="$DEVELOPER_ID"
"$builder" -Doptimize="$OPTIMIZE" ${build_args[@]+"${build_args[@]}"}

src="$workspace_root/out/mac/Adeck.app"
[ -x "$src/Contents/MacOS/adeck" ] || die "release build did not produce $src"

# --- 2. verify Developer ID signature on the app ----------------------------
if ! codesign -dvv "$src" 2>&1 | grep -Fq "Authority=$DEVELOPER_ID"; then
  signer="$mac_root/dist/sign_developer_id.sh"
  [ -x "$signer" ] || die "Developer ID signer not found at $signer"
  "$signer" --app "$src" --identity "$DEVELOPER_ID"
fi

# --- 3. package the drag-to-install DMG -------------------------------------
if [ "$CREATE_DMG" -eq 1 ]; then
  packager="$mac_root/dist/package_dmg.sh"
  [ -x "$packager" ] || die "DMG packager not found at $packager"
  "$packager" --app "$src" --output "$DMG_OUTPUT"
fi

# --- 4. optionally notarize and staple the DMG -----------------------------
if [ -n "$NOTARY_PROFILE" ]; then
  notarizer="$mac_root/dist/notarize_dmg.sh"
  [ -x "$notarizer" ] || die "DMG notarizer not found at $notarizer"
  "$notarizer" \
    --dmg "$DMG_OUTPUT" \
    --app "$src" \
    --identity "$DEVELOPER_ID" \
    --keychain-profile "$NOTARY_PROFILE"
elif [ "$CREATE_DMG" -eq 1 ] && [ -n "$DEVELOPER_ID" ]; then
  codesign --force --timestamp --sign "$DEVELOPER_ID" "$DMG_OUTPUT"
  codesign --verify --strict --verbose=2 "$DMG_OUTPUT"
fi

# --- 5. install to /Applications --------------------------------------------
dest="$DEST_DIR/Adeck.app"
[ -d "$DEST_DIR" ] || die "install dir does not exist: $DEST_DIR"
[ -w "$DEST_DIR" ] || die "$DEST_DIR is not writable; re-run with sufficient permissions or pass --dest=<dir>."

running=0
pgrep -x adeck >/dev/null 2>&1 && running=1

log "installing -> $dest"
# `cp -R` into an existing bundle nests it, so remove first. Removing a running
# app's bundle is safe (the live process keeps its open file handles).
rm -rf "$dest"
cp -R "$src" "$dest"

# The installed copy must retain the signature of the published bundle.
codesign --verify --deep --strict "$dest"
xattr -dr com.apple.quarantine "$dest" 2>/dev/null || true

log "installed: $dest"
stat -f "  %Sm  %N" "$dest/Contents/MacOS/adeck"
file "$dest/Contents/MacOS/adeck" | sed 's/^/  /'

# --- 6. make it take effect -------------------------------------------------
if [ "$running" -eq 1 ]; then
  if [ "$RELAUNCH" -eq 1 ]; then
    bundle_id="$(defaults read "$dest/Contents/Info.plist" CFBundleIdentifier 2>/dev/null || echo "dev.adeck.mac")"
    support_dir="$HOME/Library/Application Support/$bundle_id"
    mkdir -p "$support_dir"
    intent_tmp="$support_dir/relaunch-intent.json.tmp.$$"
    intent_path="$support_dir/relaunch-intent.json"
    requested_at="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
    python3 -c '
import json, sys
path, requested_at, dest = sys.argv[1], sys.argv[2], sys.argv[3]
payload = {
    "version": 1,
    "reason": "local_release_relaunch",
    "requestedAt": requested_at,
    "targetBundlePath": dest,
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(payload, f)
' "$intent_tmp" "$requested_at" "$dest"
    mv "$intent_tmp" "$intent_path"

    log "quitting running Adeck (preserving sessions & SuperAgent context)…"
    osascript -e 'tell application "Adeck" to quit' >/dev/null 2>&1 || true
    for _ in $(seq 1 150); do pgrep -x adeck >/dev/null 2>&1 || break; sleep 0.1; done
    pkill -x adeck 2>/dev/null || true
    [ "$DO_OPEN" -eq 1 ] && { log "launching $dest"; open "$dest"; }
  else
    cat <<EOF

Adeck is already running, so the new version isn't active yet. macOS reuses
the running instance — quit it (Cmd+Q) and reopen the installed copy:

  open "$dest"

(Or re-run with --relaunch to do it automatically — but not from inside the
session you want to keep.)
EOF
  fi
elif [ "$DO_OPEN" -eq 1 ]; then
  log "launching $dest"
  open "$dest"
fi
