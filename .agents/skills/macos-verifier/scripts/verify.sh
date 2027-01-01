#!/usr/bin/env bash
#
# Unified verification runner for the Adeck macos-verifier subagent.
# Never builds or touches /Applications/Adeck.app and never triggers a full
# app bundle build unless explicitly requested.
#
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../../../.." && pwd)"
cd "$repo_root"

log()  { printf '\033[1;34m[verify]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[verify]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[verify]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: verify.sh <command> [options]

Commands:
  doctor
      Check local verification toolchain (Xcode, Peekaboo, SwiftLint, AdeckHUD,
      Server venv, Debug app freshness, and multi-agent subagent sync).

  fast [--filter <SuiteName>] [--adeckkit] [--i18n] [--server] [--all]
      Run fast headless checks without stealing desktop focus or rebuilding .app.
      Default (no flags): --i18n --adeckkit.

  ui [TestClass[/testMethod]]
      Run AdeckUITests from CLI with ADECK_RUN_UI_TESTS=1 and save window
      screenshots to tmp/verify-artifacts/<timestamp>/.

  launch-isolated [--app <path>] [--repo <dir>] [--fixture-git]
      Launch an isolated Debug Adeck.app with dedicated UserDefaults, config,
      and Unix control sockets (never touches /Applications/Adeck.app).

  stop-isolated <run-dir>
      Stop the isolated Adeck instance launched by launch-isolated and clean up.

  capture --pid <pid> --out <file.png> [--no-blank-check]
      Capture the frontmost window of an isolated process (Peekaboo if installed,
      otherwise native CGWindowList + screencapture) and run blank-screen check.

  check-blank <image.png>
      Run the anti-blank / anti-black-screen pixel check on an image.
EOF
}

cmd_doctor() {
  log "Repository: $repo_root"
  printf '  xcodebuild : %s\n' "$(command -v xcodebuild || echo MISSING)"
  printf '  swift      : %s\n' "$(swift --version 2>/dev/null | head -n 1 || echo MISSING)"
  printf '  swiftlint  : %s\n' "$(command -v swiftlint || echo 'not installed')"
  if command -v peekaboo >/dev/null 2>&1; then
    printf '  peekaboo   : %s\n' "$(command -v peekaboo)"
  else
    printf '  peekaboo   : not installed (optional; install via: brew install steipete/tap/peekaboo)\n'
  fi
  if [ -x "$repo_root/Private/Cloud/Server/.venv/bin/pytest" ]; then
    printf '  cloud srv  : Private/Cloud/Server pytest ready\n'
  elif [ -d "$repo_root/Private/Cloud/Server" ]; then
    printf '  cloud srv  : Private/Cloud/Server/.venv/bin/pytest missing\n'
  else
    printf '  cloud srv  : optional Private/Cloud/Server not checked out\n'
  fi
  if [ -x "$repo_root/out/mac/Adeck.app/Contents/MacOS/adeck" ]; then
    printf '  debug app  : %s\n' "$(stat -f '%Sm  %N' "$repo_root/out/mac/Adeck.app/Contents/MacOS/adeck")"
  else
    printf '  debug app  : out/mac/Adeck.app not built yet (build explicitly with .agents/skills/build-macos-app/build.sh when needed)\n'
  fi
  printf '  agents     :'
  for cli in claude codex traex traecli agent agy gemini opencode; do
    if command -v "$cli" >/dev/null 2>&1; then
      printf ' %s' "$cli"
    fi
  done
  printf '\n'
  if "$script_dir/sync-agent-configs.sh" --check >/dev/null 2>&1; then
    printf '  subagents  : synced across all supported agents\n'
  else
    warn "subagent configs out of sync — run: $script_dir/sync-agent-configs.sh"
  fi
  if python3 "$repo_root/.agents/scripts/check-rules-sync.py" --check-index >/dev/null 2>&1; then
    printf '  rules      : registry & index synced\n'
  else
    warn "rules registry or Rules/README.md out of sync — run: python3 .agents/scripts/check-rules-sync.py --sync-index"
  fi
  if "$repo_root/.agents/scripts/check-git-identity.sh" >/dev/null 2>&1; then
    printf '  git id     : %s <%s> (project .gitconfig, global fallback blocked)\n' \
      "$(git -C "$repo_root" config --get user.name)" \
      "$(git -C "$repo_root" config --get user.email)"
  else
    warn "project-local .gitconfig not configured — run: .agents/scripts/check-git-identity.sh --init"
  fi
}

