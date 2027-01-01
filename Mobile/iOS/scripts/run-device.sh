#!/usr/bin/env bash
set -euo pipefail

ios_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
local_device_config="$ios_dir/Config/LocalDevice.env"

# Read literal KEY=VALUE settings from the gitignored local device config
# without evaluating local configuration as shell code.
read_local_env() {
  local key="$1"
  [ -f "$local_device_config" ] || return 0
  python3 - "$local_device_config" "$key" <<'PY'
import re
import sys
from pathlib import Path

config_path, target_key = sys.argv[1], sys.argv[2]
value = ""
for raw_line in Path(config_path).read_text(encoding="utf-8").splitlines():
    line = raw_line.strip()
    if not line or line.startswith("#"):
        continue
    if line.startswith("export "):
        line = line[len("export "):].lstrip()
    m = re.match(r'^([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$', line)
    if not m or m.group(1) != target_key:
        continue
    val = m.group(2).strip()
    if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
        val = val[1:-1]
    else:
        val = re.sub(r'\s+#.*$', '', val).strip()
    value = val
print(value)
PY
}

device="${ADECK_IOS_DEVICE:-$(read_local_env ADECK_IOS_DEVICE)}"
team="${ADECK_IOS_TEAM:-$(read_local_env ADECK_IOS_TEAM)}"
configuration="${ADECK_IOS_CONFIGURATION:-$(read_local_env ADECK_IOS_CONFIGURATION)}"
configuration="${configuration:-Debug}"
derived_data="${ADECK_IOS_DERIVED_DATA:-$(read_local_env ADECK_IOS_DERIVED_DATA)}"
if [ -z "$derived_data" ]; then
  derived_data="$ios_dir/build/device"
elif [[ "$derived_data" == "~/"* ]]; then
  derived_data="$HOME/${derived_data#~/}"
