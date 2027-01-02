<p align="center">
  <a href="../README.md">English README</a> | <a href="../README.zh-CN.md">简体中文 README</a>
</p>

<p align="center">
  <img src="../Desktop/Mac/Assets.xcassets/AppIconImage.imageset/macOS-AppIcon-256px-128pt@2x.png" alt="Adeck Logo" width="96" height="96" />
</p>

<h1 align="center">Adeck 功能与架构说明</h1>

<p align="center">
  <strong>基于 Ghostty 内核的 macOS 原生终端与多 Agent 开发环境</strong>
</p>

<p align="center">
  <img src="../Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/claude.png" alt="Claude Code" width="28" />
  &nbsp;
  <img src="../Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/codex.png" alt="Codex" width="28" />
  &nbsp;
  <img src="../Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/cursor.png" alt="Cursor" width="28" />
  &nbsp;
  <img src="../Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/trae.png" alt="TraeCli" width="28" />
  &nbsp;
  <img src="../Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/antigravity.png" alt="Antigravity" width="28" />
  &nbsp;
  <img src="../Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/gemini.png" alt="Gemini" width="28" />
  &nbsp;
  <img src="../Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/cli-icons/opencode.png" alt="OpenCode" width="28" />
</p>

> [!NOTE]
> 本文档中的所有功能说明、协议参数、安全机制与 CLI 支持矩阵均严格依据当前仓库实现整理。  
> **关于配图**：文档已预留 `docs/assets/guide/01-*.png` ~ `16-*.png` 共 16 个**真实截图**槽位；在尚未补入真实截图前，文内会保留明确的截图提示框，方便逐张替换为实拍图（完整截图指南见 [`docs/assets/guide/README.md`](assets/guide/README.md)）。如偏好带交互导航、主题切换与矢量架构图的网页版，请直接用浏览器打开 [`docs/adeck-feature-guide.html`](adeck-feature-guide.html)。

---

## 目录

