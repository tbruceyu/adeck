#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
skill_dir="$(cd "$script_dir/.." && pwd)"
repo_root="$(cd "$skill_dir/../../.." && pwd)"
target="${1:-}"
shift || true
dry_run=0
restart=0

for argument in "$@"; do
  case "$argument" in
    --dry-run) dry_run=1 ;;
    --restart) restart=1 ;;
    *) echo "Unknown option: $argument" >&2; exit 2 ;;
  esac
done

case "$target" in
  server|website|macos|ios|all) ;;
  *) echo "Usage: $0 {server|website|macos|ios|all} [--dry-run] [--restart]" >&2; exit 2 ;;
esac

run() {
  printf '+ ' >&2
  printf '%q ' "$@" >&2
  printf '\n' >&2
  "$@"
}

delegate_cloud() {
  local cloud_script="$repo_root/Private/Cloud/deploy/scripts/deploy.sh"
  if [ ! -x "$cloud_script" ]; then
    echo "Target '$target' is owned by the private adeck-cloud repository (expected at $cloud_script)." >&2
    exit 1
  fi
  local args=("$target")
  [ "$dry_run" -eq 1 ] && args+=(--dry-run)
  [ "$restart" -eq 1 ] && args+=(--restart)
  ADECK_CLIENT_REPO="$repo_root" exec "$cloud_script" "${args[@]}"
}

if [ "$target" = "server" ] || [ "$target" = "website" ]; then
  delegate_cloud
fi

cd "$repo_root"
branch="$(git branch --show-current)"
[ "$branch" = "main" ] || { echo "Deployments require main; current branch: $branch" >&2; exit 1; }
run git fetch origin main
counts="$(git rev-list --left-right --count main...origin/main)"
ahead="${counts%%[[:space:]]*}"
behind="${counts##*[[:space:]]}"
[ "$behind" = "0" ] || { echo "Local main is behind origin/main" >&2; exit 1; }
[ "$ahead" = "0" ] || { echo "Local main has unpushed commits" >&2; exit 1; }

if [ "$dry_run" -eq 0 ]; then
  case "$target" in
    macos) scope=(Desktop AdeckDaemon .agents Rules .cursor AGENTS.md .gitignore) ;;
    ios) scope=(Mobile/iOS .agents/skills/deploy Rules AGENTS.md .gitignore) ;;
    all) scope=(Desktop AdeckDaemon Mobile/iOS .agents Rules .cursor AGENTS.md .gitignore) ;;
  esac
  [ -z "$(git status --porcelain -- "${scope[@]}")" ] || {
    echo "Deployment target contains uncommitted changes; commit and push them first" >&2
    git status --short -- "${scope[@]}" >&2
    exit 1
  }
fi

deploy_macos() {
  if [ "$dry_run" -eq 1 ]; then
    echo "Would build and publish out/mac/Adeck.app via .agents/skills/build-macos-app/build.sh"
    return
  fi
  run "$repo_root/.agents/skills/build-macos-app/build.sh"
}

deploy_ios() {
  if [ "$dry_run" -eq 1 ]; then
    echo "Would regenerate Mobile/iOS/AdeckMobile.xcodeproj and build AdeckMobile for iOS Simulator"
    return
  fi
  run xcodegen generate --spec "$repo_root/Mobile/iOS/project.yml" --project "$repo_root/Mobile/iOS"
  run xcodebuild -project "$repo_root/Mobile/iOS/AdeckMobile.xcodeproj" -scheme AdeckMobile -destination "generic/platform=iOS Simulator" CODE_SIGNING_ALLOWED=NO build
}

case "$target" in
  macos) deploy_macos ;;
  ios) deploy_ios ;;
  all) deploy_macos; deploy_ios ;;
esac
