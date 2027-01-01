#!/usr/bin/env bash
# Package an Adeck.app bundle into a compressed drag-to-install DMG.
#
# Usage:
#   package_dmg.sh --app <Adeck.app> --output <Adeck.dmg> [--volume-name NAME]
#
# The image contains Adeck.app plus an Applications symlink. The app must
# already be signed; this script preserves and verifies that signature but does
# not perform Developer ID signing or notarization.
set -euo pipefail

usage() {
  cat >&2 <<EOF
usage: $0 --app <Adeck.app> --output <Adeck.dmg> [--volume-name NAME]
EOF
  exit 2
}

APP=""
OUTPUT=""
VOLUME_NAME="Adeck"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) APP="$2"; shift 2 ;;
    --output) OUTPUT="$2"; shift 2 ;;
    --volume-name) VOLUME_NAME="$2"; shift 2 ;;
    *) usage ;;
  esac
done

[[ -n "$APP" && -d "$APP" ]] || {
  echo "error: --app must be an Adeck.app bundle" >&2
  exit 1
}
[[ -x "$APP/Contents/MacOS/adeck" ]] || {
  echo "error: Adeck executable missing from $APP" >&2
  exit 1
}
[[ -f "$APP/Contents/Resources/Licenses/LICENSE" && -f "$APP/Contents/Resources/Licenses/NOTICE" ]] || {
  echo "error: bundled open-source LICENSE/NOTICE missing from $APP/Contents/Resources/Licenses" >&2
  exit 1
}
[[ -n "$OUTPUT" && "$OUTPUT" == *.dmg ]] || {
  echo "error: --output must end in .dmg" >&2
  exit 1
}
command -v codesign >/dev/null || { echo "error: codesign is required" >&2; exit 1; }
command -v ditto >/dev/null || { echo "error: ditto is required" >&2; exit 1; }
command -v hdiutil >/dev/null || { echo "error: hdiutil is required" >&2; exit 1; }

APP="$(cd "$(dirname "$APP")" && pwd)/$(basename "$APP")"
mkdir -p "$(dirname "$OUTPUT")"
OUTPUT="$(cd "$(dirname "$OUTPUT")" && pwd)/$(basename "$OUTPUT")"

echo "Verifying app signature: $APP"
codesign --verify --deep --strict --verbose=2 "$APP"

STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT

chmod 0755 "$STAGING"
ditto "$APP" "$STAGING/Adeck.app"
ln -s /Applications "$STAGING/Applications"

rm -f "$OUTPUT"
echo "Creating DMG: $OUTPUT"
for attempt in 1 2 3; do
  # ULMO (LZMA) is natively supported on macOS 10.15+ (deployment target is 14.0)
  # and cuts DMG download size by ~23% compared to zlib UDZO.
  if hdiutil create \
    -volname "$VOLUME_NAME" \
    -srcfolder "$STAGING" \
    -fs HFS+ \
    -format ULMO \
    -ov \
    "$OUTPUT"; then
    break
  fi
  rm -f "$OUTPUT"
  if [[ "$attempt" -eq 3 ]]; then
    echo "error: hdiutil create failed after $attempt attempts" >&2
    exit 1
  fi
  echo "hdiutil was busy; retrying ($attempt/3)…" >&2
  sleep "$attempt"
done

hdiutil verify "$OUTPUT"
[[ -s "$OUTPUT" ]] || { echo "error: DMG is empty: $OUTPUT" >&2; exit 1; }

echo "Created $OUTPUT"
ls -lh "$OUTPUT"