1. [核心亮点与系统架构](#一-核心亮点与系统架构)
2. [Ghostty 终端内核的 Agent 场景深度增强](#二-ghostty-终端内核的-agent-场景深度增强)
3. [Agent 全套核心能力：7 大主力 + 12+ 扩展 CLI](#三-agent-全套核心能力7-大主力--12-扩展-cli)
4. [桌面端效率套件：HUD、Winc、Launcher 与状态胶囊](#四-桌面端效率套件hudwinc-launcher-与状态胶囊)
5. [AdeckDaemon、Bots、Channels 与 Adeck Cloud](#五-adeckdaemonbotschannels-与-adeck-cloud)
6. [移动端 iOS App：随时随地掌上调度](#六-移动端-ios-app随时随地掌上调度)
7. [Web 在线控制台（`/console`）：浏览器全功能遥控](#七-web-在线控制台console浏览器全功能遥控)
8. [安全架构：Adeck E2EE v2、TOFU 与零知识中继](#八-安全架构adeck-e2ee-v2tofu-与零知识中继)
9. [自动化控制（`adeck +ctl`）与自托管部署](#九-自动化控制adeck-ctl与自托管部署)
10. [真实截图补全清单](#十-真实截图补全清单)

---

## 一、 核心亮点与系统架构

Adeck 保留了 **Ghostty + Metal** 的原生渲染管线，叠加纯 Rust 单二进制的 **`AdeckDaemon` 唯一协议源**、内嵌 **Winc 代码/Diff/三方合并引擎**、原生 **iOS App** 与 **Web 控制台**，把多 Agent 并发开发里最常碰到的断层一次性补齐。

| 维度 | 核心亮点 | 解决的核心痛点 |
| :--- | :--- | :--- |
| **终端体验** | 基于 Ghostty + Metal 渲染，针对 Agent 输出重写**表格识别/选单元格/整表复制 Markdown**、**终端附件芯片点击预览**、**命令块定位**、**语义通知分类**与**后台休眠回收** | CLI Agent 输出长表格难复制、图片附件看不见、多标签页吃爆内存、命令边界难以定位 |
| **双模 Agent 交互** | 任意会话可在 **Terminal（原始终端）** 与 **Visual（全页可视化对话）** 间一键切换，配有置顶实时任务清单、上下文占用环、代码 Diff 卡片、子 Agent 树与就地图片灯箱 | 纯终端阅读长回复/Diff/图片体验差，纯 Chat UI 又丢失 TUI 控制能力 |
| **统一协议与极速同步** | `AdeckDaemon`（`adeck-agent-core`）作为唯一会话发现、增量解析、工具/Diff/清单/轮次状态源，通过本地认证回环接口服务 macOS 与远程端 | 彻底杜绝多端解析口径不一致、假转圈（卡住的 Running）、状态漂移 |
| **跨 Agent 互操作** | 内置 `adeck +ctl` 本地 CLI 与 Hook 服务，支持 **Agent 发现、发消息等待回复、中断、审批决策、拉起子会话、修改全局设置、诊断修复 Hooks** | 多个 Agent 之间无法互相协调，排障 CLI Hook 配置困难 |
| **全局可见与秒级审批** | 顶部刘海/菜单栏 **AdeckHUD**（灵动岛 + 品牌小宠物动画 + 一键审批）、标题栏双段状态胶囊（Keep Awake + 额度% + 内存） | 多项目并行跑 Agent 时错过审批/提问，或者不清楚当前 Token 额度与内存占用 |
| **全端远程与零知识安全** | **iOS App** 与 **Web 控制台** 均支持 **WebRTC P2P + 专属不透明 Splice 中继**，全程 **Adeck E2EE v2**（双 DH + AES-256-GCM + TOFU 指纹校验），支持 **自托管 `adeck-gateway --standalone`** | 离开电脑无法审批/看进度，传统云中继存在明文泄露与中间人风险 |

### 全景系统架构

```mermaid
flowchart LR
    subgraph Clients["多端交互层"]
        MAC["macOS Adeck.app<br/>(Ghostty Metal + Winc + SwiftUI)"]
        IOS["iOS AdeckMobile<br/>(SwiftUI + WebRTC + xterm.js)"]
        WEB["Web Console /console<br/>(React + xterm.js + TS)"]
        IM["Bot 渠道<br/>(飞书 / 微信 Claw / Webhook)"]
    end

    subgraph LocalCore["本地唯一协议与编排核心"]
        DAEMON["AdeckDaemon (Rust)<br/>adeck-agent-core + SQLite FTS5<br/>Session / Transcript / Checklist / Cron"]
        CLIS["CLI Agent 集群<br/>Claude · Codex · Cursor · Trae<br/>Antigravity · Gemini · OpenCode + 12"]
        SSH["SSH Inject 2.0<br/>单隧道复用 Hooks 与审批"]
    end

    subgraph Cloud["零知识信令与中继层 (可选自托管)"]
        GW["adeck-gateway (Rust)<br/>信令 · 不透明 Splice 中继"]
        SRV["Adeck Cloud Server<br/>OAuth / 会话吊销 / AI Vault 同步"]
    end

    MAC <-->|"127.0.0.1 认证回环<br/>/v1/agent-core/* · /v1/webrtc/peer"| DAEMON
    DAEMON <-->|"Hook / Stream / PTY"| CLIS
    DAEMON <-->|"-R 反向 Unix Socket"| SSH
    MAC <-->|"E2EE v2 (P2P / Splice)<br/>device_e2ee_v2"| GW
    DAEMON <-->|"E2EE v2"| GW
    GW <-->|"密文透传 (零知识)"| IOS
    GW <-->|"密文透传 (零知识)"| WEB
    DAEMON <--> IM
    MAC -.->|"可选增量同步 (脱敏)"| SRV
    DAEMON -.->|"可选增量同步 (脱敏)"| SRV
```

### 图 1 · Adeck 桌面主工作台全景

> [!TIP]
> **待补真实截图：`docs/assets/guide/01-hero-workspace.png`**  
> 建议展示：左侧项目分组与竖排 Tab 栏（含运行中/待审批徽章）、中间 Ghostty 终端、右侧 Agent 会话详情栏与底部 Composer、顶部标题栏双段状态胶囊。建议分辨率：`2560 × 1600`（深色模式最佳）。

---

## 二、 Ghostty 终端内核的 Agent 场景深度增强

Adeck 保留了 Ghostty 原生的 **Metal GPU 渲染管线** 与极低输入延迟，同时直接深入 Zig 内核（`Desktop/Vendor/ghostty/src/`）和 Swift 宿主层（`Desktop/Mac/Sources/Features/Terminal/`），针对 AI Agent 场景做了大量原生增强：

### 2.1 智能表格引擎：有边框与无边框（AGY）

CLI Agent 最爱输出宽表格（对比矩阵、测试结果、文件清单），普通终端复制后总是满屏竖线和错位换行。Adeck 在 Ghostty 内核实现了统一表格引擎 **`Desktop/Vendor/ghostty/src/terminal/table.zig`**（单一事实源，同时覆盖全边框 ASCII/Unicode 表格与 Antigravity 常见的无边框/内线分隔表格，甚至支持跨 Scrollback 滚动边界和自动折行单元格）：

- **双击单元格**：精准选中逻辑单元格（点击内边距、词间空格或折行空白处同样生效），**不自动污染剪贴板**；按 `⌘C` 复制重排后的干净文本。
- **三击整表**：一键选中完整表格块（含表头、跨页行与对齐分隔线），按 `⌘C` 直接获得标准 **GFM Markdown** 表格。
- **右键上下文菜单**：内置 **Copy Table Cell**、**Copy Table as Markdown**、**Copy Table as TSV** 与 **Select Table**。
- **底层 C ABI**：导出 `ghostty_surface_has_table` / `ghostty_surface_select_table` / `ghostty_surface_read_cell` / `ghostty_surface_read_table` 供宿主层无损调用。

### 图 2 · Ghostty 终端表格识别与右键复制

> [!TIP]
> **待补真实截图：`docs/assets/guide/02-ghostty-table-selection.png`**  
> 建议展示：终端内显示一份 Agent 输出的表格，选中单个单元格或整表，同时打开右键菜单露出 `Copy Table Cell` / `Copy Table as Markdown` / `Copy Table as TSV`。

### 2.2 可点击附件芯片 & 粘贴图片缩略图

在终端里拖入/粘贴图片或查看 Agent 收发的图片、视频、音频、PDF 时：

- **粘贴标记识别**：内核识别 `/adeck-pasted-images/` 标记，宿主层在输入框和对话气泡中将其还原为清晰缩略图，而非一串冗长的临时文件路径。
- **附件芯片点击预览**（`TerminalAttachmentClickSupport.swift`）：直接解析终端视口中渲染的芯片文本（如 `▸ 📎 1 media attached (file, 774 KB, image/png)` 或 `1 image(s) (64 KB)`），点击即可就地打开**毛玻璃灯箱**预览图片/多图翻页/缩放/标注，无需手动 `open` 文件路径。
- **高保真富媒体剪贴板**（`AdeckImageClipboard`）：支持复制单张图片（同时写入 `public.png` 与 `public.tiff`），也支持**整条消息图文同拷**（写入 `dev.adeck.prompt-bundle` 供 Adeck 内无损回贴、`.rtfd` 供原生富文本 App、内联 PNG 的 `.html` 供网页编辑器、纯文本兜底）。

### 图 3 · 终端附件芯片点击预览与图片粘贴

> [!TIP]
> **待补真实截图：`docs/assets/guide/03-ghostty-attachment-chips.png`**  
> 建议展示：终端里带有 `📎` 附件芯片的行，以及点击后浮出的就地图片预览或输入框图片缩略图。

### 2.3 语义 Agent 事件分类与 OSC 协议扩展

- **内核级语义分类器**（`Desktop/Vendor/ghostty/src/agent/Classifier.zig`）：零内存分配运行在 Ghostty 核心中，双层解析：
  1. 结构化协议：`agent-tty:event=needs_confirmation;agent=claude;project=myrepo`；
  2. 启发式兜底：识别普通 OSC 9 / OSC 777 通知内容，自动归类为 `needs_confirmation`（阻塞审批/提问）、`turn_complete`（本轮完成）、`info` 或 `unknown`。
- **OSC 133 语义提示符 & 命令块跳转**：导出 `ghostty_surface_is_waiting_for_input`、`ghostty_surface_is_at_empty_prompt`、`ghostty_surface_command_blocks`、`ghostty_surface_jump_to_block`，让侧栏、自动恢复与 `adeck +ctl` 能准确判断“终端是否空闲可输入命令”以及快速跳转历史命令块。
- **OSC 7501 程序状态协议**：解析程序上报的实时运行态，并自动隐藏合成前缀，避免终端输出脏字符。

### 2.4 内存/GPU 治理、后台休眠与升级无缝恢复

并发开十几个 Agent Tab 是常态，Adeck 在终端层做了极其克制的资源治理：

- **统一指标口径的 Tab 悬停详情卡**（`TabHoverDetailCard.swift` + `TabResourceMonitor.swift`）：悬停左侧 Tab 1 秒显示 Agent 品牌/当前工具、分屏标题、远端 `@host`、**与全局监控完全一致口径**的 CPU%、物理内存、GPU 缓冲与 Scrollback 缓冲占用，以及休眠回收状态。
- **8 重安全策略的后台休眠**（`AgentHibernationController.swift`）：空闲超过阈值（默认 30 分钟，范围 5–1440 分钟，也可手动休眠）的后台 Tab，必须同时通过**可恢复、非当前可见、无活跃轮次、无活跃子 Agent、无移动端接管、无未结算 Daemon 派发**等 8 道门禁才会休眠释放 GPU/渲染缓冲；切回时自动唤醒续聊。
- **严格的自动恢复边界**（`docs/session-restore-and-agent-auto-resume.md`）：**仅在应用升级重启（Sparkle / 本地 Release 升级）和显式唤醒休眠 Tab 时**自动向终端注入 Agent `--resume` 命令（保留原启动参数与权限模式）；**普通关闭窗口、`⌘Q` 退出、崩溃重启、切换语言、Dock 重开**绝不会擅自拉起 Agent，避免误消耗额度或触发副作用。
- **渲染防白屏与 Tab 切换加速**：`release_render_targets` 按需释放隐藏渲染目标，内嵌工具 Tab 与终端切换保留已渲染表面，切换后自动保护键盘焦点不丢失；同时支持 **MRU 标签返回顺序**。
- **品牌色与主题同源**：中间对话区、右侧抽屉与 Winc 预览区均从当前终端主题（含 `light:…,dark:…` 双主题）自适应派生配色，所有高亮统一遵循 `AdeckHighlight` 清爽天青色（深色 `#47B8DB` / `#7AE0F5`，浅色 `#2485A8` / `#1B7B9E`）。

### 图 4 · 左侧竖排 Tab 栏悬停详情卡与资源监控

> [!TIP]
> **待补真实截图：`docs/assets/guide/04-ghostty-tab-hover-card.png`**  
> 建议展示：鼠标悬停在某个运行中或已休眠 Agent Tab 上弹出的毛玻璃详情卡，展示 Agent 名称、当前工具、目录、CPU/内存/GPU/Scrollback 指标。

### 2.5 远端增量 VT 流与实时光标同步

为支撑 iOS 与 Web 远程终端，Ghostty 内核新增了低带宽远端同步原语：

- `ghostty_surface_remote_snapshot` / `ghostty_surface_remote_delta`：全量快照 + 增量变更流，配合 `RemoteDirty` 跟踪**纯光标变化**。
- 结束同步输出（`?2026l`）前强制下发实时光标位置（`CUP`）、形状/闪烁（`DECSCUSR`）与显隐状态（`DECTCEM`），远程操作 TUI（如 Vim、Claude、Codex 交互界面）光标精准跟手。
- **去 C++ `WebRTC.framework` 轻量化**：macOS `Adeck.app` 将原始 WebRTC DataChannel 传输委托给 `adeck-daemon` 纯 Rust 引擎（回环 `/v1/webrtc/peer`），同时将 E2EE v2 主机私钥与加解密严格留在 `Adeck.app` 内。

### 2.6 Ghostty 增强能力对照表

| 增强能力 | 普通终端 | Adeck (Ghostty 增强) | 核心源码位置 |
| :--- | :---: | :---: | :--- |
| 有边框/无边框表格双击选单元格 & 三击复制 Markdown | ❌ | ✅ | `Desktop/Vendor/ghostty/src/terminal/table.zig` |
| 终端附件芯片点击就地灯箱预览 & 图片缩略图 | ❌ | ✅ | `TerminalAttachmentClickSupport.swift` |
| 零分配语义 Agent 事件分类（审批/完成/错误） | ❌ | ✅ | `Desktop/Vendor/ghostty/src/agent/Classifier.zig` |
| OSC 133 命令块跳转 & 空白提示符检测 | 🟡 部分 | ✅ | `Desktop/Vendor/ghostty/src/apprt/embedded.zig` |
| OSC 7501 程序状态协议解析与脏前缀隐藏 | ❌ | ✅ | `Desktop/Vendor/ghostty/src/terminal/osc.zig` |
| 单一事实源 Tab 悬停资源卡（CPU/Mem/GPU/Scrollback） | ❌ | ✅ | `TabHoverDetailCard.swift` |
| 8 条件安全后台休眠与按需唤醒续聊 | ❌ | ✅ | `AgentHibernationController.swift` |
| 升级重启保留启动参数/权限自动 `--resume` | ❌ | ✅ | `UpdateHandoverCoordinator.swift` |
| 增量 VT Delta + 实时光标同步远程流 | ❌ | ✅ | `Desktop/Vendor/ghostty/src/apprt/embedded.zig` |
| 右侧 Agent 抽屉 / 全页 Visual 模式双态切换 | ❌ | ✅ | `VisualAgentSessionSupport.swift` |

---

## 三、 Agent 全套核心能力：7 大主力 + 12+ 扩展 CLI

Adeck 采用 **“红线架构”**：**`AdeckDaemon`（`adeck-agent-core`）是唯一负责 Agent 会话发现、PID/`--resume` 反查、Transcript/Tool/Diff/Checklist/Token/Subagent/Turn 状态解析的底层核心**，macOS、iOS 与 Web 只消费标准化接口，彻底杜绝上层各自为政的解析补丁。

### 3.1 CLI Agent 支持矩阵

| 能力 | Claude | Codex | Cursor | TraeCli | Antigravity (`agy`) | Gemini | OpenCode |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| 品牌图标 & HUD 吉祥物动画 | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| 进程检测 & 自动 Hook 安装/修复 | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Transcript 轮次完成/中断判定（防假转圈） | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ | ❌ |
| 快速启动器 (`ALAgentCatalog`) | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| 会话 Resume（当前/新终端/Visual） | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| 会话 Fork（分支新对话） | ✅ | ✅ | ❌ | ✅ | ❌ | ❌ | ❌ |
| 启动参数 & 权限模式持久化/升级自动恢复 | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| 历史会话发现 & SQLite FTS 全文检索 | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| 多轮对话解析 & 工具调用卡片 | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| 用户图片附件缩略图 | ✅ | ✅ | ✅ | 🟡 仅 JSONL | ✅ | ❌ | ❌ |
| **实时任务清单 Dock（含青色扫光动效）** | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| 代码 Diff 提取 & 行内统计 | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Token 用量解析 & 仪表盘统计 | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| 子 Agent 树 & FSEvents 实时监听 | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ | ❌ |
| Composer 实时切换模型 | ✅ 目录 | ✅ 目录 | 🟡 `/model` | ✅ 目录 | 🟡 `/model` | ❌ | ❌ |
| Composer 推理强度（Reasoning Effort） | ✅ | ✅ | ❌ | ✅ | ❌ | ❌ | ❌ |
| Composer 权限 / Plan 模式切换 | ✅ | ✅ | ❌ | ✅ | ❌ | ❌ | ❌ |
| Skill 自动补全前缀 | `/` | `$` | `/` | `/` | `/` | ❌ | ❌ |
| 内置 Slash 命令菜单（macOS / iOS） | 🟡 Mac✅ | 🟡 Mac✅ | 🟡 通用 | 🟡 Mac✅ | ✅ 全量 | 🟡 通用 | 🟡 通用 |
| 远程移动控制 & AdeckDaemon 编排 | ✅ | ✅ | ✅ | ✅ | ✅ | 🟡 纯文本无resume | ✅ |
| `RuntimeHome` 凭据隔离投影 | ✅ | ✅ | ✅ | ✅ | 🟡 默认凭据 | ✅ | ✅ |

> **Tier 1 扩展支持（自动 Hook/插件 + 实时事件归一化 + `+ctl hooks status/repair`）：**  
> Windsurf (Cascade)、Amp、Auggie、Goose、Crush、GitHub Copilot CLI、Factory Droid、Kiro CLI、Qwen Code、Kimi Code、Pi / Oh My Pi、Hermes；另含 **Aider**、**Xcode** 进程检测与 **Cline** 手动 Hook，以及 `cli-adapters.toml` 中的 `codebuddy` / `qoder` 无头契约。

#### 3.1.1 无头 / Coordinator 调用契约与输出格式

| Agent | 提示词传递模式 | Coordinator 输出格式 | 无头 Resume 语法 | `RuntimeHome` 环境变量 |
| :--- | :--- | :--- | :--- | :--- |
| **Claude Code** (`claude`) | `positional`（`-- <prompt>`） | `claude_json` | `--resume <id>` | `CLAUDE_CONFIG_DIR` |
| **Codex** (`codex`) | `positional`（`-- <prompt>`） | `codex_jsonl` | `exec [opts] resume <id>` | `CODEX_HOME` |
| **Cursor** (`cursor-agent`) | `positional`（`-- <prompt>` + `--trust`） | `cursor_stream_json` | `--resume <id>` | `CURSOR_CONFIG_DIR` |
| **TraeCli** (`traecli` / `traex`) | `positional`（`-- <prompt>`） | `codex_jsonl` | `exec [opts] resume <id>` | `TRAE_HOME` |
| **Antigravity** (`agy`) | `flag_equals`（`-p=<prompt>`） | `antigravity_json` | `--resume <id>` | `AGY_HOME` |
| **OpenCode** (`opencode`) | `positional`（`-- <prompt>`） | `opencode_jsonl` | `--session <id>` | `XDG_CONFIG_HOME` |
| **Gemini CLI** (`gemini`) | `flag`（`-p <prompt>`） | `gemini_stream_json` | 不支持 | `GEMINI_CLI_HOME` |
| **Copilot / Hermes / CodeBuddy / Qoder** | `flag`（`-p <prompt>`） | `plain_text` | 不支持 | `COPILOT_HOME` / `HERMES_HOME` / `CODEBUDDY_CONFIG_DIR` / `QODER_CONFIG_DIR` |

### 3.2 Visual 双模会话 & 流式阅读体验

- **一键新建可视化会话**（`VisualAgentCreationView.swift`）：自动按历史 Agent 会话数量排序推荐工作目录，直观选择 Agent、模型、权限模式、工作区后即可开聊。
- **全页 Visual / Terminal 一键切换**：既能像 Codex Desktop 一样沉浸式阅读 Markdown、代码块、工具输出与代码 Diff，也能随时切回原始 Ghostty 终端执行按键交互。
- **平滑渐进式流式展现**（`AgentResponseStreamRevealController.swift`）：长回复平滑输出，避免整段跳变闪烁。
- **会话身份去歧义**（`AgentSessionTitleStore`）：按“自定义标题 > 会话标题 > 标签标题 > 最近提问摘要”展示，自动过滤 `cd -- /path && agy ...` 这类无意义启动指令。

### 图 5 · 全页 Visual Agent 会话模式

> [!TIP]
> **待补真实截图：`docs/assets/guide/06-agent-visual-session.png`**  
> 建议展示：打开全页 Visual Agent 模式，包含对话气泡、折叠的工具调用卡片、Markdown 回复与顶部 `Visual / Terminal` 切换按钮。

### 3.3 Composer 专业输入体验（macOS & iOS 同源）

- **零等待乐观发送**（Optimistic Send）：提交瞬间清空输入框并在第 0 帧上屏用户气泡，后台按会话 FIFO 串行投递与幂等对账；失败时安全提示并保留新输入草稿，绝不覆盖用户正在打的字。
- **排队 & 强插（Steer）**：Agent 忙碌时 `Enter` 自动进入后续队列并在空闲时自动冲刷；`⌘↩` / **Steer** 可立即强插指令。
- **统一实时任务清单 Dock**（`AgentSessionChecklistView.swift`）：在 `adeck-agent-core/src/checklist.rs` 统一归约各家 CLI 的 `update_steps`、`TodoWrite`、`TaskCreate/Update`、`update_plan`、`write_todos`、`todowrite`（含 OpenCode SQLite `todo` 表与 Antigravity 截断日志恢复），在 Composer 上方置顶展示可折叠清单条；进行中显示青色扫光脉冲动效，完成后自动折叠，支持右键复制单步或导出 Markdown 清单。
- **上下文窗口占用环**（`AgentContextRingView.swift`）：实时展示 `lastTurnInputTokens / contextWindowLimit` 占比、本会话 Token 明细、一键复制摘要及按能力门禁的 `/compact` 压缩命令。
- **多附件 & Pin 标注**：支持多图/多文件拖拽、`⌘V` 粘贴截图（iOS 支持多图相册与拍照）、**ImagePinAnnotator** 在图片上打点/框选标注再发给 Agent。
- **`@` / `/` / `$` 内联补全**：支持工作区文件（`@`）、内置 Slash 命令（`/`，如 Antigravity 的 `/grill-me`、`/goal`、`/effort`、`/boost`、`/teamwork`、`/swarm`、`/fork`、`/rewind`、`/diff` 等）与 Skill（`/` 或 `$`）模糊排序补全。
- **输入历史 & 草稿持久化**：`↑` / `↓` 回溯历史提示词，每个会话独立保留未发送草稿，IME 中文组合输入安全无误触。

### 图 6 · Composer 置顶任务清单、上下文环与补全特写

> [!TIP]
> **待补真实截图：`docs/assets/guide/07-agent-checklist-context-ring.png`**  
> 建议展示：底部 Composer 上方置顶展开的实时任务清单（最好带进行中青色扫光项），下方可见模型/推理强度/权限选择、上下文环形仪表和 `@` 或 `/` 补全浮层。

### 3.4 交互式审批/提问卡片 & 就地图片灯箱

- **实时 TUI 提问解析**（`AgentTerminalPromptParser` + `AgentQuestionToolParser`）：精确识别 Antigravity `ask_question`、Claude `AskUserQuestion`、多行选项、多选复选框、Prev/Next/Review/Skip 以及行内自定义输入（write-in），在可视化界面与等待状态行直接作答。
- **就地毛玻璃图片灯箱**（`ConversationImageLightboxOverlay.swift` / `MobileImageLightboxOverlay.swift`）：点击会话/Composer 中的位图不跳转新标签页，直接浮出毛玻璃灯箱，支持多图胶片条 `←`/`→` 切换、双击/双指缩放拖拽、`⌘C` 复制图片、一键跳转标注或升级为独立标签页，分层 `Esc` 关闭后准确恢复焦点。

### 图 7 · 交互式提问卡片与就地毛玻璃图片灯箱

> [!TIP]
> **待补真实截图：`docs/assets/guide/08-agent-interactive-prompt-lightbox.png`**  
> 建议展示：一张 `ask_question` / 权限审批卡片，或者会话内打开的毛玻璃图片灯箱（带胶片缩略图条与标注/复制工具栏）。

### 3.5 历史会话、子 Agent 树与 Resume / Fork

- **SQLite 索引秒开 & 全文检索**：本地 `index.sqlite` + 跨会话全文搜索，自动过滤空会话；搜索框防后台 Tick 抖动与闪烁。
- **Bot 执行记录与 Agent 历史会话严格隔离**（`.agents/rules/bot-execution-history-isolation.md`）：AdeckDaemon Bot（Coordinator 轮次与 Worker Dispatch）产生的底层 CLI 执行记录仅归属于专属 Bots 视图与 Bot Token 用量统计，全端（AdeckDaemon 源头、macOS 右侧「History Session」/ 独立历史窗口 / 常用目录排行、iOS 历史列表与恢复弹窗、远端 SSH 扫描）统一过滤，避免污染交互式 Agent 历史列表，同时不影响普通用户仓库（含名称包含 `bot` 的项目）。
- **保留启动参数的 Resume 与 Fork**：`AgentSessionLaunchProfileStore` 将 `--model`、bypass/sandbox/plan 等权限参数持久化到 `state.sqlite`；历史会话支持在**当前终端 / 新终端 / Visual 模式** Resume 或 Fork，活跃会话自动隐藏破坏性的 Resume/Delete 并提供 **View in Terminal**。
- **子 Agent 树与 FSEvents 监听**（`AgentSubagentSupport.swift`）：实时统计活跃子 Agent 数量，展开查看子 Agent 完整 Transcript，且支持在任意端一键导出对话为 Markdown。
- **Hooks 一键诊断与修复**：运行 `adeck +ctl hooks status` 可检测所有 CLI 版本、Hook 状态、最近事件时间与策略冲突（如 `disableAllHooks`、`hooks = false`、损坏 JSON），`adeck +ctl hooks repair` 自动修复。

### 图 8 · Agent 历史会话检索、子 Agent 树与右键菜单

> [!TIP]
> **待补真实截图：`docs/assets/guide/11-agent-history-subagents.png`**  
> 建议展示：右侧或历史面板中的会话列表（含子 Agent 树节点），右键弹出 `Resume` / `Fork Session` / `Copy Resume Command` / `Export as Markdown…` 菜单。

---

## 四、 桌面端效率套件：HUD、Winc、Launcher 与状态胶囊

### 4.1 AdeckHUD（刘海灵动岛 / 菜单栏）

- 在 Mac 刘海区或菜单栏提供低干扰悬浮面板，内置**品牌图标与小宠物动画**（`MascotView.swift`），按 `idle` / `running` / `waitingApproval` / `waitingQuestion` / `errored` 状态实时切换。
- 支持**一键允许 / 拒绝 / 回答审批**、点击直达对应终端 Tab、8-bit 提示音效，以及 SSH 远端会话 Hook 转发状态汇总。

### 图 9 · 顶部刘海灵动岛 / AdeckHUD 面板

> [!TIP]
> **待补真实截图：`docs/assets/guide/09-agent-hud-notch.png`**  
> 建议展示：展开后的刘海/菜单栏 AdeckHUD 面板，可见多个 Agent 的实时状态、品牌小宠物与审批按钮。

### 4.2 内嵌 Winc 引擎：代码、Diff、三方合并与 Markdown

macOS 端所有代码编辑、文件预览、Git Diff、三方冲突合并与多块 Markdown 均统一使用内嵌 Rust **Winc 引擎**（`App/winc-embed`）：

- **Diff 审阅窗口**（`DiffReviewWindow.swift`）：并排/行内语法高亮 Diff、图片 Diff 对比、支持 **行内审阅批注**（`DiffReviewAnnotations.swift`）并按当前文件/全量作用域一键发送到目标 Agent。
- **三方 Git 冲突合并器**（`GitConflictResolverWindow.swift`）：原生 Winc 三栏合并视图（`ours` / `base` / `theirs`），告别手改 `<<<<<<<` 冲突标记。
- **Git 提交历史与分支选择器**：`GitLogWindow.swift`、`WincBranchPicker.swift`、`WincGitChangesView.swift` 构成轻量但完整的 Git 闭环，支持 **Sub Projects（子项目）** 工作区挂载与 `.adeck/sub_projects.conf` 同步刷新。
- **富媒体文件预览**：支持代码、Markdown、HTML/SVG、PDF、音视频与图片预览，所有图片/SVG 预览均支持 `⌘C` 复制。

### 图 10 · 内嵌 Winc Diff 审阅与三方冲突合并

> [!TIP]
> **待补真实截图：`docs/assets/guide/05-ghostty-winc-diff-merge.png`**  
> 建议展示：打开的 Diff 审阅窗口（含语法高亮与行内批注）或三方 Git 冲突合并窗口，最好与当前终端主题和谐联动。

### 4.3 标题栏全局状态胶囊 & Token 用量仪表盘

- **双段状态胶囊**（`GlobalStatusTitlebarCapsule.swift`）：固定在主窗口右上角：`[☕ Keep Awake | 额度% · 内存]`。
  - 左段：一键切换防休眠菜单（Keep Awake）；
  - 右段：汇总 **Cursor / Codex / Claude / Antigravity** 实时套餐额度百分比与全局物理内存占用（点击展开全局资源与额度详情面板）。
- **Token 用量仪表盘**（`TokenUsageDashboard.swift`）：聚合本地会话与逐轮时间戳 Token 数据（Input / Cached / Output / Model），按 Agent、模型与时间维度分析成本与消耗趋势。

### 图 11 · Token 用量仪表盘与标题栏全局状态胶囊

> [!TIP]
> **待补真实截图：`docs/assets/guide/10-agent-token-dashboard.png`**  
> 建议展示：Token 用量仪表盘窗口，同时在截图右上角带出双段状态胶囊（Keep Awake + 额度% + 内存）。

### 4.4 AgenticLauncher 全局启动器

- 默认全局热键 `Cmd+Opt+Space` 呼出（支持自定义与冲突检测），集成了：
  - **Ask AI 多模型流式问答**（直接驱动本地 CLI Agent，会话同步进 AdeckHUD）；
  - **剪贴板历史监控**与**文本片段展开（Snippet Expander）**；
  - **活跃会话跳转**、**目录历史**、**计算器**与 **Skill 目录检索**；
  - 支持配置导出/备份，且 Debug 构建默认不抢占 Release 全局热键。

---

## 五、 AdeckDaemon、Bots、Channels 与 Adeck Cloud

> [!IMPORTANT]
> **Bots / AdeckDaemon** 与 **Adeck Cloud（原 Personal AI Vault）** 已完成端到端实现，目前默认关闭并位于 **Settings → System → Experimental Features** 下按需开启。

### 5.1 AdeckDaemon：~4.6 MB 纯 Rust 无头编排引擎

- **单二进制部署**：Rust + 内置 SQLite WAL + `rustls`（无 OpenSSL 依赖），无浏览器 UI，静态交叉编译为 Linux `x86_64` / `aarch64` musl 单文件（约 5.8–6.5 MB），可通过 `launchd` / `systemd --user` 常驻后台。
- **四维会话隔离**：
  1. 逻辑 `SessionKey` 路由（`mac:*`、`feishu:*:root:*`、`wechat:*`、`cron:*`）；
  2. 每会话独立 `RuntimeHome`（安全投影只读凭据/配置/Rules/Skills，到期自动 TTL GC）；
  3. 自动 Git `worktree` 隔离（`auto | always | never`）并采集 `git diff --stat`；
  4. 每次派发签发短生命周期 Bearer Lease 与只读 `turn-context.json`。
- **SSH Inject 2.0**：复用系统 OpenSSH `ControlMaster`、`~/.ssh/config`、`ProxyJump`，在单条 `-R` 反向 Unix Socket 隧道上复用 **11+ 种 CLI Hook 事件、阻塞审批/提问、心跳探测与 Worker 契约**；支持 **Scoped**（零污染全局远端配置）与 **Host-Wide**（被动观察手动运行）双模式及无残留卸载。
- **弹性监督**：支持 `headless` 与 `tmux` 双执行面（远端无 `tmux` 自动降级），启动清理僵尸进程，30 秒 Watchdog 巡检，支持一键统一停止整个进程组（`stop_session_execution`）。

### 5.2 Bots、IM 渠道、长期记忆与 Cron v2

- **多角色逻辑 Agent（Bots）**：由声明式配置文件 `AdeckDaemon/assets/default-bots.json`（支持 `~/.adeck/daemon/default-bots.json` 或 `ADECK_DAEMON_DEFAULT_BOTS_CONFIG` 热覆盖）驱动，默认仅预置 `assistant` 与 `coder`；`assistant` 默认挂载结构化 `delegation_rules` 规则将编码任务路由给 `coder`（支持在设置页、API 与 CLI 中可视化增删改和开关），启动时按配置策略与用户本地已安装/已配置的 CLI 及模型目录自动为两者分配差异化模型与推理强度，并支持自定义人设、默认模型、工作区与权限模式（实时热更新，立即重算阻塞审批）。
- **IM 渠道直连**：
  - **飞书 CLI（`lark-cli`）**：话题级会话隔离、`OnIt`/`DONE` 表情回执与主动线程通知；
  - **微信 Claw（iLink）**：扫码绑定、长轮询与主动审批/完成推送；
  - **Webhook**：支持任意告警或工作流推送与统一 `bot send` 出站接口。
- **长期记忆与跨会话检索**：本地 SQLite FTS5（`memories_fts` + `messages_fts`，带 CJK 兜底），自动召回注入 Coordinator 轮次。
- **Cron v2 定时任务**：标准 5 段 cron 表达式、时区、固定间隔、一次性 `run_at` 提醒、重试历史 `cron_runs`，任务结果自动投递飞书/微信/Webhook；直接绑定 Bot 并动态继承其默认引擎/工作区。

### 5.3 支持的 Channels 与能力矩阵

`AdeckDaemon` 通过统一的 `ChannelRuntime` 管理所有外部渠道，并为聊天类 Bot 渠道共享一套 `BotCommand` 斜杠指令（`/help`、`/status`、`/targets`、`/new`、`/sessions`、`/switch`、`/resolve` / `/answer`、`/confirm` / `/approve` / `/allow`、`/cancel` / `/stop` / `/deny`、`/continue` / `/resume`）：

| Channel | 类型 / `ChannelKind` | 入站对话 | 会话隔离 | 主动推送 / Cron 投递 | 审批交互 | 特色能力 |
| :--- | :--- | :---: | :---: | :---: | :---: | :--- |
| **macOS 桌面端** | `mac_client` | ✅ | ✅ | ✅ | ✅ | `~/.adeck/daemon/control.sock` (`0600`) 本地直连，完整 Visual 会话、定时任务与配置管理 |
| **iOS App / Web `/console`** | E2EE v2 (`device_e2ee_v2`) | ✅ | ✅ | ✅ | ✅ | WebRTC P2P + 零知识不透明 Splice 中继，兼顾远程终端、Agent Threads、Bots 与文件浏览 |
| **飞书 / Lark CLI** | `feishu_cli`（`lark-cli`） | ✅ | ✅ 话题级 | ✅ | ✅ | 群聊 `@mention` 与广播过滤、`feishu:*:root:*` 话题隔离、`OnIt`/`DONE` 表情回执、卡片摘要与可折叠步骤面板 |
| **微信 Claw** | `wechat_claw`（iLink） | ✅ | ✅ | ✅ | ✅ | 二维码扫码绑定与状态轮询、长轮询入站接收、`wechat:*` 隔离、主动审批/完成推送 |
| **Webhook（出站）** | `webhook` | ❌（规划入站） | — | ✅ | ❌ | 通用 HTTP POST 出站告警、`bot send` 与 Cron v2 结果投递 |
| **本地 CLI** | `cli` | ✅ | ✅ | — | ✅ | `adeck-daemon session ask` / `bot send`、`adeck +ctl daemon send` 脚本化调度 |

### 5.4 对标 Orca（`stablyai/orca`）的 Channel 生态与扩展路线图

以下整理自 Orca 官方文档（`orca.dev`）及其公开仓库资料，用于指导 Adeck 后续 Channel 扩展（明确区分**已实现**与**规划中**）：

| Channel / 连接器 | Orca 支持情况 | Adeck 当前状态 | 典型能力与场景 | Adeck 建议优先级 |
| :--- | :--- | :--- | :--- | :---: |
| **飞书 / Lark** | 文档/仓库覆盖 | ✅ **已支持**（`feishu_cli`） | 群 `@mention`、话题级会话隔离、`OnIt`/`DONE` 回执、折叠步骤卡片 | 已落地 |
| **微信 Claw** | 未见原生 | ✅ **已支持**（`wechat_claw`） | 扫码绑定、长轮询对话、审批/完成主动推送 | 已落地 |
| **原生 iOS / Web 遥控** | —（偏第三方 IM） | ✅ **已支持**（E2EE v2） | 零知识加密直连终端、Agent Threads、Bots 与文件预览 | 已落地 |
| **Outbound Webhook** | 支持 | ✅ **已支持**（`webhook`） | 通用 HTTP 出站推送与 Cron v2 投递 | 已落地 |
| **Inbound Webhook** | 原生支持（触发器） | ⬜ 规划中 | 外部 CI / 监控 / 脚本带签名 POST 触发 Bot 自动任务 | **P0** |
| **GitHub** | 原生支持 | ⬜ 规划中 | PR / Issue `@mention` 交互、Review 评论跟进、监听 CI 失败自动修复 | **P0** |
| **Telegram** | 原生支持 | ⬜ 规划中 | 私聊与群组 `@mention`，Bot API 长轮询，架构与现有 `wechat_claw` 高度同源 | **P1** |
| **Slack** | 原生支持（经 Orca Cloud） | ⬜ 规划中 | 频道 `@bot-name` 与私聊派单、排查 Bug、人工介入通知 | **P1** |
| **Discord** | 原生支持 | ⬜ 规划中 | 频道 `@mention` 与私聊互动，适合开源社区与个人团队 | **P1** |
| **Linear** | 原生支持 | ⬜ 规划中 | Issue `@mention` 或 `bot:<handle>` 标签自动领单、建分支并提 PR | **P2** |
| **Google Workspace** | 原生支持（触发器/数据源） | ⬜ 规划中 | Gmail / Calendar / Drive / Docs / Sheets 事件驱动自动化（或经 MCP 接入） | **P2** |
| **Microsoft Teams / WhatsApp** | 生态/社区或 Webhook 承接 | ⬜ 规划中 | 企业协同与海外私聊补齐（含国内可选的**钉钉 / 企业微信**） | **P2** |

### 5.5 Adeck Cloud 跨设备资产增量同步

- **7 张用户隔离数据表**：同步 **个人记忆（Memories）**、**Bot 画像（Agents）**、**可移植配置（Rules/Skills/MCP/Targets/Channels/Cron）** 与 **归档会话（Sessions/Messages）**。
- **游标增量同步 + 白名单控制**：`POST /api/vault/sync` 支持 LWW 冲突解决、软删除墓碑与全局检索；用户可自由勾选上传类别，**未勾选类别严格留存本地绝不上传**，且服务端强制执行 `<redacted>` 敏感字段脱敏（覆盖 `token`、`api_key`、`secret`、`password`、`private_key` 等）。

### 图 12 · Bots 对话、定时任务与 Adeck Cloud 资产视图

> [!TIP]
> **待补真实截图：`docs/assets/guide/12-bots-daemon-vault.png`**  
> 建议展示：Bots 工作窗口中的多角色对话/定时任务页面，或 Adeck Cloud 个人记忆审批与上传类别白名单设置界面。

---

## 六、 移动端 iOS App：随时随地掌上调度

`Mobile/iOS/`（SwiftUI，iOS 18.0+）基于 **WebRTC P2P + E2EE Splice 中继 + WebGL `xterm.js`** 与 Rust **`AdeckRemoteCore`** 构建，让你离开电脑也能完整操控 Mac 上的所有 Agent、Bot 与终端。

- **Codex 风格移动工作台**：按项目分组展示在线 Mac 与实时 Agent Threads，支持全局切换主机与自定义设备备注。
- **与桌面端同源的 Composer 体验**：
  - 即时乐观发送、忙碌排队/Steer、中断/关闭（关闭需显式确认，绝不会把断开连接或返回列表误当关闭终端）；
  - **置顶实时任务清单卡片**（`RemoteAgentChecklistCard`，带青色扫光动效）；
  - `@` / `/` / `$` 内联自动补全、多图相册/拍照上传、**Pin 图片标注**（`ImagePinAnnotatorView.swift`）、**快捷指令 & 语音听写**（`MobileQuickCommandsAndDictation.swift`）；
  - 就地毛玻璃图片灯箱（`MobileImageLightboxOverlay.swift`，支持双指缩放、下滑关闭、保存/复制图像）。
- **富文本对话与审批**：完整渲染工具调用卡片、代码 Diff、Markdown（`RichMarkdownView.swift`）以及权限审批/提问卡片。
- **远程 Bots 对话**：`BotChatSheet.swift` 支持多会话历史、置顶/重命名、流式回复与随时取消运行。
- **远程终端 & 远程文件浏览**：
  - `TerminalScreen.swift`（WebGL `xterm.js`）：实时光标同步、命令条、浮动方向键/粘滞修饰键、传输模式切换（`auto` 优先 P2P / `relay` 强制加密中继）；
  - `RemoteFilesView.swift`：分页浏览远程 Mac 目录、代码/Markdown/图片/PDF 预览。
- **E2EE 安全可视与 Standalone 模式**：全界面统一展示 **锁 + `E2EE` 徽章**（`MobileE2EEBadge.swift`），点击可检视协议与 TOFU 主机指纹；登录页支持切换 **Adeck Cloud** 或自托管 **Standalone** 服务器。
- **一键真机部署**：提供 `Mobile/iOS/scripts/run-device.sh` 与双击版 `run-device.command`，支持隔离环境下的 iOS 构建与自动化验证。

### 图 13 · iOS 移动端 Agent 工作台与 E2EE 徽章

> [!TIP]
> **待补真实截图：`docs/assets/guide/13-ios-codex-workspace.png`**  
> 建议展示：iPhone 上打开某个运行中 Agent 会话的画面，包含任务清单卡片、代码 Diff/工具卡片、底部 Composer 与顶部 `E2EE` 锁徽章。

### 图 14 · iOS 移动端远程终端与文件预览

> [!TIP]
> **待补真实截图：`docs/assets/guide/14-ios-terminal-files.png`**  
> 建议展示：iOS 端远程终端（带粘滞修饰键与方向键栏）或远程 Mac 文件预览页面（可拼成左右双图）。

---

## 七、 Web 在线控制台（`/console`）：浏览器全功能遥控

**Adeck Cloud Web**（React + TypeScript + Vite，部署于 `https://api.adeck.dev/console`）实现了与 iOS 端对等的远程控制台，并整合了 **Adeck Cloud 资产管理台**：

| 功能模块 | 核心能力 |
| :--- | :--- |
| **Codex Workspace Shell** | 项目分组实时 Agent Threads、在线 Mac 状态切换、**`Cmd+K` 全局命令面板**、响应式移动端抽屉、深/浅/跟随系统主题、中英文双语 |
| **Live Agent Threads & Composer** | 单调时间线对账（已提交历史 + 实时 Hook 快照）、折叠工具组、**统一代码 Diff + “Comment on diff” 行内评论**、审批/提问卡片、`@`/`/`/`$` 补全、多图 JPEG Pin/框选标注、模型/推理/权限切换、队列、语音听写与**离线发送队列** |
| **Needs You 注意力收件箱** | 降噪聚合所有待审批/待回答问题与刚完成的长任务，一键定位处理 |
| **Bots 持久化对话** | 多会话历史（置顶/重命名/删除/新建）、`watch_bot` 实时流式回放、动作卡片与取消运行 |
| **Live Remote Terminals** | **xterm.js**（WebGL/Canvas + Unicode11 + Fit + WebLinks），走 WebRTC P2P (`adeck-terminal-v1`) + WSS 加密中继双路径，支持增量游标续接、粘滞修饰键、浮动 D-pad、视口自适应与光标跟随 |
| **远程 Mac 文件浏览器 & 媒体预览** | 分页浏览与快捷目录跳转，Markdown/HTML/SVG **预览/源码双视图**，语法高亮代码、缩放图片/PDF/音视频，**4 路流水线 WebRTC 下载 + 自适应 DEFLATE 解压** |
| **Adeck Cloud & 设备管理** | 个人记忆审批/CRUD、可移植配置资产、逻辑 Bot 管理、归档会话全局检索、OAuth 绑定管理与可撤销登录设备列表 |

### 图 15 · Web 在线控制台（`/console`）

> [!TIP]
> **待补真实截图：`docs/assets/guide/15-web-console-workspace.png`**  
> 建议展示：浏览器访问 `/console`，展示项目 Threads 列表、Diff 评论或 Needs You 收件箱以及远程 xterm.js 终端（含顶部 `E2EE` 状态标识）。

---

## 八、 安全架构：Adeck E2EE v2、TOFU 与零知识中继

Adeck 的安全设计遵循 **“中继永不见明文、密钥永不出主机、权限逐边界校验、会话可即时吊销”** 四大原则，并已在 **Rust（`adeck-protocol`）· Swift（macOS & iOS CryptoKit）· TypeScript（Web）· Python（Server）** 四端实现严格线缆兼容验证。

### 8.1 Adeck E2EE v2 握手与加密通信流程

```mermaid
sequenceDiagram
    autonumber
    participant C as 客户端 (iOS / Web)
    participant S as 信令 / 零知识中继 (adeck-gateway)
    participant H as 主机 (macOS Adeck / adeck-daemon)

    Note over H: 持久化静态 X25519 密钥对 (0600)<br/>注册 e2ee_public_key
    H->>S: hello
    S->>H: host_challenge (Curve25519 + HKDF + AES-GCM + HMAC)
    H->>S: host_challenge_ack (证明私钥持有)
    S->>H: welcome

    Note over C,H: 优先尝试 WebRTC P2P (DTLS/SCTP)<br/>失败/受限自动切换专属 Splice 中继 (/api/ws/relay/{conn_id})
    C->>S: connect_device / relay 请求
    S-->>C: 一次性 256-bit splice ticket
    S-->>H: 一次性 256-bit splice ticket
    Note over S: splice_ready 后进入零知识密文透传<br/>禁用控制通道明文 frame

    C->>H: clientEph (X25519 临时公钥)
    H->>C: hostEph (X25519 临时公钥)
    Note over C,H: 双 DH: X25519(clientEph, hostStatic) || X25519(clientEph, hostEph)<br/>canonical transcript hash + HKDF-SHA256<br/>派生双向 AES-256-GCM 密钥与 sessionId
    C->>H: e2ee_confirm (counter=0, 双向确认)
    H->>C: e2ee_confirmed (counter=0)
    Note over C: 仅确认成功后写入 TOFU 主机公钥指纹<br/>密钥不匹配立即拦截 host_key_mismatch，禁止降级
    C<<->>H: 业务密文帧 [12B IV][16B Tag][Ciphertext]<br/>单调 64-bit counter + 42B AAD（P2P 下原生 Binary 零 Base64 膨胀）
```

### 8.2 全链路安全防护矩阵

| 安全层级 | 核心机制 | 关键参数 / 不变量 |
| :--- | :--- | :--- |
| **主机身份证明** | 静态 X25519 密钥对（`0600`）+ 连接时私钥持有证明 | `adeck-relay-host-proof/v1`，挑战 TTL **15 秒**，防止伪冒主机 |
| **前向保密 & 抗 MITM** | **双 DH（Dual-DH）** + HKDF-SHA256 + 双向 `counter=0` 确认 | `X25519(cEph, hStatic) \|\| X25519(cEph, hEph)`；**禁止未加密 P2P 降级** |
| **帧级认证加密** | AES-256-GCM AEAD + 42 字节 AAD + 严格单调 64-bit 计数器 | 头部 `32B session_id + 1B dir + 1B kind + 8B counter`；连续解密失败 **5 次**即熔断 |
| **TOFU 指纹钉扎** | 按 `(serverOrigin, deviceId)` 持久化钉扎主机公钥 | 发生 `host_key_mismatch` **立即阻断**且**绝不回退**明文/旧 HTTP 接口，需用户显式确认轮换 |
| **零知识不透明中继** | 控制通道彻底禁用明文 `frame`（`plaintext_relay_disabled`）；`device_e2ee_v2` 主机不再经控制 WS 发送对话快照 | 单帧上限 **2 MiB**，单连接队列 **4 MiB**，进程总预算 **64 MiB**，慢消费者踢出（`4429`） |
| **认证与会话吊销** | 统一浏览器登录门户（**Google OAuth / GitHub OAuth / 密码**）；Opaque Token 仅存 **SHA-256 摘要**；Web 使用 `HttpOnly` + `SameSite=Lax` Cookie + **CSRF 校验** | 无过期长 Token 永不写入重定向 URL；本地凭据文件权限 `0700` 目录 / `0600` 文件；吊销或禁用立即断开 HTTP 与已建长连接 |
| **隐私与日志脱敏** | 禁止记录密码、Token、命令文本、剪贴板与终端输出；Vault 上传强制敏感键脱敏（`<redacted>`） | 可观测指标仅限 ID、传输状态、结果码、耗时与聚合字节数 |
| **破坏性操作隔离** | 断开/返回/退出登录均**不会关闭** Mac 终端；关闭终端需显式确认 + 幂等操作 ID | `Ctrl+C` 仅作为终端输入发送，永不等同于关闭会话 |
| **E2EE 状态透明化** | macOS、iOS、Web 所有加密通道界面强制展示 **锁 + `E2EE` 徽章** | 可点开查看协议与指纹；**绝不**将旧版非 E2EE HTTP 回退接口错误标示为 E2EE |
| **数据面越权防护** | 每一边界强制校验 `User -> LoginSession -> Mac 归属 -> Terminal ID` | 永不信任客户端上报的设备名或终端名；授权心跳失联立即暂停远程 I/O |

### 图 16 · E2EE v2 安全徽章、TOFU 指纹与设备管理

> [!TIP]
> **待补真实截图：`docs/assets/guide/16-security-e2ee-badge.png`**  
> 建议展示：点击 `E2EE` 锁徽章后的协议详情与主机指纹弹窗（macOS / iOS / Web 任一端），或“已登录设备 / 撤销会话”安全管理页（注意遮挡真实敏感 ID）。

---

## 九、 自动化控制（`adeck +ctl`）与自托管部署

### 9.1 `adeck +ctl` 本地控制 CLI

无需鼠标点击，脚本或其他 AI Agent 可直接通过 `adeck +ctl` 安全调度整个 Adeck 桌面：

| 分类 | 代表命令 | 用途 |
| :--- | :--- | :--- |
| **终端控制** | `list` / `details` / `read` / `new-tab` / `split` / `goto-tab` / `focus` / `send` / `run` / `close` | 枚举终端、读取屏幕/Scrollback、开标签/分屏、发送输入（`run`/`close` 会弹窗向用户请求审批） |
| **Agent 协作** | `agent list` / `agent read` / `agent send <target> [--wait] [--force]` / `agent launch` / `agent interrupt` / `agent close` / `agent resolve-prompt` / `agent sessions` / `agent catalog` | 发现并排运行的 Agent、同步/异步发消息交接、拉起助手 Tab、中断或审批 |
| **Daemon 编排** | `daemon status` / `daemon list` / `daemon read` / `daemon send [--wait]` / `daemon stop` | 读取与指挥 AdeckDaemon 会话与受监督子任务 |
| **全局配置** | `config list` / `get` / `set` / `reset` / `reload`（别名 `settings`） | 与 Settings 窗口完全一致的 `AdeckSettingsRegistry` 注册项，诚实标明生效时机（`instant` / `new_window` / `restart`） |
| **子项目管理** | `subproject list` / `add` / `remove` / `rename` | 读写 `.adeck/sub_projects.conf` 并实时刷新侧边栏、文件树与 Git 视图 |
| **Hooks 诊断** | `hooks status [--source <src>] [--json]` / `hooks repair` | 一键巡检 CLI 版本、Hook 状态与配置冲突，自动修复异常配置 |

### 9.2 自托管 E2EE 中继（`adeck-gateway --standalone`）

完全不想依赖官方云？Adeck 提供单二进制纯 Rust 的零知识中继网关，内置 SQLite（`gateway.db`），无需 Redis 或外部数据库：

```bash
# 方式一：源码构建
cd AdeckDaemon && cargo build --release -p adeck-gateway

# 方式二：Docker Compose 一键启动
docker compose -f AdeckDaemon/crates/adeck-gateway/docker-compose.yml up -d --build

# 启动后建议用 Caddy / Nginx 挂载 HTTPS，创建个人账号后关闭公开注册
./adeck-gateway --standalone --bind 127.0.0.1:5101 --data-dir ./adeck-gateway-data --allow-registration=false
```

随后在 macOS / iOS 登录界面切换为 **Standalone**，或在无头服务器运行：

```bash
adeck-daemon cloud login --server https://relay.example.com --username <user>
```

即可获得完全私有的 **E2EE v2 端到端加密远程控制链路**。

---

## 十、 真实截图补全清单

请将拍摄好的真实 PNG 截图按以下文件名放入 **`docs/assets/guide/`**，然后 **Markdown 文档与 [`adeck-feature-guide.html`](adeck-feature-guide.html) 都会自动展示真实图片**（HTML 版在文件存在时自动替换占位卡，缺失时保持美观的提示卡）。

| 编号 | 文件名 | 对应章节 | 推荐尺寸 | 状态 |
| :---: | :--- | :--- | :---: | :---: |
| 01 | `01-hero-workspace.png` | 一、主工作台全景 | `2560×1600` | ⬜ 待补 |
| 02 | `02-ghostty-table-selection.png` | 二、终端表格识别与复制 | `1800×1100` | ⬜ 待补 |
| 03 | `03-ghostty-attachment-chips.png` | 二、终端附件芯片预览 | `1800×1100` | ⬜ 待补 |
| 04 | `04-ghostty-tab-hover-card.png` | 二、Tab 悬停详情卡 | `900×700` | ⬜ 待补 |
| 05 | `05-ghostty-winc-diff-merge.png` | 四、Winc Diff / 三方合并 | `2200×1400` | ⬜ 待补 |
| 06 | `06-agent-visual-session.png` | 三、全页 Visual Agent 模式 | `2400×1500` | ⬜ 待补 |
| 07 | `07-agent-checklist-context-ring.png` | 三、任务清单 Dock 与上下文环 | `1800×900` | ⬜ 待补 |
| 08 | `08-agent-interactive-prompt-lightbox.png` | 三、提问卡片 / 图片灯箱 | `1800×1200` | ⬜ 待补 |
| 09 | `09-agent-hud-notch.png` | 四、刘海 / 菜单栏 AdeckHUD | `1200×700` | ⬜ 待补 |
| 10 | `10-agent-token-dashboard.png` | 四、Token 仪表盘与状态胶囊 | `2000×1300` | ⬜ 待补 |
| 11 | `11-agent-history-subagents.png` | 三、历史检索 / 子 Agent / 右键 | `1100×1400` | ⬜ 待补 |
| 12 | `12-bots-daemon-vault.png` | 五、Bots / 定时任务 / Cloud 资产 | `2200×1400` | ⬜ 待补 |
| 13 | `13-ios-codex-workspace.png` | 六、iOS Agent 工作台与 E2EE | `1170×2532` | ⬜ 待补 |
| 14 | `14-ios-terminal-files.png` | 六、iOS 远程终端 / 文件预览 | `1170×2532` | ⬜ 待补 |
| 15 | `15-web-console-workspace.png` | 七、Web 在线控制台 `/console` | `2560×1440` | ⬜ 待补 |
| 16 | `16-security-e2ee-badge.png` | 八、E2EE 徽章 / 指纹 / 设备管理 | `1400×1000` | ⬜ 待补 |

> 完整拍摄建议与隐私脱敏提醒见 [`docs/assets/guide/README.md`](assets/guide/README.md)。
