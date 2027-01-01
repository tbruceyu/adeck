# All User Input Must Be Handled Optimistically (Immediate, Non-Blocking Send)

Every user input surface across Adeck — existing and future (macOS
`AgentDrawerComposerView` / `AgentSessionDetailView`, macOS
`VisualAgentCreationView` / `VisualAgentStreamingSessionView`, macOS
`AdeckDaemonChatView` / `AdeckDaemonStore`, iOS `CodexWorkspaceShellView` /
`CodexComposerView`, iOS `BotChatSheet` / `MobileBotObserver`, and any future
desktop, mobile, or web composer, new-session launcher, follow-up, steer, or
chat/prompt input) — MUST handle user input **optimistically by default** and
commit it **immediately on submit**.

Never hold submitted text in the input box, lock the composer, flash an empty
state (such as `"Ready in …"`), or wait for a server/RPC/PTY/transcript
acknowledgement before clearing the input and showing the user's message.

---

## Mandatory Invariants

1. **Zero-wait frame-0 commit on submit**:
   - The instant the user submits a message, synchronously:
     1. Clear the composer (`draftText`, pending attachments, selected skill) and
        persist the cleared draft state.
     2. Append an optimistic user message entry into the conversation timeline
        (with a compact left-side spinner while sending rather than a vertical
        `"Sending…"` label that shifts layout), immediately reserve the reply
        slot with animated typing dots (`• • •`) sharing the same stable row ID
        and height, and keep `• • •` visible continuously until actual visible
        non-empty reply text (or concrete named tool progress) is rendered on
        screen — never hiding or swapping `• • •` prematurely on user-prompt
        absorption, generic thinking, whitespace-only payloads, or post-Stop
        detail-fetch gaps so there is zero layout jump. On iOS, newly arrived
        live assistant and Bot replies reveal progressively (`MobileResponseStreamRevealController`)
        without auto-scrolling when the user has scrolled away from the bottom.
     3. Fire the transport dispatch (PTY inject, local daemon RPC, or remote
        relay HTTP/WebSocket request) asynchronously in the background.
   - **NEVER** wait for `await sendMessage(...)`, HTTP `200 OK`, WebSocket ACK,
     or disk JSONL flush before clearing the composer or showing the user's
     message bubble.

2. **Non-blocking composer & per-session FIFO background delivery**:
   - **NEVER** disable the composer input, Send button, Steer button, or
     attachment picker behind a modal `isSending` / `submitting` spinner while a
     previous message's transport request is in flight.
   - When multiple messages are submitted back-to-back while earlier network or
     PTY dispatches are still in flight, serialize outbound transport delivery
     in a lightweight per-session FIFO queue in the background so messages
     arrive at the Agent in exact send order without blocking the UI.

3. **Idempotent reconciliation without flicker or duplicate bubbles**:
   - Keep each optimistic user message visible seamlessly across live hook
     snapshots and disk transcript reloads until the matching committed message
     or turn arrives — anchored strictly **after** the baseline last rendered
     user/assistant entry ID (with normalized-text fallback across
     provisional-to-committed promotion), never by raw array count alone — so
     expanding the loaded history window (e.g. `maxTurns: 5 -> 8`) or
     prepending earlier paginated turns never falsely absorbs an in-flight or
     CLI-queued steered prompt or clears the reply typing-dots awaiter.
   - Skip creating fake chat bubbles for bare non-conversational CLI control
     commands (e.g. `/clear`, `/compact`, `/model`, `/effort`, `/permissions`,
     `/status`, `/help`, `/rename`) that operate on the TUI without appending a
     conversation turn.

4. **Safe failure recovery without clobbering new typing**:
   - If background delivery fails due to a transient offline/transport error (and
     the payload is queueable), automatically migrate it to the offline resend
     queue and remove the transient optimistic bubble so it does not double-show.
   - If background delivery fails with a hard error (session exited, rejected
     input, attachment failure):
     - **NEVER** overwrite a new draft or attachments the user has already
       started typing (follow `AgentComposerDraftRestoration.restore`: only
       auto-restore into the composer when the composer is currently empty).
     - Surface an explicit error state on the failed message with one-tap
       **Retry**, **Edit** (restore to composer), and **Dismiss** actions (or an
       inline error toast + safe draft restore).

