# Complete Feature Interactions and UX Core Requirements

Whenever implementing a new UI feature, view, panel, popover, sidebar, picker, or
preview surface — or extending an existing one — you MUST build the complete set
of expected user interactions in the same change rather than shipping a bare
read-only or single-path view.

## 1. Clear Identity and Disambiguation (No Bare Process or Folder Labels)

Never label a live Agent, session, terminal tab, split pane, subagent, process,
or workspace with only a bare brand name, executable name, or folder basename
(for example, `Antigravity · adeck`, `node`, or `app`) when multiple
instances can coexist.

- **Agent / Session / Picker Targets**: Resolve human-meaningful titles from the
  canonical stores in priority order (user custom title > session title >
  terminal tab title > recent prompt summary), accompanied by Agent brand,
  workspace/project name (with parent path or remote `@host` when duplicated or
  remote), live status (running, waiting approval, idle, sleeping), and a short
  session ID suffix if titles still collide. Never let shell directory-change
  preambles, raw CLI launch commands, or compound invocations (`cd -- /path &&
  agy ...`, `FOO=1 env claude ...`, `…/path`) masquerade as session titles —
  filter them through `AgentSessionTitleStore.usableTitle(_:)` and avoid
  prepending redundant `cd --` when a terminal surface is already in the target
  directory.
- **Approval / Permission / Attention Prompts**: Always display *which* Agent,
  workspace, and session is requesting action so concurrent runs cannot be
  confused.
- **Processes**: Surface PID and executable/command context (inline or in a
  tooltip) alongside the process name so identical child processes (`node`,
  `python3`, `zsh`) remain distinguishable.
- **Files / Folders / Sub-projects**: Disambiguate duplicate basenames with
  relative/parent path, expose the full path via tooltip, and badge remote SSH
  workspaces with `@host`.

## 2. Context Menus (Right-Click Parity Everywhere)

Every interactive object — list rows, cards, tabs, group headers, preview
canvases (text, Markdown, code, diff, image, PDF, HTML), annotations,
file/folder/commit/stash/branch/tag rows, resource/process rows, and chat or
tool-call blocks — MUST provide a relevant right-click context menu
(`.contextMenu` or `NSMenu`).

- **Never emit an empty context menu**: When an entity is remote (SSH),
  resolved, non-file-backed (e.g. Bash/MCP tool calls without a file URL), or
  in a secondary state, still expose all valid universal actions (such as Copy,
  Reveal, or Open).
- **Mode and Surface Parity**: Keep right-click capabilities consistent across
  expanded vs. compact modes, sidebars vs. standalone windows, and SwiftUI vs.
  AppKit menu builders. Reuse shared menu builders instead of duplicating ad-hoc
  menus per surface.
- **Lazy Context Menu Construction on Hot Rows and Headers**: Frequently
  refreshed rows, sidebar lists, file trees, and project headers (e.g.
  `AgentSessionRow`, `AgentHistorySidebar`, `TerminalView`, `WincGitChangesView`)
  MUST use `.lazyAppKitContextMenu { ... }` (or AppKit `menu(for:)` /
  `TabContextMenuHost`) backed by `WorkspaceProjectAppKitMenuBuilder` rather
  than eager SwiftUI `.contextMenu { ... }`, so live-surface scans, filesystem
  probes (`FileManager.fileExists`), and editor/agent catalog lookups never run
  during SwiftUI `body` evaluation.
- **Avoid `NSTableView.reloadData()` and AppKit `NSProgressIndicator` Churn**:
  On macOS 26/27, repeated `NSTableView.reloadData()` calls leak
  `NSKeyValueDependency` entries into `tableView._dependencyInfo`, and repeated
  mount/unmount of AppKit `NSProgressIndicator` (`ProgressView`) leaks KVO
  dependency contexts. Update realized `NSTableView` cells in place via
  `enumerateAvailableRowViews` when row identities are unchanged, apply
  structural changes via `beginUpdates()`/`removeRows`/`insertRows`/`endUpdates()`,
  and use pure-SwiftUI spinning arcs (`RailActivitySpinnerView`) for frequently
  toggled inline status spinners.

## 3. Universal Reference and Lifecycle Actions by Entity Type

Include the standard baseline actions expected for each domain entity:

