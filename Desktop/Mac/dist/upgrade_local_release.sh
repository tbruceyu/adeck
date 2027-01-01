#!/usr/bin/env bash
# Upgrade the local Release /Applications/Adeck.app via the native Sparkle
# in-app update pipeline (no GitHub upload or DMG required).
#
# HOW IT WORKS
#   1. Builds a fresh Developer ID-signed Release bundle -> out/mac/Adeck.app
#      (unless --skip-build is passed).
#   2. Bumps CFBundleVersion strictly above the currently installed
#      /Applications/Adeck.app (re-signing with Developer ID if bumped) so
#      Sparkle recognizes the new build as an upgrade.
#   3. Packages Adeck.zip, signs it with Sparkle EdDSA (sign_update), and
#      serves appcast.xml + release-notes.html on a loopback 127.0.0.1 port.
#   4. If /Applications/Adeck.app is running and supports the live loopback
#      upgrade trigger (local-sparkle-feed.json + DistributedNotificationCenter),
#      writes the one-shot loopback feed request and triggers Check for Updates
#      in the running app so Sparkle pops up the in-app update dialog. Once the
#      running app fetches appcast.xml (confirming the popup), hands off the
#      loopback feed to a detached self-cleaning background reaper and exits 0
#      immediately so callers do not block waiting for user confirmation.
#      Pass --wait to block in the foreground until installation completes.
#   5. If /Applications/Adeck.app is not running (or predates the live trigger
#      for a one-time bootstrap), verifies the Sparkle package and installs the
#      Developer ID-signed bundle directly into /Applications/Adeck.app.
#
# Usage:
#   Desktop/Mac/dist/upgrade_local_release.sh [options] [extra zig build args...]
#
# Options:
#   --skip-build         Use existing out/mac/Adeck.app without rebuilding
#   --app PATH           Explicit built Release .app (implies --skip-build)
#   --dest DIR           Install directory (default: /Applications)
#   --version VER        Override CFBundleShortVersionString for the update
#   --build NUM          Override CFBundleVersion (default: max(built, installed + 1))
#   --port PORT          Local HTTP port on 127.0.0.1 (default: auto free port)
#   --private-key FILE   Sparkle EdDSA private key (default: ~/.config/adeck/sparkle_ed_private_key)
#   --developer-id ID    Developer ID Application signing identity
#   --auto-confirm       Automatically confirm update installation in the running app
#   --wait               Block in foreground until Sparkle finishes installing (default: exit 0 once dialog opens)
#   --timeout SEC        Max seconds to wait for Sparkle installation (implies --wait; 0 = no timeout)
#   --self-test          Verify packaging, EdDSA signing, and loopback appcast, then exit
#   -h, --help           Show this help message
set -euo pipefail

DIST="$(cd "$(dirname "$0")" && pwd)"
MAC_ROOT="$(cd "$DIST/.." && pwd)"
MONOREPO_ROOT="$(cd "$DIST/../../.." && pwd)"

usage() {
  sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit "${1:-0}"
}

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarn:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

DEFAULT_DEVELOPER_ID="Developer ID Application: Chongqing Youyou Sugar Technology Co., Ltd (7836NQDV3Q)"
DEVELOPER_ID="${ADECK_CODESIGN_IDENTITY:-$DEFAULT_DEVELOPER_ID}"
DEST_DIR="/Applications"
SRC_APP=""
SKIP_BUILD=0
TARGET_SHORT_OVERRIDE=""
TARGET_BUILD_OVERRIDE=""
PORT=""
PRIVATE_KEY="${SPARKLE_PRIVATE_KEY_FILE:-}"
AUTO_CONFIRM=0
WAIT_FOR_INSTALL=0
TIMEOUT_SEC=0
SELF_TEST=0
build_args=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-build) SKIP_BUILD=1; shift ;;
    --app) SRC_APP="$2"; SKIP_BUILD=1; shift 2 ;;
    --dest) DEST_DIR="$2"; shift 2 ;;
    --dest=*) DEST_DIR="${1#*=}"; shift ;;
    --version) TARGET_SHORT_OVERRIDE="$2"; shift 2 ;;
    --build) TARGET_BUILD_OVERRIDE="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --private-key) PRIVATE_KEY="$2"; shift 2 ;;
    --developer-id) DEVELOPER_ID="$2"; shift 2 ;;
    --developer-id=*) DEVELOPER_ID="${1#*=}"; shift ;;
    --auto-confirm) AUTO_CONFIRM=1; shift ;;
    --wait) WAIT_FOR_INSTALL=1; shift ;;
    --timeout) TIMEOUT_SEC="$2"; WAIT_FOR_INSTALL=1; shift 2 ;;
    --self-test) SELF_TEST=1; shift ;;
    -h|--help) usage 0 ;;
    *) build_args+=("$1"); shift ;;
  esac
