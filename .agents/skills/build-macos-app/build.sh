#!/usr/bin/env bash
#
# Build the Adeck macOS app bundle and publish it to out/mac/Adeck.app.
#
# WHY THIS SCRIPT EXISTS
#   Two environment quirks make a plain `zig build` fail here:
#     1. The system `zig` (Homebrew) is 0.16.x, but this project pins 0.17.0
#        in build.zig.zon. build.zig itself won't even compile under 0.16.
#     2. The installed Xcode SDK is MacOSX26.x (Tahoe). Its libSystem.tbd only
#        exposes the `arm64e-macos` slice, not plain `arm64-macos`, so Zig
#        0.17.0 (target aarch64-macos) cannot link libSystem against it.
#   So we (a) use a pinned Zig 0.17.0 toolchain and (b) point Zig's native SDK
#   detection at a MacOSX15.x SDK through a tiny `xcrun` shim on PATH. The shim
#   only rewrites `--show-sdk-path`/`--show-sdk-version`; xcodebuild/Swift use
#   Xcode's own SDK and are unaffected (verified: the app links & runs).
#
# USAGE
#   .agents/skills/build-macos-app/build.sh [extra `zig build` args...]
#   Default build always emits the .app. Extra args are forwarded to
#   `zig build` (e.g. -Doptimize=ReleaseFast); this script always builds the
#   macOS app bundle.
#
# OVERRIDES (env)
#   GHOSTTY_ZIG                path to a Zig 0.17.0 binary
#   GHOSTTY_MACOS_SDK          path to a MacOSX15.x SDK directory
#   ADECK_CODESIGN_IDENTITY    override the published app's signing identity
#                              (Release builds require Developer ID Application:
#                              Chongqing Youyou Sugar Technology Co., Ltd (7836NQDV3Q))
#   ADECK_DSYM_ARCHIVE_DIR     directory to archive Release dSYMs by version/commit/UUID
#                              (default: ~/.local/share/adeck/dsyms)
#   ADECK_SKIP_STRIP           set to 1 to skip stripping Release Mach-O binaries
#
set -euo pipefail

# --- locate the repository root (this script lives at .agents/skills/<name>/) ---
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
workspace_root="$(cd "$script_dir/../../.." && pwd)"
desktop_root="$workspace_root/Desktop"
mac_root="$desktop_root/Mac"
ghostty_root="$desktop_root/Vendor/ghostty"
winc_embed_root="$desktop_root/Vendor/winc-embed"
adeck_desk_core_root="$desktop_root/AdeckDeskCore"
cd "$workspace_root"

