#!/usr/bin/env bash
#
# Cross-compile standalone Linux `adeck-daemon` binaries and release archives.
#
# Defaults to the lightweight static musl matrix (x86_64 + aarch64), producing
# zero-dependency single-file Linux executables suitable for any Linux distro
# or container without glibc version mismatches.
#
# USAGE
#   AdeckDaemon/scripts/build-linux.sh [options] [targets...]
#
# OPTIONS
#   --bin <name>            Workspace binary to build: adeck-daemon | adeck-gateway
#                           (default: adeck-daemon)
#   --target <target>       Target Rust triple or short alias (repeatable).
#                           Examples: x86_64, aarch64, x86_64-unknown-linux-musl,
#                           aarch64-unknown-linux-gnu, x86_64-unknown-linux-gnu.2.17
#   --glibc <version>       Pin minimum glibc version for *-gnu targets (default: 2.17)
#   --profile <profile>     Cargo profile: release | debug (default: release)
#   --out-dir <dir>         Output directory (default: <repo>/out/adeck-daemon/linux)
#   --no-archive            Emit raw binaries only; skip .tar.gz archives
#   --clean-target          Remove AdeckDaemon/target/<triple> after staging each target
#   --no-install-targets    Do not automatically run `rustup target add`
#   --list-targets          Print supported Linux targets and aliases, then exit
#   -h, --help              Show this help message
#
# ENVIRONMENT OVERRIDES
#   ADECK_DAEMON_ZIG          Path to a Zig binary used as `zig cc` / `zig ar`
#   GHOSTTY_ZIG             Fallback path to a Zig binary
#   RUSTUP                  Path to the `rustup` binary
#   ZIG_GLOBAL_CACHE_DIR    Persistent cache directory for Zig C/libc artifacts
#
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
adeck_daemon_dir="$(cd "$script_dir/.." && pwd)"
repo_root="$(cd "$adeck_daemon_dir/.." && pwd)"

log() { printf '\033[1;34m==>\033[0m [adeck-daemon-linux] %s\n' "$*"; }
warn() { printf '\033[1;33mwarn:\033[0m [adeck-daemon-linux] %s\n' "$*" >&2; }
die() { printf '\033[1;31merror:\033[0m [adeck-daemon-linux] %s\n' "$*" >&2; exit 1; }

usage() {
  sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
}

list_targets() {
  cat <<'EOF'
Default standalone Linux targets (lightweight static musl):
  x86_64-unknown-linux-musl        (aliases: x86_64, amd64, x86_64-musl)
  aarch64-unknown-linux-musl       (aliases: aarch64, arm64, aarch64-musl)

Additional supported Linux ABI targets:
  x86_64-unknown-linux-gnu         (alias: x86_64-gnu; supports .<glibc>, e.g. .2.17)
  aarch64-unknown-linux-gnu        (alias: aarch64-gnu; supports .<glibc>, e.g. .2.17)
  armv7-unknown-linux-musleabihf   (aliases: armv7, armv7-musl)
  armv7-unknown-linux-gnueabihf    (alias: armv7-gnu)
  i686-unknown-linux-musl          (aliases: i686, i686-musl)
  i686-unknown-linux-gnu           (alias: i686-gnu)
  riscv64gc-unknown-linux-musl     (aliases: riscv64, riscv64-musl)
  riscv64gc-unknown-linux-gnu      (alias: riscv64-gnu)
  loongarch64-unknown-linux-musl   (aliases: loongarch64, loongarch64-musl)
  loongarch64-unknown-linux-gnu    (alias: loongarch64-gnu)
  powerpc64le-unknown-linux-musl   (aliases: powerpc64le, ppc64le, ppc64le-musl)
  powerpc64le-unknown-linux-gnu    (aliases: powerpc64le-gnu, ppc64le-gnu)
  s390x-unknown-linux-musl         (aliases: s390x, s390x-musl)
  s390x-unknown-linux-gnu          (alias: s390x-gnu)
EOF
}