done

if [[ "$DEVELOPER_ID" != "Developer ID Application:"* ]] \
    && [ "${ADECK_ALLOW_NON_DEVELOPER_ID_RELEASE:-0}" != "1" ]; then
  die "Release upgrades must be signed with a Developer ID Application identity (got '$DEVELOPER_ID')"
fi

find_sparkle_bin() {
  if [[ -n "${SPARKLE_BIN:-}" && -x "$SPARKLE_BIN/sign_update" ]]; then
    (cd "$SPARKLE_BIN" && pwd)
    return
  fi
  local cand
  for cand in \
    "$MAC_ROOT/build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin" \
    "$MAC_ROOT/build/Adeck.build/ReleaseLocal/Adeck.build/DerivedSources/adeck-bridge-build/artifacts/sparkle/Sparkle/bin" \
    "$MAC_ROOT/build/Adeck.build/Debug/Adeck.build/DerivedSources/adeck-bridge-build/artifacts/sparkle/Sparkle/bin"
  do
    if [[ -x "$cand/sign_update" ]]; then
      echo "$cand"
      return
    fi
  done
  cand="$(find "$HOME/Library/Developer/Xcode/DerivedData" \
    -path '*/artifacts/sparkle/Sparkle/bin/sign_update' 2>/dev/null | head -1 || true)"
  if [[ -n "$cand" ]]; then
    dirname "$cand"
    return
  fi
  die "Could not find Sparkle sign_update binary. Build macOS once or set SPARKLE_BIN."
}

resolve_private_key() {
  if [[ -n "$PRIVATE_KEY" ]]; then
    [[ -f "$PRIVATE_KEY" ]] || die "Sparkle private key not found: $PRIVATE_KEY"
    echo "$PRIVATE_KEY"
    return
  fi
  local default_key="$HOME/.config/adeck/sparkle_ed_private_key"
  if [[ -f "$default_key" ]]; then
    echo "$default_key"
    return
  fi
  local legacy_key="$HOME/.config/agentty/sparkle_ed_private_key"
  if [[ -f "$legacy_key" ]]; then
    echo "$legacy_key"
    return
  fi
  die "Sparkle EdDSA private key not found at $default_key. Pass --private-key FILE or set SPARKLE_PRIVATE_KEY_FILE."
}

pick_free_port() {
  python3 - <<'EOF'
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
EOF
}

# --- 1. Build fresh Release bundle (unless --skip-build) --------------------
if [[ "$SKIP_BUILD" -eq 0 ]]; then
  builder="$MONOREPO_ROOT/.agents/skills/build-macos-app/build.sh"
  [[ -x "$builder" ]] || die "build wrapper not found at $builder"
  log "building ReleaseFast Adeck.app (Developer ID)..."
  export ADECK_CODESIGN_IDENTITY="$DEVELOPER_ID"
  "$builder" -Doptimize=ReleaseFast ${build_args[@]+"${build_args[@]}"}
fi

SRC_APP="${SRC_APP:-$MONOREPO_ROOT/out/mac/Adeck.app}"
[[ -x "$SRC_APP/Contents/MacOS/adeck" ]] || die "built app bundle not found at $SRC_APP"

WORKDIR="$(mktemp -d /tmp/adeck-local-upgrade.XXXXXX)"
SERVER_PID=""
REQ_PATH=""
FEED_URL=""
HANDED_OFF=0
cleanup() {
  if [[ "$HANDED_OFF" -eq 1 ]]; then
    return
  fi
  if [[ -n "$REQ_PATH" && -f "$REQ_PATH" && -n "$FEED_URL" ]]; then
    if grep -Fq "$FEED_URL" "$REQ_PATH" 2>/dev/null; then
      rm -f "$REQ_PATH"
    fi
  fi
  if [[ -n "$SERVER_PID" ]]; then
    kill "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$WORKDIR"
}
trap cleanup EXIT INT TERM

