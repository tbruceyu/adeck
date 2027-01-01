import SwiftUI

struct BotChatSheet: View {
    @ObservedObject var store: MobileStore
    @ObservedObject private var bots: MobileBotObserver
    @ObservedObject private var deviceChannel: MobileDeviceChannelManager
    @ObservedObject private var offlineQueue: MobileOfflineMessageQueue
    @ObservedObject private var dictation = MobileDictationManager.shared
    let device: RemoteDevice
    let embeddedInWorkspaceShell: Bool
    let inboxBadgeCount: Int
    let onOpenDrawer: (() -> Void)?
    let onOpenHistory: ((String?) -> Void)?
    @State private var confirmStop = false
    @State private var showingHistory = false
    @State private var showingQuickCommands = false
    @State private var renamingSession: BotConversationSummary?
    @State private var renameDraft = ""
    @State private var deletingSession: BotConversationSummary?
    @State private var previewFilePath: String?
    @State private var imageLightbox: MobileImageLightboxState?
    @State private var scrollToBottomTrigger: UInt64 = 0
    @State private var localNotice: String?
    @State private var localError: String?
    @State private var noticeTask: Task<Void, Never>?
    @State private var dictationToken: UUID?
    @StateObject private var botStreamReveal = MobileResponseStreamRevealController()
    @State private var composerFocused = false

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    init(
        store: MobileStore,
        device: RemoteDevice,
        embeddedInWorkspaceShell: Bool = false,
        inboxBadgeCount: Int = 0,
        onOpenDrawer: (() -> Void)? = nil,
        onOpenHistory: ((String?) -> Void)? = nil
    ) {
        self.store = store
        bots = store.bots
        deviceChannel = store.deviceChannel
        offlineQueue = store.offlineQueue
        self.device = device
        self.embeddedInWorkspaceShell = embeddedInWorkspaceShell
        self.inboxBadgeCount = inboxBadgeCount
        self.onOpenDrawer = onOpenDrawer
        self.onOpenHistory = onOpenHistory
    }

