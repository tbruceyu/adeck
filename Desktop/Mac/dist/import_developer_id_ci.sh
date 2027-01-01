#!/usr/bin/env bash
# Import a base64-encoded Developer ID Application P12 into a temporary
# keychain and print shell assignments for the identity/keychain paths.
#
# Required environment:
#   DEVELOPER_ID_APPLICATION_P12_BASE64
#   DEVELOPER_ID_APPLICATION_P12_PASSWORD
#   RUNNER_TEMP
set -euo pipefail

: "${DEVELOPER_ID_APPLICATION_P12_BASE64:?Developer ID P12 secret is required}"
: "${DEVELOPER_ID_APPLICATION_P12_PASSWORD:?Developer ID P12 password is required}"
: "${RUNNER_TEMP:?RUNNER_TEMP is required}"

CERTIFICATE_PATH="$RUNNER_TEMP/developer-id-application.p12"
KEYCHAIN_PATH="$RUNNER_TEMP/adeck-signing.keychain-db"
KEYCHAIN_PASSWORD="$(openssl rand -base64 32)"

printf '%s' "$DEVELOPER_ID_APPLICATION_P12_BASE64" | base64 --decode >"$CERTIFICATE_PATH"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH" >/dev/null
security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH" >/dev/null
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH" >/dev/null
security import "$CERTIFICATE_PATH" \
  -P "$DEVELOPER_ID_APPLICATION_P12_PASSWORD" \
  -T /usr/bin/codesign \
  -T /usr/bin/security \
  -t cert -f pkcs12 -k "$KEYCHAIN_PATH" >/dev/null
security set-key-partition-list \
  -S apple-tool:,apple: \
  -k "$KEYCHAIN_PASSWORD" \
  "$KEYCHAIN_PATH" >/dev/null
security list-keychains -d user -s "$KEYCHAIN_PATH" >/dev/null

IDENTITY="$(
  security find-identity -v -p codesigning "$KEYCHAIN_PATH" \
    | sed -n 's/.*"\(Developer ID Application:.*\)"/\1/p' \
    | head -n1
)"
if [[ -z "$IDENTITY" ]]; then
  echo "error: P12 does not contain a valid Developer ID Application identity" >&2
  exit 1
fi

printf 'identity=%s\n' "$IDENTITY"
printf 'keychain=%s\n' "$KEYCHAIN_PATH"
