#!/usr/bin/env bash
#
# Build the cross-platform Rust `AdeckRemoteCore` static library (`libadeck_remote_core.a`)
# for iOS (`iphoneos` / `iphonesimulator`) and stage it under `Mobile/iOS/Vendor/AdeckRemoteCore/`.
#
# USAGE
#   AdeckDaemon/scripts/build-remote-core-ios.sh [--platform iphoneos|iphonesimulator|all]
#                                                [--configuration Debug|Release]
#                                                [--xcframework]
#
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
daemon_dir="$(cd "$script_dir/.." && pwd)"
repo_root="$(cd "$daemon_dir/.." && pwd)"
vendor_root="$repo_root/Mobile/iOS/Vendor/AdeckRemoteCore"
header_src="$daemon_dir/crates/adeck-remote-core-ffi/include/adeck_remote_core.h"

platform="all"
configuration="Debug"
make_xcframework=0

while [ $# -gt 0 ]; do
  case "$1" in
    --platform)
      platform="${2:-}"
      shift 2
      ;;
    --configuration)
      configuration="${2:-}"
      shift 2
      ;;
    --debug)
      configuration="Debug"
      shift
      ;;
    --release)
      configuration="Release"
      shift
      ;;
    --xcframework)
      make_xcframework=1
      shift
      ;;
    -h|--help)
      sed -n '2,12p' "$0"
      exit 0
      ;;
    *)
      echo "error: unknown argument '$1'" >&2
      exit 1
      ;;
  esac
done

log() { printf '\033[1;34m==>\033[0m [AdeckRemoteCore] %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m [AdeckRemoteCore] %s\n' "$*" >&2; exit 1; }

# Xcode Run Script phases do not inherit ~/.cargo/bin on PATH.
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
CARGO="${CARGO:-$(command -v cargo || true)}"
[ -n "$CARGO" ] || die "cargo not found; install Rust (https://rustup.rs)."

# Prevent Xcode 26/27 ld_prime strip bug on proc-macro host builds.
export CARGO_PROFILE_RELEASE_BUILD_OVERRIDE_STRIP=none
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-18.0}"

profile_dir="debug"
cargo_flags=(-p adeck-remote-core-ffi)
if [ "$configuration" = "Release" ]; then
  profile_dir="release"
  cargo_flags+=(--release)
fi

build_slice() {
  local plat="$1"
  local triple="$2"
  local out_dir="$vendor_root/$plat"
  mkdir -p "$out_dir" "$vendor_root/include"
  cp -f "$header_src" "$vendor_root/include/adeck_remote_core.h"

  # Clear Xcode SDKROOT/CC env leakage when invoked from an Xcode Run Script phase.
  env -u SDKROOT -u CC -u CXX -u LD -u AR -u CFLAGS -u CXXFLAGS -u LDFLAGS \
    -u PLATFORM_NAME -u EFFECTIVE_PLATFORM_NAME -u IPHONEOS_DEPLOYMENT_TARGET \
    IPHONEOS_DEPLOYMENT_TARGET="$IPHONEOS_DEPLOYMENT_TARGET" \
    CARGO_PROFILE_RELEASE_BUILD_OVERRIDE_STRIP=none \
    "$CARGO" build --manifest-path "$daemon_dir/Cargo.toml" "${cargo_flags[@]}" --target "$triple"

  cp -f "$daemon_dir/target/$triple/$profile_dir/libadeck_remote_core.a" "$out_dir/libadeck_remote_core.a"
  log "staged ($configuration) -> $out_dir/libadeck_remote_core.a"
}

case "$platform" in
  iphoneos)
    build_slice "iphoneos" "aarch64-apple-ios"
    ;;
  iphonesimulator)
    build_slice "iphonesimulator" "aarch64-apple-ios-sim"
    ;;
  all)
    build_slice "iphoneos" "aarch64-apple-ios"
    build_slice "iphonesimulator" "aarch64-apple-ios-sim"
    ;;
  *)
    die "unsupported platform '$platform' (expected iphoneos, iphonesimulator, or all)"
    ;;
esac

if [ "$make_xcframework" -eq 1 ]; then
  xcfw="$vendor_root/AdeckRemoteCore.xcframework"
  rm -rf "$xcfw"
  xcodebuild -create-xcframework \
    -library "$vendor_root/iphoneos/libadeck_remote_core.a" -headers "$vendor_root/include" \
    -library "$vendor_root/iphonesimulator/libadeck_remote_core.a" -headers "$vendor_root/include" \
    -output "$xcfw"
  log "packaged -> $xcfw"
fi
