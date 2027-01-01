#!/usr/bin/env bash
# Package Adeck.app as ZIP + DMG, Sparkle-sign the ZIP, and publish both.
#
# Usage:
#   publish_sparkle_release.sh tip --app <Adeck.app> --dmg FILE [--edition official|standalone] [--private-key FILE]
#   publish_sparkle_release.sh stable --app <Adeck.app> --version X.Y.Z
#                              --dmg FILE [--edition official|standalone] [--private-key FILE]
#
# tip  → rolling release tag "nightly"  (Adeck-nightly.zip/.dmg + appcast.xml)
# stable → tag vX.Y.Z (Adeck.zip + Adeck-X.Y.Z.dmg) + rolling "appcast"
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
DIST="$(cd "$(dirname "$0")" && pwd)"
EDITION="official"
REPO_OVERRIDE="${ADECK_RELEASE_REPOSITORY:-}"

usage() {
  cat >&2 <<EOF
usage:
  $0 tip --app <Adeck.app> --dmg FILE [--edition official|standalone] [--private-key FILE]
  $0 stable --app <Adeck.app> --version X.Y.Z --dmg FILE [--edition official|standalone] [--private-key FILE]
EOF
  exit 2
}

CHANNEL="${1:-}"
shift || usage
[[ "$CHANNEL" == "tip" || "$CHANNEL" == "stable" ]] || usage

APP=""
DMG=""
VERSION=""
PRIVATE_KEY=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) APP="$2"; shift 2 ;;
    --dmg) DMG="$2"; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    --edition) EDITION="$2"; shift 2 ;;
    --private-key) PRIVATE_KEY="$2"; shift 2 ;;
    *) usage ;;
  esac
done

case "$EDITION" in
  official) DEFAULT_REPO="tbruceyu/adeck" ;;
  standalone) DEFAULT_REPO="tbruceyu/adeck-standalone" ;;
  *) echo "error: --edition must be 'official' or 'standalone'" >&2; exit 2 ;;
esac
REPO="${REPO_OVERRIDE:-$DEFAULT_REPO}"

[[ -n "$APP" && -d "$APP" ]] || { echo "error: --app must be an Adeck.app bundle" >&2; exit 1; }
if [[ -z "$DMG" || ! -f "$DMG" ]]; then
  echo "error: --dmg must be an existing notarized, stapled disk image" >&2
  exit 1
fi
if [[ "$CHANNEL" == "stable" ]]; then
  [[ -n "$VERSION" ]] || { echo "error: --version required for stable" >&2; exit 1; }
fi
if [[ -n "$PRIVATE_KEY" ]]; then
  export SPARKLE_PRIVATE_KEY_FILE="$PRIVATE_KEY"
fi

command -v gh >/dev/null || { echo "error: gh CLI required" >&2; exit 1; }
command -v ditto >/dev/null || { echo "error: ditto required" >&2; exit 1; }
command -v hdiutil >/dev/null || { echo "error: hdiutil required" >&2; exit 1; }

PLIST="$APP/Contents/Info.plist"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
SHORT="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST" 2>/dev/null || echo "")"
COMMIT="$(git -C "$ROOT" rev-parse --short HEAD)"
COMMIT_LONG="$(git -C "$ROOT" rev-parse HEAD)"

export ADECK_BUILD="$BUILD"
export ADECK_COMMIT="$COMMIT"
export ADECK_COMMIT_LONG="$COMMIT_LONG"
export ADECK_RELEASE_REPOSITORY="$REPO"
if [[ "$CHANNEL" == "stable" ]]; then
  export ADECK_VERSION="$VERSION"
fi

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

if [[ "$CHANNEL" == "tip" ]]; then
  ZIP_NAME="Adeck-nightly.zip"
  DMG_NAME="Adeck-nightly.dmg"
  VOLUME_NAME="Adeck Nightly"
  RELEASE_TAG="nightly"
else
  ZIP_NAME="Adeck.zip"
  DMG_NAME="Adeck-${VERSION}.dmg"
  VOLUME_NAME="Adeck ${VERSION}"
  RELEASE_TAG="v${VERSION}"
fi