elif [[ "$derived_data" != /* ]]; then
  derived_data="$ios_dir/$derived_data"
fi
build_only=0

usage() {
  cat <<'HELP'
Usage / 用法: run-device.sh [--device NAME_OR_UDID] [--team TEAM_ID]
                     [--configuration Debug|Release] [--build-only]

Build, sign, install and launch Adeck on a physical iPhone.
编译、签名、安装并启动真机上的 Adeck。
Device: --device, ADECK_IOS_DEVICE, or Config/LocalDevice.env (auto-selects a
single connected physical iPhone if omitted).
设备从参数、环境变量或本地配置 Config/LocalDevice.env 读取（未指定且仅连接
一台 iOS 真机时自动选择）。
Team: --team, ADECK_IOS_TEAM, Config/LocalDevice.env, or
Config/LocalSigning.xcconfig (DEVELOPMENT_TEAM).
签名团队从参数、环境变量、Config/LocalDevice.env 或本地签名配置读取。
HELP
}

fail() { printf '%s\n' "$*" >&2; exit 1; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --device|--team|--configuration)
      [ "$#" -ge 2 ] && [ -n "$2" ] || fail "Missing value / 缺少参数值: $1"
      case "$1" in
        --device) device="$2" ;;
        --team) team="$2" ;;
        --configuration) configuration="$2" ;;
      esac
      shift 2 ;;
    --build-only) build_only=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) usage >&2; fail "Unknown option / 未知参数: $1" ;;
  esac
done
case "$configuration" in
  Debug|Release) ;;
  *) fail "Configuration must be Debug or Release / 配置必须为 Debug 或 Release" ;;
esac
for tool in xcodebuild xcrun python3 codesign; do
  command -v "$tool" >/dev/null || fail "Missing tool / 缺少工具: $tool"
done
xcrun --find devicectl >/dev/null

# Read a literal team assignment without evaluating local configuration as code.
if [ -z "$team" ] && [ -f "$ios_dir/Config/LocalSigning.xcconfig" ]; then
  team="$(python3 - "$ios_dir/Config/LocalSigning.xcconfig" <<'PY'
import re
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
matches = re.findall(r'^\s*DEVELOPMENT_TEAM\s*=\s*([A-Z0-9]{10})\s*(?://.*)?$', text, re.M)
print(matches[-1] if matches else '')
PY
)"
fi
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || fail \
  "Set ADECK_IOS_TEAM or DEVELOPMENT_TEAM in Config/LocalSigning.xcconfig / 请配置本地签名 Team。"

mkdir -p "$derived_data"
derived_data="$(cd "$derived_data" && pwd)"
receipt_dir="$(mktemp -d "$derived_data/run.XXXXXX")"
xcrun devicectl list devices --timeout 30 --json-output "$receipt_dir/devices.json" >/dev/null
python3 - "$receipt_dir/devices.json" "$device" > "$receipt_dir/selected-device.txt" <<'PY'
import json
import sys

devices = json.load(open(sys.argv[1]))['result']['devices']
selector = sys.argv[2]

if selector:
    matches = [d for d in devices if selector in (
        d.get('identifier'),
        d.get('deviceProperties', {}).get('name'),
        d.get('hardwareProperties', {}).get('udid'),
    )]
    if len(matches) != 1:
        sys.exit(
            f'Device "{selector}" missing or ambiguous / 未找到唯一设备 "{selector}"，'
            '请检查连接或通过 --device / Config/LocalDevice.env 指定名称或 UDID。'
        )
    d = matches[0]
    if d.get('hardwareProperties', {}).get('platform') != 'iOS':
        sys.exit('Select a physical iOS device / 请选择 iOS 真机。')
else:
    ios_devices = [
        d for d in devices
        if d.get('hardwareProperties', {}).get('platform') == 'iOS'
    ]
    if len(ios_devices) > 1:
        connected = [
            d for d in ios_devices
            if d.get('connectionProperties', {}).get('tunnelState') == 'connected'
        ]
        if len(connected) == 1:
            ios_devices = connected
    if len(ios_devices) != 1:
        sys.exit(
            'No unique physical iOS device selected. Pass --device NAME_OR_UDID, '
            'set ADECK_IOS_DEVICE, or copy Config/LocalDevice.env.example to '
            'Config/LocalDevice.env / 未指定唯一 iOS 真机：请传入 --device，设置 '
            'ADECK_IOS_DEVICE，或将 Config/LocalDevice.env.example 复制为 '
            'Config/LocalDevice.env 进行本地配置。'
        )
    d = ios_devices[0]

print(d['identifier'])
print(d['hardwareProperties']['udid'])
print(d.get('deviceProperties', {}).get('name') or d['identifier'])
PY
device_id="$(sed -n '1p' "$receipt_dir/selected-device.txt")"
device_udid="$(sed -n '2p' "$receipt_dir/selected-device.txt")"
resolved_device_name="$(sed -n '3p' "$receipt_dir/selected-device.txt")"
printf 'Device / 设备: %s (%s)\nTeam / 签名团队: %s\nLogs / 日志: %s\n' \
  "$resolved_device_name" "$device_udid" "$team" "$receipt_dir"
xcrun devicectl device info details --device "$device_id" --timeout 30 \
  --json-output "$receipt_dir/device-details.json" >/dev/null
python3 - "$receipt_dir/device-details.json" <<'PY'
import json
import sys
properties = json.load(open(sys.argv[1]))['result']['deviceProperties']
if properties.get('developerModeStatus') != 'enabled':
    sys.exit('Enable Developer Mode on the iPhone / 请在 iPhone 上启用开发者模式。')
PY

# Use the existing Xcode project; do not overwrite local Xcode edits.
cd "$ios_dir"
if ! xcodebuild -project AdeckMobile.xcodeproj -scheme AdeckMobile \
  -configuration "$configuration" -destination "platform=iOS,id=$device_udid" \
  -destination-timeout 30 -derivedDataPath "$derived_data" \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
  "DEVELOPMENT_TEAM=$team" CODE_SIGN_STYLE=Automatic 'CODE_SIGN_IDENTITY=Apple Development' \
  build 2>&1 | tee "$receipt_dir/build.log"; then
  fail "Build/signing failed; see $receipt_dir/build.log / 编译或签名失败，请检查日志及 Xcode Apple 账户权限。"
fi
app="$derived_data/Build/Products/$configuration-iphoneos/Adeck.app"
[ -d "$app" ] || fail "App bundle missing / 未找到应用: $app"
codesign --verify --deep --strict "$app"
actual_team="$(codesign -dv "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
[ "$actual_team" = "$team" ] || fail "Signing team mismatch / 应用签名团队不匹配。"
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
if [ "$build_only" -eq 1 ]; then
  printf 'Built and signed / 已编译并签名: %s\n' "$app"
  exit 0
fi
printf 'Installing; keep the iPhone unlocked / 正在安装，请保持 iPhone 解锁。\n'
xcrun devicectl device install app --device "$device_id" "$app" --timeout 120 \
  --json-output "$receipt_dir/install.json"
xcrun devicectl device process launch --device "$device_id" --terminate-existing \
  "$bundle_id" --timeout 60 --json-output "$receipt_dir/launch.json"
printf 'Installed and launched / 已安装并启动: %s (%s)\n' "$bundle_id" "$resolved_device_name"
