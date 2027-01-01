<p align="center">
  <img src="./Desktop/Mac/Assets.xcassets/AppIconImage.imageset/macOS-AppIcon-256px-128pt@2x.png" alt="Adeck" width="116" height="116" />
</p>

<h1 align="center">Adeck</h1>

<p align="center">
  面向 macOS、iOS 与 Linux 的原生 Agentic 开发环境（ADE）。
</p>

<p align="center">
  <a href="./README.md">English</a> | 简体中文
</p>

<p align="center">
  <a href="https://adeck.dev"><img alt="Website" src="https://img.shields.io/badge/Website-adeck.dev-111111" /></a>
  <a href="https://github.com/tbruceyu/adeck/releases/latest"><img alt="Release" src="https://img.shields.io/github/v/release/tbruceyu/adeck?color=2485A8&label=Release" /></a>
  <a href="https://github.com/tbruceyu/adeck/releases/latest"><img alt="macOS DMG 体积" src="https://img.shields.io/badge/macOS%20DMG-23.7%20MB-2485A8" /></a>
  <img alt="无 Electron" src="https://img.shields.io/badge/%E8%BF%90%E8%A1%8C%E6%97%B6-%E6%97%A0%20Electron%20%C2%B7%20%E6%97%A0%20Chromium-16a34a" />
  <a href="https://github.com/tbruceyu/adeck/actions/workflows/ci.yml"><img alt="CI" src="https://img.shields.io/github/actions/workflow/status/tbruceyu/adeck/ci.yml?label=CI" /></a>
  <a href="./LICENSE"><img alt="License" src="https://img.shields.io/badge/License-Apache%202.0-2485A8" /></a>
  <br />
  <img alt="Stack" src="https://img.shields.io/badge/Built%20with-Swift%206%20%C2%B7%20Rust%202024%20%C2%B7%20Zig-b7410e" />
  <img alt="Platforms" src="https://img.shields.io/badge/Platforms-macOS%2014%2B%20%7C%20iOS%2018%2B%20%7C%20Linux%20Daemon%20(6.0%20MB)-555555" />
</p>

<p align="center">
  <a href="https://github.com/tbruceyu/adeck/releases/latest"><img alt="下载 Adeck" src="./.github/assets/download-zh.svg" /></a>
</p>

## 概述

Adeck 是一款面向多 Agent 并发软件工程的纯原生 GPU 加速工作台——**零 Electron、零 Chromium、零 Node.js 运行时臃肿**，也无任何厂商绑定。全栈基于 **Swift 6、Rust 2024 与 Zig** 原生构建，完整签名并经 Apple 公证的 macOS 桌面端安装包仅 **23.7 MB DMG**（Official 官方版）/ **23.3 MB DMG**（Standalone 纯开源版）——相比动辄 150–400 MB 的 Electron 架构 AI IDE 与终端极致轻巧，秒级冷启动、内存占用显著更低。

在这份轻巧的原生包体中，Adeck 完整整合了 **Ghostty + Metal 终端**、内嵌 **Winc** 代码/Diff/三方合并引擎、纯 Rust 单二进制 **`AdeckDaemon`** 协议与 Bot 引擎（Linux 独立静态 musl 压缩包仅 **6.0 MB**）、跨平台 **`AdeckDeskCore`** SSH/RPC 核心，以及基于端到端加密（E2EE v2）远程控制的原生 **iOS 18+ 伴侣客户端**。

## 核心功能

