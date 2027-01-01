#!/usr/bin/env bash
# Sign a DMG with Developer ID, submit it to Apple's notary service, and staple.
#
# Usage:
#   notarize_dmg.sh --dmg FILE --identity "Developer ID Application: ..."
#                    [--app Adeck.app] --keychain-profile PROFILE
#   notarize_dmg.sh --dmg FILE --identity "Developer ID Application: ..."
#                    [--app Adeck.app] --key FILE --key-id ID --issuer UUID
set -euo pipefail

usage() {
  cat >&2 <<EOF
usage:
  $0 --dmg FILE --identity IDENTITY [--app Adeck.app] --keychain-profile PROFILE
  $0 --dmg FILE --identity IDENTITY [--app Adeck.app] --key FILE --key-id ID --issuer UUID
EOF
  exit 2
}

DMG=""
APP=""
IDENTITY=""
KEYCHAIN_PROFILE=""
API_KEY=""
API_KEY_ID=""
API_ISSUER=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dmg) DMG="$2"; shift 2 ;;
    --app) APP="$2"; shift 2 ;;
    --identity) IDENTITY="$2"; shift 2 ;;
    --keychain-profile) KEYCHAIN_PROFILE="$2"; shift 2 ;;
    --key) API_KEY="$2"; shift 2 ;;
    --key-id) API_KEY_ID="$2"; shift 2 ;;
    --issuer) API_ISSUER="$2"; shift 2 ;;
    *) usage ;;
  esac
done

[[ -n "$DMG" && -f "$DMG" ]] || { echo "error: --dmg must be an existing file" >&2; exit 1; }
if [[ -n "$APP" && ! -d "$APP" ]]; then
  echo "error: --app must be an existing app bundle" >&2
  exit 1
fi
[[ -n "$IDENTITY" ]] || { echo "error: --identity is required" >&2; exit 1; }
if [[ "$IDENTITY" != "Developer ID Application:"* ]]; then
  if [[ "$IDENTITY" != "-" || "${ADECK_ALLOW_ADHOC_SIGN_TEST:-0}" != "1" ]]; then
    echo "error: --identity must be a Developer ID Application identity" >&2
    exit 1
  fi
fi
command -v codesign >/dev/null || { echo "error: codesign is required" >&2; exit 1; }
command -v hdiutil >/dev/null || { echo "error: hdiutil is required" >&2; exit 1; }
command -v xcrun >/dev/null || { echo "error: xcrun is required" >&2; exit 1; }

auth_args=()
if [[ -n "$KEYCHAIN_PROFILE" ]]; then
  [[ -z "$API_KEY$API_KEY_ID$API_ISSUER" ]] || {
    echo "error: use either --keychain-profile or API key options, not both" >&2
    exit 1
  }
  auth_args=(--keychain-profile "$KEYCHAIN_PROFILE")
else
  [[ -n "$API_KEY" && -f "$API_KEY" ]] || {
    echo "error: --key must point to an App Store Connect API .p8 file" >&2
    exit 1
  }
  [[ -n "$API_KEY_ID" ]] || { echo "error: --key-id is required" >&2; exit 1; }
  [[ -n "$API_ISSUER" ]] || { echo "error: --issuer is required for a Team API key" >&2; exit 1; }
  auth_args=(--key "$API_KEY" --key-id "$API_KEY_ID" --issuer "$API_ISSUER")
fi

DMG="$(cd "$(dirname "$DMG")" && pwd)/$(basename "$DMG")"
if [[ -n "$APP" ]]; then
  APP="$(cd "$(dirname "$APP")" && pwd)/$(basename "$APP")"
fi

echo "Signing DMG with: $IDENTITY"
codesign --force --timestamp --sign "$IDENTITY" "$DMG"
codesign --verify --strict --verbose=2 "$DMG"
hdiutil verify "$DMG"

RESULT="$(mktemp)"
trap 'rm -f "$RESULT"' EXIT
echo "Submitting DMG to Apple's notary service"
submit_rc=0
xcrun notarytool submit \
    "$DMG" \
    "${auth_args[@]}" \
    --wait \
    --timeout "${ADECK_NOTARY_TIMEOUT:-90m}" \
    --output-format json >"$RESULT" || submit_rc=$?
cat "$RESULT"

STATUS="$(
  /usr/bin/python3 - "$RESULT" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    try:
        print(json.load(handle).get("status", ""))
    except json.JSONDecodeError:
        pass
PY
)"
if [[ "$submit_rc" -ne 0 || "$STATUS" != "Accepted" ]]; then
  SUBMISSION_ID="$(
    /usr/bin/python3 - "$RESULT" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        print(json.load(handle).get("id", ""))
except (OSError, json.JSONDecodeError):
    pass
PY
  )"
  if [[ -n "$SUBMISSION_ID" ]]; then
    xcrun notarytool log "${auth_args[@]}" "$SUBMISSION_ID" || true
  fi
  echo "error: notarization failed with status: ${STATUS:-unknown} (exit $submit_rc)" >&2
  exit 1
fi

xcrun stapler staple -v "$DMG"
xcrun stapler validate -v "$DMG"
codesign --verify --strict --verbose=2 "$DMG"
hdiutil verify "$DMG"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
if [[ -n "$APP" ]]; then
  xcrun stapler staple -v "$APP"
  xcrun stapler validate -v "$APP"
  codesign --verify --deep --strict --verbose=2 "$APP"
  spctl --assess --type execute --verbose=2 "$APP"
fi
echo "Notarized and stapled: $DMG"