cmd_fast() {
  local run_i18n=0
  local run_adeckkit=0
  local run_rules=0
  local run_server=0
  local macos_filter=""

  if [ $# -eq 0 ]; then
    run_i18n=1
    run_adeckkit=1
    run_rules=1
  fi

  while [ $# -gt 0 ]; do
    case "$1" in
      --i18n) run_i18n=1 ;;
      --adeckkit) run_adeckkit=1 ;;
      --rules) run_rules=1 ;;
      --server) run_server=1 ;;
      --filter)
        shift
        [ $# -gt 0 ] || die "--filter requires an AdeckTests suite or test name"
        macos_filter="$1"
        ;;
      --all)
        run_i18n=1
        run_adeckkit=1
        run_rules=1
        if [ -x "$repo_root/Private/Cloud/Server/.venv/bin/pytest" ]; then
          run_server=1
        fi
        ;;
      *) die "Unknown fast option: $1" ;;
    esac
    shift
  done

  if [ "$run_rules" -eq 1 ]; then
    log "Checking rule registry, links, and generated Rules/README.md index..."
    python3 "$repo_root/.agents/scripts/check-rules-sync.py" --check-index
  fi

  if [ "$run_i18n" -eq 1 ]; then
    log "Checking English and Simplified Chinese localizations..."
    "$repo_root/.agents/scripts/check-localizations.sh"
  fi

  if [ "$run_adeckkit" -eq 1 ]; then
    log "Running AdeckKit swift test..."
    (cd "$repo_root/Desktop/Mac/AdeckKit" && swift test)
  fi

  if [ -n "$macos_filter" ]; then
    log "Running focused AdeckTests/$macos_filter..."
    (
      cd "$repo_root/Desktop/Mac"
      xcodebuild test \
        -project Adeck.xcodeproj \
        -scheme Adeck \
        -configuration Debug \
        -destination 'platform=macOS,arch=arm64' \
        -only-testing:"AdeckTests/$macos_filter" \
        CODE_SIGNING_ALLOWED=NO
    )
  fi

  if [ "$run_server" -eq 1 ]; then
    [ -x "$repo_root/Private/Cloud/Server/.venv/bin/pytest" ] || die "Private/Cloud/Server/.venv/bin/pytest not found (Server lives in private repo adeck-cloud)"
    log "Running Private/Cloud/Server pytest..."
    (cd "$repo_root/Private/Cloud/Server" && .venv/bin/pytest -q)
  fi
}

cmd_ui() {
  local target="${1:-}"
  local stamp
  stamp="$(date +%Y%m%d-%H%M%S)"
  local artifacts_dir="$repo_root/tmp/verify-artifacts/$stamp"
  mkdir -p "$artifacts_dir"

  local only_arg="AdeckUITests"
  if [ -n "$target" ]; then
    only_arg="AdeckUITests/$target"
  fi

  log "Running XCUITest ($only_arg) with isolated config; artifacts -> $artifacts_dir"
  rm -rf "$HOME"/Library/Developer/Xcode/DerivedData/Adeck-*/Build/Products/Debug/AdeckUITests-Runner.app 2>/dev/null || true
  (
    cd "$repo_root/Desktop/Mac"
    TEST_RUNNER_ADECK_RUN_UI_TESTS=1 \
    TEST_RUNNER_ADECK_UI_ARTIFACTS_DIR="$artifacts_dir" \
    ADECK_RUN_UI_TESTS=1 \
    ADECK_UI_ARTIFACTS_DIR="$artifacts_dir" \
    xcodebuild test \
      -project Adeck.xcodeproj \
      -scheme Adeck \
      -configuration Debug \
      -destination 'platform=macOS,arch=arm64' \
      -only-testing:"$only_arg"
  )
  log "UI test artifacts directory: $artifacts_dir"
}

create_fixture_git_repo() {
  local repo_dir="$1"
  mkdir -p "$repo_dir"
  git -C "$repo_dir" init --quiet -b main
  git -C "$repo_dir" config user.name "Adeck Verifier"
  git -C "$repo_dir" config user.email "verifier@adeck.local"
  printf 'line 1\nbase value\nline 3\n' > "$repo_dir/sample.swift"
  printf 'unchanged\n' > "$repo_dir/keep.txt"
  git -C "$repo_dir" add .
  git -C "$repo_dir" commit --quiet -m "initial fixture"
  printf 'line 1\nmodified value\nline 3\nadded line 4\n' > "$repo_dir/sample.swift"
  printf 'untracked content\n' > "$repo_dir/new_file.md"
}