| 模块 | 能力亮点 |
| --- | --- |
| **终端体验** | 基于 Ghostty + Metal GPU 渲染并针对 Agent 场景深度增强：有边框/无边框表格智能选区与 Markdown/TSV 整表复制、终端附件芯片点击预览、命令块跳转、语义化通知、剪贴板图片路径粘贴，以及克制可靠的会话恢复 |
| **双模 Agent 视图** | 任意运行中的 Agent 会话可在原始终端与结构化 **Visual Agent** 视图间一键切换，内置按轮次内联任务清单、上下文占用环、可折叠子 Agent 树、按轮次代码 Diff、图片灯箱，以及即时乐观发送与忙碌追问/强插（Steer）路由 |
| **代码与差异（Winc）** | 内嵌 Rust 驱动的 Winc 引擎：文件树、代码高亮预览（默认自动换行、Sticky Scroll、Minimap、行内 Git Blame）、并排与统一 Diff、三方合并冲突解决与 Markdown 渲染，全面适配浅色/深色主题 |
| **HUD 与快速启动** | 常驻刘海/菜单栏 **AdeckHUD** 实时状态与一键审批、标题栏内存/CPU 与额度交替状态胶囊、三档防休眠（Keep Awake）以及 **AgenticLauncher / QuickPalette** 快速启动器 |
| **守护引擎与 Bots** | 纯 Rust 无头后台 **`AdeckDaemon`**（`adeck-agent-core`）作为全端唯一的会话发现与增量解析源（涵盖消息、思考、工具、Diff、任务清单与 Antigravity `transcript_full.jsonl` 完整恢复），提供本地 Adeck Hub 资产管理（Skills、Rules、MCP、Hooks）、Bots 协作（`⌘@` / `@bot` / `adeck +ctl bot`）、飞书与微信 Claw 渠道、SQLite FTS5 长期记忆及 Cron v2 定时任务 |
| **SSH 与远程开发** | 跨平台 **`AdeckDeskCore`** 核心：同主机共享 `ControlMaster` / `ControlPersist=60` 连接复用、VPN 切换暂停与自动重连、`adeck +ssh --doctor` 诊断、SSH Inject 2.0 Hook 转发以及令牌认证的反向 SSH RPC |
| **iOS 与 E2EE v2** | 原生 SwiftUI iOS 18+ 客户端（`Mobile/iOS/`），内置 WebGL `xterm.js` 终端与桌面对齐的 Agent 输入器，支持 WebRTC P2P 直连或零知识不透明 Splice 中继（`adeck-gateway --standalone`），全程双 DH X25519 + AES-256-GCM + TOFU 指纹校验 |
| **界面与资源治理** | 原生浅色/深色自适应主题、完整英文与简体中文界面、快捷键提示体系，以及后台离屏 GPU/Winc 显存自动回收 |

## 支持的 CLI Agent

<p align="center">
  <img src="./Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/claude.png" alt="Claude Code" width="28" />
  &nbsp;
  <img src="./Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/codex.png" alt="Codex CLI" width="28" />
  &nbsp;
  <img src="./Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/cursor.png" alt="Cursor Agent" width="28" />
  &nbsp;
  <img src="./Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/trae.png" alt="TraeCli" width="28" />
  &nbsp;
  <img src="./Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/antigravity.png" alt="Antigravity" width="28" />
  &nbsp;
  <img src="./Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/gemini.png" alt="Gemini CLI" width="28" />
  &nbsp;
  <img src="./Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/opencode.png" alt="OpenCode" width="28" />
</p>

Adeck 自动检测本机已安装的 CLI Agent，对 **7 大主力 CLI** 提供完整协议、Hook、模型/推理强度输入器与会话支持，同时兼容 **12+ 扩展 CLI** 及 **ACP（Agent Client Protocol）** 自定义 Agent：

| 主力 CLI Agent | 支持亮点 |
| --- | --- |
| **Claude Code** (`claude`) | Hooks、日志/Diff/子 Agent/任务清单解析、实时模型/推理强度/权限模式切换、忙碌排队、分叉（Fork）与恢复 |
| **Codex CLI** (`codex`) | App-server 与 rollout 日志接入、实时输入器控制、按轮次 Diff、审批、Steer 强插与恢复 |
| **Cursor Agent** (`cursor-agent` / `agent`) | Hooks、日志与 SQLite 会话读取、子 Agent 谱系、Diff、模型与模式切换 |
| **Gemini CLI** (`gemini`) | 会话发现、工具/Diff/任务清单提取、Hooks 与审批 |
| **Antigravity** (`agy`) | `transcript_full.jsonl` 完整消息/思考/工具/Diff/清单恢复、子 Agent、无边框表格选区复制、`⌥M` Steer 强插与模型/推理强度控制 |
| **TraeCli** (`traecli` / `traex`) | 会话发现、日志解析、审批、Steer 强插与输入器集成 |
| **OpenCode** (`opencode`) | SQLite 会话与待办清单集成、工具与 Diff 检视 |