WORK_APP="$SRC_APP"
if [[ "$SELF_TEST" -eq 1 ]]; then
  WORK_APP="$WORKDIR/Adeck.app"
  /usr/bin/ditto "$SRC_APP" "$WORK_APP"
fi

DEST_APP="$DEST_DIR/Adeck.app"
SRC_PLIST="$WORK_APP/Contents/Info.plist"
BUILT_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$SRC_PLIST")"
BUILT_SHORT="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SRC_PLIST" 2>/dev/null || echo "0.0.0")"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SRC_PLIST")"

INSTALLED_BUILD=""
INSTALLED_SHORT=""
if [[ -f "$DEST_APP/Contents/Info.plist" ]]; then
  INSTALLED_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$DEST_APP/Contents/Info.plist" 2>/dev/null || true)"
  INSTALLED_SHORT="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$DEST_APP/Contents/Info.plist" 2>/dev/null || true)"
fi

# --- 2. Compute strictly newer CFBundleVersion for Sparkle ------------------
TARGET_BUILD="$BUILT_BUILD"
if [[ -n "$TARGET_BUILD_OVERRIDE" ]]; then
  TARGET_BUILD="$TARGET_BUILD_OVERRIDE"
elif [[ "$INSTALLED_BUILD" =~ ^[0-9]+$ && "$BUILT_BUILD" =~ ^[0-9]+$ && "$BUILT_BUILD" -le "$INSTALLED_BUILD" ]]; then
  TARGET_BUILD="$((INSTALLED_BUILD + 1))"
fi

TARGET_SHORT="${TARGET_SHORT_OVERRIDE:-$BUILT_SHORT}"

NEEDS_RESIGN=0
if [[ "$TARGET_BUILD" != "$BUILT_BUILD" ]]; then
  log "bumping CFBundleVersion: $BUILT_BUILD -> $TARGET_BUILD (installed: ${INSTALLED_BUILD:-none})"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $TARGET_BUILD" "$SRC_PLIST"
  NEEDS_RESIGN=1
fi
if [[ "$TARGET_SHORT" != "$BUILT_SHORT" ]]; then
  log "updating CFBundleShortVersionString: $BUILT_SHORT -> $TARGET_SHORT"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $TARGET_SHORT" "$SRC_PLIST"
  NEEDS_RESIGN=1
fi

if [[ "$NEEDS_RESIGN" -eq 1 ]] || ! codesign -dvv "$WORK_APP" 2>&1 | grep -Fq "Authority=$DEVELOPER_ID"; then
  signer="$DIST/sign_developer_id.sh"
  [[ -x "$signer" ]] || die "Developer ID signer not found at $signer"
  log "signing $WORK_APP with $DEVELOPER_ID"
  "$signer" --app "$WORK_APP" --identity "$DEVELOPER_ID"
fi
codesign --verify --deep --strict "$WORK_APP"

# --- 3. Package & Sparkle EdDSA-sign the update archive ---------------------
SPARKLE_BIN_DIR="$(find_sparkle_bin)"
KEY_FILE="$(resolve_private_key)"
PORT="${PORT:-$(pick_free_port)}"

SERVE_DIR="$WORKDIR/server"
mkdir -p "$SERVE_DIR"

ZIP_PATH="$SERVE_DIR/Adeck.zip"
log "packaging Sparkle update archive -> $ZIP_PATH"
(
  cd "$(dirname "$WORK_APP")"
  /usr/bin/ditto -c -k --keepParent "$(basename "$WORK_APP")" "$ZIP_PATH"
)

log "signing update archive with Sparkle EdDSA"
SIGN_OUTPUT="$("$SPARKLE_BIN_DIR/sign_update" --ed-key-file "$KEY_FILE" "$ZIP_PATH" | tr '\n' ' ')"

BASE_URL="http://127.0.0.1:${PORT}"
APPCAST_PATH="$SERVE_DIR/appcast.xml"
NOTES_PATH="$SERVE_DIR/release-notes.html"
COMMIT_SHORT="$(git -C "$MONOREPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo "local")"

