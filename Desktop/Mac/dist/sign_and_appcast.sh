#!/usr/bin/env bash
# Sign an Adeck update ZIP and produce appcast_new.xml.
#
# Usage:
#   sign_and_appcast.sh tip|stable <zip-path> [--workdir DIR]
#
# Env:
#   ADECK_BUILD, ADECK_COMMIT, ADECK_COMMIT_LONG  (required)
#   ADECK_VERSION                                     (required for stable)
#   SPARKLE_PRIVATE_KEY_FILE   path to EdDSA private key (default ~/.config/adeck/sparkle_ed_private_key)
#   SPARKLE_PRIVATE_KEY        key contents (alternative to file; written to a temp file)
#   SPARKLE_BIN                directory containing sign_update (optional; auto-detected)
#   EXISTING_APPCAST           path to current appcast.xml (optional; uses seed if missing)
set -euo pipefail

MAC_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$(cd "$(dirname "$0")" && pwd)"

usage() {
  echo "usage: $0 tip|stable <zip-path> [--workdir DIR]" >&2
  exit 2
}

CHANNEL="${1:-}"
ZIP="${2:-}"
shift 2 || usage
WORKDIR=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --workdir) WORKDIR="$2"; shift 2 ;;
    *) usage ;;
  esac
done

[[ "$CHANNEL" == "tip" || "$CHANNEL" == "stable" ]] || usage
[[ -n "$ZIP" && -f "$ZIP" ]] || { echo "error: zip not found: $ZIP" >&2; exit 1; }

: "${ADECK_BUILD:?ADECK_BUILD required}"
: "${ADECK_COMMIT:?ADECK_COMMIT required}"
: "${ADECK_COMMIT_LONG:?ADECK_COMMIT_LONG required}"
if [[ "$CHANNEL" == "stable" ]]; then
  : "${ADECK_VERSION:?ADECK_VERSION required for stable}"
fi

find_sparkle_bin() {
  if [[ -n "${SPARKLE_BIN:-}" && -x "$SPARKLE_BIN/sign_update" ]]; then
    # Resolve to an absolute path: the caller may pass a path relative to the
    # repo root, but we `cd "$WORKDIR"` before invoking sign_update.
    (cd "$SPARKLE_BIN" && pwd)
    return
  fi
  local cand
  for cand in \
    "$MAC_ROOT/build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin" \
    "$MAC_ROOT/build/Adeck.build/ReleaseLocal/Adeck.build/DerivedSources/adeck-bridge-build/artifacts/sparkle/Sparkle/bin" \
    "$MAC_ROOT/build/Adeck.build/Debug/Adeck.build/DerivedSources/adeck-bridge-build/artifacts/sparkle/Sparkle/bin"
  do
    if [[ -x "$cand/sign_update" ]]; then
      echo "$cand"
      return
    fi
  done
  cand="$(find "$HOME/Library/Developer/Xcode/DerivedData" \
    -path '*/artifacts/sparkle/Sparkle/bin/sign_update' 2>/dev/null | head -1 || true)"
  if [[ -n "$cand" ]]; then
    dirname "$cand"
    return
  fi
  echo "error: could not find Sparkle sign_update; set SPARKLE_BIN" >&2
  exit 1
}

resolve_private_key() {
  if [[ -n "${SPARKLE_PRIVATE_KEY_FILE:-}" ]]; then
    [[ -f "$SPARKLE_PRIVATE_KEY_FILE" ]] || {
      echo "error: SPARKLE_PRIVATE_KEY_FILE not found: $SPARKLE_PRIVATE_KEY_FILE" >&2
      exit 1
    }
    echo "$SPARKLE_PRIVATE_KEY_FILE"
    return
  fi
  if [[ -n "${SPARKLE_PRIVATE_KEY:-}" ]]; then
    local tmp
    tmp="$(mktemp)"
    printf '%s' "$SPARKLE_PRIVATE_KEY" >"$tmp"
    chmod 600 "$tmp"
    echo "$tmp"
    return
  fi
  local default="$HOME/.config/adeck/sparkle_ed_private_key"
  if [[ -f "$default" ]]; then
    echo "$default"
    return
  fi
  echo "error: no private key — set SPARKLE_PRIVATE_KEY_FILE, SPARKLE_PRIVATE_KEY, or $default" >&2
  exit 1
}

SPARKLE_BIN="$(find_sparkle_bin)"
KEY_FILE="$(resolve_private_key)"
WORKDIR="${WORKDIR:-$(mktemp -d)}"
mkdir -p "$WORKDIR"

ZIP_ABS="$(cd "$(dirname "$ZIP")" && pwd)/$(basename "$ZIP")"
cp "$ZIP_ABS" "$WORKDIR/$(basename "$ZIP_ABS")"
cd "$WORKDIR"

echo "Signing $(basename "$ZIP_ABS") with Sparkle EdDSA…"
"$SPARKLE_BIN/sign_update" --ed-key-file "$KEY_FILE" "$(basename "$ZIP_ABS")" | tee sign_update.txt
# sign_update prints attrs; ensure single-line for the Python parser
tr '\n' ' ' <sign_update.txt | sed 's/[[:space:]]*$/\n/' >sign_update.normalized.txt
mv sign_update.normalized.txt sign_update.txt

if [[ -n "${EXISTING_APPCAST:-}" && -f "$EXISTING_APPCAST" ]]; then
  cp "$EXISTING_APPCAST" appcast.xml
elif [[ "$CHANNEL" == "tip" ]]; then
  cp "$DIST/appcast_tip_seed.xml" appcast.xml
else
  cp "$DIST/appcast_stable_seed.xml" appcast.xml
fi

export ADECK_BUILD ADECK_COMMIT ADECK_COMMIT_LONG
if [[ "$CHANNEL" == "tip" ]]; then
  python3 "$DIST/update_appcast_tip.py"
else
  export ADECK_VERSION
  python3 "$DIST/update_appcast_tag.py"
fi

echo "Wrote $WORKDIR/appcast_new.xml"
echo "$WORKDIR"
