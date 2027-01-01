#!/usr/bin/env bash
#
# Compile the native Mach-O mock-agent launcher once and clone it per supported
# CLI agent name so `proc_pidpath` matches `CLIProcessResolver` exactly.
#
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../../.." && pwd)"
out_dir="${1:-$repo_root/tmp/pipeline-cache/mock-bin}"

mkdir -p "$out_dir"

base_bin="$out_dir/.launcher-base"
src_file="$script_dir/launcher.c"

if [ ! -x "$base_bin" ] || [ "$src_file" -nt "$base_bin" ]; then
  cc -O2 -Wall -Wextra -o "$base_bin" "$src_file"
fi

# Clone a distinct native binary per CLI name (never symlink, because macOS
# `proc_pidpath` resolves symlinks to the target path).
agents=(
  claude
  codex
  cursor-agent
  agent
  traecli
  traex
  agy
  gemini
  opencode
)

for name in "${agents[@]}"; do
  target="$out_dir/$name"
  if [ ! -x "$target" ] || [ "$base_bin" -nt "$target" ]; then
    rm -f "$target"
    cp -c "$base_bin" "$target" 2>/dev/null || cp "$base_bin" "$target"
    chmod +x "$target"
  fi
done

printf '%s\n' "$out_dir"