| Entity Type | Required Baseline Interactions |
| --- | --- |
| **File / Folder / Diff / Preview** | Open / Open with System App or External Editor, Reveal in Finder (or remote-aware fallback), Copy Absolute Path and Copy Relative Path (using consistent labels across all views), Reload from Disk (`Cmd+R`), Find (`Cmd+F` / `Cmd+G`), Copy Selection / Content, Send Selection or File to Agent where applicable, and Drag-and-Drop where natural. Every image and rendered SVG preview surface (File Preview window/tabs, Diff Review image panes, QuickPalette clipboard/file previews, Image Pin Annotator, lightbox overlays, and embedded QR/artwork previews) MUST support copying the image via `AdeckImageClipboard` (writing both `public.png` and `public.tiff`), exposing right-click `Copy Image`, toolbar/pane actions, and `⌘C` (including for in-memory git blobs and rendered SVGs without stealing `⌘C` from focused text inputs). |
| **Agent Session / Tab / Process** | Click or right-click to Jump to / Focus Terminal Tab for every live item, Copy Session ID, Copy Resume Command (preserving live/persisted permissions & safe launch flags via `AgentSessionLaunchProfileStore`), Copy Working Directory, Copy PID/Command (for processes), Reveal Workspace or Transcript in Finder, Rename, Export as Markdown…, and lifecycle controls (Interrupt, Sleep/Hibernate, Wake, Close/Terminate). Inactive sessions expose a **Resume** submenu (`Resume in Current Terminal` when the host terminal is idle in sidebar/tab menus, `Resume in New Terminal`, `Visual Resume`); Active sessions running in any tab/window MUST hide `Resume` and `Delete` (in both single-row and batch actions) while exposing `View in Terminal` and a **Fork Session** submenu whenever the Agent supports fork. Multi-select resume exposes both terminal and visual resume modes. |
| **Annotation / Reference / Message / Tool Output / Error** | Click annotation or file reference to jump to the target file and line, Copy full untruncated content (never trap users with truncated-only selectable previews), Copy Error / Copy All Errors, Edit / Resolve / Delete. User prompt bubbles with image attachments MUST copy both clean prompt text and images together via `AdeckImageClipboard.copyPromptMessage` (writing `dev.adeck.prompt-bundle` for composer round-trip paste, flat `.rtfd` for native rich-text apps, inline-PNG `.html` for web/Electron editors, and clean plain text fallback), while offering `Copy Prompt Text Only` in the bubble menu and `Copy Image` directly on every file-backed or embedded thumbnail. |
| **Agent Live Task / Steps Checklist (All Supported Agents, macOS & iOS)** | All CLI Agent checklist/plan/todo parsing and state reduction (`update_steps`, `TodoWrite`, `TaskCreate`/`TaskUpdate`, `update_plan` + `event_msg/plan_update`, `updateTodosToolCall`/`todo_write`, `write_todos`, `todowrite` + OpenCode SQLite `todo` table, and Antigravity `transcript_full.jsonl` recovery) MUST live solely in `AdeckDaemon/crates/adeck-agent-core/src/checklist.rs` and be served through `adeck-daemon`. Visual Agent sessions, Bot visual sessions, and iOS remote sessions MUST render the collapsible checklist card **inline inside the scrollable conversation timeline so it follows the conversation and scrolls naturally with the thread — NEVER pinned/sticky above the composer (`不吸底`)** (`WincConversationView` inline `AgentSessionChecklistBar` aligned to `AgentConversationLayout` on macOS without a nested vertical `ScrollView`; `RemoteAgentChecklistCard` inline in `AgentThreadTimelineReconciler` on iOS). Preserve auto-expand while incomplete/failed, auto-collapse when complete, hiding on later turns once complete (or staying anchored to its owning turn inline), right-click `Copy Step`, `Copy Checklist as Markdown`, and `Expand`/`Collapse`, while inline timeline tool cards display the daemon's compact `ChecklistToolMeta` summary instead of raw JSON. |
| **Conversation / Composer Image Preview (Agents & Bots, macOS & iOS)** | Raster images clicked inside Agent sessions, Bot sessions, creation canvases, or composers MUST open in an in-place frosted-glass lightbox overlay (`ConversationImageLightboxOverlay` on macOS, `MobileImageLightboxOverlay` on iOS) rather than jumping to a separate tab or modal page. Support layered `Esc` / backdrop-tap (and swipe-down on iOS) dismissal with clean focus restoration, multi-image gallery navigation (`←`/`→` + filmstrip), double-click/double-tap & pinch zoom with clamped pan, `⌘C` / Copy Image (PNG+TIFF on macOS via `AdeckImageClipboard`, `UIPasteboard.general.image` on iOS including remote image previews), Annotate handoff, and 1-click escalation to a full tab/viewer; keep videos and editable SVGs on their dedicated viewers. |
| **Terminal Table (Bordered & Borderless / AGY)** | Single source of truth in `Desktop/Vendor/ghostty/src/terminal/table.zig` for both full-bordered and borderless/inner-ruled tables (including wrapped multi-line cells, GFM alignment/spaced separators, and tables partially scrolled off the top or bottom of the viewport via bounded `RowWindow` pin scanning). Double-click anywhere inside a non-empty cell (including padding whitespace, inter-word spaces, and blank continuation rows) selects the logical cell **without** auto-copying to the clipboard (`⌘C` copies clean reflowed cell text); triple-click selects the entire table block without auto-copying (`⌘C` copies clean GFM Markdown); right-click context menu offers `Copy Table Cell`, `Copy Table as Markdown`, `Copy Table as TSV`, and `Select Table`. |
| **Unbounded Lists & Status Panels** | Search/filter, sort, and manual Refresh with visible feedback (plus last-updated context where relevant) whenever the list can grow beyond a handful of items. |