5. **Per-Agent terminal queue & native Steer (`interactiveInput`)**:
   - Busy follow-ups from both macOS (`AgentDrawerComposerView`) and iOS (`CodexWorkspaceShellView`) MUST dispatch immediately to the Mac Host (`ChannelCoordinator.deliverOrStageMessage`) instead of being trapped in client-side memory/storage, so iOS can background or disconnect immediately without losing queued prompts.
   - Delivery keys are declared per Agent in `agent-manifest.json` / `AgentCapabilities.json` (`interactiveInput.busyQueue` / `busySteer`: e.g. Antigravity `enter` / `alt+m`, Codex & TraeCli `tab` / `enter`, Claude Code `enter` / `none`, unsupported CLIs `host_queue` / `none`).
   - Hide the lightning Steer (`⚡`) button on both macOS and iOS whenever `supportsNativeSteer == false` (such as Claude Code, Cursor, Gemini, OpenCode).
   - When a user explicitly triggers immediate **Steer** (or `adeck +ctl agent send --force`) while an Agent is running, the host transport honors the Agent's native steer key (never spuriously rejecting Steer with `agent_busy`). For `.altM` steer/promotion, always write raw `\u{1B}m` (`0x1B 0x6D`) directly to the PTY (`send_agent_keys` / Ghostty `text:\\x1bm`) rather than synthetic `sendKeyEvent(.m, mods: .alt)` (which Ghostty drops when `macos-option-as-alt` is disabled) or bracketed-paste `sendText`.
   - When a follow-up is delivered directly into a CLI's native terminal queue (`delivery == "terminal_queued"`) on an Agent that supports standalone terminal-queue promotion (`supportsTerminalQueuePromote`, e.g. Antigravity's `▸ ... (alt+m to send immediately)`), mark the optimistic user bubble as terminal-queued and display an inline **⚡ Steer now** action directly on that sent bubble (plus `⌥M` shortcut on macOS) that triggers `promote_terminal_queue` (raw `\u{1B}m` without re-pasting text) while the turn remains busy.

6. **4-Layer terminal input guard & Mac Host staging**:
   - Before writing any bytes into a live Agent PTY, `TerminalInputGuard.assessReadiness` MUST verify: (1) foreground process & non-waiting Hook status, (2) blacklist check for interactive prompts and TUI overlays (such as `/tasks`, `/model`, `/diff`, `/config`, `/help`), (3) whitelist check for the Agent's main composer prompt markers, and (4) protection against overwriting an uncommitted user draft in the terminal prompt.
   - When blocked (or when `busyQueue == "host_queue"`), stage the prompt in Mac Host's `HostAgentInputQueueStore` (shared across macOS & iOS, removing the transient optimistic bubble to avoid double-display) and auto-flush once the terminal returns to a safe main composer state.
   - Never silently press `Esc` to close an open user overlay (e.g. `/tasks`); instead surface a clear banner with an explicit confirmation action (**Close Overlay & Send**) that sends `Esc`, re-verifies Layer 2 readiness, and delivers.
   - After submitting, Layer 4 (`TerminalInputGuard.didSubmitConsumeText`) verifies the pasted text was consumed and retries the submit key at most once (without re-pasting) if swallowed.
   - Retain client-side `CodexMobileFollowUpStore` only as a backward-compatible fallback for older Mac hosts returning `agent_busy` and `MobileOfflineMessageQueue` only when iOS is genuinely offline.

6. **New thread / session launch (optimistic first prompt required)**:
   - Whenever the user submits an initial prompt while launching a brand-new
     Agent session or thread, the submitted text MUST still be cleared
     immediately and rendered **optimistically on frame 0** in the target
     conversation view together with a starting/working status indicator — never
     showing a blank spinner or flashing an empty `"Ready in …"` placeholder
     while waiting for CLI boot, hook events, or disk JSONL flush.
   - Only duplicate-session prevention (ignoring rapid double-taps before a
     session/thread ID exists, e.g. `CodexWorkspaceShellView` initial
     `observer.launch(...)`) is permitted as a brief guard; once a session
     exists, every follow-up message MUST obey Invariants 1–5 strictly.
   - For macOS Visual Agent creation (`VisualAgentCreationView` ->
     `AgentSessionDetailView`), `pendingInitialPrompt` MUST be seeded
     synchronously into `optimisticTurns` on frame 0 (via
     `AgentSessionDetailView.makeInitialOptimisticTurn`, ID
     `AgentOptimisticTurnReconciler.initialPromptID`) so the user's first bubble
     and running status remain visible continuously across CLI bootstrap and
     first-turn ingestion — never flashing the empty `"Ready in …"` state. If
     `VisualAgentLaunchScheduler` skips automatic delivery (blocking dialog or
     foreground timeout), `onInitialPromptSkipped` rolls back the optimistic
     turn and safely restores the prompt into an empty composer draft.
   - For iOS saved historical sessions (`SavedSessionComposerMode.autoResumeOnPrompt`
     in `CodexWorkspaceShellView`), submitting a prompt clears the composer and
     appends the optimistic user bubble on frame 0, resumes the remote session
     with the prompt via `MobileAgentObserver.launch(..., resumeSessionID:, operationID:)`,
     and carries over cached history, optimistic prompts, queued follow-ups, and
     any in-progress draft onto the new live session via
     `AgentThreadTimelineState.carriedOverForResume` +
     `MobileAgentObserver.carryOverSavedSessionState` so the thread never wipes
     or flashes empty while the CLI resumes.

