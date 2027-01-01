#!/usr/bin/env bash
#
# Enforces that commits in this repository use a project-local `.gitconfig`
# file at the repository root and never fall back to global/system Git
# `user.name` or `user.email`.
#
# Never touches `core.hookspath`.
#
# Usage:
#   .agents/scripts/check-git-identity.sh          # Verify project-local identity
#   .agents/scripts/check-git-identity.sh --init   # Configure .git/config to block global fallback and include ../.gitconfig
#
set -euo pipefail

mode="check"
if [ "${1:-}" = "--init" ]; then
  mode="init"
  shift
elif [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 0
fi

if [ $# -gt 0 ]; then
  echo "Unknown argument: $1" >&2
  exit 2
fi

repo_root="$(git rev-parse --show-toplevel)"
common_dir="$(cd "$(git rev-parse --git-common-dir)" && pwd -P)"
common_root="$(cd "$(dirname "$common_dir")" && pwd -P)"
project_gitconfig="$common_root/.gitconfig"

resolve_path() {
  python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1"
}

if [ "$mode" = "init" ]; then
  # Configure local .git/config so empty local user.name/user.email +
  # user.useConfigOnly=true block global/system fallback BEFORE including
  # ../.gitconfig. Never touch core.hookspath.
  git config --local --unset-all include.path '^\.\./\.gitconfig$' 2>/dev/null || true
  git config --local --unset-all user.name 2>/dev/null || true
  git config --local --unset-all user.email 2>/dev/null || true
  git config --local user.useConfigOnly true
  git config --local user.name ""
  git config --local user.email ""
  git config --local --add include.path ../.gitconfig
fi

fail_setup() {
  echo "ERROR: $1" >&2
  echo "" >&2
  echo "This repository forbids using global/system Git user.name and user.email." >&2
  echo "Configure a project-local .gitconfig before committing:" >&2
  echo "  1. cp .gitconfig.example .gitconfig" >&2
  echo "  2. Edit .gitconfig with your own [user] name and email" >&2
  echo "  3. .agents/scripts/check-git-identity.sh --init" >&2
  exit 1
}

if [ ! -f "$project_gitconfig" ]; then
  fail_setup "Project-local .gitconfig is missing at $project_gitconfig."
fi

file_name="$(git config --file "$project_gitconfig" --get user.name 2>/dev/null || true)"
file_email="$(git config --file "$project_gitconfig" --get user.email 2>/dev/null || true)"

if [ -z "$file_name" ] || [ -z "$file_email" ]; then
  fail_setup "$project_gitconfig must define non-empty user.name and user.email."
fi

if [ "$file_name" = "Your Name" ] || [ "$file_email" = "you@example.com" ]; then
  fail_setup "$project_gitconfig still contains placeholder values (Your Name / you@example.com)."
fi

# Verify .git/config itself blocks global/system fallback via empty local user
# keys + user.useConfigOnly=true before including ../.gitconfig.
local_use_config_only="$(git config --local --no-includes --get user.useConfigOnly 2>/dev/null || true)"
if [ "$local_use_config_only" != "true" ]; then
  fail_setup ".git/config is not enforcing local-only identity (user.useConfigOnly != true)."
fi

if ! local_raw_name="$(git config --local --no-includes --get user.name 2>/dev/null)" || [ -n "$local_raw_name" ]; then
  fail_setup ".git/config must blank out global user.name before including ../.gitconfig (run --init)."
fi

if ! local_raw_email="$(git config --local --no-includes --get user.email 2>/dev/null)" || [ -n "$local_raw_email" ]; then
  fail_setup ".git/config must blank out global user.email before including ../.gitconfig (run --init)."
fi

expected_real="$(resolve_path "$project_gitconfig")"

check_effective_key() {
  local key="$1"
  local expected_value="$2"
  local line scope origin_raw value origin_path origin_real

  line="$(git config --show-scope --show-origin --get "$key" 2>/dev/null || true)"
  if [ -z "$line" ]; then
    fail_setup "Effective git config '$key' is empty (ensure [include] path = ../.gitconfig appears after [user] in .git/config)."
  fi

  IFS=$'\t' read -r scope origin_raw value <<< "$line"

  if [ "$scope" != "local" ]; then
    fail_setup "Effective '$key' resolved from '$scope' ($origin_raw) instead of project-local .gitconfig."
  fi

  if [[ "$origin_raw" != file:* ]]; then
    fail_setup "Effective '$key' did not come from a file origin ($origin_raw)."
  fi

  origin_path="${origin_raw#file:}"
  if [[ "$origin_path" != /* ]]; then
    origin_path="$repo_root/$origin_path"
  fi
  origin_real="$(resolve_path "$origin_path")"

  if [ "$origin_real" != "$expected_real" ]; then
    fail_setup "Effective '$key' resolved from $origin_real instead of project-local $expected_real."
  fi

  if [ "$value" != "$expected_value" ]; then
    fail_setup "Effective '$key' ('$value') does not match $project_gitconfig ('$expected_value')."
  fi
}

check_effective_key "user.name" "$file_name"
check_effective_key "user.email" "$file_email"

echo "Git identity check passed: $file_name <$file_email> (from $project_gitconfig; global fallback blocked)"