## 4. Scope Honesty, Live Target Validation, and Safe Destructive Actions

- **Match Action Scope to Visible Filter**: When a view offers a scope filter
  (such as "This File" vs. "All Files", agent filter, or repository scope),
  primary and bulk actions ("Send to Agent", "Clear All") must operate on the
  active scope or explicitly label their broader scope — never silently act
  globally while displaying a filtered subset.
- **List Only Actionable Targets**: Filter pickers using the same liveness and
  eligibility predicates that execution enforces (for example, foreground agent
  liveness), and show explicit visual feedback (toast/status) for copy, send,
  or fallback actions.
- **Protect Destructive Actions**: Clearing user data (memory, annotations,
  history), closing tabs with running processes, or permanently skipping an
  update must require confirmation or separate safe dismissal ("Close" /
  "Remind Me Later") from destructive commit ("Skip This Version" / "Delete").
- **Prefer Sibling SwiftUI `Button`s Over Outer `.onTapGesture` in AppKit-Hosted Rails**:
  When a SwiftUI row or header lives inside an AppKit `NSScrollView` /
  `NSHostingView` alongside sibling action buttons or a `TabContextMenuHost`
  overlay (such as the left rail `Bots` header, Bot rows, and nested session
  rows), wrap each clickable region in a dedicated `.buttonStyle(.plain)`
  `Button` with `.contentShape(Rectangle())` instead of an outer `.onTapGesture`
  so left-clicks always register reliably. In the left rail `Bots` section, keep
  the top-left `[Icon] Bots` header as the direct click trigger to open the
  Level-2 session history page rather than adding a duplicate right-side history
  icon.
- **Bind Scheduled Tasks Directly to Bots**: Manage scheduled tasks inside each
  Bot's Settings (`Scheduled Tasks` tab) and on the shared Bots management pages
  (`Bots` window and `Settings → Bots → Scheduled Tasks`), surfaced via
  first-level `Agent` menu and `Settings → Agent` entries, always inheriting the
  bound Bot's defaults dynamically (`""` stored for unset `executor`,
  `target_id`, and `workspace_path` overrides so changing the Bot's engine or
  workspace updates existing inherited jobs automatically) unless explicitly
  overridden. When an explicit CLI override differs from the Bot's or global
  configured CLI, never leak the other CLI's default model ID across engines.
- **Immediate Live Reconciliation for Bot & Global Permission Modes**:
  `HookWorkerServer` MUST resolve blocking `PermissionRequest` hooks with the
  exact same precedence as `ExecutionBroker` (explicit per-session override >
  bound Bot `default_permission_mode` > global `default_permission_mode` /
  `permission_policy`), and Bot channels must not pass global runtime defaults
  that shadow a Bot's own overrides. Whenever a user updates a Bot's
  `default_permission_mode` (`POST /v1/agents`) or global permission settings
  (`PATCH /v1/config`), the daemon MUST invalidate stale per-session snapshots
  and immediately auto-allow any currently open blocking `PermissionRequest`
  attentions now permitted by the updated mode so already-running sessions stop
  re-prompting.
- **Unified Immediate Stop Across All Turn Origins**: Stopping any Bot, Cron,
  Channel (Feishu/WeChat), Mobile/Remote, or Debug Panel turn MUST route through
  the canonical daemon stop contract (`stop_session_execution` /
  `POST /v1/sessions/{id}/turns/stop` or `POST /v1/cron/{id}/stop`) to dismiss
  open blocking permission attentions, cancel active coordinator turns (killing
  their full Unix process group without triggering cron retries), stop active
  dispatches, and clear both desktop-managed and external streaming UI slots
  immediately.
- **Reuse the Canonical Recommended Workspace Directory Picker**: Workspace
  directory selectors across Agent creation and Bot / Daemon settings
  (`AdeckDaemonBotSettingsSheet`, `AdeckDaemonSettingsView`,
  `AdeckDaemonScheduledTasksView`) MUST present the canonical recommended
  workspace list via `RecommendedWorkspaceDirectoryPopover` (backed by
  `VisualAgentDirectoryRankCache` +
  `VisualAgentSessionLauncher.immediateCandidateDirectories`, sorted by Agent
  session count descending with disambiguated labels, live search, keyboard
  navigation, context menus, and a fallback `Choose Folder…` `NSOpenPanel`)
  rather than jumping directly to a bare `NSOpenPanel`. Bot execution defaults
  default to `High` reasoning effort (persisting the last user-selected effort)
  and `Full access` permission mode.
