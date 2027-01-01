#!/usr/bin/env bash
#
# Upgrade the pristine upstream Winc submodule (`Desktop/Vendor/winc`) and verify
# that `Desktop/Vendor/winc-embed` still compiles and passes all tests against it.
#
# USAGE
#   Desktop/Vendor/winc-embed/sync-winc.sh [git-ref]
#
# Examples:
#   Desktop/Vendor/winc-embed/sync-winc.sh              # fast-forward to upstream origin/main
#   Desktop/Vendor/winc-embed/sync-winc.sh v0.4.0       # pin to a specific tag or commit SHA
#
# Because `Desktop/Vendor/winc` is kept 100% unmodified (zero local patches),
# upgrading Winc only updates the submodule pointer and, if an upstream crate
# signature changed, adapts the thin glue inside `Desktop/Vendor/winc-embed/src/`.
#
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
vendor_dir="$(cd "$script_dir/.." && pwd)"
desktop_dir="$(cd "$vendor_dir/.." && pwd)"
workspace_root="$(cd "$desktop_dir/.." && pwd)"
vendor_winc="$vendor_dir/winc"
target_ref="${1:-origin/main}"

log() { printf '\033[1;34m==>\033[0m [sync-winc] %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m [sync-winc] %s\n' "$*" >&2; exit 1; }

if [ ! -f "$vendor_winc/Cargo.toml" ]; then
  log "initializing Desktop/Vendor/winc submodule"
  git -C "$workspace_root" submodule update --init Desktop/Vendor/winc
fi

if [ -n "$(git -C "$vendor_winc" status --porcelain)" ]; then
  die "Desktop/Vendor/winc has local modifications; keep upstream pristine and put all glue in Desktop/Vendor/winc-embed/"
fi

old_sha="$(git -C "$vendor_winc" rev-parse HEAD)"
log "current Winc commit: $(git -C "$vendor_winc" log -1 --oneline "$old_sha")"

log "fetching upstream Winc (DEEIX-AI/Winc)..."
git -C "$vendor_winc" fetch --tags origin

if [ "$target_ref" = "origin/main" ]; then
  git -C "$vendor_winc" fetch origin main
fi

log "checking out $target_ref"
git -C "$vendor_winc" checkout --detach "$target_ref"

new_sha="$(git -C "$vendor_winc" rev-parse HEAD)"
log "new Winc commit:     $(git -C "$vendor_winc" log -1 --oneline "$new_sha")"

if [ "$old_sha" != "$new_sha" ]; then
  log "upstream commits pulled:"
  git -C "$vendor_winc" log --oneline "${old_sha}..${new_sha}" || true
else
  log "already up to date"
fi

log "updating Cargo.lock and running winc-embed tests..."
(cd "$script_dir" && cargo test)

log "staging updated libwinc_embed.a..."
"$script_dir/build.sh"

cat <<EOF

Winc upgrade verified ($old_sha -> $new_sha).
Next steps:
  1. Run the macOS app build: .agents/skills/build-macos-app/build.sh
  2. Commit the updated submodule pointer & Cargo.lock:
       git add Desktop/Vendor/winc Desktop/Vendor/winc-embed/Cargo.lock
EOF
