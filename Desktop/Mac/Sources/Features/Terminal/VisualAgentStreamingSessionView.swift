#if os(macOS)
import AppKit
import AdeckCore
import AdeckHUD
import SwiftUI

// MARK: - Streaming Visual Agent Session Controller

/// Drives a single headless streaming Visual Agent tab exclusively through
/// `adeck-daemon`'s `POST /v1/agent-core/stream-turn` SSE endpoint.
///
/// Strictly obeys the AdeckDaemon sole-source boundary: zero CLI spawning or
/// `stream-json` parsing happens in Swift. All turns are rendered through the
/// same `WincConversationView` + `AgentSessionConversationBuilder` pipeline as
/// interactive Visual Agent sessions, while switching back to Terminal stays
/// permanently disallowed for the lifetime of this tab.
@MainActor
final class VisualAgentStreamingSessionController: ObservableObject {
    @Published var messages: [AdeckDaemonMessage] = []
    @Published var streamingText: String? = nil
    @Published var streamingActivities: [AdeckDaemonToolActivity] = []
    @Published var streamingStatus: String? = nil
    @Published var latestUsage: AdeckDaemonTokenUsage? = nil
    @Published var isRunning: Bool = false
    @Published var errorMessage: String? = nil
    @Published var cliSessionID: String? = nil
    @Published var sessionTitle: String? = nil
    @Published var selectedModelID: String?
    @Published var selectedEffort: ALAgentReasoningEffort?
    @Published var selectedPermissionMode: AgentLivePermissionMode

    let sessionID: String
    let agentID: String
    let sourceID: String
    let displayName: String
    let workingDirectory: String

    private var hasDispatchedInitialPrompt = false
    private var activeTask: Task<Void, Never>?
    private var queuedPrompts: [String] = []
    private var messageOrdinal = 0
    private var currentAssistantRunID: String?

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    init(binding: VisualAgentStreamingSessionBinding) {
        self.sessionID = binding.sessionID
        self.agentID = binding.agentID
        self.sourceID = binding.sourceID
        self.displayName = binding.displayName
        self.workingDirectory = binding.workingDirectory
        self.selectedModelID = binding.selectedModelID
        self.selectedEffort = binding.selectedEffort
        self.selectedPermissionMode = binding.selectedPermissionMode
        self.cliSessionID = binding.cliSessionID
        self.sessionTitle = binding.title
    }

    deinit {
        activeTask?.cancel()
    }

    var turns: [AgentConversationTurn] {
        AdeckDaemonConversationTurnBuilder.buildTurns(
            messages: messages,
            streamingText: streamingText,
            streamingActivities: streamingActivities,
            isRunning: isRunning
        )
    }

    func startInitialPromptIfNeeded(_ prompt: String?) {
        guard !hasDispatchedInitialPrompt else { return }
        hasDispatchedInitialPrompt = true
        guard let prompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !prompt.isEmpty else {
            return
        }
        sendPrompt(prompt)
    }

    /// Commits the user's message immediately on frame 0 (optimistic UI) and
    /// dispatches turns sequentially through `adeck-daemon`.
    func sendPrompt(_ rawPrompt: String) {
        let trimmed = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if AgentConversationResetCommand.isConversationResetCommand(trimmed) {
            resetConversation()
            return
        }

        errorMessage = nil
        if sessionTitle == nil {
            let firstLine = trimmed
                .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
                .first
                .map(String.init) ?? trimmed
            sessionTitle = String(firstLine.prefix(60))
        }

        appendMessage(role: .user, content: trimmed, status: .final)

        if isRunning {
            queuedPrompts.append(trimmed)
            return
        }
        launchTurn(prompt: trimmed)
    }

    /// Clears the streaming visual conversation in place (e.g. `/clear`, `/new`,
    /// `/reset`) and drops the prior CLI session binding so the next prompt
    /// starts a fresh thread.
    func resetConversation() {
        let wasRunning = isRunning
        queuedPrompts.removeAll()
        activeTask?.cancel()
        activeTask = nil
        currentAssistantRunID = nil
        messages = []
        streamingText = nil
        streamingActivities = []
        streamingStatus = nil
        latestUsage = nil
        errorMessage = nil
        cliSessionID = nil
        sessionTitle = nil
        isRunning = false
        messageOrdinal = 0
        if wasRunning {
            let sid = sessionID
            Task.detached(priority: .userInitiated) {
                _ = try? await AdeckDaemonClient.shared.stopDirectAgentTurn(sessionID: sid)
            }
        }
    }

