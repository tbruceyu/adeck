#!/usr/bin/env bash
#
# Build the Rust `adeck-agent-core` static library and stage it for Xcode.
#
# USAGE
#   AdeckDaemon/crates/adeck-agent-core/build.sh [--debug|--release] [--native|--universal]
#
# Outputs:
#   Desktop/Mac/Vendor/AgentCore/libadeck_agent_core.a
#   Desktop/Mac/Vendor/AgentCore/include/adeck_agent_core.h
#
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
adeck_daemon_dir="$(cd "$script_dir/../.." && pwd)"
workspace_root="$(cd "$adeck_daemon_dir/.." && pwd)"
stage_dir="$workspace_root/Desktop/Mac/Vendor/AgentCore"

profile="release"
arch_mode="native"

for arg in "$@"; do
  case "$arg" in
    --debug)     profile="debug" ;;
    --release)   profile="release" ;;
    --native)    arch_mode="native" ;;
    --universal) arch_mode="universal" ;;
    -h|--help)
      sed -n '2,12p' "$0"
      exit 0
      ;;
    *)
      echo "error: unknown argument '$arg'" >&2
      exit 1
      ;;
  esac
done

log() { printf '\033[1;34m==>\033[0m [adeck-agent-core] %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m [adeck-agent-core] %s\n' "$*" >&2; exit 1; }

CARGO="${CARGO:-$(command -v cargo || echo "$HOME/.cargo/bin/cargo")}"
[ -x "$CARGO" ] || die "cargo not found on PATH; install Rust toolchain."

export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
# Static library archives must not strip symbols during cargo release compilation.
export CARGO_PROFILE_RELEASE_STRIP=none

cargo_flags=(-p adeck-agent-core)
profile_dir="debug"
if [ "$profile" = "release" ]; then
  cargo_flags+=(--release)
  profile_dir="release"
fi

mkdir -p "$stage_dir/include"
cp -f "$script_dir/include/adeck_agent_core.h" "$stage_dir/include/adeck_agent_core.h"

cd "$adeck_daemon_dir"

if [ "$arch_mode" = "universal" ]; then
  log "building universal ($profile) libadeck_agent_core.a"
  "$CARGO" build "${cargo_flags[@]}" --target aarch64-apple-darwin
  "$CARGO" build "${cargo_flags[@]}" --target x86_64-apple-darwin
  lipo -create \
    "target/aarch64-apple-darwin/$profile_dir/libadeck_agent_core.a" \
    "target/x86_64-apple-darwin/$profile_dir/libadeck_agent_core.a" \
    -output "$stage_dir/libadeck_agent_core.a"
else
  host_arch="$(uname -m)"
  log "building native $host_arch ($profile) libadeck_agent_core.a"
  "$CARGO" build "${cargo_flags[@]}"
  cp -f "target/$profile_dir/libadeck_agent_core.a" "$stage_dir/libadeck_agent_core.a"
fi

log "staged -> $stage_dir/libadeck_agent_core.a"
