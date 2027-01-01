#!/usr/bin/env bash
#
# Unified local automated user-simulation test pipeline for Adeck (L1 + L2).
#
# Stages:
#   fast   (L1): Headless, zero-interruption gates & unit suites (case-sync, pipeline harness,
#                EN/zh-Hans i18n, AdeckKit swift test, focused Agent/Detail/Restore/AdeckDaemon AdeckTests).
#   agent  (L2): Isolated Debug Adeck.app + Mock Agent CLI multi-agent matrix, interrupt,
#                allow/deny approval, close/resume, concurrency, runtime controls, and +ctl contracts.
#   all        : Runs L1 -> L2 sequentially and produces JSON/Markdown/HTML reports.
#
# Safety invariants:
#   - Never touches `/Applications/Adeck.app` or live `~/.adeck/daemon`.
#   - Never rebuilds the full `.app` bundle unless `--build` is explicitly passed.
#   - Always stops isolated test processes (including isolated AdeckDaemon instances) and cleans temp sockets.
#
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"
cd "$repo_root"

log()  { printf '\033[1;34m[pipeline]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[pipeline]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[pipeline]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: ./Testing/pipeline/run.sh [options]

Options:
  --stage <fast|agent|all>      Stage to run (default: all = L1 -> L2)
  --scenario <id1,id2,...>      Run only specific scenario IDs from Testing/pipeline/cases.json
  --agents <a1,a2,...>          Agents for L2 matrix (default: claude,codex,cursor,traecli,agy,gemini,opencode)
  --app <path>                  Debug Adeck.app bundle path (default: auto-resolved *.debug bundle)
  --build                       Explicitly rebuild out/mac/Adeck.app before running L2
  --skip-macos-unit             In L1 fast stage, skip xcodebuild AdeckTests (run gates + harness + i18n + AdeckKit)
  --diff [base_ref]             Check git diff impact against cases.json and .agents/rules/registry.json
  --strict-sync                 Fail if --diff detects tracked feature changes with no test updates
  --strict-rules                Fail if --diff detects rule-governed changes with no rule/spec updates
  --keep-artifacts              Preserve temp mock state and fixture repo after completion
  --list                        List all registered scenarios in Testing/pipeline/cases.json
  -h, --help                    Show this help message

Examples:
  ./Testing/pipeline/run.sh --stage fast
  ./Testing/pipeline/run.sh --stage agent --agents claude,codex,traecli
  ./Testing/pipeline/run.sh --stage all
  ./Testing/pipeline/run.sh --scenario S-GATE-CASE-SYNC,S-UNIT-PIPELINE-HARNESS,S-AGENT-CLOSE-RESTORE
  ./Testing/pipeline/run.sh --diff origin/main
  ./Testing/pipeline/run.sh --diff origin/main --strict-sync
EOF
}

STAGE="all"
SCENARIO_FILTER=""
AGENTS="claude,codex,cursor,traecli,agy,gemini,opencode"
APP_BUNDLE=""
DO_BUILD=0
SKIP_MACOS_UNIT=0
DIFF_MODE=0
DIFF_BASE=""
STRICT_SYNC=0
STRICT_RULES=0
KEEP_ARTIFACTS=0
LIST_ONLY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --stage)
      shift; STAGE="${1:-}" ;;
    --scenario)
      shift; SCENARIO_FILTER="${1:-}" ;;
    --agents)
      shift; AGENTS="${1:-}" ;;
    --app)
      shift; APP_BUNDLE="${1:-}" ;;
    --build)
      DO_BUILD=1 ;;
    --skip-macos-unit)
      SKIP_MACOS_UNIT=1 ;;
    --diff)
      DIFF_MODE=1
      if [ $# -gt 1 ] && [[ "${2:-}" != --* ]]; then
        shift; DIFF_BASE="$1"
      fi
      ;;
    --strict-sync)
      STRICT_SYNC=1 ;;
    --strict-rules)
      STRICT_RULES=1 ;;
    --keep-artifacts)
      KEEP_ARTIFACTS=1 ;;
    --list)
      LIST_ONLY=1 ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      die "Unknown option: $1 (use --help)" ;;
  esac
  shift
