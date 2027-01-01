<p align="left">
  <a href="../../../README.md">← Adeck README</a> · <a href="../../../README.zh-CN.md">简体中文</a> · <a href="../../adeck-feature-guide.md">功能指南</a>
</p>

# Adeck 功能说明文档 · 真实截图补全指南

将真实 PNG 截图按以下文件名放入本目录（`docs/assets/guide/`），即可自动被以下两份文档引用：

- [`docs/adeck-feature-guide.md`](../../adeck-feature-guide.md)
- [`docs/adeck-feature-guide.html`](../../adeck-feature-guide.html)（打开即自动检测已存在的 PNG 并替换占位卡，右上角实时更新 `X/16` 进度）

## 截图前脱敏提醒

- 遮挡或避开真实 API Key、Token、账号邮箱、私有域名、内部 IP、真实客户/公司机密代码。
- 推荐使用 **深色模式（2× Retina）** 统一视觉风格；若要突出主题自适应能力，可额外在副图中混搭浅色模式。
- macOS 快捷键：`⌘⇧4` 再按 `Space` 可精准截取单个窗口（带干净阴影）；按住 `Option` 点击可去掉外阴影。

## 16 张截图清单

| 编号 | 文件名 | 建议内容 | 推荐尺寸 |
| :---: | :--- | :--- | :---: |
| `01` | `01-hero-workspace.png` | 主工作台全景：左侧项目与竖排 Tab 栏 + 中间 Ghostty 终端 + 右侧 Agent 会话详情栏与 Composer + 顶部双段状态胶囊 | `2560×1600` |
| `02` | `02-ghostty-table-selection.png` | Ghostty 终端内 Agent 输出的表格（有边框或 AGY 无边框），选中单元格或整表并展开右键菜单露出 `Copy Table Cell / Markdown / TSV` | `1800×1100` |
| `03` | `03-ghostty-attachment-chips.png` | 终端内带 `📎 1 media attached` / `image(s)` 芯片的行，或点击后浮出的图片预览 / 输入框粘贴图片缩略图 | `1800×1100` |
| `04` | `04-ghostty-tab-hover-card.png` | 左侧竖排 Tab 栏悬停 1 秒后的毛玻璃详情卡（含 Agent 品牌/状态/工具、CPU/内存/GPU/Scrollback 及休眠标识） | `900×700` |
| `05` | `05-ghostty-winc-diff-merge.png` | 内嵌 Winc 引擎渲染的 Diff 审阅窗口（含语法高亮与行内批注）或三栏 Git 冲突合并窗口 | `2200×1400` |
| `06` | `06-agent-visual-session.png` | 全页 Visual Agent 会话模式（对话气泡、折叠工具卡、Markdown 回复与顶部 `Visual / Terminal` 切换按钮） | `2400×1500` |
| `07` | `07-agent-checklist-context-ring.png` | 底部 Composer 特写：置顶展开的实时任务清单（带青色扫光动效）、模型/推理/权限切换、上下文环与 `@`/`/` 补全 | `1800×900` |
| `08` | `08-agent-interactive-prompt-lightbox.png` | 交互式提问卡片（如 `ask_question` 多选/自定义输入）或会话内就地打开的毛玻璃图片灯箱（带胶片条） | `1800×1200` |
| `09` | `09-agent-hud-notch.png` | 展开后的顶部刘海灵动岛 / 菜单栏 AdeckHUD 面板（多 Agent 实时状态、品牌小宠物与一键审批按钮） | `1200×700` |
| `10` | `10-agent-token-dashboard.png` | Token 用量仪表盘窗口，同时尽量带出主窗口右上角 `[☕ Keep Awake \| 额度% · 内存]` 状态胶囊 | `2000×1300` |
| `11` | `11-agent-history-subagents.png` | 历史会话检索面板（含子 Agent 树），右键菜单展示 `Resume` / `Fork Session` / `Copy Resume Command` / `Export as Markdown…` | `1100×1400` |
| `12` | `12-bots-daemon-vault.png` | Bots（AdeckDaemon）多角色对话/定时任务界面，或 Adeck Cloud 个人记忆审批与上传类别白名单设置页 | `2200×1400` |
| `13` | `13-ios-codex-workspace.png` | iOS App 中打开的运行中 Agent 会话（实时任务清单卡片、Diff/工具卡、Composer 与顶部 `E2EE` 锁徽章） | `1170×2532` |
| `14` | `14-ios-terminal-files.png` | iOS App 远程终端（WebGL `xterm.js`，含粘滞修饰键与方向键栏）或远程 Mac 文件预览页 | `1170×2532` |
| `15` | `15-web-console-workspace.png` | 浏览器打开 `https://api.adeck.dev/console`（或自托管实例）：项目分组 Threads、Diff 评论/收件箱与远程 xterm.js 终端 | `2560×1440` |
| `16` | `16-security-e2ee-badge.png` | 点击 `E2EE` 锁徽章后的协议详情与 TOFU 主机指纹弹窗，或“已登录设备 / 撤销会话”管理页 | `1400×1000` |