    func stopCurrentTurn() {
        queuedPrompts.removeAll()
        activeTask?.cancel()
        activeTask = nil
        if let partial = streamingText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !partial.isEmpty {
            appendMessage(
                role: .assistant,
                content: partial,
                status: .canceled,
                activities: streamingActivities,
                usage: latestUsage
            )
        }
        streamingText = nil
        streamingActivities = []
        streamingStatus = nil
        isRunning = false
        let sid = sessionID
        Task.detached(priority: .userInitiated) {
            _ = try? await AdeckDaemonClient.shared.stopDirectAgentTurn(sessionID: sid)
        }
    }

    private func launchTurn(prompt: String) {
        let runID = UUID().uuidString
        currentAssistantRunID = runID
        isRunning = true
        streamingText = ""
        streamingActivities = []
        streamingStatus = String(localized: "Starting…")

        let sid = sessionID
        let cliID = daemonCLIID(for: agentID)
        let cwd = workingDirectory
        let resumeID = cliSessionID
        let model = selectedModelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effort = selectedEffort?.rawValue
        let perm = daemonPermissionMode(for: selectedPermissionMode)

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var accumulated = ""
            var activities: [AdeckDaemonToolActivity] = []
            var turnUsage: AdeckDaemonTokenUsage?
            var completedTurn: AdeckDaemonClient.DaemonTurnResult?
            var streamError: String?

            do {
                let stream = await AdeckDaemonClient.shared.streamDirectAgentTurn(
                    sessionID: sid,
                    agentID: cliID,
                    prompt: prompt,
                    workspacePath: cwd,
                    resumeSessionID: resumeID,
                    model: (model?.isEmpty == false) ? model : nil,
                    reasoningEffort: effort,
                    permissionMode: perm
                )
                for try await event in stream {
                    guard !Task.isCancelled, self.currentAssistantRunID == runID else { break }
                    switch event {
                    case .started(_, _):
                        self.streamingStatus = String(localized: "Thinking…")
                    case .delta(let delta):
                        accumulated.append(delta)
                        self.streamingText = accumulated
                    case .status(let status):
                        self.streamingStatus = status
                    case .activity(let act):
                        let mapped = AdeckDaemonToolActivity(
                            id: act.id,
                            name: act.name,
                            input: act.input,
                            output: act.output,
                            status: act.status
                        )
                        if let idx = activities.firstIndex(where: { $0.id == mapped.id }) {
                            activities[idx] = mapped
                        } else {
                            activities.append(mapped)
                        }
                        self.streamingActivities = activities
                    case .usage(let rawUsage):
                        let mapped = AdeckDaemonTokenUsage(
                            inputTokens: rawUsage.inputTokens,
                            outputTokens: rawUsage.outputTokens,
                            cachedInputTokens: rawUsage.cachedInputTokens,
                            cacheWriteTokens: rawUsage.cacheWriteTokens,
                            lastTurnInputTokens: rawUsage.lastTurnInputTokens,
                            lastTurnCachedInputTokens: rawUsage.lastTurnCachedInputTokens,
                            contextWindow: rawUsage.contextWindow,
                            model: rawUsage.model,
                            reportsCache: rawUsage.reportsCache
                        )
                        turnUsage = mapped
                        self.latestUsage = mapped
                    case .reset:
                        accumulated = ""
                        self.streamingText = ""
                    case .completed(let turn):
                        completedTurn = turn
                    case .error(let message):
                        streamError = message
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                streamError = error.localizedDescription
            }

            guard !Task.isCancelled, self.currentAssistantRunID == runID else { return }

            if let newCLIID = completedTurn?.cliSessionID, !newCLIID.isEmpty {
                self.cliSessionID = newCLIID
            }

            let finalReply = (completedTurn?.reply ?? accumulated)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let exitCode = completedTurn?.exitCode ?? (streamError == nil ? 0 : -1)

            if let streamError {
                if !finalReply.isEmpty {
                    self.appendMessage(
                        role: .assistant,
                        content: finalReply,
                        status: .failed,
                        activities: activities,
                        usage: turnUsage
                    )
                }
                self.errorMessage = streamError
            } else if !finalReply.isEmpty || !activities.isEmpty {
                self.appendMessage(
                    role: .assistant,
                    content: finalReply,
                    status: exitCode == 0 ? .final : .failed,
                    activities: activities,
                    usage: turnUsage
                )
                if exitCode != 0 {
                    self.errorMessage = String(
                        format: String(localized: "Streaming session exited with code %lld"),
                        Int64(exitCode)
                    )
                }
            } else if exitCode != 0 {
                self.errorMessage = String(
                    format: String(localized: "Streaming session exited with code %lld"),
                    Int64(exitCode)
                )
            }

            self.streamingText = nil
            self.streamingActivities = []
            self.streamingStatus = nil
            self.isRunning = false
            self.activeTask = nil

            if !self.queuedPrompts.isEmpty {
                let next = self.queuedPrompts.removeFirst()
                self.launchTurn(prompt: next)
            }
        }
    }

    private func appendMessage(
        role: AdeckDaemonMessageRole,
        content: String,
        status: AdeckDaemonMessageStatus,
        activities: [AdeckDaemonToolActivity] = [],
        usage: AdeckDaemonTokenUsage? = nil
    ) {
        messageOrdinal += 1
        let now = Self.isoFormatter.string(from: Date())
        messages.append(
            AdeckDaemonMessage(
                id: "vs-\(messageOrdinal)-\(UUID().uuidString.prefix(8))",
                runID: currentAssistantRunID,
                ordinal: messageOrdinal,
                role: role,
                content: content,
                status: status,
                revision: 1,
                clientOperationID: nil,
                createdAt: now,
                updatedAt: now,
                activities: activities,
                usage: usage
            )
        )
    }

    private func daemonCLIID(for rawID: String) -> String {
        switch rawID {
        case "traeCli": return "traecli"
        case "openCode": return "opencode"
        case "agy": return "antigravity"
        default: return rawID
        }
    }

    private func daemonPermissionMode(for mode: AgentLivePermissionMode) -> String? {
        switch mode {
        case .defaultMode: return nil
        case .acceptEdits: return "acceptEdits"
        case .plan: return "plan"
        case .fullAccess: return "fullAccess"
        case .readOnly: return "readOnly"
        }
    }
}

// MARK: - Streaming Visual Agent Session View

struct VisualAgentStreamingSessionView: View {
    let binding: VisualAgentStreamingSessionBinding
    let onStartNewSession: () -> Void
    let onClose: () -> Void
    let onMetadataChange: ((String?, Bool) -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared
    @StateObject private var session: VisualAgentStreamingSessionController
    @StateObject private var composer = AgentComposerController()
    @State private var draftText = ""
    @State private var expansionState = AgentPreviewExpansionState()
    @State private var copiedPromptTurnID: String?
    @State private var scrollToBottomTrigger = 0
    @State private var imageLightbox: ConversationImageLightboxState?
    @State private var catalog = AgentLiveModelCatalogSnapshot.empty

    private static let fullAccessAmber = Color(red: 0.90, green: 0.68, blue: 0.16)

    init(
        binding: VisualAgentStreamingSessionBinding,
        onStartNewSession: @escaping () -> Void,
        onClose: @escaping () -> Void,
        onMetadataChange: ((String?, Bool) -> Void)? = nil
    ) {
        self.binding = binding
        self.onStartNewSession = onStartNewSession
        self.onClose = onClose
        self.onMetadataChange = onMetadataChange
        _session = StateObject(wrappedValue: VisualAgentStreamingSessionController(binding: binding))
    }

    private var palette: CodexThreadPalette {
        CodexThreadPalette.forScheme(colorScheme)
    }

    private var catalogAgent: ALAgent {
        VisualAgentPreferences.catalogAgent(forAnyID: session.agentID) ?? ALAgentCatalog.claude
    }

    private var selectablePermissionModes: [AgentLivePermissionMode] {
        VisualAgentPreferences.selectablePermissionModes(for: catalogAgent)
    }

    private var availableEffortOptions: [ALAgentReasoningEffort] {
        let supported = catalogAgent.supportedReasoningEfforts
        guard !supported.isEmpty else { return [] }
        let explicit = session.selectedModelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if catalogAgent.kind == .cursor, explicit?.isEmpty != false {
            return []
        }
        return ALAgentReasoningEffort.allCases.filter { supported.contains($0) }
    }

    private var activeModelLabel: String {
        if let explicit = session.selectedModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return catalog.matchingOption(for: explicit)?.displayName ?? explicit
        }
        if let configured = catalog.configuredDisplayName, !configured.isEmpty {
            return configured
        }
        return String(localized: "Default model")
    }