done

if [ "$LIST_ONLY" -eq 1 ]; then
  python3 - "$script_dir/cases.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
print(f"Registered Adeck Test Scenarios ({len(data['scenarios'])}) — updated {data.get('updated_at')}:\n")
for s in data["scenarios"]:
    agents = ",".join(s.get("agents", []))
    print(f"  {s['id']:<34} [{s['layer']}] ({s['category']})  {s['title']}")
    print(f"      agents: {agents}")
PY
  exit 0
fi

if [ "$DIFF_MODE" -eq 1 ]; then
  sync_args=(--diff)
  [ -n "$DIFF_BASE" ] && sync_args+=("$DIFF_BASE")
  [ "$STRICT_SYNC" -eq 1 ] && sync_args+=(--strict)

  rule_args=(--check-index --diff)
  [ -n "$DIFF_BASE" ] && rule_args+=("$DIFF_BASE")
  [ "$STRICT_RULES" -eq 1 ] && rule_args+=(--strict)

  case_rc=0
  rule_rc=0
  boundary_rc=0
  leak_rc=0
  python3 "$script_dir/check-case-sync.py" "${sync_args[@]}" || case_rc=$?
  python3 "$repo_root/.agents/scripts/check-rules-sync.py" "${rule_args[@]}" || rule_rc=$?
  python3 "$repo_root/.agents/scripts/check-code-boundaries.py" || boundary_rc=$?
  python3 "$repo_root/.agents/scripts/check-sensitive-leaks.py" || leak_rc=$?
  if [ "$case_rc" -ne 0 ]; then
    exit "$case_rc"
  fi
  if [ "$rule_rc" -ne 0 ]; then
    exit "$rule_rc"
  fi
  if [ "$boundary_rc" -ne 0 ]; then
    exit "$boundary_rc"
  fi
  exit "$leak_rc"
fi

case "$STAGE" in
  fast|agent|all) ;;
  *) die "Invalid --stage '$STAGE' (expected fast|agent|all)" ;;
esac

if [ "$APP_BUNDLE" = "/Applications/Adeck.app" ]; then
  die "Refusing to test against /Applications/Adeck.app; use a Debug bundle such as out/mac/Adeck.app"
fi

stamp="$(date +%Y%m%d-%H%M%S)"
run_dir="$repo_root/tmp/pipeline-runs/$stamp"
mkdir -p "$run_dir"
results_file="$run_dir/results.jsonl"
: > "$results_file"

# Record a single JSONL result line safely via python3.
record_result() {
  local id="$1" layer="$2" status="$3" duration="$4" detail="$5" log_file="$6"
  python3 - "$results_file" "$id" "$layer" "$status" "$duration" "$detail" "$log_file" <<'PY'
import json, sys
path, sid, layer, status, dur, detail, logf = sys.argv[1:]
rec = {
    "id": sid,
    "layer": layer,
    "status": status,
    "duration_sec": float(dur),
    "detail": detail,
    "log_file": logf,
}
with open(path, "a", encoding="utf-8") as fh:
    fh.write(json.dumps(rec, ensure_ascii=False) + "\n")
PY
}

scenario_selected() {
  local sid="$1"
  if [ -z "$SCENARIO_FILTER" ]; then
    return 0
  fi
  case ",$SCENARIO_FILTER," in
    *",$sid,"*) return 0 ;;
    *) return 1 ;;
  esac
}

run_cmd_scenario() {
  local sid="$1" layer="$2" log_file="$3"
  shift 3
  local t0 t1 dur status detail
  t0="$(python3 -c 'import time; print(time.monotonic())')"
  log ">>> [$layer] $sid"
  if "$@" >"$log_file" 2>&1; then
    status="PASS"
    detail="$(tail -n 3 "$log_file" | tr '\n' ' ' | sed 's/[[:space:]]\+/ /g' | cut -c1-220)"
    log "PASS $sid"
  else
    status="FAIL"
    detail="$(tail -n 8 "$log_file" | tr '\n' ' ' | sed 's/[[:space:]]\+/ /g' | cut -c1-260)"
    warn "FAIL $sid (see $log_file)"
    ANY_FAILED=1
  fi
  t1="$(python3 -c 'import time; print(time.monotonic())')"
  dur="$(python3 -c "print(round($t1 - $t0, 2))")"
  record_result "$sid" "$layer" "$status" "$dur" "$detail" "$log_file"
}