bin_name="adeck-daemon"
profile="release"
glibc_version="2.17"
out_dir=""
create_archive=1
clean_target=0
auto_install_targets=1
raw_targets=()

while [ $# -gt 0 ]; do
  case "$1" in
    --bin)
      [ $# -ge 2 ] || die "--bin requires an argument"
      bin_name="$2"
      shift 2
      ;;
    --bin=*)
      bin_name="${1#*=}"
      shift
      ;;
    --target)
      [ $# -ge 2 ] || die "--target requires an argument"
      raw_targets+=("$2")
      shift 2
      ;;
    --target=*)
      raw_targets+=("${1#*=}")
      shift
      ;;
    --glibc)
      [ $# -ge 2 ] || die "--glibc requires an argument"
      glibc_version="$2"
      shift 2
      ;;
    --glibc=*)
      glibc_version="${1#*=}"
      shift
      ;;
    --profile)
      [ $# -ge 2 ] || die "--profile requires an argument"
      profile="$2"
      shift 2
      ;;
    --profile=*)
      profile="${1#*=}"
      shift
      ;;
    --out-dir)
      [ $# -ge 2 ] || die "--out-dir requires an argument"
      out_dir="$2"
      shift 2
      ;;
    --out-dir=*)
      out_dir="${1#*=}"
      shift
      ;;
    --no-archive)
      create_archive=0
      shift
      ;;
    --clean-target)
      clean_target=1
      shift
      ;;
    --no-install-targets)
      auto_install_targets=0
      shift
      ;;
    --list-targets)
      list_targets
      exit 0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      die "unknown option '$1' (use --help for usage)"
      ;;
    *)
      raw_targets+=("$1")
      shift
      ;;
  esac
done

case "$bin_name" in
  adeck-daemon)
    [ -n "$out_dir" ] || out_dir="$repo_root/out/adeck-daemon/linux"
    ;;
  adeck-gateway)
    [ -n "$out_dir" ] || out_dir="$repo_root/out/gateway/linux"
    ;;
  *)
    die "unsupported --bin '$bin_name' (expected 'adeck-daemon' or 'adeck-gateway')"
    ;;
esac

case "$profile" in
  release|debug) ;;
  *) die "unsupported --profile '$profile' (expected 'release' or 'debug')" ;;
esac

if [ "${#raw_targets[@]}" -eq 0 ]; then
  raw_targets=(
    "x86_64-unknown-linux-musl"
    "aarch64-unknown-linux-musl"
  )
fi

# Split comma-separated target arguments if provided.
expanded_targets=()
for item in "${raw_targets[@]}"; do
  IFS=',' read -r -a parts <<< "$item"
  for part in "${parts[@]}"; do
    [ -n "$part" ] && expanded_targets+=("$part")
  done
done