    private var workspaceDisplayName: String {
        let leaf = URL(fileURLWithPath: session.workingDirectory).lastPathComponent
        return leaf.isEmpty ? session.workingDirectory : leaf
    }

    private var hasPromptContent: Bool {
        composer.hasSubmittableContent(draftText: draftText)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(palette.border).frame(height: 1)

            transcriptArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.canvasBg)

            if let errorMessage = session.errorMessage, !errorMessage.isEmpty {
                errorBanner(errorMessage)
            }

            composerArea
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvasBg)
        .overlay {
            ConversationImageLightboxOverlay(
                state: $imageLightbox,
                onOpenInTab: { item in
                    if let url = item.fileURL {
                        AgentMarkdownHostActions.presentFilePreview(url)
                    }
                },
                onAnnotate: { item, _ in
                    if let matched = composer.attachments.first(where: { $0.id.uuidString == item.id }) {
                        composer.annotatingAttachment = matched
                    }
                }
            )
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("visual-agent-streaming-canvas")
        .onAppear {
            session.startInitialPromptIfNeeded(binding.initialPrompt)
            composer.focusInputTrigger &+= 1
            onMetadataChange?(session.sessionTitle, session.isRunning)
        }
        .onChange(of: session.sessionTitle) { _, title in
            onMetadataChange?(title, session.isRunning)
        }
        .onChange(of: session.isRunning) { _, running in
            onMetadataChange?(session.sessionTitle, running)
        }
        .task(id: "\(session.sourceID)|\(session.workingDirectory)") {
            catalog = await AgentLiveModelCatalogLoader.loadAsync(
                agentID: session.sourceID,
                workingDirectory: session.workingDirectory
            )
        }
    }