resolve_debug_app() {
  if [ -n "$APP_BUNDLE" ]; then
    local bid
    bid="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || true)"
    case "$bid" in
      *.debug) printf '%s\n' "$APP_BUNDLE"; return 0 ;;
      *) die "Refusing non-Debug bundle '$APP_BUNDLE' (CFBundleIdentifier=$bid). Isolated tests require a *.debug bundle." ;;
    esac
  fi

  python3 - "$repo_root" <<'PY'
import os, subprocess, sys
from pathlib import Path

repo = Path(sys.argv[1])
candidates = [
    repo / "out/mac/Adeck.app",
    repo / "Desktop/Mac/build/Debug/Adeck.app",
]
dd = Path.home() / "Library/Developer/Xcode/DerivedData"
if dd.is_dir():
    candidates.extend(dd.glob("Adeck-*/Build/Products/Debug/Adeck.app"))

valid = []
for cand in candidates:
    b = cand / "Contents/MacOS/adeck"
    plist = cand / "Contents/Info.plist"
    if not (b.is_file() and os.access(b, os.X_OK) and plist.is_file()):
        continue
    p = subprocess.run(["/usr/libexec/PlistBuddy", "-c", "Print :CFBundleIdentifier", str(plist)], capture_output=True, text=True)
    if p.returncode == 0 and p.stdout.strip().lower().endswith(".debug"):
        valid.append((b.stat().st_mtime, cand.resolve()))

if not valid:
    sys.exit(1)
valid.sort(key=lambda x: x[0], reverse=True)
print(valid[0][1])
PY
}

check_app_freshness() {
  RESOLVED_APP_BUNDLE="$(resolve_debug_app)" || die "No Debug (*.debug) Adeck.app found in out/mac, Desktop/Mac/build/Debug, or DerivedData. Pass --app <debug-bundle> or --build."
  local newer_count
  newer_count="$(find "$repo_root/Desktop/Mac/Sources" "$repo_root/Desktop/Mac/AdeckKit/Sources" -type f -name '*.swift' -newer "$RESOLVED_APP_BUNDLE/Contents/MacOS/adeck" 2>/dev/null | wc -l | tr -d ' ')"
  log "Using isolated Debug bundle: $RESOLVED_APP_BUNDLE"
  if [ "$newer_count" -gt 0 ]; then
    warn "Notice: $newer_count Swift source file(s) are newer than $RESOLVED_APP_BUNDLE (pass --build to rebuild a fresh Debug bundle)."
  fi
}

run_xctest_scenario() {
  local sid="$1"
  shift
  local only_args=()
  local suite
  for suite in "$@"; do
    only_args+=("-only-testing:$suite")
  done
  run_cmd_scenario "$sid" "L1" "$run_dir/$sid.log" \
    bash -c '
      cd "$1/Desktop/Mac"
      shift
      xcodebuild test \
        -project Adeck.xcodeproj \
        -scheme Adeck \
        -configuration Debug \
        -destination "platform=macOS,arch=arm64" \
        "$@" \
        CODE_SIGNING_ALLOWED=NO
    ' _ "$repo_root" "${only_args[@]}"
}

ANY_FAILED=0

if [ "$DO_BUILD" -eq 1 ]; then
  log "Rebuilding Debug out/mac/Adeck.app as requested via --build ..."
  "$repo_root/.agents/skills/build-macos-app/build.sh"
fi

