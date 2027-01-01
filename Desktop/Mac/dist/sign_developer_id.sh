#!/usr/bin/env bash
# Sign Adeck.app with the selected code signing identity.
#
# Usage:
#   sign_developer_id.sh --app <Adeck.app> --identity <codesign identity>
#                        [--entitlements FILE] [--no-timestamp]
set -euo pipefail

MAC_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

usage() {
  cat >&2 <<EOF
usage: $0 --app <Adeck.app> --identity <codesign identity>
          [--entitlements FILE] [--no-timestamp]
EOF
  exit 2
}

APP=""
IDENTITY=""
ENTITLEMENTS="$MAC_ROOT/Adeck.entitlements"
TIMESTAMP=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) APP="$2"; shift 2 ;;
    --identity) IDENTITY="$2"; shift 2 ;;
    --entitlements) ENTITLEMENTS="$2"; shift 2 ;;
    --no-timestamp) TIMESTAMP=0; shift ;;
    *) usage ;;
  esac
done

[[ -n "$APP" && -d "$APP" ]] || {
  echo "error: --app must be an Adeck.app bundle" >&2
  exit 1
}
[[ -n "$IDENTITY" ]] || { echo "error: --identity is required" >&2; exit 1; }
if [[ "$IDENTITY" == "-" && "${ADECK_ALLOW_ADHOC_SIGN_TEST:-0}" != "1" ]]; then
  echo "error: ad-hoc signing is only allowed in tests" >&2
  exit 1
fi
[[ -f "$ENTITLEMENTS" ]] || {
  echo "error: entitlements file not found: $ENTITLEMENTS" >&2
  exit 1
}
command -v codesign >/dev/null || { echo "error: codesign is required" >&2; exit 1; }
command -v file >/dev/null || { echo "error: file is required" >&2; exit 1; }

APP="$(cd "$(dirname "$APP")" && pwd)/$(basename "$APP")"
ENTITLEMENTS="$(cd "$(dirname "$ENTITLEMENTS")" && pwd)/$(basename "$ENTITLEMENTS")"
MAIN_EXECUTABLE="$APP/Contents/MacOS/adeck"
[[ -x "$MAIN_EXECUTABLE" ]] || {
  echo "error: Adeck executable missing from $APP" >&2
  exit 1
}

timestamp_args=(--timestamp)
if [[ "$TIMESTAMP" -eq 0 ]]; then
  timestamp_args=(--timestamp=none)
fi

sign_nested() {
  codesign \
    --force \
    --options runtime \
    "${timestamp_args[@]}" \
    --preserve-metadata=identifier,entitlements \
    --sign "$IDENTITY" \
    "$1"
}

echo "Signing nested Mach-O files with: $IDENTITY"
while IFS= read -r -d '' item; do
  [[ "$item" == "$MAIN_EXECUTABLE" ]] && continue
  file -b "$item" | grep -q "Mach-O" || continue
  sign_nested "$item"
done < <(
  find "$APP/Contents" -type f \
    \( -perm -111 -o -name "*.dylib" -o -name "*.so" \) \
    -print0
)

echo "Signing nested code bundles"
while IFS= read -r -d '' bundle; do
  sign_nested "$bundle"
done < <(
  find "$APP/Contents" -depth -type d \
    \( -name "*.framework" -o -name "*.xpc" -o -name "*.app" -o -name "*.plugin" \) \
    -print0
)

echo "Signing Adeck.app with release entitlements"
codesign \
  --force \
  --options runtime \
  "${timestamp_args[@]}" \
  --entitlements "$ENTITLEMENTS" \
  --sign "$IDENTITY" \
  "$APP"

codesign --verify --deep --strict --verbose=2 "$APP"
codesign -dvv "$APP" 2>&1 | grep -E "^(Identifier|Authority|TeamIdentifier|Signature|CodeDirectory)"
