#!/usr/bin/env bash
# Copy repository-root license and third-party attribution files into an app
# bundle's Licenses resource directory so binary distributions (macOS .app /
# .dmg and iOS .app) always carry up-to-date Apache-2.0, Ghostty MIT, and Winc
# Apache-2.0 notices without duplicating text files in Git.
#
# Usage:
#   copy_licenses.sh <repo_root> <dest_licenses_dir>
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 <repo_root> <dest_licenses_dir>" >&2
  exit 2
fi

REPO_ROOT="$1"
DEST_DIR="$2"

mkdir -p "$DEST_DIR"

copy_required() {
  local src="$1"
  local dst="$2"
  if [[ ! -f "$src" ]]; then
    echo "error: required license file missing: $src" >&2
    exit 1
  fi
  cp -f "$src" "$dst"
}

copy_optional() {
  local src="$1"
  local dst="$2"
  if [[ -f "$src" ]]; then
    cp -f "$src" "$dst"
  fi
}

copy_required "$REPO_ROOT/LICENSE" "$DEST_DIR/LICENSE"
copy_required "$REPO_ROOT/NOTICE" "$DEST_DIR/NOTICE"
copy_required "$REPO_ROOT/THIRD_PARTY_NOTICES.md" "$DEST_DIR/THIRD_PARTY_NOTICES.md"
copy_optional "$REPO_ROOT/Desktop/Vendor/ghostty/LICENSE" "$DEST_DIR/Ghostty-LICENSE.txt"
copy_optional "$REPO_ROOT/Desktop/Vendor/ghostty/NOTICE" "$DEST_DIR/Ghostty-NOTICE.txt"
copy_optional "$REPO_ROOT/Desktop/Vendor/winc/LICENSE" "$DEST_DIR/Winc-LICENSE.txt"
copy_optional "$REPO_ROOT/Desktop/Vendor/winc/NOTICE" "$DEST_DIR/Winc-NOTICE.txt"