cat >"$NOTES_PATH" <<EOF
<!doctype html>
<html>
<head><meta charset="utf-8"><title>Adeck Local Release Upgrade</title></head>
<body style="font-family:-apple-system,sans-serif;background:#101216;color:#f7f8fa;padding:20px;">
  <h2>Adeck ${TARGET_SHORT} (Build ${TARGET_BUILD})</h2>
  <p>Local Developer ID + Sparkle EdDSA Release upgrade from commit <code>${COMMIT_SHORT}</code>.</p>
  <ul>
    <li>Installed: <code>${INSTALLED_SHORT:-none} (${INSTALLED_BUILD:-none})</code></li>
    <li>Target: <code>${TARGET_SHORT} (${TARGET_BUILD})</code></li>
  </ul>
</body>
</html>
EOF

python3 - "$APPCAST_PATH" "$BASE_URL" "$TARGET_SHORT" "$TARGET_BUILD" "$SIGN_OUTPUT" <<'EOF'
import sys
import xml.etree.ElementTree as ET
from datetime import datetime, timezone

appcast_path, base_url, short_ver, build_ver, sign_output = sys.argv[1:6]
attrs = {}
for pair in sign_output.split():
    if "=" not in pair:
        continue
    k, v = pair.split("=", 1)
    attrs[k.strip()] = v.strip().strip('"')

if "sparkle:edSignature" not in attrs or "length" not in attrs:
    raise SystemExit(f"Unexpected sign_update output: {sign_output!r}")

ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", ns)

rss = ET.Element("rss", {"version": "2.0"})
channel = ET.SubElement(rss, "channel")
ET.SubElement(channel, "title").text = "Adeck Local Release Upgrade"
ET.SubElement(channel, "link").text = base_url
ET.SubElement(channel, "description").text = "Local loopback Sparkle Release upgrade feed"
ET.SubElement(channel, "language").text = "en"

item = ET.SubElement(channel, "item")
ET.SubElement(item, "title").text = f"Adeck {short_ver}"
ET.SubElement(item, "pubDate").text = datetime.now(timezone.utc).strftime("%a, %d %b %Y %H:%M:%S %z")
ET.SubElement(item, f"{{{ns}}}version").text = build_ver
ET.SubElement(item, f"{{{ns}}}shortVersionString").text = short_ver
ET.SubElement(item, f"{{{ns}}}minimumSystemVersion").text = "14.0.0"
ET.SubElement(item, f"{{{ns}}}releaseNotesLink").text = f"{base_url}/release-notes.html"

enclosure = ET.SubElement(item, "enclosure")
enclosure.set("url", f"{base_url}/Adeck.zip")
enclosure.set("type", "application/octet-stream")
for k, v in attrs.items():
    enclosure.set(k, v)

ET.ElementTree(rss).write(appcast_path, encoding="utf-8", xml_declaration=True)
EOF

HTTP_LOG="$WORKDIR/http.log"
log "starting loopback Sparkle server at $BASE_URL"
SERVER_PID="$(python3 - "$PORT" "$SERVE_DIR" "$HTTP_LOG" <<'EOF'
import subprocess
import sys

port, serve_dir, log_path = sys.argv[1:4]
with open(log_path, "wb") as log_file:
    proc = subprocess.Popen(
        [sys.executable, "-u", "-m", "http.server", port, "--bind", "127.0.0.1", "--directory", serve_dir],
        stdin=subprocess.DEVNULL,
        stdout=log_file,
        stderr=subprocess.STDOUT,
        start_new_session=True,
        close_fds=True,
    )
print(proc.pid)
EOF
)"

READY=0
for _ in $(seq 1 40); do
  if curl -fsS "$BASE_URL/appcast.xml" >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 0.1
done
[[ "$READY" -eq 1 ]] || die "Local HTTP server failed to start on $BASE_URL"
# Clear readiness probe log lines so we can detect real Sparkle requests below.
: >"$HTTP_LOG"

if [[ "$SELF_TEST" -eq 1 ]]; then
  APPCAST_XML="$(curl -fsS "$BASE_URL/appcast.xml")"
  grep -Fq "sparkle:edSignature=" <<<"$APPCAST_XML" || die "appcast missing edSignature"
  grep -Fq "<sparkle:version>${TARGET_BUILD}</sparkle:version>" <<<"$APPCAST_XML" || die "appcast missing target build"
  curl -fsSI "$BASE_URL/Adeck.zip" | grep -qi "200 OK" || die "Adeck.zip not served"
  log "SELF-TEST PASSED: ${INSTALLED_SHORT:-none} (${INSTALLED_BUILD:-none}) -> ${TARGET_SHORT} (${TARGET_BUILD})"
  exit 0