cmd_launch_isolated() {
  local app_bundle="$repo_root/out/mac/Adeck.app"
  local work_repo=""
  local make_fixture=0

  while [ $# -gt 0 ]; do
    case "$1" in
      --app)
        shift
        [ $# -gt 0 ] || die "--app requires a path to a Debug Adeck.app"
        app_bundle="$1"
        ;;
      --repo)
        shift
        [ $# -gt 0 ] || die "--repo requires a directory path"
        work_repo="$1"
        ;;
      --fixture-git)
        make_fixture=1
        ;;
      *) die "Unknown launch-isolated option: $1" ;;
    esac
    shift
  done

  if [ "$app_bundle" = "/Applications/Adeck.app" ]; then
    die "Refusing to launch /Applications/Adeck.app for isolated testing; pass a Debug bundle such as out/mac/Adeck.app"
  fi

  local bin="$app_bundle/Contents/MacOS/adeck"
  [ -x "$bin" ] || die "Debug app binary not found: $bin (build explicitly first if needed)"

  local run_id
  run_id="$(date +%Y%m%d-%H%M%S)-$$"
  local run_dir="$repo_root/tmp/verify-runs/$run_id"
  mkdir -p "$run_dir"

  # Use a short isolated TMPDIR under /tmp so `SocketPath.ctlHostPath()` and
  # `SocketPath.agentHostPath()` (pinned by `main.swift`) stay well under the
  # macOS 104-byte Unix domain socket path limit while isolating sockets per run.
  local sock_tmp="/tmp/adeck-v-$$"
  mkdir -p "$sock_tmp"
  echo "$sock_tmp" > "$run_dir/sock_tmpdir"
  local uid
  uid="$(id -u)"

  local cfg="$run_dir/config.ghostty"
  local ctl_sock="$sock_tmp/adeck-${uid}-debug.ctl.sock"
  local agent_sock="$sock_tmp/adeck-${uid}-debug.agent.sock"
  local sa_ctl_sock="$sock_tmp/sa-${uid}.ctl.sock"
  local sa_hook_sock="$sock_tmp/sa-${uid}.hook.sock"
  local defaults_suite="dev.adeck.verify.$run_id"
  echo "$sa_ctl_sock" > "$run_dir/sa_ctl_sock"

  if [ "$make_fixture" -eq 1 ]; then
    work_repo="$run_dir/fixture-repo"
    create_fixture_git_repo "$work_repo"
  fi

  {
    echo "confirm-close-surface = false"
    echo "window-save-state = never"
    if [ -n "$work_repo" ]; then
      echo "working-directory = $work_repo"
    fi
  } > "$cfg"

  env -u ADECK_DAEMON_SESSION_ID \
  TMPDIR="$sock_tmp" \
  GHOSTTY_CONFIG_PATH="$cfg" \
  GHOSTTY_USER_DEFAULTS_SUITE="$defaults_suite" \
  ADECK_DAEMON_DATA_DIR="$run_dir/daemon" \
  ADECK_DAEMON_CONTROL_SOCKET="$sa_ctl_sock" \
  ADECK_DAEMON_HOOK_SOCKET_PATH="$sa_hook_sock" \
  ADECK_CTL_SOCKET_PATH="$ctl_sock" \
  ADECK_AGENT_SOCKET_PATH="$agent_sock" \
  "$bin" -ApplePersistenceIgnoreState YES >"$run_dir/stdout.log" 2>"$run_dir/stderr.log" &
  local pid=$!
  echo "$pid" > "$run_dir/pid"

  # Wait briefly for the isolated control socket to come up.
  for _ in $(seq 1 40); do
    if [ -S "$ctl_sock" ] || ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    sleep 0.15
  done

  if ! kill -0 "$pid" 2>/dev/null; then
    warn "Isolated app exited early. stderr:"
    cat "$run_dir/stderr.log" >&2
    exit 1
  fi

  cat <<EOF
RUN_DIR=$run_dir
PID=$pid
CTL_BIN=$bin
CTL_SOCKET=$ctl_sock
AGENT_SOCKET=$agent_sock
DEFAULTS_SUITE=$defaults_suite
FIXTURE_REPO=$work_repo
EOF
}