- **Visual Agent Interactive Prompt & Layered Escape Discipline**: Inside
  `AgentDrawerComposerView` / `AgentSessionDetailView`, multi-select question
  cards MUST toggle checkboxes via `Space` with explicit Confirm submission
  (while single-select and simple approvals keep 1-click confirmation), expose
  `Prev`/`Next` navigation from both footer hints and `Question N/M` progress,
  expand `Write-in` / `Other…` custom answers inline without kicking focus back
  to the raw terminal, keep the red Stop/Interrupt button visible with a light
  confirmation popover while waiting on prompts (using safe single `Ctrl+C`),
  suppress routine non-error feedback banners and transition-time fallback card
  flicker, and render `Review` in-card with layered `Esc` via
  `AgentComposerEscapeCoordinator` so `Esc` exits Review/Write-in/confirmations
  back to the options without ever interrupting the session.

## 5. Keyboard, Focus, and Shortcut Fidelity

- Follow `.agents/rules/secondary-window-escape.md` (dismiss the deepest layer
  first: selection, inline editor, search bar, compare mode, confirmation card,
  *before* closing the outer drawer or window).
- Follow `.agents/rules/selectable-text-copy.md` (`Cmd+C` / `Cmd+A` must work
  reliably on all selectable text, including custom `NSView` renderers,
  drawers, and non-activating panels).
- **Show Wired Shortcuts in All Action Tooltips / Hints**: Every interactive
  button, toolbar item, header action, icon button, or tab/rail control that has
  a wired keyboard shortcut MUST display that shortcut in its tooltip/hint
  (`.help(...)` / `.toolTip`) in the canonical `"<Action> (<Shortcut>)"` format
  via `ShortcutTooltipFormatter.tooltip(_:shortcut:)` (fixed AppKit/SwiftUI
  shortcuts such as `⇧⌘E`, `⌥⌘T`, `⌘F`, `⌘G`, `⇧⌘G`, `Esc`, `⌘↩`) or
  `ShortcutTooltipFormatter.tooltip(_:ghosttyAction:fallback:)` (Ghostty
  config-driven bindings such as `new_tab`, `close_surface`,
  `toggle_split_zoom`). Refresh AppKit `toolTip`s on `.ghosttyConfigDidChange`
  so custom bindings stay accurate and unbound actions omit stale hints. Keep
  `.accessibilityLabel(...)` clean (plain action label without raw shortcut
  glyphs).
- **Never Advertise Unwired Shortcuts**: Never display a keyboard shortcut in a
  tooltip, hint, or label (`⌘+`, `⌘↩`, `Esc`) unless that exact handler is wired
  and verified to work in that focus state (for example, do not advertise
  shortcuts that only live inside a closed SwiftUI `Menu` or have no active
  handler).
- Do not let window-level shortcut routers swallow custom editor `Cmd+Z` /
  `Shift+Cmd+Z`.
- Auto-focus search inputs when toggled open, reset selection index to `0` when
  a filter query narrows results, and support `↑`/`↓`/`Return` in searchable
  pickers and `⌘↩` in multi-line composers.
- When renaming or editing via sheet/alert, focus and pre-select the text field
  so the user can type immediately.

## Pre-Completion Checklist for Any UI Feature

Before marking a feature complete, verify:

1. **Disambiguation**: If 3 identical-type items exist in the same repo/host,
   can the user tell them apart at a glance?
2. **Right-Click Menu**: Does every visible item, header, tab, and preview
   canvas have a non-empty, domain-appropriate context menu?
3. **Reference Actions**: Can the user copy key identifiers/paths/outputs,
   reveal/open underlying files, and jump to live terminals without dead ends?
4. **Scope & Safety**: Do filtered views match button actions, and are
   destructive actions clearly confirmed or separated from dismiss?
5. **Keyboard, Focus & Shortcut Hints**: Do `Cmd+C`, `Cmd+Z`, `Cmd+F`, `⌘↩`,
   and layered `Esc` work without conflicting with outer window handlers, and
   does every shortcut-backed button/action tooltip display its real active
   shortcut via `ShortcutTooltipFormatter`?
6. **Localization & Single Source of Truth**: Are all new menu/UI strings
   localized in English and Simplified Chinese (`.agents/rules/localize-all-strings.md`),
   and do shared metrics/states come from their canonical store
   (`.agents/rules/single-source-of-truth-metrics.md`)?