# ---------------------------------------------------------------------------
# Stage L1: Fast Headless Gates & Unit Suites (zero focus steal)
# ---------------------------------------------------------------------------
if [ "$STAGE" = "fast" ] || [ "$STAGE" = "all" ] || [ -n "$SCENARIO_FILTER" ]; then
  if { [ "$STAGE" = "fast" ] || [ "$STAGE" = "all" ]; } && scenario_selected "S-GATE-CASE-SYNC" \
     || { [ -n "$SCENARIO_FILTER" ] && scenario_selected "S-GATE-CASE-SYNC"; }; then
    run_cmd_scenario "S-GATE-CASE-SYNC" "L1" "$run_dir/S-GATE-CASE-SYNC.log" \
      python3 "$script_dir/check-case-sync.py"
  fi

  if { [ "$STAGE" = "fast" ] || [ "$STAGE" = "all" ]; } && scenario_selected "S-GATE-RULE-SYNC" \
     || { [ -n "$SCENARIO_FILTER" ] && scenario_selected "S-GATE-RULE-SYNC"; }; then
    run_cmd_scenario "S-GATE-RULE-SYNC" "L1" "$run_dir/S-GATE-RULE-SYNC.log" \
      python3 "$repo_root/.agents/scripts/check-rules-sync.py" --check-index
  fi

  if { [ "$STAGE" = "fast" ] || [ "$STAGE" = "all" ]; } && scenario_selected "S-GATE-CODE-BOUNDARIES" \
     || { [ -n "$SCENARIO_FILTER" ] && scenario_selected "S-GATE-CODE-BOUNDARIES"; }; then
    run_cmd_scenario "S-GATE-CODE-BOUNDARIES" "L1" "$run_dir/S-GATE-CODE-BOUNDARIES.log" \
      python3 "$repo_root/.agents/scripts/check-code-boundaries.py"
  fi

  if { [ "$STAGE" = "fast" ] || [ "$STAGE" = "all" ]; } && scenario_selected "S-GATE-SENSITIVE-LEAKS" \
     || { [ -n "$SCENARIO_FILTER" ] && scenario_selected "S-GATE-SENSITIVE-LEAKS"; }; then
    run_cmd_scenario "S-GATE-SENSITIVE-LEAKS" "L1" "$run_dir/S-GATE-SENSITIVE-LEAKS.log" \
      python3 "$repo_root/.agents/scripts/check-sensitive-leaks.py"
  fi

  if { [ "$STAGE" = "fast" ] || [ "$STAGE" = "all" ]; } && scenario_selected "S-UNIT-PIPELINE-HARNESS" \
     || { [ -n "$SCENARIO_FILTER" ] && scenario_selected "S-UNIT-PIPELINE-HARNESS"; }; then
    run_cmd_scenario "S-UNIT-PIPELINE-HARNESS" "L1" "$run_dir/S-UNIT-PIPELINE-HARNESS.log" \
      python3 -m unittest discover -s "$script_dir/tests" -p "test_*.py" -v
  fi

  if { [ "$STAGE" = "fast" ] || [ "$STAGE" = "all" ]; } && scenario_selected "S-UNIT-I18N-ADECKKIT" \
     || { [ -n "$SCENARIO_FILTER" ] && scenario_selected "S-UNIT-I18N-ADECKKIT"; }; then
    run_cmd_scenario "S-UNIT-I18N-ADECKKIT" "L1" "$run_dir/S-UNIT-I18N-ADECKKIT.log" \
      "$repo_root/.agents/skills/macos-verifier/scripts/verify.sh" fast --i18n --adeckkit
  fi

  if [ "$SKIP_MACOS_UNIT" -eq 0 ]; then
    if { [ "$STAGE" = "fast" ] || [ "$STAGE" = "all" ]; } && scenario_selected "S-UNIT-AGENT-LIFECYCLE" \
       || { [ -n "$SCENARIO_FILTER" ] && scenario_selected "S-UNIT-AGENT-LIFECYCLE"; }; then
      run_xctest_scenario "S-UNIT-AGENT-LIFECYCLE" \
        AdeckTests/AgentControlServerTests \
        AdeckTests/AgentDrawerComposerTests \
        AdeckTests/AgentAutoResumeSchedulerTests \
        AdeckTests/VisualAgentSessionTests \
        AdeckTests/AgentCapabilityConfigTests \
        AdeckTests/AgentLaunchFlagsExtractorTests \
        AdeckTests/SessionPersistenceTests \
        AdeckTests/SessionClosePersistenceTests \
        AdeckTests/TerminalRestorationPreparationTests \
        AdeckTests/TerminalRestorationLifecycleTests \
        AdeckTests/UpdateHandoverCoordinatorTests
    fi

    if { [ "$STAGE" = "fast" ] || [ "$STAGE" = "all" ]; } && scenario_selected "S-UNIT-AGENT-DETAIL-AND-WORKSPACE" \
       || { [ -n "$SCENARIO_FILTER" ] && scenario_selected "S-UNIT-AGENT-DETAIL-AND-WORKSPACE"; }; then
      run_xctest_scenario "S-UNIT-AGENT-DETAIL-AND-WORKSPACE" \
        AdeckTests/AgentSessionDetailTests \
        AdeckTests/AgentTokenUsageTests \
        AdeckTests/ConversationTurnReviewRailTests \
        AdeckTests/ChangesSidebarTests \
        AdeckTests/DiffReviewWindowTests \
        AdeckTests/WorkspaceSubProjectsTests
    fi

    if { [ "$STAGE" = "fast" ] || [ "$STAGE" = "all" ]; } && scenario_selected "S-UNIT-ADECK-DAEMON" \
       || { [ -n "$SCENARIO_FILTER" ] && scenario_selected "S-UNIT-ADECK-DAEMON"; }; then
      run_xctest_scenario "S-UNIT-ADECK-DAEMON" \
        AdeckTests/AdeckDaemonHubStatusTests \
        AdeckTests/AdeckDaemonDebugPanelTests \
        AdeckTests/AdeckDaemonRailWorkspaceTests \
        AdeckTests/AdeckDaemonSplitLayoutTests \
        AdeckTests/AdeckDaemonWeChatQRTests
    fi
  fi