cmd_stop_isolated() {
  local run_dir="${1:-}"
  [ -n "$run_dir" ] || die "Usage: verify.sh stop-isolated <run-dir>"
  [ -d "$run_dir" ] || die "Run directory not found: $run_dir"

  if [ -f "$run_dir/pid" ]; then
    local pid
    pid="$(cat "$run_dir/pid")"
    if kill -0 "$pid" 2>/dev/null; then
      kill -TERM "$pid" 2>/dev/null || true
      for _ in $(seq 1 20); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
      done
      if kill -0 "$pid" 2>/dev/null; then
        kill -KILL "$pid" 2>/dev/null || true
      fi
    fi
  fi
  if [ -f "$run_dir/sa_ctl_sock" ]; then
    local sa_ctl_sock
    sa_ctl_sock="$(cat "$run_dir/sa_ctl_sock")"
    if [ -S "$sa_ctl_sock" ]; then
      local sa_pid
      sa_pid="$(curl -sS --max-time 1.5 --unix-socket "$sa_ctl_sock" http://localhost/v1/health 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("pid",""))' 2>/dev/null || true)"
      if [ -n "$sa_pid" ] && kill -0 "$sa_pid" 2>/dev/null; then
        kill -TERM "$sa_pid" 2>/dev/null || true
      fi
    fi
  fi
  if [ -f "$run_dir/daemon/adeck-daemon.pid" ]; then
    local sa_file_pid
    sa_file_pid="$(cat "$run_dir/daemon/adeck-daemon.pid")"
    if [ -n "$sa_file_pid" ] && kill -0 "$sa_file_pid" 2>/dev/null; then
      kill -TERM "$sa_file_pid" 2>/dev/null || true
    fi
  fi
  if [ -f "$run_dir/sock_tmpdir" ]; then
    local sock_tmp
    sock_tmp="$(cat "$run_dir/sock_tmpdir")"
    [ -n "$sock_tmp" ] && rm -rf "$sock_tmp"
  fi
  rm -rf "$run_dir"
  log "Stopped isolated run and cleaned $run_dir"
}

find_frontmost_window_id() {
  local target_pid="$1"
  swift -e '
import CoreGraphics
import Foundation
let pid = Int32(CommandLine.arguments[1])!
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
for w in list {
    let ownerPID = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? -1
    let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
    let bounds = w[kCGWindowBounds as String] as? [String: Any]
    let width = (bounds?["Width"] as? NSNumber)?.doubleValue ?? 0
    let height = (bounds?["Height"] as? NSNumber)?.doubleValue ?? 0
    if ownerPID == pid && layer == 0 && width >= 120 && height >= 120,
       let wid = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value {
        print(wid)
        exit(0)
    }
}
exit(1)
' "$target_pid"
}

cmd_capture() {
  local pid=""
  local out_file=""
  local blank_check=1

  while [ $# -gt 0 ]; do
    case "$1" in
      --pid) shift; pid="${1:-}" ;;
      --out) shift; out_file="${1:-}" ;;
      --no-blank-check) blank_check=0 ;;
      *) die "Unknown capture option: $1" ;;
    esac
    shift
  done

  [ -n "$pid" ] || die "--pid is required"
  [ -n "$out_file" ] || die "--out is required"
  mkdir -p "$(dirname "$out_file")"

  if command -v peekaboo >/dev/null 2>&1; then
    peekaboo image --pid "$pid" --path "$out_file" >/dev/null 2>&1 || {
      local wid
      wid="$(find_frontmost_window_id "$pid")" || die "No visible window found for PID $pid"
      /usr/sbin/screencapture -l "$wid" -x "$out_file"
    }
  else
    local wid
    wid="$(find_frontmost_window_id "$pid")" || die "No visible window found for PID $pid"
    /usr/sbin/screencapture -l "$wid" -x "$out_file"
  fi

  [ -s "$out_file" ] || die "Screenshot capture failed: $out_file"
  log "Captured screenshot: $out_file"

  if [ "$blank_check" -eq 1 ]; then
    python3 "$script_dir/check_blank_screenshot.py" "$out_file"
  fi
}

main() {
  local subcmd="${1:-}"
  [ -n "$subcmd" ] || { usage; exit 1; }
  shift

  case "$subcmd" in
    doctor) cmd_doctor "$@" ;;
    fast) cmd_fast "$@" ;;
    ui) cmd_ui "$@" ;;
    launch-isolated) cmd_launch_isolated "$@" ;;
    stop-isolated) cmd_stop_isolated "$@" ;;
    capture) cmd_capture "$@" ;;
    check-blank) python3 "$script_dir/check_blank_screenshot.py" "$@" ;;
    -h|--help|help) usage ;;
    *) die "Unknown command: $subcmd" ;;
  esac
}

main "$@"
