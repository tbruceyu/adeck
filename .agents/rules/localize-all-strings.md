# All User-Visible Text Must Support English and Simplified Chinese

- Every user-visible string must be available in both English and Simplified Chinese.
  This includes labels, buttons, menus, tooltips, placeholders, alerts, errors,
  accessibility copy, notifications, App Intents, empty states, and secondary windows.
- Never ship hardcoded UI copy in any language. Product names, symbols, keyboard keys,
  user data, file paths, commands, and protocol identifiers are not translated.
- Main macOS app strings belong in `Desktop/Mac/Sources/Localizable.xcstrings`.
  - English is the source language.
  - Every natural-language key must have a translated `zh-Hans` value.
  - If an existing source key is Chinese, it must also have an explicit English
    localization; prefer migrating new keys to meaningful English source text.
  - SwiftUI string literals may use `LocalizedStringKey`. AppKit, model, dynamic, and
    runtime strings must use `String(localized:)` before reaching the UI.
- AdeckHUD uses `Desktop/Mac/AdeckKit/Sources/AdeckHUD/L10n.swift`.
  Every key used by UI code must exist in both the `en` and `zh` dictionaries.
- iOS strings belong in `Mobile/iOS/AdeckMobile/Resources/Localizable.xcstrings`
  and must follow the same terminology, quality, and length rules below.
- The application language is one app-wide setting with only `en` and `zh-Hans`.
  English is the default when no value exists or a legacy value is unsupported.
  Main AppKit/SwiftUI UI, AdeckHUD, menus, permission copy, and embedded Web pages
  must all use this same setting. Web pages must read `/api/language`; they must not
  infer language from the browser or operating system.
- Language changes take effect after restarting Adeck. Never hot-switch only one UI
  subsystem because that leaves the application in a mixed-language state.
- Zig-backed UI must keep display copy in a centralized bilingual table or pass semantic
  data to Swift for localization. Do not scatter visible literals through Zig call sites.
- Preserve interpolation and formatting placeholders exactly across languages
  (`%@`, `%d`, `%lld`, Swift interpolation, and similar tokens).
- When adding or changing visible copy, update code and both baseline translations in the
  same change. Never defer translation to a later task.

## Translation Quality & Context-First Rules

Adeck is an AI Agent-native terminal and assistant. Never machine-translate strings in
isolation — always verify the call site and UI container before writing `zh-Hans` copy.

- **Inspect call-site semantics for ambiguous words**: Short English keys often have
  multiple meanings (e.g., `Right` as mouse button → `右键`, never `正确的`; `Space` as
  Spacebar → `空格`, never `空间`; `Key` → `按键`, never `钥匙`/`密钥`; `Enter` → `回车`,
  never `进入`; `Escape` → `Esc`, never `逃脱`; `Home`/`End` keys → `Home`/`End`, never
  `家`/`结尾`; `Import` → `导入`, never `进口`; `Deny` → `拒绝`, never `否定`; `Changes`
  (Git) → `更改`, never `变化`; `Processes` → `进程`, never `流程`; `Rename Mac…` on iOS
  → `重命名 Mac…`, never `修改本机标签…`).