fi

# ---------------------------------------------------------------------------
# Stage L2: Isolated Live-App Multi-Agent & Lifecycle E2E Scenarios
# ---------------------------------------------------------------------------
l2_candidates=(
  S-AGENT-MATRIX
  S-AGENT-INTERRUPT
  S-AGENT-APPROVAL
  S-AGENT-CLOSE-RESTORE
  S-AGENT-CONCURRENT
  S-AGENT-CONTROLS
  S-CTL-CONFIG-AND-SUBPROJECT
)
l2_to_run=()
if [ "$STAGE" = "agent" ] || [ "$STAGE" = "all" ] || [ -n "$SCENARIO_FILTER" ]; then
  for sid in "${l2_candidates[@]}"; do
    if [ "$STAGE" = "agent" ] || [ "$STAGE" = "all" ]; then
      if scenario_selected "$sid"; then
        l2_to_run+=("$sid")
      fi
    elif [ -n "$SCENARIO_FILTER" ] && scenario_selected "$sid"; then
      l2_to_run+=("$sid")
    fi
  done
fi

if [ "${#l2_to_run[@]}" -gt 0 ]; then
  check_app_freshness
  l2_csv="$(IFS=,; echo "${l2_to_run[*]}")"
  l2_dir="$run_dir/l2-agent-e2e"
  mkdir -p "$l2_dir"
  log "Running L2 isolated live-app scenarios: $l2_csv (agents=$AGENTS)"
  l2_flags=(
    --app "$RESOLVED_APP_BUNDLE"
    --run-dir "$l2_dir"
    --results-file "$results_file"
    --scenarios "$l2_csv"
    --agents "$AGENTS"
  )
  [ "$KEEP_ARTIFACTS" -eq 1 ] && l2_flags+=(--keep-artifacts)
  if ! python3 "$script_dir/scenarios/agent_e2e.py" "${l2_flags[@]}"; then
    ANY_FAILED=1
  fi
fi

# ---------------------------------------------------------------------------
# Report Generation & Latest Symlink
# ---------------------------------------------------------------------------
ln -sfn "$run_dir" "$repo_root/tmp/pipeline-runs/latest"
python3 "$script_dir/report.py" "$run_dir" || ANY_FAILED=1

if [ "$ANY_FAILED" -ne 0 ]; then
  warn "Pipeline completed with FAILURES. Inspect: $run_dir/report.md"
  exit 1
fi

log "Pipeline PASSED! Report: $run_dir/report.md"