    // MARK: - Header (intentionally omits any Terminal switch button)

    private var header: some View {
        HStack(spacing: 10) {
            AgentBrandIcon(source: session.sourceID, size: 18)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(session.sessionTitle ?? session.displayName)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)

                    Text(String(localized: "Streaming"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule().fill(AdeckHighlight.softFill(for: colorScheme))
                        )
                        .help(String(localized: "Streaming mode — switching back to Terminal is disabled for this tab."))
                        .accessibilityIdentifier("visual-agent-streaming-badge")
                }

                HStack(spacing: 5) {
                    Text(session.displayName)
                    Text(verbatim: "·")
                    Text(workspaceDisplayName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.system(size: 11))
                .foregroundStyle(palette.textSecondary)
                .help(session.workingDirectory)
            }

            Spacer(minLength: 8)

            if session.isRunning {
                Button {
                    session.stopCurrentTurn()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9, weight: .semibold))
                        Text(String(localized: "Stop"))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.red)
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.red.opacity(0.12))
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Stop streaming turn"))
                .accessibilityIdentifier("visual-agent-streaming-stop-button")
            }

            Button(action: onStartNewSession) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(palette.hoverBg.opacity(0.6))
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "New Agent Session"))
            .accessibilityLabel(String(localized: "New Agent Session"))

            Button(action: {
                session.stopCurrentTurn()
                onClose()
            }) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(palette.hoverBg.opacity(0.6))
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(
                ShortcutTooltipFormatter.tooltip(
                    String(localized: "Close Tab"),
                    ghosttyAction: "close_surface",
                    fallback: "⌘W"
                )
            )
            .commandShortcutOverlayBadge(
                ShortcutTooltipFormatter.shortcutDisplay(
                    forGhosttyAction: "close_surface",
                    fallback: "⌘W"
                ),
                style: .overlay,
                alignment: .bottom,
                compact: true,
                offset: CGSize(width: 0, height: 7)
            )
            .accessibilityLabel(String(localized: "Close Tab"))
            .accessibilityIdentifier("visual-agent-streaming-close-button")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(palette.headerBg)
    }

    // MARK: - Transcript

    @ViewBuilder
    private var transcriptArea: some View {
        let currentTurns = session.turns
        if currentTurns.isEmpty {
            VStack(spacing: 10) {
                AgentBrandIcon(source: session.sourceID, size: 28)
                Text(String(localized: "Streaming session ready"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text(String(localized: "Send a message to stream responses directly from AdeckDaemon."))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let doc = AgentSessionConversationBuilder.buildDocument(
                turns: currentTurns,
                hiddenTurnCount: 0,
                isLoadingEarlierTurns: false,
                isSessionRunning: session.isRunning,
                isSessionWaitingAttention: false,
                workingDirectory: session.workingDirectory,
                palette: palette,
                expansionState: expansionState,
                copiedPromptTurnID: copiedPromptTurnID,
                materializedImageURLs: [:],
                runningStatusText: session.streamingStatus
            )
            let rev = makeDocumentRevision(turns: currentTurns)
            WincConversationView(
                document: doc,
                documentRevision: rev,
                isDark: palette.isDark,
                fontSize: 13.5,
                searchQuery: "",
                searchOptions: AgentSessionSearchOptions(),
                activeSearchMatchIndex: nil,
                searchScrollToken: 0,
                scrollToBottomToken: scrollToBottomTrigger,
                scrollToTurnID: nil,
                scrollToTurnToken: 0,
                initialScrollToBottom: true,
                isPinnedToBottom: true,
                preserveAnchorOnPrepend: false,
                onAction: { action in
                    handleConversationAction(action, turns: currentTurns)
                }
            )
            .id(session.sessionID)
        }
    }

    private func makeDocumentRevision(turns: [AgentConversationTurn]) -> Int {
        var hasher = Hasher()
        hasher.combine(turns.count)
        hasher.combine(session.isRunning)
        hasher.combine(session.streamingText?.utf8.count ?? -1)
        hasher.combine(session.streamingActivities.count)
        hasher.combine(session.streamingStatus)
        hasher.combine(palette.isDark)
        hasher.combine(expansionState.expandedPromptTurnIDs)
        hasher.combine(expansionState.expandedMessageBlockIDs)
        hasher.combine(expansionState.expandedToolIDs)
        hasher.combine(expansionState.expandedToolGroupIDs)
        hasher.combine(copiedPromptTurnID)
        if let last = turns.last {
            hasher.combine(last.id)
            hasher.combine(last.responses.count)
            hasher.combine(last.responses.last?.text.utf8.count ?? 0)
            hasher.combine(last.tools.count)
        }
        return hasher.finalize()
    }

    private func handleConversationAction(
        _ action: WincConversationAction,
        turns: [AgentConversationTurn]
    ) {
        switch action {
        case .toggleMessageExpand(_, let blockID):
            if expansionState.expandedMessageBlockIDs.contains(blockID) {
                expansionState.expandedMessageBlockIDs.remove(blockID)
            } else {
                expansionState.expandedMessageBlockIDs.insert(blockID)
            }
        case .togglePromptExpand(let turnID):
            if expansionState.expandedPromptTurnIDs.contains(turnID) {
                expansionState.expandedPromptTurnIDs.remove(turnID)
            } else {
                expansionState.expandedPromptTurnIDs.insert(turnID)
            }
        case .steerPrompt, .toggleChecklistCard, .copyChecklistMarkdown, .copyChecklistStep:
            break
        case .toggleToolStep(_, let toolID):
            if expansionState.expandedToolIDs.contains(toolID) {
                expansionState.expandedToolIDs.remove(toolID)
            } else {
                expansionState.expandedToolIDs.insert(toolID)
            }
        case .toggleToolGroup(_, let groupID):
            if expansionState.expandedToolGroupIDs.contains(groupID) {
                expansionState.expandedToolGroupIDs.remove(groupID)
            } else {
                expansionState.expandedToolGroupIDs.insert(groupID)
            }
        case .copyPrompt(let turnID):
            if let text = turns.first(where: { $0.id == turnID })?.prompt?.text, !text.isEmpty {
                AgentSessionClipboard.copy(text)
                copiedPromptTurnID = turnID
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.4))
                    if copiedPromptTurnID == turnID {
                        copiedPromptTurnID = nil
                    }
                }
            }
        case .copyPromptTextOnly(let turnID):
            if let text = turns.first(where: { $0.id == turnID })?.prompt?.text, !text.isEmpty {
                AgentSessionClipboard.copy(text)
            }
        case .openFile(let path):
            AgentMarkdownHostActions.presentFilePreview(URL(fileURLWithPath: path))
        case .openURL(let urlString):
            if let url = URL(string: urlString) {
                NSWorkspace.shared.open(url)
            }
        default:
            break
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button {
                session.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(palette.isDark ? 0.14 : 0.10))
    }

    // MARK: - Composer

    private var composerArea: some View {
        AgentComposerBaseView(
            controller: composer,
            agentID: session.sourceID,
            sessionID: session.sessionID,
            workingDirectory: session.workingDirectory,
            placeholder: String(
                format: String(localized: "Message %@…"),
                session.displayName
            ),
            palette: palette,
            outerBackground: palette.canvasBg,
            isInteractiveInputMounted: true,
            persistsDraft: false,
            autoFocusOnSessionChange: true,
            allowSlashCommands: false,
            skillPrefix: nil,
            onPreviewImages: { items, index in
                guard let next = ConversationImageLightboxState(items: items, currentIndex: index) else {
                    return
                }
                withAnimation(.easeOut(duration: 0.16)) {
                    imageLightbox = next
                }
            },
            draftText: $draftText,
            onSubmit: { _ in
                submitFollowUp()
            },
            topContent: { EmptyView() },
            leadingControls: {
                modelMenu
                if !availableEffortOptions.isEmpty {
                    effortMenu
                }
                if !selectablePermissionModes.isEmpty {
                    permissionMenu
                }
            },
            trailingControls: {
                if session.isRunning && !hasPromptContent {
                    Button {
                        session.stopCurrentTurn()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(Color.red))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Stop streaming turn"))
                } else {
                    Button {
                        submitFollowUp()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(
                                hasPromptContent
                                    ? (palette.isDark ? Color.black : Color.white)
                                    : palette.textDim
                            )
                            .frame(width: 26, height: 26)
                            .background(
                                Circle().fill(
                                    hasPromptContent
                                        ? (palette.isDark ? Color.white : Color.primary)
                                        : palette.hoverBg
                                )
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!hasPromptContent)
                    .help(String(localized: "Send (Enter)"))
                    .accessibilityIdentifier("visual-agent-streaming-send-button")
                }
            }
        )
    }

    private var modelMenu: some View {
        Menu {
            Button(String(localized: "Default model")) {
                session.selectedModelID = nil
            }
            if !catalog.options.isEmpty {
                Divider()
                ForEach(catalog.options.prefix(24)) { opt in
                    Button(opt.displayName) {
                        session.selectedModelID = opt.id.isEmpty ? nil : opt.id
                    }
                }
            }
        } label: {
            Text(activeModelLabel)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(palette.textSecondary)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(palette.hoverBg.opacity(0.65))
                )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Select model"))
    }

    private var effortMenu: some View {
        Menu {
            Button(String(localized: "Default")) {
                session.selectedEffort = nil
            }
            Divider()
            ForEach(availableEffortOptions, id: \.rawValue) { effort in
                Button(effort.rawValue.capitalized) {
                    session.selectedEffort = effort
                }
            }
        } label: {
            Text(session.selectedEffort?.rawValue.capitalized ?? String(localized: "Effort"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.textSecondary)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(palette.hoverBg.opacity(0.65))
                )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Reasoning effort"))
    }

    private var permissionMenu: some View {
        let mode = session.selectedPermissionMode
        return Menu {
            ForEach(selectablePermissionModes) { option in
                Button(option.localizedTitle) {
                    session.selectedPermissionMode = option
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: mode.iconName)
                    .font(.system(size: 10.5))
                Text(mode.localizedTitle)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(mode.isWarningTint ? Self.fullAccessAmber : palette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        mode.isWarningTint
                            ? Self.fullAccessAmber.opacity(0.14)
                            : palette.hoverBg.opacity(0.65)
                    )
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Permission mode"))
    }

    private func submitFollowUp() {
        guard hasPromptContent else { return }
        let composed = composer.composePayload(draftText: draftText)
        guard !composed.payload.isEmpty else { return }
        if !composed.trimmedText.isEmpty {
            composer.recordSentAndClear(trimmedText: composed.trimmedText, draftText: $draftText)
        } else {
            draftText = ""
            composer.attachments.removeAll()
        }
        session.sendPrompt(composed.payload)
        scrollToBottomTrigger &+= 1
    }
}
#endif