echo "Packaging $APP → $WORKDIR/$ZIP_NAME"
(
  cd "$(dirname "$APP")"
  ditto -c -k --keepParent "$(basename "$APP")" "$WORKDIR/$ZIP_NAME"
)
cp "$DMG" "$WORKDIR/$DMG_NAME"
hdiutil verify "$WORKDIR/$DMG_NAME"
xcrun stapler validate -v "$WORKDIR/$DMG_NAME"

# Prefer existing published appcast so we append history.
EXISTING=""
if gh release view "$RELEASE_TAG" --repo "$REPO" >/dev/null 2>&1; then
  if gh release download "$RELEASE_TAG" --repo "$REPO" --pattern 'appcast.xml' --dir "$WORKDIR/prev" 2>/dev/null; then
    EXISTING="$WORKDIR/prev/appcast.xml"
  fi
fi
# Stable feed lives on the rolling "appcast" release, not on vX.Y.Z.
if [[ "$CHANNEL" == "stable" ]]; then
  EXISTING=""
  mkdir -p "$WORKDIR/prev"
  if gh release download appcast --repo "$REPO" --pattern 'appcast.xml' --dir "$WORKDIR/prev" 2>/dev/null; then
    EXISTING="$WORKDIR/prev/appcast.xml"
  fi
fi

export EXISTING_APPCAST="${EXISTING:-}"
mkdir -p "$WORKDIR/sign"
"$DIST/sign_and_appcast.sh" "$CHANNEL" "$WORKDIR/$ZIP_NAME" --workdir "$WORKDIR/sign"
APPCAST="$WORKDIR/sign/appcast_new.xml"
[[ -f "$APPCAST" ]] || { echo "error: appcast_new.xml missing" >&2; exit 1; }
cp "$APPCAST" "$WORKDIR/appcast.xml"

if [[ "$CHANNEL" == "tip" ]]; then
  DATE="$(date -u +%Y-%m-%d)"
  NOTES="Automated, Developer ID-signed and notarized Adeck nightly.

Source commit: \`$COMMIT_LONG\`
Build date: $DATE

The ZIP is signed for Sparkle automatic updates; the DMG is notarized and stapled."
  gh release delete nightly --repo "$REPO" --yes --cleanup-tag 2>/dev/null || true
  gh release create nightly \
    "$WORKDIR/$ZIP_NAME" \
    "$WORKDIR/$DMG_NAME" \
    "$WORKDIR/appcast.xml" \
    --repo "$REPO" \
    --title "Nightly ($DATE, $COMMIT)" \
    --notes "$NOTES" \
    --prerelease \
    --target main
  echo "Published tip: $REPO @ nightly ($ZIP_NAME + $DMG_NAME + appcast.xml)"
else
  NOTES="Adeck v${VERSION} (build $BUILD, $COMMIT). Developer ID-signed, notarized DMG installer and Sparkle-signed ZIP."
  if gh release view "$RELEASE_TAG" --repo "$REPO" >/dev/null 2>&1; then
    gh release upload "$RELEASE_TAG" \
      "$WORKDIR/$ZIP_NAME" \
      "$WORKDIR/$DMG_NAME" \
      --repo "$REPO" \
      --clobber
  else
    gh release create "$RELEASE_TAG" \
      "$WORKDIR/$ZIP_NAME" \
      "$WORKDIR/$DMG_NAME" \
      --repo "$REPO" \
      --title "Adeck v${VERSION}" \
      --notes "$NOTES" \
      --target main
  fi

  # Rolling appcast-only release for the stable feed URL.
  if gh release view appcast --repo "$REPO" >/dev/null 2>&1; then
    gh release upload appcast \
      "$WORKDIR/appcast.xml" \
      --repo "$REPO" \
      --clobber
  else
    gh release create appcast \
      "$WORKDIR/appcast.xml" \
      --repo "$REPO" \
      --title "Sparkle appcast (stable)" \
      --notes "Rolling Sparkle appcast for Adeck stable channel. Enclosure ZIPs live on v*.*.* releases." \
      --target main
  fi
  echo "Published stable: $REPO @ $RELEASE_TAG ($ZIP_NAME + $DMG_NAME) + appcast release"
fi