fi

# --- 4. Determine live Sparkle upgrade vs one-time bootstrap install --------
IS_RUNNING=0
if ps -axo comm= | grep -Fx "${DEST_APP}/Contents/MacOS/adeck" >/dev/null 2>&1; then
  IS_RUNNING=1
fi

SUPPORTS_LIVE_TRIGGER=0
if [[ -x "$DEST_APP/Contents/MacOS/adeck" ]] \
    && LC_ALL=C grep -Fq "local-sparkle-feed.json" "$DEST_APP/Contents/MacOS/adeck"; then
  SUPPORTS_LIVE_TRIGGER=1
fi

if [[ "$IS_RUNNING" -eq 1 && "$SUPPORTS_LIVE_TRIGGER" -eq 1 ]]; then
  FEED_URL="$BASE_URL/appcast.xml"
  SUPPORT_DIR="$HOME/Library/Application Support/$BUNDLE_ID"
  mkdir -p "$SUPPORT_DIR"
  STATE_PATH="$SUPPORT_DIR/local-sparkle-server.json"
  # Stop any previous detached loopback Sparkle server so old temp bundles do not accumulate.
  if [[ -f "$STATE_PATH" ]]; then
    python3 - "$STATE_PATH" <<'EOF'
import json
import os
import shutil
import signal
import sys

