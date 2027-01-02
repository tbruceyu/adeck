import AdeckCore
import AdeckHUD
import AppKit
import SwiftUI

/// Docked ephemeral Side Chat (`/btw` / `/side`) companion panel rendered beside
/// an active Agent conversation when `ExperimentalFeaturesSettings.agentSideChatEnabled`
/// is turned on.
///
/// Strictly in-memory: never writes to the parent session transcript or sidebar
/// session history, and never interrupts the parent Agent's PTY.
struct AgentSideChatPanelView: View {
    let parentContext: AgentSideChatParentContext
    let canForkParent: Bool
    let palette: CodexThreadPalette
    @ObservedObject var store: AgentSideChatStore
    let onInsertIntoMainComposer: (String) -> Void
    let onPromoteFork: (AgentSessionLaunchTarget, String?) -> Void
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var expandedToolMessageIDs: Set<UUID> = []
    @FocusState private var isInputFocused: Bool

    private var sessionKey: String { parentContext.sessionKey }

    private var sessionState: AgentSideChatStore.SessionState {
        store.state(for: sessionKey, defaultAnchorTurnCount: parentContext.currentMainTurnCount)
    }

    private var activeThread: AgentSideChatThread {
        sessionState.activeThread
    }

    private var turnDrift: Int {
        sessionState.mainTurnDrift(currentMainTurnCount: parentContext.currentMainTurnCount)
    }

    var body: some View {
        VStack(spacing: 0) {
            panelHeader
            Rectangle().fill(palette.border).frame(height: 1)
            routeAndDriftBar
            Rectangle().fill(palette.border).frame(height: 1)
            messagesBody
            Rectangle().fill(palette.border).frame(height: 1)
            composerFooter
        }
        .background(palette.headerBg)
        .onAppear {
            DispatchQueue.main.async {
                isInputFocused = true
            }
        }
    }

    // MARK: - Header