完整逐项能力对照矩阵见 [`docs/agent-capabilities.md`](docs/agent-capabilities.md)。

## 支持平台与安装

| 端侧 | 运行要求 | 分发形式 |
| --- | --- | --- |
| **macOS 桌面端** | macOS 14+ · Apple Silicon（`arm64`）· 无 Electron / Chromium | Developer ID 签名与 Apple 公证 DMG（Official **23.7 MB** / Standalone **23.3 MB**）+ Sparkle 自动更新 |
| **Linux 无头守护进程** | Linux `x86_64` 或 `aarch64`（零运行库依赖） | 静态 musl `adeck-daemon` 二进制包（**6.0 MB** `.tar.gz`） |
| **自托管加密中继** | macOS / Linux / Docker（`adeck-gateway --standalone`） | 单二进制或 Docker Compose |
| **iOS 伴侣客户端** | iOS 18.0+ · iPhone | 通过 Xcode 从 [`Mobile/iOS/`](Mobile/iOS/README.md) 构建安装 |

### macOS 桌面应用

前往 [GitHub Releases](https://github.com/tbruceyu/adeck/releases/latest) 或 [adeck.dev](https://adeck.dev) 下载最新签名公证的 DMG 安装包（Official 版仅 **23.7 MB**；纯开源 Standalone 版仅 **23.3 MB**，发布于 [`tbruceyu/adeck-standalone`](https://github.com/tbruceyu/adeck-standalone/releases/latest)，不捆绑任何 Electron / Chromium / Node.js）：

1. 打开 `Adeck-0.3.0.dmg`（**23.7 MB**），将 **Adeck.app** 拖入 `/Applications`。
2. 启动 **Adeck**，首次打开即可自动发现本机已安装的 CLI Agent。

### Linux 独立版 `adeck-daemon`

零依赖静态 musl 二进制，适合直接部署在 Linux 服务器、SSH 开发机或容器中：

```bash
# x86_64（ARM64 Linux 请替换为 aarch64-unknown-linux-musl）
curl -fSLO https://github.com/tbruceyu/adeck/releases/download/v0.3.0/adeck-daemon-v0.1.1-x86_64-unknown-linux-musl.tar.gz
mkdir -p ~/.local/bin
tar -xzf adeck-daemon-v0.1.1-x86_64-unknown-linux-musl.tar.gz -C ~/.local/bin
chmod 0755 ~/.local/bin/adeck-daemon
~/.local/bin/adeck-daemon doctor
```

### 自托管 E2EE 中继（`adeck-gateway`）

内置 SQLite，无需任何外部云服务即可运行个人零知识 WebRTC 信令与不透明 WebSocket Splice 中继，详见 [`docs/self-hosted-relay.md`](docs/self-hosted-relay.md)。

### 版本说明：Standalone（独立开源版）与 Official（官方发行版）

- **Standalone（默认源码构建）**：直接克隆并构建本仓库即产出 100% 独立自包含的开源版本（`ADECK_OPEN_SOURCE_BUILD=1`），无任何闭源依赖。全部终端、Visual Agent、Winc、AdeckHUD、本地 Adeck Hub、SSH、Bots 以及自托管 `adeck-gateway --standalone` 能力均可完全离线或对接自建服务使用。
- **Official（官方预构建版）**：通过 [adeck.dev](https://adeck.dev) 发布的预构建版本在编译期可选接入托管中继与 Personal AI Vault 云端同步。

## 命令行控制

Adeck 同时提供桌面自动化命令与后台守护进程 CLI：

```bash
# 诊断/修复 CLI Agent Hooks，或向正在运行的 Agent / Bot 发送指令
adeck +ctl hooks status
adeck +ctl hooks repair
adeck +ctl bot send --bot coder "总结当前工作区未提交的改动"

# 诊断 SSH ControlMaster 连接复用与反向 RPC 隧道
adeck +ssh --doctor

# 管理无头后台 AdeckDaemon 会话、长期记忆与定时任务
adeck-daemon doctor
adeck-daemon serve --permission-policy auto_allow_read
adeck-daemon daemon
```

## 从源代码构建

### 环境要求

- **macOS 14+**，Apple Silicon（`arm64`）
- **Xcode 26+**（含 macOS SDK 与 Swift 6 工具链）
- **Zig 0.17.0**（版本固定在 [`Desktop/Vendor/ghostty/build.zig.zon`](Desktop/Vendor/ghostty/build.zig.zon)）
- **MacOSX15.x SDK**（如 `~/macos-sdks/MacOSX15.5.sdk` 或设置 `GHOSTTY_MACOS_SDK`，用于 Zig 0.17.0 链接 `aarch64-macos`）
- **Rust 1.85+**（edition 2024，通过 `rustup` 安装）
- **XcodeGen**（仅在重新生成 `Mobile/iOS/AdeckMobile.xcodeproj` 时需要）

### 克隆并编译 macOS 应用

```bash
git clone --recursive https://github.com/tbruceyu/adeck.git
cd adeck

# Debug 构建（默认 ad-hoc 签名，产物输出至 out/mac/Adeck.app）
ADECK_OPEN_SOURCE_BUILD=1 .agents/skills/build-macos-app/build.sh

# 本地 ad-hoc Release 构建（无需 Developer ID 证书）
ADECK_OPEN_SOURCE_BUILD=1 \
ADECK_ALLOW_NON_DEVELOPER_ID_RELEASE=1 \
ADECK_CODESIGN_IDENTITY=- \
  .agents/skills/build-macos-app/build.sh -Doptimize=ReleaseFast
```

### 各模块测试与交叉编译

```bash
# Rust 工作区测试（AdeckDaemon 与跨平台 AdeckDeskCore）
cargo test --manifest-path AdeckDaemon/Cargo.toml --workspace
cargo test --manifest-path Desktop/AdeckDeskCore/Cargo.toml --workspace

# 纯开源 SwiftPM 包（AdeckKit）测试
ADECK_OPEN_SOURCE_BUILD=1 swift test --package-path Desktop/Mac/AdeckKit

# 交叉编译静态 Linux musl adeck-daemon（x86_64 & aarch64）
AdeckDaemon/scripts/build-linux.sh

# iOS 伴侣客户端模拟器构建
cd Mobile/iOS && xcodegen generate && xcodebuild -project AdeckMobile.xcodeproj \
  -scheme AdeckMobile -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build
```

各子项目详细构建说明见 [`Desktop/Mac/README.md`](Desktop/Mac/README.md)、[`AdeckDaemon/README.md`](AdeckDaemon/README.md)、[`Desktop/AdeckDeskCore/README.md`](Desktop/AdeckDeskCore/README.md) 与 [`Mobile/iOS/README.md`](Mobile/iOS/README.md)。

## 架构与项目结构

| 模块 | 职责说明 | 文档入口 |
| --- | --- | --- |
| [`Desktop/Mac/`](Desktop/Mac/README.md) | macOS 主应用（`Adeck.xcodeproj`、SwiftUI/AppKit、Ghostty Metal 终端、Visual Agent、Winc 面板、Sparkle 更新）与 `AdeckKit` SwiftPM（`AdeckCore`、`AdeckHUD`） | [macOS 文档](Desktop/Mac/README.md) · [发布与 Sparkle](Desktop/Mac/dist/README.md) |
| [`Desktop/AdeckDeskCore/`](Desktop/AdeckDeskCore/README.md) | 跨平台 Rust 桌面核心与 C99 FFI（`libadeck_desk_core.a`）：SSH 复用/配置/反向 RPC、远端缓存、统一守护进程 HTTP/SSE 客户端 | [AdeckDeskCore 文档](Desktop/AdeckDeskCore/README.md) |
| [`Desktop/Vendor/`](Desktop/Vendor/) | 内置 Ghostty 终端核心（`ghostty/`）、上游 Winc 子模块（`winc/`，Apache-2.0）与 Rust FFI 桥接层（`winc-embed/`） | — |
| [`AdeckDaemon/`](AdeckDaemon/README.md) | 无头 Rust 工作区（`adeck-daemon`、`adeck-agent-core`、`adeck-gateway`、`adeck-protocol`、`adeck-remote-core-ffi`）：唯一 Agent 会话/日志源、Bots、Cron、FTS5 记忆与 E2EE v2 中继 | [AdeckDaemon 文档](AdeckDaemon/README.md) · [自托管中继](docs/self-hosted-relay.md) |
| [`Mobile/iOS/`](Mobile/iOS/README.md) | 原生 SwiftUI iOS 18+ 客户端（`XcodeGen`、WebRTC、WebGL `xterm.js`、Rust `AdeckRemoteCore` E2EE v2） | [iOS 文档](Mobile/iOS/README.md) |
| [`Testing/pipeline/`](Testing/pipeline/README.md) | 确定性双层（L1 无头单测 + L2 隔离实机模拟 Agent）自动化回归流水线（16 个场景） | [测试流水线文档](Testing/pipeline/README.md) |

## 文档导航

| 文档 | 内容简介 |
| --- | --- |
| [English README](README.md) | 英文主页与快速上手 |
| [功能与架构全景指南（中文）](docs/adeck-feature-guide.md) | 完整功能拆解、交互说明与截图清单（另提供[交互式 HTML 网页版](docs/adeck-feature-guide.html)） |
| [Agent 能力支持矩阵](docs/agent-capabilities.md) | 7 大主力与 12+ 扩展 CLI Agent 的逐项能力与接入清单 |
| [自托管 E2EE 中继部署指南](docs/self-hosted-relay.md) | 通过单二进制或 Docker Compose 部署 `adeck-gateway --standalone` |
| [会话恢复与 Agent 自动续跑规范](docs/session-restore-and-agent-auto-resume.md) | 升级重启恢复、空闲休眠唤醒与常规关闭的严格边界规范 |
| [设计系统（`DESIGN.md`）](docs/DESIGN.md) | macOS 与 iOS 视觉规范、`AdeckHighlight` 品牌色与微交互标准 |
| [产品路线图（Roadmap）](Roadmap.md) | 已发布里程碑与后续规划（另见[个人 AI 平台路线图](docs/personal-ai-platform-roadmap.md)） |
| [工程架构与规范索引](Rules/README.md) | 模块边界、并发安全、隐私清理与验证门禁规范总览 |

## 参与贡献与安全

- 提交 Pull Request 前请先阅读 [`CONTRIBUTING.md`](CONTRIBUTING.md)。
- 如需私密反馈安全漏洞，请参阅 [`SECURITY.md`](SECURITY.md)。
- 社区协作遵循 [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md)。
- 官网与支持：[adeck.dev](https://adeck.dev) · 版本发布：[GitHub Releases](https://github.com/tbruceyu/adeck/releases)

## 许可证与第三方声明

Adeck 原创源代码、文档与资产基于 **[Apache License 2.0](LICENSE)** 开源（`SPDX-License-Identifier: Apache-2.0`），详见 [`NOTICE`](NOTICE) 与 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)。

上游与第三方组件各自保留其原始许可证：

- **Ghostty**（[`Desktop/Vendor/ghostty/`](Desktop/Vendor/ghostty/)）— MIT License
- **Winc**（[`Desktop/Vendor/winc/`](Desktop/Vendor/winc/) 与 [`Desktop/Vendor/winc-embed/`](Desktop/Vendor/winc-embed/)）— Apache License 2.0
- **xterm.js** — MIT License · **Sparkle / Yams / Nuke** — MIT License · **WebRTC** — BSD 3-Clause · **内置字体** — SIL OFL-1.1