- **Preserve meaning, causality, and polarity**: Never add unprompted sentences absent
  from the English source, and double-check negations/numbers/order of events (e.g.,
  `Precheck Skips (0 Tokens)` means 0 tokens spent, not 0 tokens saved; "saved and
  resumed after restart" means saved before restart and resumed after).
- **Natural tone & clean typography**:
  - Address the user consistently with `你` (avoid mixing `您`).
  - Avoid slang (`强杀` → `强制退出`) and literal calques (`冻住终端` → `导致终端无响应`,
    `幽灵文本` → `行内灰色提示文本`, `按键无法送达` → `无法接收该快捷键`).
  - Use standard Simplified Chinese punctuation (`：`, `（）`, `“”`, `，`, `。`, `…`)
    for Chinese sentences; do not use ASCII `...` in Chinese copy, and never leave
    invisible zero-width characters (`U+200B`) or corrupted emojis (`??`).

## Domain Glossary (macOS, AdeckHUD & iOS)

Keep these terms consistent across all clients:

| English Concept | Required Simplified Chinese | Avoid |
|---|---|---|
| `Agent` (AI coding agent) | `Agent` | `代理` (proxy only), stray `智能体` |
| `Bots` / `Bot` | `Bots` / `Bot` | `超级智能体`, legacy `SuperAgent` / `LeaderAgent` |
| `Adeck Cloud` | `Adeck Cloud` | `个人 AI 资产库`, `个人资产库`, `AI 资产库`, `云端资产库`, `云端 Vault`, legacy `Personal AI Vault` / `AI Vault` / `Cloud Vault` |
| `Adeck Daemon` | `Adeck Daemon` / `后台服务` | legacy `SuperAgent` / `LeaderAgent` |
| `Subagent` | `子 Agent` | `子智能体`, untranslated `subagent` |
| `Worker` (AdeckDaemon worker) | `Worker` | `工作智能体` |
| `Transcript` (session file/log) | `会话文件` / `会话记录` | `成绩单`, `底层转录文件` |
| `Turn` (conversation turn) | `轮次` / `本轮` | `转弯`, untranslated `turn` |
| `Prompt` | `提示词` (input) / `确认请求` (approval) | untranslated `Prompt` |
| `Token` (LLM usage) | `Token` | lowercase `token`, `令牌` |
| `Hook` / `Hooks` | `Hook` / `Hooks` | `钩子`, `挂钩` |
| `Diff` | `Diff` | `差异` (in developer actions like `复制 Diff`) |
| `Worktree` (Git) | `Worktree` | `工作树` |
| `Split` / `Surface` | `分屏` / `终端面板` | `分裂`, `分割`, `表面` |
| `Remote` | `远程` | `远端` |
| `Server` (in iOS/remote UI) | `服务器` (`服务器中继`, `服务器地址`) | untranslated `Server`, `打洞` |
| `Channel` (WeChat / Feishu) | `渠道` | `频道`, untranslated `Channel` |
| `Finder` | `Finder` | mixing `访达` and `Finder` |
| `Direction pad` / `D-pad` | `方向键面板` | `方向盘` |
| `Modifier(s)` (keyboard) | `修饰键` | `修饰符` |
| `Numpad ...` | `小键盘 ...` (`小键盘小数点`, `小键盘回车`) | `数字键`, `十进制`, `添加` |
| `QuickPalette` | `QuickPalette` | stale `AgenticLauncher` |
| `Notch` | `刘海` | untranslated `notch` |
| `Haptic feedback` | `触感反馈` | `震动` |
| `Undo` | `撤销` | `撤消` |

## UI Length & Compact Layout Discipline

- Match the visual width and layout budget of the English UI element — especially for
  buttons, status pills, badges, segmented controls, toolbar items, AdeckHUD notch HUD
  copy, and narrow iOS screens.
- Short English labels (1–3 words) should typically translate to **2–6 Chinese characters**
  (e.g., `Amend` → `修补提交`, `Missing` → `缺失`, `No Enter` → `不回车`, `Recording…` →
  `录制中…`, `Worked for %@` → `耗时 %@`, `Awaiting worker configuration` → `待配置 Worker`
  or `等待配置 Worker`).
- Do not pad headings or toggles with redundant parenthetical English
  (`定时任务（Automations）` → `定时任务`) or unnecessary filler words
  (`开启 · 保持屏幕常亮` → `开启 · 屏幕常亮`, `点击跳转会话后自动收起面板` → `跳转会话后自动收起`).

## Verification

- Before finishing any UI-copy change, run `.agents/scripts/check-localizations.sh`.
  A change is incomplete if the checker reports missing English, missing Simplified
  Chinese, mismatched placeholders, forbidden mistranslations, or a AdeckHUD key
  mismatch.
- For iOS copy changes, verify `Mobile/iOS/AdeckMobile/Resources/Localizable.xcstrings`
  compiles cleanly via the iOS Simulator build.