    private var panelHeader: some View {
        HStack(spacing: 6) {
            Image(systemName: "bubble.left.and.text.bubble.right.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))

            Text(String(localized: "Side Chat"))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(palette.textPrimary)

            if sessionState.threads.count > 1 {
                Menu {
                    ForEach(Array(sessionState.threads.enumerated()), id: \.element.id) { index, thread in
                        Button {
                            store.selectThread(sessionKey: sessionKey, threadID: thread.id)
                        } label: {
                            if thread.id == activeThread.id {
                                Label("\(index + 1). \(thread.title)", systemImage: "checkmark")
                            } else {
                                Text("\(index + 1). \(thread.title)")
                            }
                        }
                    }
                    Divider()
                    Button {
                        store.startNewThread(
                            sessionKey: sessionKey,
                            currentMainTurnCount: parentContext.currentMainTurnCount
                        )
                    } label: {
                        Label(String(localized: "New Side Chat"), systemImage: "plus")
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(activeThread.title)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(palette.cardBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(palette.border, lineWidth: 1)
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(maxWidth: 150, alignment: .leading)
            }

            Spacer(minLength: 4)

            Button {
                store.startNewThread(
                    sessionKey: sessionKey,
                    currentMainTurnCount: parentContext.currentMainTurnCount
                )
                isInputFocused = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "New Side Chat"))

            Menu {
                if let handoff = store.buildPromoteHandoffPrompt(sessionKey: sessionKey) {
                    Button {
                        onInsertIntoMainComposer(handoff)
                    } label: {
                        Label(String(localized: "Insert Summary into Main Input"), systemImage: "arrow.uturn.left")
                    }

                    Button {
                        AgentSessionClipboard.copy(handoff)
                    } label: {
                        Label(String(localized: "Copy Side Chat Summary"), systemImage: "doc.on.doc")
                    }

                    if canForkParent {
                        Divider()
                        Button {
                            onPromoteFork(.visual, handoff)
                        } label: {
                            Label(String(localized: "Promote to Visual Fork"), systemImage: "sparkles")
                        }
                        Button {
                            onPromoteFork(.newTerminal, handoff)
                        } label: {
                            Label(String(localized: "Promote to New Terminal Fork"), systemImage: "plus.square.on.square")
                        }
                    }
                    Divider()
                }

                Button(role: .destructive) {
                    store.clearActiveThread(
                        sessionKey: sessionKey,
                        currentMainTurnCount: parentContext.currentMainTurnCount
                    )
                } label: {
                    Label(String(localized: "Clear Side Chat"), systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(String(localized: "Side Chat Actions"))

            Button {
                onClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(ShortcutTooltipFormatter.tooltip(String(localized: "Close Side Chat"), shortcut: "Esc"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Route & Context Drift Strip

    private var routeAndDriftBar: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if let meta = sessionState.lastRouteMeta {
                    let isNative = meta.route == .nativeEphemeralFork
                    HStack(spacing: 4) {
                        Image(systemName: isNative ? "bolt.fill" : "camera.viewfinder")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(isNative
                             ? String(localized: "Native Ephemeral Fork")
                             : String(localized: "Daemon Live Snapshot"))
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(isNative
                                     ? AdeckHighlight.foreground(for: colorScheme)
                                     : Color.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(
                            isNative
                                ? AdeckHighlight.softFill(for: colorScheme)
                                : Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.12)
                        )
                    )
                    .help(meta.commandPreview)

                    if let cachePct = meta.cacheHitPercent {
                        Text(String(format: String(localized: "Cache %d%%"), cachePct))
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.green)
                    } else if meta.usedFallbackAgent, !meta.effectiveAgentID.isEmpty {
                        Text(meta.effectiveAgentID)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.textDim)
                    }
                } else {
                    Text(String(localized: "Ephemeral · Never written to main history"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textDim)
                }

                Spacer(minLength: 4)

                if parentContext.parentIsBusy {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(AdeckHighlight.accent(for: colorScheme))
                            .frame(width: 5.5, height: 5.5)
                        Text(String(localized: "Main running"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                    }
                }
            }

            if turnDrift > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(String(format: String(localized: "Main conversation advanced (+%d)"), turnDrift))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.orange)
                    Spacer(minLength: 4)
                    Button {
                        store.syncAnchorToMain(
                            sessionKey: sessionKey,
                            currentMainTurnCount: parentContext.currentMainTurnCount
                        )
                    } label: {
                        Text(String(localized: "Sync Latest"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.orange.opacity(colorScheme == .dark ? 0.14 : 0.10))
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(palette.canvasBg.opacity(0.5))
    }

    // MARK: - Messages Body

    private var messagesBody: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if activeThread.messages.isEmpty {
                    emptyState
                } else {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(activeThread.messages) { msg in
                            messageRow(msg)
                                .id(msg.id)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                }
            }
            .onChange(of: activeThread.messages.count) { _, _ in
                if let lastID = activeThread.messages.last?.id {
                    withAnimation(.easeOut(duration: 0.14)) {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
            .onChange(of: activeThread.messages.last?.text) { _, _ in
                if let lastID = activeThread.messages.last?.id, sessionState.isStreaming {
                    proxy.scrollTo(lastID, anchor: .bottom)
                }
            }
        }
        .background(palette.canvasBg)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(AdeckHighlight.foreground(for: colorScheme).opacity(0.85))
            Text(String(localized: "Ask a Side Question"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
            Text(String(localized: "Ask about code, errors, or design choices while the main Agent keeps running. Answers stay read-only by default and never enter the main conversation."))
                .font(.system(size: 11.5))
                .foregroundStyle(palette.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 36)
        .frame(maxWidth: .infinity)
    }

    private func messageRow(_ message: AgentSideChatMessage) -> some View {
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 5) {
            VStack(alignment: .leading, spacing: 6) {
                if let quote = message.quotedSelection, !quote.isEmpty {
                    HStack(spacing: 6) {
                        Rectangle()
                            .fill(AdeckHighlight.accent(for: colorScheme))
                            .frame(width: 2.5)
                        Text(quote)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(3)
                    }
                    .padding(.vertical, 3)
                    .padding(.horizontal, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(palette.canvasBg.opacity(0.75))
                    )
                }

                if !message.tools.isEmpty {
                    toolCallsDisclosure(message)
                }

                if message.isStreaming && message.text.isEmpty {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(String(localized: "Inspecting context…"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.textSecondary)
                    }
                } else {
                    Text(message.text)
                        .font(.system(size: 12.5))
                        .foregroundStyle(message.role == .error ? Color.red : palette.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(bubbleBackground(for: message.role))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(bubbleBorder(for: message.role), lineWidth: 1)
            )
            .frame(
                maxWidth: message.role == .user ? 310 : .infinity,
                alignment: message.role == .user ? .trailing : .leading
            )

            if message.role == .assistant && !message.isStreaming && !message.text.isEmpty {
                HStack(spacing: 8) {
                    Button {
                        onInsertIntoMainComposer(message.text)
                    } label: {
                        Label(String(localized: "Quote to Main"), systemImage: "arrow.uturn.left")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                    }
                    .buttonStyle(.plain)

                    Button {
                        AgentSessionClipboard.copy(message.text)
                    } label: {
                        Label(String(localized: "Copy"), systemImage: "doc.on.doc")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                    }
                    .buttonStyle(.plain)

                    if let ms = message.durationMs, ms > 0 {
                        Text(String(format: "%.1fs", Double(ms) / 1000.0))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(palette.textDim)
                    }
                }
                .padding(.horizontal, 2)
            } else if message.role == .error && message.retryQuestion != nil {
                Button {
                    store.retryFailedMessage(
                        sessionKey: sessionKey,
                        messageID: message.id,
                        context: parentContext
                    )
                } label: {
                    Label(String(localized: "Retry"), systemImage: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule().fill(AdeckHighlight.softFill(for: colorScheme))
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
    }

    private func toolCallsDisclosure(_ message: AgentSideChatMessage) -> some View {
        let isExpanded = expandedToolMessageIDs.contains(message.id)
        let runningCount = message.tools.filter { $0.status == "running" }.count
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                if isExpanded {
                    expandedToolMessageIDs.remove(message.id)
                } else {
                    expandedToolMessageIDs.insert(message.id)
                }
            } label: {
                HStack(spacing: 5) {
                    if runningCount > 0 {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.green)
                    }
                    Text(
                        runningCount > 0
                            ? String(format: String(localized: "Running %d tool(s)…"), runningCount)
                            : String(format: String(localized: "Called %d tool(s)"), message.tools.count)
                    )
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    Spacer(minLength: 4)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(palette.textDim)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(message.tools) { tool in
                        HStack(alignment: .top, spacing: 5) {
                            Text(tool.name)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.textSecondary)
                            if !tool.detail.isEmpty {
                                Text(tool.detail)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(palette.textDim)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(palette.canvasBg.opacity(0.75))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(palette.border, lineWidth: 0.75)
        )
    }

    private func bubbleBackground(for role: AgentSideChatMessage.Role) -> Color {
        switch role {
        case .user:
            return AdeckHighlight.softFill(for: colorScheme)
        case .assistant:
            return palette.cardBg
        case .error:
            return Color.red.opacity(colorScheme == .dark ? 0.14 : 0.08)
        }
    }

    private func bubbleBorder(for role: AgentSideChatMessage.Role) -> Color {
        switch role {
        case .user:
            return AdeckHighlight.softBorder(for: colorScheme)
        case .assistant:
            return palette.border
        case .error:
            return Color.red.opacity(0.35)
        }
    }

    // MARK: - Composer Footer

    private var composerFooter: some View {
        let draftBinding = Binding<String>(
            get: { sessionState.draft },
            set: { store.setDraft($0, for: sessionKey, anchorTurnCount: parentContext.currentMainTurnCount) }
        )
        let isWritable = !sessionState.permissionMode.isReadOnly

        return VStack(alignment: .leading, spacing: 6) {
            if let pendingQuote = sessionState.pendingQuote, !pendingQuote.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "text.quote")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                    Text(pendingQuote)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        store.clearPendingQuote(for: sessionKey)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textDim)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(AdeckHighlight.softFill(for: colorScheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(AdeckHighlight.softBorder(for: colorScheme), lineWidth: 1)
                )
            }

            if isWritable {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                    Text(String(localized: "Edits unlocked in shared workspace — avoid conflicting with the running main Agent."))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.orange.opacity(colorScheme == .dark ? 0.14 : 0.10))
                )
            }

            HStack(alignment: .bottom, spacing: 6) {
                TextField(
                    String(localized: "Ask a side question…"),
                    text: draftBinding,
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .lineLimit(1...5)
                .focused($isInputFocused)
                .onSubmit {
                    submitSideDraft()
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(palette.cardBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(
                            isInputFocused ? AdeckHighlight.accent(for: colorScheme) : palette.border,
                            lineWidth: 1
                        )
                )

                if sessionState.isStreaming {
                    Button {
                        store.cancelActiveRequest(sessionKey: sessionKey)
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color.red.opacity(0.85))
                            )
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Stop Side Chat"))
                } else {
                    let canSend = !sessionState.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Button {
                        submitSideDraft()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(canSend ? .white : palette.textDim)
                            .frame(width: 28, height: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(canSend ? AdeckHighlight.solidFill(for: colorScheme) : palette.cardBg)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .help(String(localized: "Send Side Question"))
                }
            }

            HStack(spacing: 6) {
                Button {
                    let next: AgentSideChatPermissionMode = isWritable ? .readOnly : .workspaceWrite
                    store.setPermissionMode(
                        next,
                        for: sessionKey,
                        anchorTurnCount: parentContext.currentMainTurnCount
                    )
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isWritable ? "pencil" : "lock.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(isWritable
                             ? String(localized: "Allow Edits")
                             : String(localized: "Read-Only"))
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(isWritable ? Color.orange : palette.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Capsule().fill(
                            isWritable
                                ? Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.12)
                                : palette.cardBg
                        )
                    )
                    .overlay(
                        Capsule().stroke(
                            isWritable ? Color.orange.opacity(0.4) : palette.border,
                            lineWidth: 0.75
                        )
                    )
                }
                .buttonStyle(.plain)
                .help(String(localized: "Toggle Read-Only or Allow Edits for Side Chat"))

                Spacer(minLength: 4)

                Text(String(localized: "Esc hides panel"))
                    .font(.system(size: 10))
                    .foregroundStyle(palette.textDim)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(palette.headerBg)
    }

    private func submitSideDraft() {
        let trimmed = sessionState.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.submitQuestion(trimmed, context: parentContext)
    }
}