# Normalize aliases and optional inline glibc suffix (e.g. x86_64-unknown-linux-gnu.2.28).
resolve_target_spec() {
  local raw="$1"
  local inline_glibc=""
  local base="$raw"

  if [[ "$raw" == *-gnu.* ]] || [[ "$raw" == *-gnueabihf.* ]]; then
    inline_glibc="${raw##*.}"
    base="${raw%.*}"
  fi

  local rust_triple=""
  case "$base" in
    x86_64|amd64|x86_64-musl|x86_64-unknown-linux-musl)
      rust_triple="x86_64-unknown-linux-musl" ;;
    aarch64|arm64|aarch64-musl|aarch64-unknown-linux-musl)
      rust_triple="aarch64-unknown-linux-musl" ;;
    x86_64-gnu|x86_64-unknown-linux-gnu)
      rust_triple="x86_64-unknown-linux-gnu" ;;
    aarch64-gnu|aarch64-unknown-linux-gnu)
      rust_triple="aarch64-unknown-linux-gnu" ;;
    armv7|armv7-musl|armv7-unknown-linux-musleabihf)
      rust_triple="armv7-unknown-linux-musleabihf" ;;
    armv7-gnu|armv7-unknown-linux-gnueabihf)
      rust_triple="armv7-unknown-linux-gnueabihf" ;;
    i686|i686-musl|i686-unknown-linux-musl)
      rust_triple="i686-unknown-linux-musl" ;;
    i686-gnu|i686-unknown-linux-gnu)
      rust_triple="i686-unknown-linux-gnu" ;;
    riscv64|riscv64-musl|riscv64gc-unknown-linux-musl)
      rust_triple="riscv64gc-unknown-linux-musl" ;;
    riscv64-gnu|riscv64gc-unknown-linux-gnu)
      rust_triple="riscv64gc-unknown-linux-gnu" ;;
    loongarch64|loongarch64-musl|loongarch64-unknown-linux-musl)
      rust_triple="loongarch64-unknown-linux-musl" ;;
    loongarch64-gnu|loongarch64-unknown-linux-gnu)
      rust_triple="loongarch64-unknown-linux-gnu" ;;
    powerpc64le|ppc64le|ppc64le-musl|powerpc64le-unknown-linux-musl)
      rust_triple="powerpc64le-unknown-linux-musl" ;;
    powerpc64le-gnu|ppc64le-gnu|powerpc64le-unknown-linux-gnu)
      rust_triple="powerpc64le-unknown-linux-gnu" ;;
    s390x|s390x-musl|s390x-unknown-linux-musl)
      rust_triple="s390x-unknown-linux-musl" ;;
    s390x-gnu|s390x-unknown-linux-gnu)
      rust_triple="s390x-unknown-linux-gnu" ;;
    *)
      die "unsupported Linux target '$raw' (run with --list-targets to see supported ABIs)" ;;
  esac

  local eff_glibc="${inline_glibc:-$glibc_version}"
  local zig_target=""
  local extra_cflags=""
  local is_musl=0

  case "$rust_triple" in
    x86_64-unknown-linux-musl)
      zig_target="x86_64-linux-musl"
      is_musl=1
      ;;
    aarch64-unknown-linux-musl)
      zig_target="aarch64-linux-musl"
      is_musl=1
      ;;
    x86_64-unknown-linux-gnu)
      zig_target="x86_64-linux-gnu.${eff_glibc}"
      ;;
    aarch64-unknown-linux-gnu)
      zig_target="aarch64-linux-gnu.${eff_glibc}"
      ;;
    armv7-unknown-linux-musleabihf)
      zig_target="arm-linux-musleabihf"
      extra_cflags="-march=armv7-a -mfloat-abi=hard"
      is_musl=1
      ;;
    armv7-unknown-linux-gnueabihf)
      zig_target="arm-linux-gnueabihf.${eff_glibc}"
      extra_cflags="-march=armv7-a -mfloat-abi=hard"
      ;;
    i686-unknown-linux-musl)
      zig_target="x86-linux-musl"
      extra_cflags="-march=pentium4"
      is_musl=1
      ;;
    i686-unknown-linux-gnu)
      zig_target="x86-linux-gnu.${eff_glibc}"
      extra_cflags="-march=pentium4"
      ;;
    riscv64gc-unknown-linux-musl)
      zig_target="riscv64-linux-musl"
      is_musl=1
      ;;
    riscv64gc-unknown-linux-gnu)
      zig_target="riscv64-linux-gnu.${eff_glibc}"
      ;;
    loongarch64-unknown-linux-musl)
      zig_target="loongarch64-linux-musl"
      is_musl=1
      ;;
    loongarch64-unknown-linux-gnu)
      zig_target="loongarch64-linux-gnu.${eff_glibc}"
      ;;
    powerpc64le-unknown-linux-musl)
      zig_target="powerpc64le-linux-musl"
      is_musl=1
      ;;
    powerpc64le-unknown-linux-gnu)
      zig_target="powerpc64le-linux-gnu.${eff_glibc}"
      ;;
    s390x-unknown-linux-musl)
      zig_target="s390x-linux-musl"
      is_musl=1
      ;;
    s390x-unknown-linux-gnu)
      zig_target="s390x-linux-gnu.${eff_glibc}"
      ;;
  esac

  printf '%s|%s|%s|%s\n' "$rust_triple" "$zig_target" "$is_musl" "$extra_cflags"
}