    var body: some View {
        ZStack(alignment: .leading) {
            VStack(spacing: 0) {
                if embeddedInWorkspaceShell {
                    embeddedTopHeaderBar
                    Rectangle().fill(Theme.hairline).frame(height: 1)
                }
                if deviceChannel.activeDeviceID == device.id,
                   let mismatch = deviceChannel.hostKeyMismatch {
                    hostKeyMismatchBanner(mismatch)
                }
                ZStack {
                    Theme.bg.ignoresSafeArea()
                    transcript
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                composer
            }
            .accessibilityHidden(!embeddedInWorkspaceShell && showingHistory)

            if !embeddedInWorkspaceShell && showingHistory {
                Color.black.opacity(0.38)
                    .ignoresSafeArea(edges: .bottom)
                    .transition(.opacity)
                    .onTapGesture {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
                            showingHistory = false
                        }
                    }

                historySidebar
                    .frame(width: 292)
                    .transition(.move(edge: .leading))
                    .zIndex(1)
            }
        }
        .overlay {
            MobileImageLightboxOverlay(
                state: $imageLightbox,
                store: store,
                onOpenFullViewer: { path in
                    previewFilePath = path
                }
            )
        }
        .navigationTitle("Bots")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar((!embeddedInWorkspaceShell && imageLightbox == nil) ? .visible : .hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            if !embeddedInWorkspaceShell {
                ToolbarItem(placement: .principal) {
                    botPickerMenu
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        composerFocused = false
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
                            showingHistory.toggle()
                        }
                    } label: {
                        Image(systemName: "sidebar.left")
                    }
                    .accessibilityLabel(Text("History"))

                    Button {
                        composerFocused = false
                        Task {
                            await bots.createNewSession()
                            if showingHistory {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
                                    showingHistory = false
                                }
                            }
                        }
                    } label: {
                        if bots.creatingSession {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "square.and.pencil")
                        }
                    }
                    .disabled(bots.creatingSession || bots.availability != .available)
                    .accessibilityLabel(Text("New Session"))
                }
            }
        }
        .task {
            if bots.snapshot == nil && !bots.loading {
                bots.refresh()
            }
            await bots.refreshBotProfiles()
        }
        .onAppear {
            registerBotDictationHandler()
            syncBotStreamReveal(seedOnly: true)
        }
        .onChange(of: scrollKey) { _, _ in
            syncBotStreamReveal(seedOnly: false)
        }
        .onChange(of: bots.selectedConversationID) { _, _ in
            syncBotStreamReveal(seedOnly: true)
        }
        .onChange(of: bots.inputDisabled) { _, disabled in
            if disabled {
                composerFocused = false
            }
        }
        .onChange(of: dictation.error) { _, newError in
            if let newError, !newError.isEmpty {
                localError = newError
            }
        }
        .onDisappear {
            dictation.unregisterInsertHandler(dictationToken)
            dictationToken = nil
            noticeTask?.cancel()
            noticeTask = nil
            botStreamReveal.finishImmediately()
        }
        .sheet(isPresented: $showingQuickCommands) {
            QuickCommandsSheet(
                store: store,
                deviceID: device.id,
                preferredKind: .prompt,
                cwd: nil
            ) { command in
                let current = bots.draft
                let next = current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? command.body
                    : "\(current)\n\(command.body)"
                bots.setDraft(next)
            }
        }
        .sheet(isPresented: Binding(
            get: { previewFilePath != nil },
            set: { if !$0 { previewFilePath = nil } }
        )) {
            if let previewFilePath {
                NavigationStack {
                    RemoteFileViewerView(
                        store: store,
                        deviceID: device.id,
                        filePath: previewFilePath
                    )
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { self.previewFilePath = nil }
                        }
                    }
                }
            }
        }
        .alert("Stop Bot?", isPresented: $confirmStop) {
            Button("Keep Running", role: .cancel) {}
            Button("Stop", role: .destructive) {
                Task { await bots.cancelActiveRun() }
            }
        } message: {
            Text("Already launched or instructed Agents will continue. Prior effects will not be reverted.")
        }
        .alert(
            String(localized: "Rename Session"),
            isPresented: Binding(
                get: { renamingSession != nil },
                set: { if !$0 { renamingSession = nil } }
            )
        ) {
            TextField(String(localized: "Session Name"), text: $renameDraft)
            Button(String(localized: "Cancel"), role: .cancel) {
                renamingSession = nil
            }
            Button(String(localized: "Save")) {
                if let target = renamingSession {
                    let nextTitle = renameDraft
                    renamingSession = nil
                    Task { await bots.renameSession(target.id, title: nextTitle) }
                }
            }
        } message: {
            Text("Enter a new name for this Bot session. Leave empty to reset.")
        }
        .alert(
            String(localized: "Delete Session?"),
            isPresented: Binding(
                get: { deletingSession != nil },
                set: { if !$0 { deletingSession = nil } }
            )
        ) {
            Button(String(localized: "Cancel"), role: .cancel) {
                deletingSession = nil
            }
            Button(String(localized: "Delete"), role: .destructive) {
                if let target = deletingSession {
                    deletingSession = nil
                    Task { await bots.deleteSession(target.id) }
                }
            }
        } message: {
            Text("This permanently deletes the session's conversation history.")
        }
    }

    private var activeBot: RemoteBotProfile {
        if let profile = bots.botProfiles.first(where: { $0.id == bots.selectedBotID }) {
            return profile
        }
        if let profile = bots.botProfiles.first(where: { $0.id == bots.snapshot?.conversation.effectiveBotID }) {
            return profile
        }
        let fallbackID = bots.snapshot?.conversation.effectiveBotID ?? bots.selectedBotID
        return RemoteBotProfile(id: fallbackID, title: fallbackID)
    }

    private var sidebarSessions: [BotConversationSummary] {
        bots.sessions.filter { $0.effectiveBotID == bots.selectedBotID }
    }

    private var embeddedTopHeaderBar: some View {
        HStack(spacing: 10) {
            Button {
                dismissComposerKeyboard()
                onOpenDrawer?()
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: 34, height: 34)
                    if inboxBadgeCount > 0 {
                        Circle()
                            .fill(Theme.attention)
                            .frame(width: 8, height: 8)
                            .offset(x: -3, y: 4)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Open sidebar"))

            Menu {
                ForEach(bots.botProfiles) { profile in
                    Button {
                        bots.selectBot(profile.id)
                    } label: {
                        if profile.id == bots.selectedBotID {
                            Label(profile.displayName, systemImage: "checkmark")
                        } else {
                            Label(profile.displayName, systemImage: BotVisualStyle.symbolName(for: profile.id) ?? "sparkles")
                        }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    BotAvatarBadge(
                        profile: activeBot,
                        size: 26,
                        isRunning: bots.snapshot?.isRunning == true,
                        hasAttention: bots.snapshot?.activeRun?.state.requiresConfiguration == true
                            || !(bots.snapshot?.openAttentions.isEmpty ?? true),
                        ringColor: Theme.bg
                    )
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(activeBot.displayName)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(Theme.textTertiary)
                        }
                        statusLabel
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Select Bot"))

            if let onOpenHistory {
                Button {
                    dismissComposerKeyboard()
                    onOpenHistory(activeBot.id)
                    MobileHaptics.light()
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("History"))
            }

            Button {
                dismissComposerKeyboard()
                Task { await bots.createNewSession(agentID: activeBot.id) }
                MobileHaptics.light()
            } label: {
                if bots.creatingSession {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 32, height: 32)
                } else {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(bots.availability == .available ? Theme.textPrimary : Theme.textTertiary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .disabled(bots.creatingSession || bots.availability != .available)
            .accessibilityLabel(Text("New Session"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var botPickerMenu: some View {
        Menu {
            ForEach(bots.botProfiles) { profile in
                Button {
                    bots.selectBot(profile.id)
                } label: {
                    if profile.id == bots.selectedBotID {
                        Label(profile.displayName, systemImage: "checkmark")
                    } else {
                        Label(profile.displayName, systemImage: BotVisualStyle.symbolName(for: profile.id) ?? "sparkles")
                    }
                }
            }
        } label: {
            VStack(spacing: 1) {
                HStack(spacing: 5) {
                    BotAvatarBadge(profile: activeBot, size: 18, ringColor: Theme.bg)
                    Text(activeBot.displayName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                }
                statusLabel
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("Select Bot"))
    }

    private var botPickerChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(bots.botProfiles) { profile in
                    Button {
                        bots.selectBot(profile.id)
                    } label: {
                        HStack(spacing: 5) {
                            BotIcon(size: 13, style: .branded)
                            Text(profile.displayName)
                                .font(.system(size: 12, weight: profile.id == bots.selectedBotID ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(profile.id == bots.selectedBotID ? Theme.textPrimary : Theme.textSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            profile.id == bots.selectedBotID
                                ? Theme.accent.opacity(0.16)
                                : Theme.surfaceRaised
                        )
                        .clipShape(Capsule())
                        .overlay(
                            Capsule().stroke(
                                profile.id == bots.selectedBotID ? Theme.accent.opacity(0.45) : Theme.border,
                                lineWidth: 1
                            )
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Switch to \(profile.displayName)"))
                }
            }
            .padding(.horizontal, 14)
        }
    }

    private var historySidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Label("History", systemImage: "clock.arrow.circlepath")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Button {
                    Task {
                        await bots.createNewSession()
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
                            showingHistory = false
                        }
                    }
                } label: {
                    if bots.creatingSession {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(
                                bots.availability == .available ? Theme.accent : Theme.textTertiary
                            )
                    }
                }
                .disabled(bots.creatingSession || bots.availability != .available)
                .accessibilityLabel(Text("New Session"))
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 12)

            if let sidebarError = bots.error {
                ErrorBannerView(
                    message: sidebarError,
                    onRetry: { bots.refresh() },
                    onDismiss: { bots.dismissError() }
                )
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }

            workingDirectoryCard
                .padding(.horizontal, 14)
                .padding(.bottom, 10)

            botPickerChips
                .padding(.bottom, 12)

            Divider().overlay(Theme.border)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if sidebarSessions.isEmpty {
                        ContentUnavailableView(
                            "No sessions for this Bot",
                            systemImage: "clock.arrow.circlepath",
                            description: Text("Start a new conversation with \(activeBot.displayName).")
                        )
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.top, 24)
                    } else {
                        ForEach(sidebarSessions) { session in
                            sessionRow(session)
                        }
                    }
                }
                .padding(10)
            }
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.sidebarBg, ignoresSafeAreaEdges: .bottom)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 1)
        }
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(Theme.border)
                .frame(width: 1)
                .ignoresSafeArea(edges: .bottom)
        }
        .overlay(alignment: .trailing) {
            // Hardware-composited edge gradient avoids CoreAnimation off-screen
            // shadow blur passes across the live scrolling history list.
            LinearGradient(
                colors: [Color.black.opacity(0.20), Color.black.opacity(0.06), .clear],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: 14)
            .offset(x: 14)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }

    private var workingDirectoryCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Label("Bot Workspaces", systemImage: "folder")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 4)
            }
            Text(activeBot.defaultWorkspace ?? BotWorkspaceInfo.defaultRootDisplayPath)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(fill: Theme.surfaceDeep)
    }

    private func sessionRow(_ session: BotConversationSummary) -> some View {
        let isSelected = session.id == (bots.selectedConversationID ?? bots.snapshot?.conversation.id)
        let isMutating = bots.mutatingSessionIDs.contains(session.id)
        let hasTitle = session.hasExplicitTitle
        return HStack(alignment: .top, spacing: 6) {
            Button {
                scrollToBottomTrigger &+= 1
                bots.selectSession(session.id)
                MobileHaptics.selection()
                withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
                    showingHistory = false
                }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .center, spacing: 5) {
                        if session.pinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.accent)
                        }
                        Text(hasTitle ? (session.title ?? "") : String(localized: "New Session"))
                            .font(.system(size: 13, weight: hasTitle && isSelected ? .semibold : .medium))
                            .foregroundStyle(hasTitle ? Theme.textPrimary : Theme.textTertiary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if isMutating {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(Theme.textSecondary)
                        } else if session.active_run_state == .awaitingConfiguration {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.warning)
                        } else if session.active_run_state?.isActive == true {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(Theme.accent)
                        } else if session.active_run_state == .blocked || session.active_run_state == .partial {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.warning)
                        }
                    }
                    if let preview = session.preview, !preview.isEmpty {
                        Text(preview)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(2)
                    }
                    HStack(spacing: 6) {
                        if let updated = formattedSessionDate(session.updated_at) {
                            Text(updated)
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.textTertiary)
                        }
                        Spacer(minLength: 0)
                        if session.message_count > 0 {
                            Text(String(localized: "\(session.message_count) msgs"))
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.textTertiary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                sessionMenuItems(for: session)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .disabled(isMutating)
            .accessibilityLabel(Text("Session Actions"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isSelected ? Theme.accent.opacity(0.16) : Color.clear,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .contextMenu {
            sessionMenuItems(for: session)
        }
    }

    @ViewBuilder
    private func sessionMenuItems(for session: BotConversationSummary) -> some View {
        Button {
            Task { await bots.togglePinSession(session) }
        } label: {
            Label(
                session.pinned ? String(localized: "Unpin") : String(localized: "Pin"),
                systemImage: session.pinned ? "pin.slash" : "pin"
            )
        }
        Button {
            renameDraft = session.title ?? ""
            renamingSession = session
        } label: {
            Label("Rename", systemImage: "pencil")
        }
        Divider()
        Button(role: .destructive) {
            deletingSession = session
        } label: {
            Label("Delete", systemImage: "trash")
        }
        .disabled(session.isLiveRunning)
    }

    private func formattedSessionDate(_ isoString: String?) -> String? {
        guard let isoString,
              let date = RemoteAgent.parseISO8601Date(isoString) else {
            return nil
        }
        let now = Date()
        if date >= now || now.timeIntervalSince(date) < 5 {
            return String(localized: "Just now")
        }
        return Self.relativeDateFormatter.localizedString(for: date, relativeTo: now)
    }

    private var isSwitchingSession: Bool {
        if let selected = bots.selectedConversationID,
           let current = bots.snapshot?.conversation.id,
           selected != current {
            return true
        }
        return false
    }

    private enum BotTranscriptRowItem: Identifiable, Equatable {
        case message(key: String, BotMessage, displayedContent: String?, isRevealing: Bool)
        case pendingReplyPlaceholder
        case action(BotAction)

        var id: String {
            switch self {
            case .message(let key, _, _, _):
                return key
            case .pendingReplyPlaceholder:
                return "__bot_pending_reply__"
            case .action(let action):
                return "action-" + action.id
            }
        }
    }

    private var botStreamSessionIdentity: String {
        let conversationKey = bots.snapshot?.conversation.id ?? bots.selectedConversationID ?? device.id
        return "\(device.id)::\(conversationKey)"
    }

    private func syncBotStreamReveal(seedOnly: Bool) {
        let messages = bots.snapshot?.messages ?? []
        let blocks: [MobileResponseStreamRevealController.RevealBlock] = messages.compactMap { message in
            guard message.role == .assistant else { return nil }
            return MobileResponseStreamRevealController.RevealBlock(
                id: stableMessageKey(message),
                text: message.content
            )
        }
        botStreamReveal.ingest(
            blocks: blocks,
            sessionIdentity: botStreamSessionIdentity,
            isLiveSession: bots.availability == .available && !isSwitchingSession,
            seedOnly: seedOnly || bots.isShowingCachedSnapshot
        )
    }

    private func stableMessageKey(_ message: BotMessage) -> String {
        if let opID = message.client_operation_id, !opID.isEmpty {
            return "op-\(opID)"
        }
        return message.id
    }

    private static func fnv1a64(_ string: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash == 0 ? 1 : hash
    }

    private var transcript: some View {
        let isLoadingSession = (bots.loading && bots.snapshot == nil) || (bots.loading && isSwitchingSession)
        let messages = bots.snapshot?.messages ?? []
        let actions = bots.snapshot?.actions ?? []
        let activeRevealID = botStreamReveal.activeReveal?.blockID
        let lastMessage = messages.last
        let needsPendingReplyPlaceholder: Bool = {
            guard !isLoadingSession, let lastMessage, lastMessage.role == .user else { return false }
            return lastMessage.status == .pending
                || bots.submitting
                || bots.snapshot?.isRunning == true
        }()
        let messageRows: [BotTranscriptRowItem] = isLoadingSession || messages.isEmpty
            ? []
            : messages.map { message in
                let key = stableMessageKey(message)
                if message.role == .assistant, key == activeRevealID {
                    let slice = botStreamReveal.displayMarkdown(for: key, fullText: message.content)
                    return .message(
                        key: key,
                        message,
                        displayedContent: slice.isRevealing ? slice.markdown : nil,
                        isRevealing: slice.isRevealing
                    )
                }
                return .message(key: key, message, displayedContent: nil, isRevealing: false)
            }
        let rowItems: [BotTranscriptRowItem] = isLoadingSession || messages.isEmpty
            ? []
            : messageRows
                + (needsPendingReplyPlaceholder ? [.pendingReplyPlaceholder] : [])
                + actions.map { .action($0) }
        let trailingAssistantWaitingForVisibleText: Bool = {
            guard let lastMessage, lastMessage.role == .assistant else { return false }
            let key = stableMessageKey(lastMessage)
            let displayed = (key == activeRevealID)
                ? botStreamReveal.displayMarkdown(for: key, fullText: lastMessage.content).markdown
                : lastMessage.content
            let hasVisibleText = !displayed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return !hasVisibleText
                && (lastMessage.status == .pending
                    || lastMessage.status == .streaming
                    || bots.snapshot?.isRunning == true)
        }()
        let waitingForFirstToken = needsPendingReplyPlaceholder || trailingAssistantWaitingForVisibleText
        let showsRunningFooter = !rowItems.isEmpty
            && bots.snapshot?.isRunning == true
            && (!waitingForFirstToken || bots.snapshot?.activeRun?.state.requiresConfiguration == true)
        let conversationKey = bots.snapshot?.conversation.id ?? bots.selectedConversationID ?? device.id
        let headerTitle = bots.snapshot?.conversation.title ?? ""
        let headerExplicit = bots.snapshot?.conversation.hasExplicitTitle ?? false
        let combinedRevision = Self.fnv1a64(scrollKey)
            ^ (botStreamReveal.revealRevision &* 0x9e37_79b9_7f4a_7c15)
            ^ (needsPendingReplyPlaceholder ? 0x517c_c1b7_2722_0a95 : 0)

        return Group {
            if isLoadingSession || messages.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        header
                        if isLoadingSession {
                            ProgressView("Loading conversation…")
                                .tint(Theme.accent)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 60)
                        } else {
                            emptyState
                        }
                    }
                    .padding(EdgeInsets(top: 16, leading: 18, bottom: 16, trailing: 18))
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    dismissComposerKeyboard()
                }
                .scrollDismissesKeyboard(.interactively)
            } else {
                VirtualizedTranscriptCollectionView(
                    sessionKey: "\(device.id)::\(conversationKey)",
                    items: rowItems,
                    itemsRevision: combinedRevision,
                    contentFingerprint: device.id,
                    scrollToBottomTrigger: scrollToBottomTrigger,
                    contentPadding: EdgeInsets(top: 16, leading: 18, bottom: 16, trailing: 18),
                    itemSpacing: 16,
                    showsHeader: true,
                    headerFingerprint: "\(device.name):\(headerExplicit):\(headerTitle)",
                    showsFooter: showsRunningFooter,
                    footerFingerprint: "\(showsRunningFooter):\(runStatusText):\(bots.snapshot?.activeRun?.state.requiresConfiguration == true)",
                    onTapBackground: {
                        dismissComposerKeyboard()
                    },
                    header: {
                        header
                            .padding(.bottom, 16)
                    },
                    footer: {
                        HStack(spacing: 9) {
                            if let attentions = bots.snapshot?.openAttentions, !attentions.isEmpty {
                ForEach(attentions.prefix(3)) { attention in
                    BotInlineAttentionCard(
                        attention: attention,
                        busy: false
                    ) { allow, answer in
                        Task {
                            await bots.resolveAttention(attention, allow: allow, answer: answer)
                        }
                    }
                }
            }
            if bots.snapshot?.activeRun?.state.requiresConfiguration == true {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Theme.warning)
                            } else {
                                ProgressView().tint(Theme.accent)
                            }
                            Text(runStatusText)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Theme.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 8)
                    },
                    emptyContent: {
                        EmptyView()
                    },
                    rowContent: { item in
                        switch item {
                        case .message(_, let message, let displayedContent, let isRevealing):
                            messageBubble(
                                message,
                                displayedContent: displayedContent,
                                isRevealing: isRevealing
                            )
                        case .pendingReplyPlaceholder:
                            pendingBotReplyRow
                        case .action(let action):
                            actionCard(action)
                        }
                    },
                    jumpButton: { scrollToBottom in
                        Button(action: scrollToBottom) {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.down")
                                    .font(.system(size: 11, weight: .bold))
                                Text("Bottom")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(Theme.surfaceRaised.opacity(0.95))
                            .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
                            .clipShape(Capsule())
                            .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 16)
                        .padding(.bottom, 12)
                    }
                )
            }
        }
    }

    private var header: some View {
        let hasTitle = bots.snapshot?.conversation.hasExplicitTitle ?? false
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(device.name, systemImage: "desktopcomputer")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .layoutPriority(1)
                Spacer(minLength: 4)
                Text(hasTitle ? (bots.snapshot?.conversation.title ?? "") : String(localized: "New Session"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(hasTitle ? Theme.textSecondary : Theme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
                Text(activeBot.defaultWorkspace ?? BotWorkspaceInfo.defaultRootDisplayPath)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .card()
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(spacing: 8) {
                BotIcon(size: 48, style: .branded)
                Text("Start with an objective")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                Text("Describe the work below. Review the task graph and worker configuration before starting execution.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            exampleButton("Plan a review of the current project's changes, with separate implementation and verification tasks.")
            exampleButton("Create a task graph to investigate this project's failing tests. Do not start workers yet.")
        }
        .padding(.top, 24)
    }

    private func exampleButton(_ text: String) -> some View {
        Button {
            bots.setDraft(String(localized: String.LocalizationValue(text)))
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "arrow.up.left")
                    .foregroundStyle(Theme.accent)
                Text(LocalizedStringKey(text))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(14)
            .card(fill: Theme.surfaceRaised)
        }
        .buttonStyle(.plain)
        .disabled(bots.inputDisabled)
    }

    private func dismissComposerKeyboard() {
        if composerFocused {
            composerFocused = false
        }
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }

    private var pendingBotReplyRow: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                BotIcon(size: 14, style: .branded)
                Text("Bot")
            }
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(Theme.textTertiary)
            HStack(spacing: 8) {
                CodexTypingDotsView()
            }
            .frame(minHeight: 24, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func messageBubble(
        _ message: BotMessage,
        displayedContent: String? = nil,
        isRevealing: Bool = false
    ) -> some View {
        if message.role == .user {
            CodexUserPromptBubble(
                text: message.content,
                opacity: message.status == .pending ? 0.92 : 1.0,
                isSending: message.status == .pending,
                onOpenImagePaths: { paths, index in
                    presentRemoteImageLightbox(paths: paths, selectedIndex: index)
                }
            )
        } else {
            let renderedText = displayedContent ?? message.content
            let hasVisibleText = !renderedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    if message.role == .assistant {
                        BotIcon(size: 14, style: .branded)
                    } else {
                        Image(systemName: "info.circle")
                    }
                    Text(message.role == .assistant ? "Bot" : "System")
                    if (message.status == .streaming || isRevealing) && hasVisibleText {
                        ProgressView().controlSize(.mini).tint(Theme.textSecondary)
                    }
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Theme.textTertiary)
                if !hasVisibleText {
                    if message.status == .pending
                        || message.status == .streaming
                        || (message.role == .assistant && bots.snapshot?.isRunning == true) {
                        HStack(spacing: 8) {
                            CodexTypingDotsView()
                        }
                        .frame(minHeight: 24, alignment: .leading)
                    }
                } else {
                    RichMarkdownView(
                        markdown: renderedText,
                        workingDirectory: nil,
                        fontSize: 15,
                        enableInlineTextSelection: false,
                        onOpenFile: { path in
                            if MobileImageLightboxState.isSupportedRasterImagePath(path) {
                                presentRemoteImageLightbox(paths: [path], selectedIndex: 0)
                            } else {
                                previewFilePath = path
                            }
                        }
                    )
                    .inPlaceMessageMenu(
                        copyText: message.content,
                        isMarkdown: true
                    )
                }
                if message.status == .canceled || message.status == .failed {
                    Text(message.status == .canceled ? "Stopped" : "Failed")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(message.status == .failed ? Theme.danger : Theme.textTertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func actionCard(_ action: BotAction) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: actionIcon(action.kind))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(actionColor(action.state))
                .frame(width: 30, height: 30)
                .background(actionColor(action.state).opacity(0.13))
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(actionTitle(action.kind))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                    Text(actionStateText(action.state))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(actionColor(action.state))
                }
                if let summary = action.result_summary ?? action.request_summary, !summary.isEmpty {
                    Text(summary)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(3)
                }
            }
        }
        .padding(12)
        .card(fill: Theme.surfaceDeep)
    }

    private var activeConversationID: String? {
        bots.selectedConversationID ?? bots.snapshot?.conversation.id
    }

    private func presentRemoteImageLightbox(paths: [String], selectedIndex: Int) {
        let items = paths.enumerated().map { idx, path in
            MobileImageLightboxItem.remote(
                deviceID: device.id,
                path: path,
                ordinal: paths.count > 1 ? idx + 1 : nil
            )
        }
        guard let next = MobileImageLightboxState(items: items, currentIndex: selectedIndex) else {
            return
        }
        composerFocused = false
        withAnimation(.easeOut(duration: 0.16)) {
            imageLightbox = next
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let errorMessage = localError ?? bots.error {
                ErrorBannerView(
                    message: errorMessage,
                    onRetry: {
                        localError = nil
                        bots.refresh()
                    },
                    onDismiss: {
                        localError = nil
                        bots.dismissError()
                    }
                )
            } else if let localNotice {
                Label(localNotice, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.success)
            }
            let queuedBotItems = offlineQueue.items(
                targetKind: .bot,
                deviceID: device.id,
                sessionID: activeConversationID
            )
            if !queuedBotItems.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(queuedBotItems) { item in
                        HStack(spacing: 8) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.warning)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.text)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(1)
                                Text(item.lastError ?? String(localized: "Queued · sends automatically on reconnect"))
                                    .font(.system(size: 10))
                                    .foregroundStyle(item.lastError != nil ? Theme.danger : Theme.textSecondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if item.lastError != nil && bots.availability == .available {
                                Button(String(localized: "Retry")) {
                                    bots.retryOfflineMessage(id: item.id)
                                }
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                                .buttonStyle(.plain)
                            }
                            Button {
                                offlineQueue.remove(id: item.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .accessibilityLabel(Text("Remove queued message"))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Theme.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.warning.opacity(0.35)))
                    }
                }
            }
            if let attentions = bots.snapshot?.openAttentions, !attentions.isEmpty {
                ForEach(attentions.prefix(3)) { attention in
                    BotInlineAttentionCard(
                        attention: attention,
                        busy: false
                    ) { allow, answer in
                        Task {
                            await bots.resolveAttention(attention, allow: allow, answer: answer)
                        }
                    }
                }
            }
            if bots.snapshot?.activeRun?.state.requiresConfiguration == true {
                Label(
                    "Worker dispatch is locked until you confirm configuration on your remote host.",
                    systemImage: "lock.fill"
                )
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.warning)
            } else if bots.availability == .unsupported || bots.availability == .unavailable {
                Label(availabilityText, systemImage: availabilityIcon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
            }
            let composerLocked = bots.availability != .offline && bots.inputDisabled
            CodexComposerView(
                text: Binding(
                    get: { bots.draft },
                    set: { bots.setDraft($0) }
                ),
                placeholder: String(localized: "Ask \(activeBot.displayName) to coordinate work…"),
                isFocused: $composerFocused,
                isEffectivelyOffline: bots.availability == .offline,
                // Bot follow-ups are queued locally while a run is active; keep the
                // composer and send action enabled rather than showing a blocking spinner.
                isSending: false,
                isAgentRunning: bots.snapshot?.isRunning == true,
                isStopping: bots.stopping,
                canSend: canSend,
                supportsAttachments: false,
                isLoadingAttachment: false,
                isEditable: !composerLocked,
                selectedSkill: nil,
                isDictationListening: dictation.isListening,
                sendAccessibilityLabel: bots.availability == .offline
                    ? "Queue message for Bot"
                    : "Send to Bot",
                onOpenQuickCommands: {
                    showingQuickCommands = true
                },
                onToggleDictation: {
                    registerBotDictationHandler()
                    composerFocused = true
                    dictation.toggle()
                },
                onSend: submitComposer,
                onStop: {
                    confirmStop = true
                }
            ) {
                EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(Theme.bg)
    }

    private func showNotice(_ message: String) {
        localError = nil
        localNotice = message
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(3.0))
            guard !Task.isCancelled else { return }
            localNotice = nil
        }
    }

    private var canSend: Bool {
        let hasText = !bots.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasText else { return false }
        if bots.availability == .offline { return true }
        return !bots.inputDisabled
    }

    private func registerBotDictationHandler() {
        dictationToken = dictation.registerLiveFieldHandler(
            read: { bots.draft },
            write: { bots.setDraft($0) }
        )
    }

    private func submitComposer() {
        if dictation.isListening {
            dictation.stop(commit: false, clearOutput: true)
        }
        guard canSend else { return }
        composerFocused = false
        scrollToBottomTrigger &+= 1
        if bots.availability == .offline {
            if bots.enqueueOfflineMessage() != nil {
                MobileHaptics.light()
                showNotice(String(localized: "Queued offline — will send automatically on reconnect."))
            } else {
                MobileHaptics.error()
                localError = String(localized: "Offline queue is full. Remove a queued message and try again.")
            }
            return
        }
        botStreamReveal.markExpectingLiveReply(sessionIdentity: botStreamSessionIdentity)
        MobileHaptics.light()
        Task { await bots.submit() }
    }

    private var statusLabel: some View {
        HStack(spacing: 5) {
            if deviceChannel.isEncrypted(for: device.id) {
                MobileE2EEBadge(
                    mode: MobileE2EEConnectionMode(deviceTransport: deviceChannel.transport),
                    fingerprint: deviceChannel.hostKeyFingerprint ?? device.e2ee_key_fingerprint,
                    style: .compact
                )
            }
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            Text(statusText)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(Theme.textSecondary)
    }

    private func hostKeyMismatchBanner(_ mismatch: RemoteHostKeyMismatchInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "lock.trianglebadge.exclamationmark.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.danger)
                Text(String(localized: "Host encryption key changed"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.danger)
                Spacer()
                Button(String(localized: "Trust New Key")) {
                    deviceChannel.trustUpdatedHostKeyAndReconnect()
                    bots.refresh()
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Theme.danger)
                .clipShape(Capsule())
                .buttonStyle(.plain)
            }
            Text("\(mismatch.pinnedFingerprint) → \(mismatch.receivedFingerprint)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Theme.surfaceDeep)
    }

    private var statusText: String {
        if bots.availability == .available && !bots.connected {
            return deviceChannel.state == .connecting
                ? deviceChannel.stage.localizedDescription
                : String(localized: "Reconnecting…")
        }
        if bots.isRefreshing {
            return String(localized: "Syncing…")
        }
        if bots.snapshot?.isRunning == true { return runStatusText }
        switch bots.availability {
        case .loading: return String(localized: "Loading…")
        case .available: return String(localized: "Connected")
        case .offline: return String(localized: "Remote host offline")
        case .unsupported: return String(localized: "Bots unavailable")
        case .unavailable: return String(localized: "Unavailable")
        }
    }

    private var runStatusText: String {
        switch bots.snapshot?.activeRun?.state {
        case .planning: String(localized: "Planning")
        case .awaitingConfiguration: String(localized: "Awaiting worker configuration")
        case .queued: String(localized: "Queued")
        case .dispatching: String(localized: "Starting…")
        case .running: String(localized: "Working…")
        case .verifying: String(localized: "Verifying")
        case .cancelRequested: String(localized: "Stopping…")
        default: String(localized: "Working…")
        }
    }

    private var statusColor: Color {
        if bots.snapshot?.activeRun?.state.requiresConfiguration == true { return Theme.warning }
        if bots.availability == .offline { return Theme.warning }
        if bots.availability == .available && !bots.connected { return Theme.warning }
        if bots.snapshot?.isRunning == true { return Theme.accent }
        return bots.availability == .available ? Theme.success : Theme.textTertiary
    }

    private var availabilityText: String {
        switch bots.availability {
        case .loading: String(localized: "Loading Bots…")
        case .offline: String(localized: "Remote host offline — messages will queue and send on reconnect.")
        case .unsupported: String(localized: "Update Adeck on this remote host to use Bots.")
        case .unavailable: String(localized: "Bots are temporarily unavailable.")
        case .available: ""
        }
    }

    private var availabilityIcon: String {
        switch bots.availability {
        case .offline: "desktopcomputer.trianglebadge.exclamationmark"
        case .unsupported: "arrow.down.app"
        default: "exclamationmark.triangle"
        }
    }

    private var scrollKey: String {
        let messages = bots.snapshot?.messages ?? []
        let actions = bots.snapshot?.actions ?? []
        let messageKey = messages.map {
            "\($0.id):\($0.revision):\($0.content.count)"
        }.joined(separator: "|")
        let actionKey = actions.map {
            "\($0.id):\($0.state.rawValue):\(($0.result_summary ?? $0.request_summary ?? "").count)"
        }.joined(separator: "|")
        return messageKey + "|" + actionKey + "|" + (bots.snapshot?.activeRun?.state.rawValue ?? "")
    }

    private func actionTitle(_ kind: BotActionKind) -> String {
        switch kind {
        case .inspectWorkspace: String(localized: "Inspect workspace")
        case .assignAgent: String(localized: "Assign Agent")
        case .launchAgent: String(localized: "Launch Agent")
        case .unknown: String(localized: "Agent Action")
        }
    }

    private func actionIcon(_ kind: BotActionKind) -> String {
        switch kind {
        case .inspectWorkspace: "folder.badge.gearshape"
        case .assignAgent: "arrowshape.turn.up.right"
        case .launchAgent: "plus.circle"
        case .unknown: "sparkles"
        }
    }

    private func actionStateText(_ state: BotActionState) -> String {
        switch state {
        case .started: String(localized: "Started")
        case .accepted: String(localized: "Accepted")
        case .delivered: String(localized: "Delivered")
        case .observed: String(localized: "Observed")
        case .unknown: String(localized: "Confirming…")
        case .failed: String(localized: "Failed")
        }
    }

    private func actionColor(_ state: BotActionState) -> Color {
        switch state {
        case .observed, .delivered: Theme.success
        case .failed: Theme.danger
        case .unknown: Theme.warning
        default: Theme.accent
        }
    }
}