7. **Default requirement for all future input surfaces**:
   - Any new feature that accepts user text/attachments and dispatches it
     asynchronously (new Agent UI, streaming mode, bot chat, quick launch,
     inline reply, review/annotation submit, mobile/web composer) MUST ship
     with frame-0 optimistic commit, non-blocking input, idempotent
     reconciliation, and safe non-clobbering failure recovery from day one —
     never deferring optimistic handling to a follow-up patch.

---

## Governed Surfaces & Canonical Implementations

| Surface | Canonical Files |
| --- | --- |
| macOS Live Agent Drawer & Visual Agent | `Desktop/Mac/Sources/Features/Terminal/AgentDrawerComposerView.swift`, `Desktop/Mac/Sources/Features/Terminal/AgentSessionDetail.swift` (`AgentOptimisticTurnReconciler`, `AgentComposerDraftRestoration`, `makeInitialOptimisticTurn`), `Desktop/Mac/Sources/Features/Terminal/VisualAgentCreationView.swift`, `Desktop/Mac/Sources/Features/Terminal/VisualAgentStreamingSessionView.swift`, `Desktop/Mac/Sources/Features/Terminal/VisualAgentSessionSupport.swift` (`VisualAgentLaunchScheduler`), `Desktop/Mac/Sources/Features/Terminal/BaseTerminalController.swift` |
| iOS Remote Agent Thread | `Mobile/iOS/AdeckMobile/Features/CodexWorkspaceShellView.swift`, `Mobile/iOS/AdeckMobile/Features/CodexComposerView.swift`, `Mobile/iOS/AdeckMobile/Features/CodexComposerEngine.swift`, `Mobile/iOS/AdeckMobile/Models/AgentThreadTimelineReconciler.swift`, `Mobile/iOS/AdeckMobile/Networking/MobileAgentObserver.swift` |
| Host Remote Agent Action Delivery | `Desktop/Mac/AdeckKit/Sources/AdeckHUD/Channels/ChannelCoordinator.swift`, `Desktop/Mac/Sources/Features/AgentControl/AgentControlServer.swift` |
| iOS Bots Chat | `Mobile/iOS/AdeckMobile/Features/BotChatSheet.swift`, `Mobile/iOS/AdeckMobile/Networking/MobileBotObserver.swift` |
| macOS Bots / AdeckDaemon Chat | `Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonStore.swift` (`sendMessage`, `startLauncherConversation`, `sendLauncherFollowUp`), `Desktop/Mac/Sources/Features/AdeckDaemon/AdeckDaemonChatView.swift` |
| macOS AgenticLauncher Bot Launch & Chat | `Desktop/Mac/Sources/Features/AgenticLauncher/ALViewModel.swift` (`startAdeckDaemonPrompt`, `replaceActiveConversationID`, `abortPendingConversation`), `Desktop/Mac/Sources/Features/AgenticLauncher/ALController.swift` (`ALChatDetailView`) |

---

## Verification Checklist

- Submitting a message (including the first message of a newly launched session)
  clears the input box and appends the user bubble on frame 0, even when CLI
  startup, network, or daemon response takes several seconds — never flashing an
  empty `"Ready in …"` screen.
- Sending two messages back-to-back works without waiting for the first request
  to return and delivers both to the Agent in strict FIFO order.
- When the matching live hook or disk transcript turn arrives, the optimistic
  bubble is absorbed cleanly with zero duplicate bubbles and zero layout jumps.
- Simulated send failure (or skipped initial launch delivery) while the user is
  typing a second message preserves the second draft untouched and lets the user
  retry, edit, or dismiss the failed message.
- Clicking **Steer now** on an active Agent (or passing `--force` via `+ctl`)
  succeeds immediately instead of returning `agent_busy`.