# --- 1. Resolve rustup / cargo / rustc --------------------------------------
RUSTUP_BIN=""
for cand in \
  "${RUSTUP:-}" \
  "$(command -v rustup 2>/dev/null || true)" \
  "$HOME/.cargo/bin/rustup" \
  "/opt/homebrew/opt/rustup/bin/rustup" \
  "/usr/local/opt/rustup/bin/rustup"
do
  if [ -n "$cand" ] && [ -x "$cand" ]; then
    RUSTUP_BIN="$cand"
    break
  fi
done

if [ -n "$RUSTUP_BIN" ]; then
  # Resolve the active rustup-managed toolchain binaries directly so a
  # symlinked Homebrew `rustup` never accidentally delegates to single-target
  # Homebrew `rustc`/`cargo`.
  RUSTC_BIN="$("$RUSTUP_BIN" which rustc 2>/dev/null || true)"
  CARGO_BIN="$("$RUSTUP_BIN" which cargo 2>/dev/null || true)"
  if [ -n "$RUSTC_BIN" ]; then
    export RUSTC="$RUSTC_BIN"
    export PATH="$(dirname "$RUSTC_BIN"):$PATH"
  fi
else
  CARGO_BIN="$(command -v cargo 2>/dev/null || true)"
  RUSTC_BIN="$(command -v rustc 2>/dev/null || true)"
fi
[ -n "${CARGO_BIN:-}" ] || die "cargo not found. Install rustup (e.g. 'brew install rustup')."
[ -n "${RUSTC_BIN:-}" ] || die "rustc not found. Install rustup (e.g. 'brew install rustup')."

log "rustc: $("$RUSTC_BIN" --version) ($RUSTC_BIN)"

# --- 2. Resolve Zig (used as cross C compiler, archiver, and ELF linker) ----
ZIG_BIN=""
shopt -s nullglob
zig_candidates=(
  "${ADECK_DAEMON_ZIG:-}"
  "${GHOSTTY_ZIG:-}"
  "$HOME"/zig-toolchain/zig-*/zig
  "$HOME"/.cache/ghostty-zig/zig-*/zig
  "$(command -v zig 2>/dev/null || true)"
)
shopt -u nullglob

# Prefer the newest available Zig binary when multiple cached versions exist.
best_zig=""
best_ver=""
for cand in "${zig_candidates[@]}"; do
  [ -n "$cand" ] && [ -x "$cand" ] || continue
  ver="$("$cand" version 2>/dev/null || true)"
  [ -n "$ver" ] || continue
  if [ -z "$best_zig" ] || [ "$(printf '%s\n%s\n' "$best_ver" "$ver" | sort -V | tail -n 1)" = "$ver" ]; then
    best_zig="$cand"
    best_ver="$ver"
  fi
done
ZIG_BIN="$best_zig"
[ -n "$ZIG_BIN" ] || die "zig not found. Set ADECK_DAEMON_ZIG or install Zig to use 'zig cc' for Linux cross-compilation."
log "zig: $ZIG_BIN ($best_ver)"

export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/adeck-daemon-zig-cc}"
mkdir -p "$ZIG_GLOBAL_CACHE_DIR"

