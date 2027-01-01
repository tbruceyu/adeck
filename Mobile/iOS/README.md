<p align="left">
  <a href="../../README.md">← Adeck README</a> · <a href="../../README.zh-CN.md">简体中文</a> · <a href="../../docs/self-hosted-relay.md">Self-Hosted Relay</a> · <a href="../../docs/DESIGN.md">Design System</a>
</p>

# Adeck Mobile for iOS (`Mobile/iOS`)

Native SwiftUI companion app for **iOS 18.0+** enabling end-to-end encrypted (`device_e2ee_v2`) remote control of macOS Adeck workspaces, live CLI Agents, Bots, files, and terminals from iPhone.

## Architecture & Dependencies

Pinned in [`project.yml`](project.yml):

- **Swift 6 + SwiftUI** (`iOS 18.0+`, bilingual English & Simplified Chinese)
- **`AdeckRemoteCore`** (`AdeckDaemon/crates/adeck-remote-core-ffi`): Rust static library built automatically during Xcode pre-build via `AdeckDaemon/scripts/build-remote-core-ios.sh` for dual-DH X25519 + AES-256-GCM + TOFU key pinning
- **WebRTC (`140.0.0`)**: P2P data channels with transparent fallback to zero-knowledge opaque splice relay (`adeck-gateway --standalone`)
- **WebGL `xterm.js`** (`AdeckMobile/Resources/OrcaTerminal/`): Full ANSI/TUI terminal rendering with sticky modifier keys and floating arrow controls
- **Nuke / NukeUI (`13.2.3`)**: Progressive image decoding and lightbox caching
- **`AdeckMobileCloudBridge`**: Optional compile-time SPI bridge (pure open-source Standalone builds work out of the box with zero proprietary dependencies)

## Remote Terminal & Self-Hosted Mode

Open-source builds connect directly to any self-hosted [`adeck-gateway --standalone`](../../docs/self-hosted-relay.md) server over HTTPS/WSS:

1. Start `adeck-gateway --standalone` and create an account.
2. On macOS Adeck, open **Settings → Account**, switch to **Standalone**, sign in to your relay URL, and enable **Remote Access**.
3. On iOS Adeck, switch to **Standalone**, sign in with the same relay URL and account, and connect to your registered Mac.

## Generating the Xcode Project & Simulator Build

Regenerate `AdeckMobile.xcodeproj` whenever `project.yml` changes (and keep the generated project & `Package.resolved` in sync):

```bash
cd Mobile/iOS
xcodegen generate

# Headless iOS Simulator build (no signing team required)
xcodebuild -project AdeckMobile.xcodeproj \
  -scheme AdeckMobile \
  -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build

# Run iOS unit tests on an available iOS Simulator
xcodebuild test -project AdeckMobile.xcodeproj \
  -scheme AdeckMobile \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  CODE_SIGNING_ALLOWED=NO
```

## Physical iPhone Build & Run (一键真机编译运行)

No personal signing team or device identifier is committed to Git. Configure local gitignored overrides once:

1. Copy `Config/LocalSigning.xcconfig.example` to `Config/LocalSigning.xcconfig` and set your Xcode `DEVELOPMENT_TEAM`.
2. *(Optional)* Copy `Config/LocalDevice.env.example` to `Config/LocalDevice.env` and set `ADECK_IOS_DEVICE` to your iPhone name or UDID (auto-selected when a single physical iPhone is connected).
3. Connect and trust the iPhone, enable **Developer Mode**, keep it unlocked, and run from the repository root (or double-click `Mobile/iOS/run-device.command` in Finder):

```bash
# Default Debug build, sign, verify, install & launch
Mobile/iOS/scripts/run-device.sh

# Override target device or configuration
Mobile/iOS/scripts/run-device.sh --device 'My iPhone' --configuration Release

# Build and verify signature only (skip install & launch)
Mobile/iOS/scripts/run-device.sh --build-only
```

- **Override precedence**: CLI flags (`--team`, `--device`, `--configuration`) > environment variables (`ADECK_IOS_TEAM`, `ADECK_IOS_DEVICE`, `ADECK_IOS_CONFIGURATION`, `ADECK_IOS_DERIVED_DATA`) > `Config/LocalDevice.env`.
- Build logs and device receipts are saved under `Mobile/iOS/build/device/run.*`.

> **中文快速说明**：将 `Config/LocalSigning.xcconfig.example` 复制为 `Config/LocalSigning.xcconfig` 并填入 Apple 开发者 Team ID（可选复制 `Config/LocalDevice.env.example` 为 `Config/LocalDevice.env` 指定默认设备，两个文件均已被 `.gitignore` 忽略），连接并解锁已开启开发者模式的 iOS 真机，在仓库根目录执行 `Mobile/iOS/scripts/run-device.sh` 或双击 `Mobile/iOS/run-device.command` 即可自动完成编译、签名、安装与启动。