state_path = sys.argv[1]
try:
    with open(state_path, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    data = {}

for key in ("reaperPid", "serverPid"):
    pid = data.get(key)
    if isinstance(pid, int) and pid > 1:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass

workdir = data.get("workdir")
if isinstance(workdir, str) and os.path.basename(workdir).startswith("adeck-local-upgrade."):
    shutil.rmtree(workdir, ignore_errors=True)

try:
    os.remove(state_path)
except OSError:
    pass
EOF
  fi
  REQ_TMP="$SUPPORT_DIR/local-sparkle-feed.json.tmp.$$"
  REQ_PATH="$SUPPORT_DIR/local-sparkle-feed.json"
  write_local_feed_request() {
    local requested_at
    requested_at="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
    python3 - "$REQ_TMP" "$FEED_URL" "$requested_at" "$DEST_APP" "$AUTO_CONFIRM" <<'EOF'
import json, sys
path, feed_url, requested_at, target_bundle, auto_confirm = sys.argv[1:6]
payload = {
    "version": 1,
    "feedURL": feed_url,
    "requestedAt": requested_at,
    "targetBundlePath": target_bundle,
    "autoConfirm": auto_confirm == "1",
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(payload, f)
EOF
    mv "$REQ_TMP" "$REQ_PATH"
  }

  post_local_upgrade_notification() {
    osascript -l JavaScript -e "ObjC.import('Foundation'); $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately('${NOTIFY_NAME}', \$(), \$(), true);" >/dev/null
  }

  NOTIFY_NAME="${BUNDLE_ID}.localSparkleUpgrade"
  write_local_feed_request
  log "triggering live Sparkle update on running $DEST_APP -> $TARGET_SHORT (build $TARGET_BUILD)"
  post_local_upgrade_notification

  # Confirm the running in-memory process actually fetched the local appcast.
  # If a stale update dialog/popover was open, the first notification cancels it
  # (which on older builds can also delete local-sparkle-feed.json), so re-write
  # and re-post once after 2s before timing out.
  FETCHED=0
  for attempt in $(seq 1 24); do
    if grep -Fq "/appcast.xml" "$HTTP_LOG" 2>/dev/null; then
      FETCHED=1
      break
    fi
    if [[ "$attempt" -eq 5 ]]; then
      write_local_feed_request
      post_local_upgrade_notification
    fi
    sleep 0.5
  done

  if [[ "$FETCHED" -eq 1 ]]; then
    if [[ "$WAIT_FOR_INSTALL" -eq 0 ]]; then
      REAPER_SCRIPT="$WORKDIR/reaper.py"
      cat >"$REAPER_SCRIPT" <<'PYEOF'
import json
import os
import plistlib
import shutil
import signal
import sys
import time

server_pid = int(sys.argv[1])
workdir = sys.argv[2]
dest_app = sys.argv[3]
target_build = sys.argv[4]
req_path = sys.argv[5]
feed_url = sys.argv[6]
http_log = sys.argv[7]
state_path = sys.argv[8]
ttl_sec = int(sys.argv[9])

stop_requested = False

def handle_signal(_signum, _frame):
    global stop_requested
    stop_requested = True

signal.signal(signal.SIGTERM, handle_signal)
signal.signal(signal.SIGINT, handle_signal)

def pid_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False

def current_build():
    plist_path = os.path.join(dest_app, "Contents", "Info.plist")
    try:
        with open(plist_path, "rb") as f:
            return str(plistlib.load(f).get("CFBundleVersion", ""))
    except Exception:
        return ""

def req_state():
    if not os.path.exists(req_path):
        return "missing"
    try:
        with open(req_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        return "ours" if data.get("feedURL") == feed_url else "replaced"
    except Exception:
        return "missing"

def zip_requested():
    try:
        with open(http_log, "r", encoding="utf-8", errors="ignore") as f:
            return "/Adeck.zip" in f.read()
    except Exception:
        return False

state_tmp = f"{state_path}.tmp.{os.getpid()}"
with open(state_tmp, "w", encoding="utf-8") as f:
    json.dump(
        {
            "reaperPid": os.getpid(),
            "serverPid": server_pid,
            "workdir": workdir,
            "feedURL": feed_url,
            "targetBuild": target_build,
        },
        f,
    )
os.replace(state_tmp, state_path)

started = time.monotonic()
req_gone_since = None

try:
    while not stop_requested:
        if (time.monotonic() - started) >= ttl_sec:
            break
        if not pid_alive(server_pid):
            break
        if current_build() == target_build:
            time.sleep(3)
            break
        rstate = req_state()
        if rstate == "replaced":
            break
        if rstate == "missing":
            now = time.monotonic()
            if req_gone_since is None:
                req_gone_since = now
            # Sparkle clears local-sparkle-feed.json both on cancel and while
            # launching the installer; allow a grace window so an active
            # Adeck.zip download/swap finishes cleanly before shutting down.
            grace_sec = 60 if zip_requested() else 15
            if (now - req_gone_since) >= grace_sec:
                break
        else:
            req_gone_since = None
        time.sleep(2)
finally:
    if pid_alive(server_pid):
        try:
            os.kill(server_pid, signal.SIGTERM)
        except OSError:
            pass
        for _ in range(10):
            if not pid_alive(server_pid):
                break
            time.sleep(0.2)
        if pid_alive(server_pid):
            try:
                os.kill(server_pid, signal.SIGKILL)
            except OSError:
                pass
    if req_state() == "ours":
        try:
            os.remove(req_path)
        except OSError:
            pass
    if os.path.basename(workdir).startswith("adeck-local-upgrade."):
        shutil.rmtree(workdir, ignore_errors=True)
    try:
        with open(state_path, "r", encoding="utf-8") as f:
            cur = json.load(f)
        if cur.get("reaperPid") == os.getpid():
            os.remove(state_path)
    except Exception:
        pass
PYEOF
      REAPER_PID="$(python3 - "$REAPER_SCRIPT" "$SERVER_PID" "$WORKDIR" "$DEST_APP" "$TARGET_BUILD" "$REQ_PATH" "$FEED_URL" "$HTTP_LOG" "$STATE_PATH" "21600" <<'EOF'
import subprocess
import sys

proc = subprocess.Popen(
    [sys.executable, *sys.argv[1:]],
    stdin=subprocess.DEVNULL,
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
    start_new_session=True,
    close_fds=True,
)
print(proc.pid)
EOF
)"
      HANDED_OFF=1
      log "Sparkle update dialog triggered on $DEST_APP -> $TARGET_SHORT (build $TARGET_BUILD)"
      log "loopback feed $BASE_URL stays active in background (reaper PID $REAPER_PID) until installed or dismissed; confirm in Adeck when ready."
      exit 0
    fi

    if [[ "$TIMEOUT_SEC" -gt 0 ]]; then
      log "running Adeck picked up local Sparkle feed; waiting up to ${TIMEOUT_SEC}s for build ${TARGET_BUILD}..."
    else
      log "running Adeck picked up local Sparkle feed; waiting for build ${TARGET_BUILD} (no timeout; Ctrl+C to cancel)..."
    fi
    if [[ "$AUTO_CONFIRM" -eq 0 ]]; then
      log "confirm the update in Adeck's update dialog to complete installation and relaunch."
    fi

    DEADLINE=$((SECONDS + TIMEOUT_SEC))
    REQ_GONE_AT=0
    while [[ "$TIMEOUT_SEC" -eq 0 || "$SECONDS" -lt "$DEADLINE" ]]; do
      CUR_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$DEST_APP/Contents/Info.plist" 2>/dev/null || true)"
      if [[ "$CUR_BUILD" == "$TARGET_BUILD" ]]; then
        codesign --verify --deep --strict "$DEST_APP"
        log "Sparkle upgrade complete: $DEST_APP is now $TARGET_SHORT (build $TARGET_BUILD)"
        stat -f "  %Sm  %N" "$DEST_APP/Contents/MacOS/adeck"
        file "$DEST_APP/Contents/MacOS/adeck" | sed 's/^/  /'
        exit 0
      fi
      # Adeck deletes local-sparkle-feed.json both when the user dismisses the
      # dialog and when Sparkle begins installing/relaunching. Allow a grace
      # window (longer if Adeck.zip was fetched) so an active install finishes.
      if [[ ! -f "$REQ_PATH" ]]; then
        if [[ "$REQ_GONE_AT" -eq 0 ]]; then
          REQ_GONE_AT="$SECONDS"
        fi
        GRACE_SEC=10
        if grep -Fq "/Adeck.zip" "$HTTP_LOG" 2>/dev/null; then
          GRACE_SEC=60
        fi
        if [[ $((SECONDS - REQ_GONE_AT)) -ge "$GRACE_SEC" ]]; then
          CUR_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$DEST_APP/Contents/Info.plist" 2>/dev/null || true)"
          if [[ "$CUR_BUILD" == "$TARGET_BUILD" ]]; then
            codesign --verify --deep --strict "$DEST_APP"
            log "Sparkle upgrade complete: $DEST_APP is now $TARGET_SHORT (build $TARGET_BUILD)"
            stat -f "  %Sm  %N" "$DEST_APP/Contents/MacOS/adeck"
            file "$DEST_APP/Contents/MacOS/adeck" | sed 's/^/  /'
            exit 0
          fi
          warn "Sparkle update was dismissed or cancelled in Adeck (installed remains ${CUR_BUILD:-unknown}); stopping local server."
          exit 1
        fi
      else
        REQ_GONE_AT=0
      fi
      sleep 1
    done

    rm -f "$REQ_PATH"
    die "Timed out after ${TIMEOUT_SEC}s waiting for Sparkle to install build ${TARGET_BUILD} (installed is still ${CUR_BUILD:-unknown})."
  fi

  rm -f "$REQ_PATH"
  die "Running $DEST_APP supports live Sparkle upgrades but did not fetch $FEED_URL within 12s (a previous update prompt or modal may still be open). Dismiss any open update dialog and retry instead of overwriting the running bundle."
fi

# --- 5. Bootstrap / not-running direct install ------------------------------
[[ -d "$DEST_DIR" && -w "$DEST_DIR" ]] || die "install directory not writable: $DEST_DIR"
if [[ "$IS_RUNNING" -eq 1 ]]; then
  warn "running $DEST_APP predates live local Sparkle trigger; performing one-time bootstrap install."
  warn "after you relaunch Adeck once, all future Release upgrades will use live Sparkle in-app updates."
else
  log "$DEST_APP is not running; installing Developer ID-signed Release bundle directly."
fi

rm -rf "$DEST_APP"
cp -R "$SRC_APP" "$DEST_APP"
codesign --verify --deep --strict "$DEST_APP"
xattr -dr com.apple.quarantine "$DEST_APP" 2>/dev/null || true

log "installed: $DEST_APP ($TARGET_SHORT build $TARGET_BUILD)"
stat -f "  %Sm  %N" "$DEST_APP/Contents/MacOS/adeck"
file "$DEST_APP/Contents/MacOS/adeck" | sed 's/^/  /'