# --- 3. Parse crate version and prepare workspace/output paths --------------
version="$(sed -n 's/^version = "\([^"]*\)".*/\1/p' "$adeck_daemon_dir/Cargo.toml" | head -n 1)"
version="${version:-0.1.0}"

mkdir -p "$out_dir"
# Keep wrapper shims at a stable path under the Zig cache directory so
# cc-rs / Cargo do not invalidate cached C builds (ring, libsqlite3-sys)
# across invocations.
wrapper_dir="$ZIG_GLOBAL_CACHE_DIR/shims"
mkdir -p "$wrapper_dir"

commit_executable_if_changed() {
  local tmp="$1"
  local dest="$2"
  if [ -f "$dest" ] && cmp -s "$dest" "$tmp"; then
    rm -f "$tmp"
  else
    mv -f "$tmp" "$dest"
    chmod +x "$dest"
  fi
}

tmp_ar="$wrapper_dir/.zig-ar.tmp.$$"
cat > "$tmp_ar" <<EOF
#!/bin/sh
exec "$ZIG_BIN" ar "\$@"
EOF
commit_executable_if_changed "$tmp_ar" "$wrapper_dir/zig-ar"

tmp_ranlib="$wrapper_dir/.zig-ranlib.tmp.$$"
cat > "$tmp_ranlib" <<EOF
#!/bin/sh
exec "$ZIG_BIN" ranlib "\$@"
EOF
commit_executable_if_changed "$tmp_ranlib" "$wrapper_dir/zig-ranlib"

sha256_file() {
  local file="$1"
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  else
    die "neither shasum nor sha256sum found on PATH"
  fi
}

cargo_profile_args=()
if [ "$profile" = "release" ]; then
  cargo_profile_args+=(--release)
fi

built_artifacts=()

# --- 4. Build each requested Linux ABI target -------------------------------
for raw in "${expanded_targets[@]}"; do
  IFS='|' read -r rust_triple zig_target is_musl extra_cflags <<< "$(resolve_target_spec "$raw")"

  # Ensure rust-std for this target is installed.
  sysroot="$("$RUSTC_BIN" --print sysroot)"
  if [ ! -d "$sysroot/lib/rustlib/$rust_triple" ]; then
    if [ -n "$RUSTUP_BIN" ] && [ "$auto_install_targets" -eq 1 ]; then
      log "installing Rust target: $rust_triple"
      "$RUSTUP_BIN" target add "$rust_triple"
    else
      die "Rust target '$rust_triple' is not installed in $sysroot. Install rustup and run: rustup target add $rust_triple"
    fi
  fi

  triple_us="${rust_triple//-/_}"
  triple_upper="$(printf '%s' "$triple_us" | tr '[:lower:]' '[:upper:]')"

  shim_tag="${zig_target//[^a-zA-Z0-9._-]/_}"
  cc_shim="$wrapper_dir/zig-cc-${shim_tag}"
  cxx_shim="$wrapper_dir/zig-cxx-${shim_tag}"
  linker_shim="$wrapper_dir/zig-linker-${shim_tag}"

  # C / C++ compiler and linker shims for native crates (libsqlite3-sys, ring)
  # and final ELF linking. Strip incoming Rust-style --target=<triple> flags
  # because `zig cc` expects <arch>-<os>-<abi> (without the vendor field), and
  # strip aarch64 linker flags rejected by Zig's LLD driver (e.g.
  # -Wl,--fix-cortex-a53-843419).
  write_zig_shim() {
    local shim_path="$1"
    local subcmd="$2"
    local tmp_shim="${shim_path}.tmp.$$"
    cat > "$tmp_shim" <<EOF
#!/usr/bin/env bash
set -euo pipefail
args=()
while [ \$# -gt 0 ]; do
  case "\$1" in
    --target=*) shift ;;
    --target|-target)
      if [ \$# -ge 2 ]; then shift 2; else shift; fi
      ;;
    -Wl,--fix-cortex-a53-843419|--fix-cortex-a53-843419)
      shift
      ;;
    *) args+=("\$1"); shift ;;
  esac
done
exec "$ZIG_BIN" $subcmd -target "$zig_target" $extra_cflags \${args[@]+"\${args[@]}"}
EOF
    commit_executable_if_changed "$tmp_shim" "$shim_path"
  }

  write_zig_shim "$cc_shim" "cc"
  write_zig_shim "$cxx_shim" "c++"
  write_zig_shim "$linker_shim" "cc"

  # For musl targets, link statically using Zig's musl CRT/libc to avoid duplicate
  # CRT symbols with rustc's self-contained musl objects.
  rustflags_extra="${RUSTFLAGS:-}"
  if [ "$is_musl" -eq 1 ]; then
    rustflags_extra="${rustflags_extra:+$rustflags_extra }-C target-feature=+crt-static -C link-self-contained=no"
  fi

  log "building $rust_triple (zig target: $zig_target, profile: $profile)"
  (
    cd "$adeck_daemon_dir"
    export "CC_${triple_us}=$cc_shim"
    export "CXX_${triple_us}=$cxx_shim"
    export "AR_${triple_us}=$wrapper_dir/zig-ar"
    export "RANLIB_${triple_us}=$wrapper_dir/zig-ranlib"
    export "CARGO_TARGET_${triple_upper}_LINKER=$linker_shim"
    if [ -n "$rustflags_extra" ]; then
      export "CARGO_TARGET_${triple_upper}_RUSTFLAGS=$rustflags_extra"
    fi
    "$CARGO_BIN" build \
      --manifest-path "$adeck_daemon_dir/Cargo.toml" \
      --bin "$bin_name" \
      --target "$rust_triple" \
      "${cargo_profile_args[@]}"
  )

  built_bin="$adeck_daemon_dir/target/$rust_triple/$profile/$bin_name"
  [ -f "$built_bin" ] || die "expected binary not found after build: $built_bin"

  stage_dir="$out_dir/$rust_triple"
  mkdir -p "$stage_dir"
  staged_bin="$stage_dir/$bin_name"
  cp -f "$built_bin" "$staged_bin"
  chmod 0755 "$staged_bin"

  size_human="$(du -h "$staged_bin" | awk '{print $1}')"
  file_desc="$(file -b "$staged_bin" 2>/dev/null || echo 'ELF binary')"
  log "staged -> $staged_bin ($size_human)"
  printf '    %s\n' "$file_desc"

  if [ "$create_archive" -eq 1 ]; then
    archive_name="${bin_name}-v${version}-${rust_triple}.tar.gz"
    archive_path="$out_dir/$archive_name"
    # Strip macOS AppleDouble ._ files and libarchive xattr PAX headers so GNU tar
    # on Linux extracts release archives without extended-header warnings.
    tar_extra_args=()
    if tar --version 2>/dev/null | grep -qi 'bsdtar'; then
      tar_extra_args+=(--no-xattrs --no-mac-metadata)
    fi
    COPYFILE_DISABLE=1 tar ${tar_extra_args[@]+"${tar_extra_args[@]}"} -C "$stage_dir" -czf "$archive_path" "$bin_name"
    archive_size="$(du -h "$archive_path" | awk '{print $1}')"
    log "archive -> $archive_path ($archive_size)"
    built_artifacts+=("$archive_name")
  else
    built_artifacts+=("$rust_triple/$bin_name")
  fi

  if [ "$clean_target" -eq 1 ]; then
    log "cleaning intermediate artifacts: $adeck_daemon_dir/target/$rust_triple"
    rm -rf "$adeck_daemon_dir/target/$rust_triple"
  fi
done

# --- 5. Write SHA256SUMS for generated standalone artifacts -----------------
checksum_file="$out_dir/SHA256SUMS"
: > "$checksum_file"
for rel in "${built_artifacts[@]}"; do
  hash="$(sha256_file "$out_dir/$rel")"
  printf '%s  %s\n' "$hash" "$rel" >> "$checksum_file"
done
log "checksums -> $checksum_file"
cat "$checksum_file" | sed 's/^/    /'

log "done (${#built_artifacts[@]} standalone Linux artifact(s) in $out_dir)"
