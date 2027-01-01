#!/usr/bin/env bash
#
# Build the cross-platform Rust `AdeckDeskCore` static library (`libadeck_desk_core.a`)
# and stage it for Xcode (`Desktop/Mac/Vendor/AdeckDeskCore/`).
#
# USAGE
#   Desktop/AdeckDeskCore/build.sh [--debug|--release] [--native|--universal]
#
# Defaults:
#   --release   (optimized LTO staticlib)
#   --native    (current host architecture, e.g. arm64)
#
# Outputs:
#   Desktop/Mac/Vendor/AdeckDeskCore/libadeck_desk_core.a
#   Desktop/Mac/Vendor/AdeckDeskCore/include/adeck_desk_core.h
#
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
desktop_dir="$(cd "$script_dir/.." && pwd)"
stage_dir="$desktop_dir/Mac/Vendor/AdeckDeskCore"

profile="release"
arch_mode="native"

for arg in "$@"; do
  case "$arg" in
    --debug)     profile="debug" ;;
    --release)   profile="release" ;;
    --native)    arch_mode="native" ;;
    --universal) arch_mode="universal" ;;
    -h|--help)
      sed -n '2,16p' "$0"
      exit 0
      ;;
    *)
      echo "error: unknown argument '$arg'" >&2
      exit 1
      ;;
  esac
done

log() { printf '\033[1;34m==>\033[0m [AdeckDeskCore] %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m [AdeckDeskCore] %s\n' "$*" >&2; exit 1; }

CARGO="${CARGO:-$(command -v cargo || true)}"
if [ -z "$CARGO" ] && [ -x "$HOME/.cargo/bin/cargo" ]; then
  CARGO="$HOME/.cargo/bin/cargo"
fi
[ -n "$CARGO" ] || die "cargo not found on PATH; install Rust toolchain (brew install rust or rustup)."

if [ "$(uname -s)" = "Darwin" ]; then
  export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
fi

cargo_flags=(-p adeck-desk-core-ffi)
profile_dir="debug"
if [ "$profile" = "release" ]; then
  cargo_flags+=(--release)
  profile_dir="release"
fi

mkdir -p "$stage_dir/include"
cp -f "$script_dir/include/adeck_desk_core.h" "$stage_dir/include/adeck_desk_core.h"

cd "$script_dir"

if [ "$arch_mode" = "universal" ]; then
  log "building universal ($profile) libadeck_desk_core.a"
  "$CARGO" build "${cargo_flags[@]}" --target aarch64-apple-darwin
  "$CARGO" build "${cargo_flags[@]}" --target x86_64-apple-darwin
  lipo -create \
    "target/aarch64-apple-darwin/$profile_dir/libadeck_desk_core.a" \
    "target/x86_64-apple-darwin/$profile_dir/libadeck_desk_core.a" \
    -output "$stage_dir/libadeck_desk_core.a"
else
  host_arch="$(uname -m)"
  log "building native $host_arch ($profile) libadeck_desk_core.a"
  "$CARGO" build "${cargo_flags[@]}"
  cp -f "target/$profile_dir/libadeck_desk_core.a" "$stage_dir/libadeck_desk_core.a"
fi

log "staged -> $stage_dir/libadeck_desk_core.a"
