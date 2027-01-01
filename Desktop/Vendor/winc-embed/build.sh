#!/usr/bin/env bash
#
# Build the Rust `winc-embed` static library and stage it for Xcode.
#
# USAGE
#   Desktop/Vendor/winc-embed/build.sh [--debug|--release] [--native|--universal]
#
# Defaults:
#   --release   (always optimizes Rust rendering & LargeText even in Debug macOS builds)
#   --native    (current host architecture, e.g. arm64)
#
# Outputs:
#   Desktop/Mac/Vendor/WincEmbed/libwinc_embed.a
#   Desktop/Mac/Vendor/WincEmbed/include/winc_embed.h
#
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
vendor_dir="$(cd "$script_dir/.." && pwd)"
desktop_dir="$(cd "$vendor_dir/.." && pwd)"
workspace_root="$(cd "$desktop_dir/.." && pwd)"
vendor_winc="$vendor_dir/winc"
stage_dir="$desktop_dir/Mac/Vendor/WincEmbed"

profile="release"
arch_mode="native"

for arg in "$@"; do
  case "$arg" in
    --debug)     profile="debug" ;;
    --release)   profile="release" ;;
    --native)    arch_mode="native" ;;
    --universal) arch_mode="universal" ;;
    -h|--help)
      sed -n '2,15p' "$0"
      exit 0
      ;;
    *)
      echo "error: unknown argument '$arg'" >&2
      exit 1
      ;;
  esac
done

log() { printf '\033[1;34m==>\033[0m [winc-embed] %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m [winc-embed] %s\n' "$*" >&2; exit 1; }

# Ensure the pristine upstream Winc submodule is initialized.
if [ ! -f "$vendor_winc/Cargo.toml" ]; then
  log "initializing Desktop/Vendor/winc git submodule"
  git -C "$workspace_root" submodule update --init --depth 1 Desktop/Vendor/winc
fi
[ -f "$vendor_winc/Cargo.toml" ] || die "Desktop/Vendor/winc/Cargo.toml is missing"

CARGO="${CARGO:-$(command -v cargo || true)}"
[ -n "$CARGO" ] || die "cargo not found on PATH; install Rust toolchain (brew install rust or rustup)."

export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

cargo_flags=()
profile_dir="debug"
if [ "$profile" = "release" ]; then
  cargo_flags+=(--release)
  profile_dir="release"
fi

mkdir -p "$stage_dir/include"
cp -f "$script_dir/include/winc_embed.h" "$stage_dir/include/winc_embed.h"

cd "$script_dir"

if [ "$arch_mode" = "universal" ]; then
  log "building universal ($profile) libwinc_embed.a"
  "$CARGO" build "${cargo_flags[@]}" --target aarch64-apple-darwin
  "$CARGO" build "${cargo_flags[@]}" --target x86_64-apple-darwin
  lipo -create \
    "target/aarch64-apple-darwin/$profile_dir/libwinc_embed.a" \
    "target/x86_64-apple-darwin/$profile_dir/libwinc_embed.a" \
    -output "$stage_dir/libwinc_embed.a"
else
  host_arch="$(uname -m)"
  log "building native $host_arch ($profile) libwinc_embed.a"
  "$CARGO" build "${cargo_flags[@]}"
  cp -f "target/$profile_dir/libwinc_embed.a" "$stage_dir/libwinc_embed.a"
fi

log "staged -> $stage_dir/libwinc_embed.a"