req_zig="$(sed -n 's/.*\.minimum_zig_version = "\([^"]*\)".*/\1/p' "$ghostty_root/build.zig.zon")"
req_zig="${req_zig:-0.17.0}"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

log "checking English and Simplified Chinese localizations"
"$workspace_root/.agents/scripts/check-localizations.sh"

# A normal build only publishes Adeck.app. Desktop/Vendor/ghostty/zig-out and
# Desktop/Mac/build remain internal staging directories; user-facing macOS
# artifacts always live under out/mac.
output_dir="$workspace_root/out/mac"
mkdir -p "$output_dir"
dmg="$output_dir/Adeck.dmg"
if [ -e "$dmg" ]; then
  log "removing stale release DMG: $dmg"
  rm -f "$dmg"
fi
app="$output_dir/Adeck.app"
if [ -e "$app" ]; then
  log "removing stale app bundle: $app"
  rm -rf "$app"
fi
dsym_zip="$output_dir/Adeck.app.dSYM.zip"
if [ -e "$dsym_zip" ]; then
  log "removing stale dSYM archive: $dsym_zip"
  rm -f "$dsym_zip"
fi

prune_oversize_zig_cache() {
  local cache_dir="$ghostty_root/.zig-cache"
  local max_gb=16
  local max_kb size_kb size_gb

  [ -d "$cache_dir" ] || return 0

  size_kb="$(du -sk "$cache_dir" | cut -f1)"
  max_kb=$((max_gb * 1024 * 1024))
  [ "$size_kb" -le "$max_kb" ] && return 0

  size_gb=$(((size_kb + 1024 * 1024 - 1) / (1024 * 1024)))
  log "resetting ${size_gb} GiB Zig cache (limit: ${max_gb} GiB): $cache_dir"
  rm -rf "$cache_dir"
}

prune_zig_static_lib_cache() {
  local cache_o="$ghostty_root/.zig-cache/o"
  local cache_h="$ghostty_root/.zig-cache/h"
  local count=0
  local invalidate_manifests=0
  local lib dir

  if [ -d "$cache_o" ]; then
    while IFS= read -r -d '' lib; do
      dir="$(dirname "$lib")"
      case "$dir" in
        "$cache_o"/*)
          rm -rf "$dir"
          count=$((count + 1))
          invalidate_manifests=1
          ;;
      esac
    done < <(find "$cache_o" -mindepth 2 -maxdepth 2 -type f \( \
      -name 'ghostty-internal.a' -o \
      -name 'libghostty-internal-fat.a' \
    \) -print0)
  fi

  if [ "$invalidate_manifests" -eq 0 ] && [ -d "$cache_h" ] && \
    grep -R -q -e 'ghostty-internal\.a' -e 'libghostty-internal-fat\.a' "$cache_h" 2>/dev/null
  then
    invalidate_manifests=1
  fi

  if [ "$invalidate_manifests" -eq 1 ]; then
    rm -rf "$cache_h"
    log "pruned $count Zig static-library cache entr$( [ "$count" -eq 1 ] && printf 'y' || printf 'ies' ) and invalidated manifests"
  fi
}

# --- 1. resolve a Zig 0.17.0 toolchain --------------------------------------
zig_version() { "$1" version 2>/dev/null; }

ZIG=""
for cand in \
  "${GHOSTTY_ZIG:-}" \
  "$HOME/zig-toolchain/zig-aarch64-macos-$req_zig/zig" \
  "$HOME/.cache/ghostty-zig/zig-aarch64-macos-$req_zig/zig" \
  "$(command -v zig 2>/dev/null || true)"
do
  [ -n "$cand" ] && [ -x "$cand" ] || continue
  if [ "$(zig_version "$cand")" = "$req_zig" ]; then ZIG="$cand"; break; fi
done
[ -n "$ZIG" ] || die "no Zig $req_zig found. Set GHOSTTY_ZIG to a $req_zig binary
  (system zig is $(zig_version "$(command -v zig)" 2>/dev/null || echo none))."
log "zig: $ZIG ($req_zig)"

# --- 2. resolve a usable macOS SDK ------------------------------------------
# A SDK is "usable" only if Zig can actually link an aarch64-macos binary
# against its libSystem. Grepping the .tbd is unreliable (the Xcode 26.x SDK
# mentions arm64-macos in a re-export entry yet still fails to link), so we
# settle it with a real test-link.
sdk_ok() {
  local s="$1" tmp rc
  [ -d "$s/usr/lib" ] || return 1
  tmp="$(mktemp -d)"
  printf 'pub fn main() void {}\n' > "$tmp/t.zig"
  "$ZIG" build-exe "$tmp/t.zig" -lc --sysroot "$s" \
    -femit-bin="$tmp/t" --cache-dir "$tmp/c" >/dev/null 2>&1
  rc=$?
  rm -rf "$tmp"
  return $rc
}

shopt -s nullglob
SDK="${GHOSTTY_MACOS_SDK:-}"
if [ -n "$SDK" ]; then
  sdk_ok "$SDK" || die "SDK '$SDK' can't link an aarch64-macos binary; pick a MacOSX15.x SDK."
else
  # Prefer a pinned MacOSX15.x SDK (known good); fall back to Xcode's default.
  for cand in "$HOME/macos-sdks"/MacOSX15.*.sdk "$(/usr/bin/xcrun --show-sdk-path 2>/dev/null || true)"; do
    [ -n "$cand" ] || continue
    if sdk_ok "$cand"; then SDK="$cand"; break; fi
  done
  [ -n "$SDK" ] || die "no macOS SDK can link aarch64-macos. Install a MacOSX15.x SDK
  (e.g. ~/macos-sdks/MacOSX15.5.sdk) or set GHOSTTY_MACOS_SDK."
fi
shopt -u nullglob
log "sdk: $SDK"

# --- 3. shim xcrun so Zig's native SDK detection uses $SDK -------------------
# Only needed when $SDK differs from what plain xcrun would return.
PATH_PREFIX=""
if [ "$SDK" != "$(/usr/bin/xcrun --show-sdk-path 2>/dev/null || true)" ]; then
  sdk_ver="$(basename "$SDK" | sed -n 's/^MacOSX\(.*\)\.sdk$/\1/p')"
  sdk_ver="${sdk_ver:-15.5}"
  shim_dir="$HOME/.cache/ghostty-build-shim"
  mkdir -p "$shim_dir"
  cat > "$shim_dir/xcrun" <<EOF
#!/bin/sh
# Auto-generated by build-macos-app skill. Redirects Zig's SDK probe to $SDK.
for a in "\$@"; do
  case "\$a" in
    --show-sdk-path)    echo "$SDK"; exit 0 ;;
    --show-sdk-version) echo "$sdk_ver"; exit 0 ;;
  esac
done
exec /usr/bin/xcrun "\$@"
EOF
  chmod +x "$shim_dir/xcrun"
  PATH_PREFIX="$shim_dir:"
  log "xcrun shim -> $SDK (v$sdk_ver)"
fi

# --- 4. build vendored engines + Desktop/Mac/Adeck.xcodeproj ----------------
# Default to a native (current-arch, e.g. arm64-only) build: it's ~half the
# size of the default universal build and all we need for local dev. Pass your
# own -Dxcframework-target=universal to override (e.g. for a distributable app).
# Zig does not garbage-collect stale content-addressed entries, so reset the
# complete cache once it crosses the configured limit. Removing the whole cache
# avoids leaving manifests that reference individually deleted hash directories.
prune_oversize_zig_cache
prune_zig_static_lib_cache

arch_args=()
xcframework_target=""
zig_optimize="Debug"
for arg in "$@"; do
  case "$arg" in
    -Dxcframework-target=*) xcframework_target="${arg#*=}" ;;
    -Doptimize=*) zig_optimize="${arg#*=}" ;;
  esac
done
if [ -z "$xcframework_target" ]; then
  xcframework_target="native"
  arch_args+=("-Dxcframework-target=native")
fi

case "$zig_optimize" in
  Debug|debug) xc_config="Debug" ;;
  ReleaseFast|ReleaseSafe|ReleaseSmall|fast|safe|small) xc_config="ReleaseLocal" ;;
  *) xc_config="Debug" ;;
esac

# Build embedded Rust static libraries (Winc editor/diff + cross-platform AdeckDeskCore)
# before xcodebuild runs.
# Agent protocol/transcript parsing is served exclusively by the bundled AdeckDaemon binary over loopback TCP/IP.
# Never strip host proc-macro dylibs during Cargo release builds (avoids Xcode 27
# ld_prime LINKEDIT misalignment on proc-macro .dylib files).
export CARGO_PROFILE_RELEASE_BUILD_OVERRIDE_STRIP="${CARGO_PROFILE_RELEASE_BUILD_OVERRIDE_STRIP:-none}"
winc_arch_flag="--native"
if [ "$xcframework_target" = "universal" ]; then
  winc_arch_flag="--universal"
fi
"$winc_embed_root/build.sh" --release "$winc_arch_flag"
"$adeck_desk_core_root/build.sh" --release "$winc_arch_flag"

# Build GhosttyKit.xcframework + Ghostty resources from Desktop/Vendor/ghostty.
log "zig build (Desktop/Vendor/ghostty) -Demit-macos-app=false ${arch_args[*]-} $*"
build_cmd=("$ZIG" build -Demit-macos-app=false)
if [ "${#arch_args[@]}" -gt 0 ]; then
  build_cmd+=("${arch_args[@]}")
fi
build_cmd+=("$@")
(
  cd "$ghostty_root"
  PATH="$PATH_PREFIX$PATH" "${build_cmd[@]}"
)

# Build the main Adeck macOS Xcode project under Desktop/Mac/Adeck.xcodeproj.
# Note: run xcodebuild with the real system PATH (NOT PATH_PREFIX's MacOSX15 shim)
# so Swift/Xcode compiles against the installed Xcode SDK.
git_commit="${ADECK_GIT_COMMIT:-$(git -C "$workspace_root" rev-parse HEAD 2>/dev/null || true)}"
symroot="$mac_root/build"
index_store="$mac_root/build/Index.noindex/DataStore"
staged_app="$symroot/$xc_config/Adeck.app"
if [ -e "$staged_app" ]; then
  log "removing stale staged app bundle: $staged_app"
  rm -rf "$staged_app"
fi

xc_cmd=(
  xcodebuild
  -project Adeck.xcodeproj
  -target Adeck
  -configuration "$xc_config"
  "SYMROOT=$symroot"
  "INDEX_DATA_STORE_DIR=$index_store"
  "ADECK_GIT_COMMIT=$git_commit"
)
if [ "$xc_config" = "Debug" ]; then
  if [ -n "${ADECK_DEVELOPMENT_TEAM:-}" ]; then
    xc_cmd+=("DEVELOPMENT_TEAM=$ADECK_DEVELOPMENT_TEAM")
  else
    # Open-source checkouts clear DEVELOPMENT_TEAM in project.pbxproj; fall back
    # to ad-hoc signing for local Debug builds so `build.sh` works out-of-the-box.
    xc_cmd+=("CODE_SIGN_STYLE=Manual" "CODE_SIGN_IDENTITY=-" "DEVELOPMENT_TEAM=")
  fi
fi
if [ "$xcframework_target" = "native" ]; then
  xc_cmd+=(-arch "$(uname -m)")
fi
log "xcodebuild (Desktop/Mac) -project Adeck.xcodeproj -target Adeck -configuration $xc_config"
(
  cd "$mac_root"
  "${xc_cmd[@]}"
)

# --- 5. publish and verify out/mac/Adeck.app ------------------------------
staged_bin="$staged_app/Contents/MacOS/adeck"
[ -x "$staged_bin" ] || die "build finished but $staged_bin is missing."
log "publishing -> $app"
/usr/bin/ditto "$staged_app" "$app"

bin="$app/Contents/MacOS/adeck"   # note: lowercase inner binary
if [ ! -x "$bin" ]; then
  die "publish finished but $bin is missing."
fi

# Bundle the headless Rust AdeckDaemon engine right inside Adeck.app/Contents/MacOS/
# so Adeck ships with a self-contained, Developer ID-signed adeck-daemon binary.
# When the optional Private/Cloud/Client/rust companion workspace is present (and
# ADECK_OPEN_SOURCE_BUILD != 1), build the Private cloud-enabled wrapper binary;
# otherwise build the pure open-source AdeckDaemon binary.
private_daemon_manifest="$workspace_root/Private/Cloud/Client/rust/Cargo.toml"
adeck_daemon_manifest="$workspace_root/AdeckDaemon/Cargo.toml"
adeck_daemon_target_dir="$workspace_root/AdeckDaemon/target"
if [ "${ADECK_OPEN_SOURCE_BUILD:-0}" != "1" ] && [ -f "$private_daemon_manifest" ]; then
  adeck_daemon_manifest="$private_daemon_manifest"
  adeck_daemon_target_dir="$workspace_root/Private/Cloud/Client/rust/target"
  log "[AdeckDaemon] detected Private/Cloud Rust client; building cloud-enabled binary"
else
  log "[AdeckDaemon] building open-source binary (no Private/Cloud Rust client)"
fi
if [ -f "$adeck_daemon_manifest" ]; then
  cargo_bin="${CARGO:-$(command -v cargo 2>/dev/null || echo "$HOME/.cargo/bin/cargo")}"
  [ -x "$cargo_bin" ] || die "cargo not found to build bundled AdeckDaemon binary"
  export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
  bundled_adeck_daemon="$app/Contents/MacOS/adeck-daemon"
  if [ "$xcframework_target" = "universal" ]; then
    log "[AdeckDaemon] building universal (arm64 + x86_64) release binary"
    "$cargo_bin" build --release --bin adeck-daemon --manifest-path "$adeck_daemon_manifest" --target aarch64-apple-darwin
    "$cargo_bin" build --release --bin adeck-daemon --manifest-path "$adeck_daemon_manifest" --target x86_64-apple-darwin
    lipo -create \
      "$adeck_daemon_target_dir/aarch64-apple-darwin/release/adeck-daemon" \
      "$adeck_daemon_target_dir/x86_64-apple-darwin/release/adeck-daemon" \
      -output "$bundled_adeck_daemon"
  else
    log "[AdeckDaemon] building native release binary"
    "$cargo_bin" build --release --bin adeck-daemon --manifest-path "$adeck_daemon_manifest"
    cp -f "$adeck_daemon_target_dir/release/adeck-daemon" "$bundled_adeck_daemon"
  fi
  chmod 0755 "$bundled_adeck_daemon"
  rm -f "$app/Contents/MacOS/superagent" "$app/Contents/MacOS/adeck-bridge"
  log "[AdeckDaemon] bundled unified binary -> $bundled_adeck_daemon"
fi

# Some prebuilt dependencies ship only as universal binaries. Native builds do
# not need the unused architecture, so remove it before signing the final app.
if [ "$xcframework_target" = "native" ]; then
  native_arch="$(uname -m)"
  thinned=0
  while IFS= read -r -d '' macho; do
    archs="$(lipo -archs "$macho" 2>/dev/null || true)"
    case " $archs " in
      *" $native_arch "*)
        [ "$(wc -w <<<"$archs")" -gt 1 ] || continue
        mode="$(stat -f '%Lp' "$macho")"
        lipo "$macho" -thin "$native_arch" -output "$macho.thin"
        chmod "$mode" "$macho.thin"
        mv -f "$macho.thin" "$macho"
        thinned=$((thinned + 1))
        ;;
    esac
  done < <(find "$app" -type f -perm -111 -print0)
  log "thinned $thinned universal Mach-O file(s) to $native_arch"
fi

# Ensure Git commit metadata is always stamped into Info.plist (both Debug and
# Release), even if Xcode skipped regenerating Info.plist or ran incrementally.
stamp_plist_key() {
  local plist="$1" key="$2" value="$3"
  local current=""
  current="$(/usr/libexec/PlistBuddy -c "Print :$key" "$plist" 2>/dev/null || true)"
  if [ "$current" = "$value" ]; then
    return 0
  fi
  if /usr/libexec/PlistBuddy -c "Print :$key" "$plist" >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy -c "Set :$key $value" "$plist"
  else
    /usr/libexec/PlistBuddy -c "Add :$key string $value" "$plist"
  fi
}

app_plist="$app/Contents/Info.plist"
git_commit="${ADECK_GIT_COMMIT:-$(git -C "$workspace_root" rev-parse HEAD 2>/dev/null || true)}"
if [ -n "$git_commit" ]; then
  stamp_plist_key "$app_plist" "AdeckCommit" "$git_commit"
  stamp_plist_key "$app_plist" "GhosttyCommit" "$git_commit"
  log "stamped commit -> ${git_commit:0:7} ($git_commit)"
fi

# Xcode's incremental staging copy can leave the bundle with a signature
# that verifies on disk but is rejected by the kernel at launch with
# "CODE SIGNING: rejecting invalid page". Re-sign the published bundle so the
# exact bits under out/mac/ are launchable. All Release builds (`dev.adeck.mac`)
# must use the team's Developer ID Application identity so signatures stay
# consistent with the installed Release app, macOS TCC permissions survive
# updates, and Gatekeeper/notarization remain valid.
REQUIRED_RELEASE_IDENTITY="Developer ID Application: Chongqing Youyou Sugar Technology Co., Ltd (7836NQDV3Q)"
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app_plist")"

# For Release builds, archive the matching dSYM bundle first (keyed by version,
# build, commit, and Mach-O UUID) and then strip the published executable before
# code signing. Debug builds remain completely unstripped for local debugging.
if [ "$bundle_id" = "dev.adeck.mac" ] && [ "${ADECK_SKIP_STRIP:-0}" != "1" ]; then
  dsym_src=""
  for cand in \
    "$mac_root/build/ReleaseLocal/Adeck.app.dSYM" \
    "$mac_root/build/Release/Adeck.app.dSYM"
  do
    if [ -d "$cand" ]; then
      dsym_src="$cand"
      break
    fi
  done

  bin_uuids="$(dwarfdump --uuid "$bin" 2>/dev/null | awk '{print $2}' | sort -u || true)"
  dsym_uuids=""
  if [ -n "$dsym_src" ]; then
    dsym_uuids="$(dwarfdump --uuid "$dsym_src" 2>/dev/null | awk '{print $2}' | sort -u || true)"
  fi

  if [ -n "$dsym_src" ] && [ -n "$bin_uuids" ] && [ "$bin_uuids" = "$dsym_uuids" ]; then
    short_ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app_plist" 2>/dev/null || echo "0.0.0")"
    build_num="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app_plist" 2>/dev/null || echo "0")"
    short_commit="${git_commit:0:7}"
    short_commit="${short_commit:-unknown}"
    primary_uuid="$(printf '%s\n' "$bin_uuids" | head -n 1)"

    dsym_stage="$(mktemp -d)"
    /usr/bin/ditto "$dsym_src" "$dsym_stage/Adeck.app.dSYM"
    dock_dsym="$(dirname "$dsym_src")/DockTilePlugin.plugin.dSYM"
    if [ -d "$dock_dsym" ]; then
      /usr/bin/ditto "$dock_dsym" "$dsym_stage/DockTilePlugin.plugin.dSYM"
    fi
    /usr/bin/ditto -c -k "$dsym_stage" "$dsym_zip"
    rm -rf "$dsym_stage"

    dsym_archive_dir="${ADECK_DSYM_ARCHIVE_DIR:-$HOME/.local/share/adeck/dsyms}"
    mkdir -p "$dsym_archive_dir"
    archived_dsym="$dsym_archive_dir/Adeck-${short_ver}-build${build_num}-${short_commit}-${primary_uuid}.dSYM.zip"
    cp -f "$dsym_zip" "$archived_dsym"
    log "archived dSYM (UUID $primary_uuid) -> $archived_dsym"

    raw_bytes_before="$(stat -f '%z' "$bin")"
    strip "$bin"
    dock_bin="$app/Contents/PlugIns/DockTilePlugin.plugin/Contents/MacOS/DockTilePlugin"
    if [ -x "$dock_bin" ] && [ -d "$dock_dsym" ]; then
      strip -x "$dock_bin"
    fi
    raw_bytes_after="$(stat -f '%z' "$bin")"

    post_uuids="$(dwarfdump --uuid "$bin" 2>/dev/null | awk '{print $2}' | sort -u || true)"
    [ "$post_uuids" = "$bin_uuids" ] || die "Mach-O UUID changed unexpectedly after strip ($bin_uuids -> $post_uuids)"

    log "stripped Release binary: $((raw_bytes_before / 1048576)) MB -> $((raw_bytes_after / 1048576)) MB (saved $(((raw_bytes_before - raw_bytes_after) / 1048576)) MB)"
  else
    log "warn: matching Adeck.app.dSYM not found (bin UUIDs: ${bin_uuids:-none}, dSYM UUIDs: ${dsym_uuids:-none}); skipping strip to preserve symbolication"
  fi
fi

sign_identity="${ADECK_CODESIGN_IDENTITY:-}"
if [ "$bundle_id" = "dev.adeck.mac" ]; then
  if [ -z "$sign_identity" ]; then
    sign_identity="$REQUIRED_RELEASE_IDENTITY"
  fi
  if [[ "$sign_identity" != "Developer ID Application:"* ]] \
      && [ "${ADECK_ALLOW_NON_DEVELOPER_ID_RELEASE:-0}" != "1" ]; then
    die "Release builds (dev.adeck.mac) must be signed with a Developer ID Application identity (expected '$REQUIRED_RELEASE_IDENTITY', got '$sign_identity'). For local open-source ad-hoc Release builds, set ADECK_ALLOW_NON_DEVELOPER_ID_RELEASE=1 and ADECK_CODESIGN_IDENTITY=-."
  fi
  if [ "$sign_identity" = "-" ]; then
    log "ad-hoc sign local open-source Release build: $app"
    codesign --force --deep --sign - \
      --preserve-metadata=identifier,entitlements,flags,runtime "$app"
    codesign --verify --deep --strict --verbose=2 "$app" >/dev/null
  else
    if ! security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"$sign_identity\""; then
      die "Required Release signing identity not found in Keychain: $sign_identity"
    fi
    signer="$mac_root/dist/sign_developer_id.sh"
    [ -x "$signer" ] || die "Developer ID signer not found at $signer"
    log "sign Release with '$sign_identity': $app"
    "$signer" --app "$app" --identity "$sign_identity"
  fi
else
  if [ -z "$sign_identity" ]; then
    # Preserve the Xcode identity for Debug so macOS TCC permissions survive
    # rebuilds. A hash avoids encoding issues with localized certificate names.
    cert_dir="$(mktemp -d)"
    if codesign -d --extract-certificates="$cert_dir/cert" "$staged_app" >/dev/null 2>&1 \
        && [ -f "$cert_dir/cert0" ]; then
      sign_identity="$(shasum -a 1 "$cert_dir/cert0" | awk '{print toupper($1)}')"
    fi
    rm -rf "$cert_dir"
  fi
  sign_identity="${sign_identity:--}"
  if [ "$sign_identity" = "-" ]; then
    log "ad-hoc sign (no certificate-backed Xcode signature found): $app"
  else
    log "sign with '$sign_identity': $app"
  fi
  codesign --force --deep --sign "$sign_identity" \
    --preserve-metadata=identifier,entitlements,flags,runtime "$app"
  codesign --verify --deep --strict --verbose=2 "$app" >/dev/null
fi

log "built: $app"
stat -f "  %Sm  %N" "$bin"
file "$bin" | sed 's/^/  /'
cat <<EOF

Adeck.app is fresh. macOS reuses a running instance, so quit any running
Adeck (Cmd+Q) before launching:

  open "$app"
EOF
