import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct BotChatSheet: View {
    @ObservedObject var store: MobileStore
    @ObservedObject private var bots: MobileBotObserver
    @ObservedObject private var agentsObserver: MobileAgentObserver
    @ObservedObject private var deviceChannel: MobileDeviceChannelManager
    @ObservedObject private var offlineQueue: MobileOfflineMessageQueue
    @ObservedObject private var followUpStore = CodexMobileFollowUpStore.shared
    @ObservedObject private var dictation = MobileDictationManager.shared
    let device: RemoteDevice
    let embeddedInWorkspaceShell: Bool
    let inboxBadgeCount: Int
    let onOpenDrawer: (() -> Void)?
    let onOpenHistory: ((String?) -> Void)?
    @State private var confirmStop = false
    @State private var showingHistory = false
    @State private var showingQuickCommands = false
    @State private var showingSkills = false
    @State private var showingCommands = false
    @State private var showingModelPicker = false
    @State private var showingDirectoryBrowser = false
    @State private var showingPhotoPicker = false
    @State private var showingFileImporter = false
    @State private var showingCameraPicker = false
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @StateObject private var attachmentCoordinator = MobileComposerAttachmentCoordinator()
    @State private var annotatingAttachment: CodexMobileComposerAttachment?
    @State private var selectedSkill: RemoteAgentSkill?
    @State private var draftController: CodexComposerDraftController
    @State private var workspaceFiles: [String] = []
    @State private var workspaceFilesLoadedKey: String?
    @State private var workspaceFilesTask: Task<Void, Never>?
    @State private var botProfilesRefreshTask: Task<Void, Never>?
    @State private var lastBotProfilesLoadedAt: Date?
    @State private var historyNavigator = CodexMobileHistoryNavigator()
    @State private var renamingSession: BotConversationSummary?
    @State private var renameDraft = ""
    @State private var deletingSession: BotConversationSummary?
    @State private var previewFileTarget: RemoteFilePreviewSheetTarget?
    @State private var imageLightbox: MobileImageLightboxState?
    @State private var scrollToBottomTrigger: UInt64 = 0
    @State private var localNotice: String?
    @State private var localError: String?
    @State private var noticeTask: Task<Void, Never>?
    @State private var dictationToken: UUID?
    @State private var botStreamReveal = MobileResponseStreamRevealController()

    private var draftText: String { draftController.text }
    private var composerFocused: Bool {
        get { draftController.isFocused }
        nonmutating set { draftController.isFocused = newValue }
    }
    private var activeTrigger: CodexMobileTrigger? {
        get { draftController.activeTrigger }
        nonmutating set { draftController.activeTrigger = newValue }
    }
    private var caretUTF16: Int {
        get { draftController.caretUTF16 }
        nonmutating set { draftController.caretUTF16 = newValue }
    }
    private var requestedCaretUTF16: Int? {
        get { draftController.requestedCaretUTF16 }
        nonmutating set { draftController.requestedCaretUTF16 = newValue }
    }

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
        agentsObserver = store.agents
        deviceChannel = store.deviceChannel
        offlineQueue = store.offlineQueue
        self.device = device
        self.embeddedInWorkspaceShell = embeddedInWorkspaceShell
        self.inboxBadgeCount = inboxBadgeCount
        self.onOpenDrawer = onOpenDrawer
        self.onOpenHistory = onOpenHistory
        _draftController = State(initialValue: CodexComposerDraftController(initialText: store.bots.draft))
    }

    var body: some View {
        withBotAlerts(
            withBotSheets(
                withBotLifecycle(mainContent)
            )
        )
    }

    private var mainContent: some View {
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
                onAnnotate: { item, _ in
                    if let matched = attachmentCoordinator.attachments.first(where: { $0.id.uuidString == item.id }) {
                        annotatingAttachment = matched
                    }
                },
                onOpenFullViewer: { path in
                    previewFileTarget = RemoteFilePreviewSheetTarget(deviceID: device.id, filePath: path)
                }
            )
        }
        .photosPicker(
            isPresented: $showingPhotoPicker,
            selection: $selectedPhotos,
            maxSelectionCount: max(1, attachmentCoordinator.remainingSlots),
            matching: .any(of: [.images, .videos])
        )
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                Task { await loadFileAttachments(from: urls) }
            case .failure:
                localError = String(localized: "Some selected files could not be attached.")
                MobileHaptics.warning()
            }
        }
        .fullScreenCover(isPresented: $showingCameraPicker) {
            CodexCameraImagePicker { captured in
                Task { await attachUIImage(captured) }
            }
            .ignoresSafeArea()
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
    }

    private func withBotLifecycle<Content: View>(_ content: Content) -> some View {
        content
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
                draftController.resetDraft(bots.draft)
                historyNavigator.reset()
            }
            .onChange(of: bots.draft) { _, nextDraft in
                if draftController.text != nextDraft {
                    draftController.resetDraft(nextDraft)
                }
            }
            .onChange(of: selectedPhotos) { _, items in
                guard !items.isEmpty else { return }
                let picked = items
                selectedPhotos = []
                Task { await loadAttachments(from: picked) }
            }
            .onChange(of: effectiveExecution.workspacePath) { _, _ in
                if let selectedSkill, !selectedSkill.isAvailable(in: effectiveExecution.workspacePath) {
                    self.selectedSkill = nil
                }
                if case .fileMention = activeTrigger {
                    ensureWorkspaceFilesLoaded()
                }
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
                workspaceFilesTask?.cancel()
                workspaceFilesTask = nil
                botProfilesRefreshTask?.cancel()
                botProfilesRefreshTask = nil
                botStreamReveal.finishImmediately()
            }
    }

    private func withBotSheets<Content: View>(_ content: Content) -> some View {
        content
            .sheet(isPresented: $showingModelPicker) {
                modelPickerSheet
            }
            .sheet(isPresented: $showingDirectoryBrowser) {
                NavigationStack {
                    AgentDirectoryBrowserView(store: store, deviceID: device.id) { path in
                        bots.setWorkspacePath(path, forBotID: activeBot.id)
                        MobileHaptics.selection()
                    }
                }
            }
            .sheet(isPresented: $showingSkills) {
                SkillPickerSheet(skills: availableSkills) { skill in
                    selectedSkill = skill
                    showingSkills = false
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showingCommands) {
                SlashCommandPickerSheet(commands: slashCommands) { command in
                    applyBotDraft(
                        AgentSlashCommandPrompt.inserting(commandName: command.name, into: draftText),
                        moveCaretToEnd: true
                    )
                    selectedSkill = nil
                    showingCommands = false
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showingQuickCommands) {
                QuickCommandsSheet(
                    store: store,
                    deviceID: device.id,
                    preferredKind: .prompt,
                    cwd: effectiveExecution.workspacePath
                ) { command in
                    let current = draftText
                    let next = current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? command.body
                        : "\(current)\n\(command.body)"
                    applyBotDraft(next, moveCaretToEnd: true)
                }
            }
            .sheet(item: $annotatingAttachment) { target in
                annotationSheet(for: target)
            }
            .sheet(item: $previewFileTarget) { target in
                NavigationStack {
                    RemoteFileViewerView(
                        store: store,
                        deviceID: target.deviceID,
                        filePath: target.filePath
                    )
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { self.previewFileTarget = nil }
                        }
                    }
                }
            }
    }

    private var modelPickerSheet: some View {
        let eff = effectiveExecution
        let models = BotComposerSupport.catalogModels(for: eff.coordinatorCLI, catalog: deviceCatalog)
        let efforts = BotComposerSupport.effortOptions(
            for: eff.coordinatorCLI,
            modelID: eff.modelID,
            catalog: deviceCatalog
        )
        let hasModelOverride = bots.executionOverrides(forBotID: activeBot.id)
            .model?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty == false
        return BotModelPickerSheet(
            models: models,
            currentModelID: eff.modelID,
            effortOptions: efforts,
            currentEffort: CodexMobileEffortOption(rawConfigValue: eff.reasoningEffort),
            onSelectEffort: { chosenEffort in
                bots.setReasoningEffort(chosenEffort.rawValue, forBotID: activeBot.id)
                MobileHaptics.selection()
            },
            onResetToDefault: hasModelOverride ? {
                bots.setModel(nil, forBotID: activeBot.id)
                MobileHaptics.selection()
            } : nil
        ) { chosenID, displayName, chosenEffort in
            showingModelPicker = false
            bots.setModel(chosenID, effort: chosenEffort?.rawValue, forBotID: activeBot.id)
            MobileHaptics.success()
            showNotice(String(format: String(localized: "Switched model: %@"), displayName))
        }
        .presentationDetents([.medium, .large])
    }

    private func annotationSheet(for target: CodexMobileComposerAttachment) -> some View {
        let source = target.previewImage ?? UIImage()
        return ImagePinAnnotatorView(sourceImage: source) { annotatedImage, items in
            Task {
                do {
                    let result = try await AgentImageAttachmentProcessor.processUIImage(annotatedImage)
                    attachmentCoordinator.updateAnnotation(
                        id: target.id,
                        attachment: result.attachment,
                        previewImage: result.preview,
                        prompt: "annotated"
                    )
                } catch {
                    self.localError = String(localized: "The annotated image could not be compressed.")
                }
                let updated = MobileImageAnnotationPromptFormatter.appendingNotes(
                    items,
                    to: draftText
                )
                applyBotDraft(updated, moveCaretToEnd: true)
            }
        }
    }

    private func withBotAlerts<Content: View>(_ content: Content) -> some View {
        content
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
                .message(
                    key: stableMessageKey(message),
                    message,
                    displayedContent: nil,
                    isRevealing: false
                )
            }
        let rowItems: [BotTranscriptRowItem] = isLoadingSession || messages.isEmpty
            ? []
            : messageRows
                + (needsPendingReplyPlaceholder ? [.pendingReplyPlaceholder] : [])
                + actions.map { .action($0) }
        let trailingAssistantWaitingForVisibleText: Bool = {
            guard let lastMessage, lastMessage.role == .assistant else { return false }
            let hasVisibleText = !lastMessage.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
                    isActivelyStreaming: botStreamReveal.activeBlockID != nil || bots.snapshot?.isRunning == true,
                    reuseClassKey: { item in
                        switch item {
                        case .message(_, let message, _, _):
                            return message.role == .user ? 0 : 1
                        case .action:
                            return 2
                        case .pendingReplyPlaceholder:
                            return 3
                        }
                    },
                    contextMenuPayload: { item in
                        guard case .message(_, let message, _, _) = item else { return nil }
                        return TranscriptContextMenuPayload(
                            copyText: message.content,
                            isMarkdown: message.role != .user
                        )
                    },
                    onTapBackground: {
                        dismissComposerKeyboard()
                    },
                    header: {
                        header
                            .padding(.bottom, 16)
                    },
                    footer: {
                        HStack(spacing: 9) {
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
                        case .message(let key, let message, _, _):
                            messageBubble(
                                message,
                                messageKey: key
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
            applyBotDraft(String(localized: String.LocalizationValue(text)), moveCaretToEnd: true)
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
        messageKey: String
    ) -> some View {
        if message.role == .user {
            let pendingLocal = message.id.hasPrefix("optimistic-")
                ? bots.pendingAttachments(forOptimisticMessageID: message.id)
                : []
            CodexUserPromptBubble(
                entryID: messageKey,
                text: message.content,
                opacity: message.status == .pending ? 0.92 : 1.0,
                isSending: message.status == .pending,
                attachmentCount: message.localAttachmentCount,
                enableInPlaceMenu: false,
                onOpenImagePaths: { paths, index in
                    presentRemoteImageLightbox(paths: paths, selectedIndex: index)
                },
                onOpenFilePath: { path in
                    previewFileTarget = RemoteFilePreviewSheetTarget(deviceID: device.id, filePath: path)
                },
                onTapAttachmentCount: pendingLocal.isEmpty ? nil : {
                    presentOptimisticAttachmentsLightbox(for: message.id)
                }
            )
        } else {
            BotAssistantBubbleView(
                messageKey: messageKey,
                message: message,
                streamReveal: message.role == .assistant ? botStreamReveal : nil,
                enableInPlaceMenu: false,
                isConversationRunning: bots.snapshot?.isRunning == true,
                workingDirectory: effectiveExecution.workspacePath,
                onOpenFile: { path in
                    if MobileImageLightboxState.isSupportedRasterImagePath(path) {
                        presentRemoteImageLightbox(paths: [path], selectedIndex: 0)
                    } else {
                        previewFileTarget = RemoteFilePreviewSheetTarget(deviceID: device.id, filePath: path)
                    }
                }
            )
            .equatable()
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
            let promptHistory = followUpStore.history(
                deviceID: device.id,
                sessionID: botHistorySessionKey
            )
            let isBotRunning = bots.snapshot?.isRunning == true
            let placeholderText = isBotRunning
                ? String(localized: "Queue a follow-up…")
                : String(localized: "Ask \(activeBot.displayName) to coordinate work…")
            let hasBlockingUploads = attachmentCoordinator.hasInFlightUploads
                || attachmentCoordinator.hasFailedUploads
            let hasAttachments = !attachmentCoordinator.attachments.isEmpty
            let isOffline = bots.availability == .offline
            let inputDisabled = bots.inputDisabled
            let currentEngineID = effectiveExecution.coordinatorCLI
            let currentBots = mentionableBots
            let currentFiles = workspaceFiles
            let currentSlash = slashCommands
            let currentSkills = availableSkills
            let completionSig = "\(currentEngineID)|\(currentBots.count)|\(currentFiles.count)|\(currentSlash.count)|\(currentSkills.count)"

            CodexThreadComposerHost(
                draftController: draftController,
                savedSessionMode: .live,
                isSocketOffline: isOffline,
                hasBlockingUploads: hasBlockingUploads,
                hasAttachments: hasAttachments,
                placeholder: placeholderText,
                isEffectivelyOffline: isOffline,
                isAgentRunning: isBotRunning,
                isStopping: bots.stopping,
                isLoadingAttachment: attachmentCoordinator.isPreparing,
                isEditable: !composerLocked,
                canSendOverride: { hasText in
                    guard hasText || hasAttachments else { return false }
                    if isOffline { return true }
                    return !inputDisabled
                },
                selectedSkill: selectedSkill,
                attachments: attachmentCoordinator.attachments,
                transferSummary: attachmentCoordinator.transferSummary,
                completionSourceSignature: completionSig,
                resolveCompletions: { trigger in
                    BotComposerSupport.inlineCompletions(
                        trigger: trigger,
                        engineID: currentEngineID,
                        availableBots: currentBots,
                        workspaceFiles: currentFiles,
                        slashCommands: currentSlash,
                        skills: currentSkills
                    )
                },
                supportsBotMentions: !currentBots.isEmpty,
                recentPrompts: promptHistory,
                isDictationListening: dictation.isListening,
                sendAccessibilityLabel: isOffline
                    ? "Queue message for Bot"
                    : "Send to Bot",
                onDraftChanged: { newValue in
                    bots.setDraftSilently(newValue)
                },
                onTextOrCaretChanged: { nextText, nextCaret in
                    updateInlineTrigger(text: nextText, caret: nextCaret)
                },
                onRemoveSkill: { selectedSkill = nil },
                onOpenSkills: { showingSkills = true },
                onOpenSlashCommands: { showingCommands = true },
                onOpenQuickCommands: { showingQuickCommands = true },
                onOpenPhotoPicker: { showingPhotoPicker = true },
                onOpenFilePicker: { showingFileImporter = true },
                onOpenCamera: { showingCameraPicker = true },
                onPasteImage: { image in
                    Task { await attachUIImage(image) }
                },
                onInsertTrigger: { token in
                    insertInlineTrigger(token)
                },
                onSelectRecentPrompt: { prompt in
                    applyBotDraft(prompt, moveCaretToEnd: true)
                    composerFocused = true
                },
                onSelectCompletion: { item in
                    acceptInlineCompletion(item)
                },
                onDismissCompletion: {
                    draftController.clearTrigger()
                },
                onPreviewAttachment: { target in
                    if target.isImage && target.previewImage != nil {
                        presentComposerImageLightbox(selected: target)
                    } else if let remotePath = target.attachment.uploadedRemotePath {
                        previewFileTarget = RemoteFilePreviewSheetTarget(deviceID: device.id, filePath: remotePath)
                    }
                },
                onAnnotateAttachment: { target in
                    if target.isImage && target.previewImage != nil {
                        annotatingAttachment = target
                    }
                },
                onRetryAttachment: { id in
                    attachmentCoordinator.retryUpload(
                        id: id,
                        api: store.api,
                        deviceID: device.id,
                        transportMode: store.mode
                    )
                },
                onRetryFailedAttachments: {
                    attachmentCoordinator.retryAllFailed(
                        api: store.api,
                        deviceID: device.id,
                        transportMode: store.mode
                    )
                },
                onCancelUploads: {
                    attachmentCoordinator.cancelActiveUploads()
                },
                onRemoveAttachment: { id in
                    attachmentCoordinator.remove(id: id)
                },
                onHistoryUp: {
                    handleBotHistoryUp()
                },
                onHistoryDown: {
                    handleBotHistoryDown()
                },
                onToggleDictation: {
                    registerBotDictationHandler()
                    composerFocused = true
                    dictation.toggle()
                },
                onSend: submitComposer,
                onSteerNow: nil,
                onStop: {
                    confirmStop = true
                }
            ) {
                BotComposerLeadingChips(
                    effective: effectiveExecution,
                    overrides: bots.executionOverrides(forBotID: activeBot.id),
                    catalog: deviceCatalog,
                    isOffline: bots.availability != .available,
                    onSelectEngine: { engineID in
                        bots.setCoordinatorCLI(engineID, forBotID: activeBot.id)
                        MobileHaptics.selection()
                    },
                    onOpenModelPicker: {
                        showingModelPicker = true
                    },
                    onSelectEffort: { effort in
                        bots.setReasoningEffort(effort?.rawValue, forBotID: activeBot.id)
                        MobileHaptics.selection()
                    },
                    onSelectPermissionMode: { mode in
                        bots.setPermissionMode(mode?.rawValue, forBotID: activeBot.id)
                        MobileHaptics.selection()
                    },
                    onSelectWorkspace: { path in
                        bots.setWorkspacePath(path, forBotID: activeBot.id)
                        MobileHaptics.selection()
                    },
                    onOpenDirectoryBrowser: {
                        showingDirectoryBrowser = true
                    }
                )
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(Theme.bg)
    }

    private var deviceCatalog: RemoteAgentCatalog {
        agentsObserver.catalogs[device.id] ?? .empty
    }

    private var effectiveExecution: EffectiveBotExecution {
        bots.effectiveExecution(for: activeBot)
    }

    private var botHistorySessionKey: String {
        "bot::\(activeBot.id)"
    }

    private var availableSkills: [RemoteAgentSkill] {
        deviceCatalog.skills.filter { $0.isAvailable(in: effectiveExecution.workspacePath) }
    }

    private var slashCommands: [AgentSlashCommandOption] {
        BotComposerSupport.slashCommands(
            for: effectiveExecution.coordinatorCLI,
            catalog: deviceCatalog,
            skills: availableSkills
        )
    }

    private var mentionableBots: [CodexMobileBotMention] {
        guard bots.availability != .unsupported else { return [] }
        return CodexMobileBotMention.fromProfiles(bots.botProfiles)
    }

    private func applyBotDraft(_ next: String, moveCaretToEnd: Bool = false) {
        draftController.text = next
        bots.setDraftSilently(next)
        if moveCaretToEnd {
            let end = (next as NSString).length
            draftController.caretUTF16 = end
            draftController.requestedCaretUTF16 = end
        }
    }

    private func updateInlineTrigger(text: String, caret: Int) {
        let caps = CodexMobileAgentCapabilities.forAgent(effectiveExecution.coordinatorCLI)
        let (_, detected) = draftController.syncTriggerIfNeeded(
            text: text,
            caret: caret,
            skillPrefix: caps.skillPrefix
        )
        if case .fileMention = detected {
            ensureBotProfilesLoaded()
            ensureWorkspaceFilesLoaded()
        }
    }

    private func ensureBotProfilesLoaded() {
        guard bots.availability == .available else { return }
        if let last = lastBotProfilesLoadedAt, Date().timeIntervalSince(last) < 30 {
            return
        }
        guard botProfilesRefreshTask == nil else { return }
        lastBotProfilesLoadedAt = Date()
        botProfilesRefreshTask = Task {
            defer { botProfilesRefreshTask = nil }
            await bots.refreshBotProfiles()
        }
    }

    private func ensureWorkspaceFilesLoaded() {
        guard bots.availability == .available,
              let api = store.api,
              let cwd = effectiveExecution.workspacePath,
              !cwd.isEmpty else { return }
        let key = "\(device.id)::\(cwd)"
        if workspaceFilesLoadedKey == key, !workspaceFiles.isEmpty { return }
        workspaceFilesTask?.cancel()
        workspaceFilesTask = Task {
            let files = await CodexMobileWorkspaceFileCache.shared.fetchFiles(
                api: api,
                deviceID: device.id,
                cwd: cwd
            )
            guard !Task.isCancelled else { return }
            workspaceFiles = files
            workspaceFilesLoadedKey = key
        }
    }

    private func insertInlineTrigger(_ token: String) {
        let current = draftText
        let next: String
        if current.isEmpty {
            next = token
        } else if current.hasSuffix(" ") || current.hasSuffix("\n") {
            next = current + token
        } else {
            next = current + " " + token
        }
        applyBotDraft(next, moveCaretToEnd: true)
        composerFocused = true
        updateInlineTrigger(text: next, caret: caretUTF16)
    }

    private func acceptInlineCompletion(_ item: CodexMobileCompletionItem) {
        guard let trigger = activeTrigger else { return }
        let replaced = CodexMobileTriggerParser.replacing(
            trigger: trigger,
            in: draftText,
            with: item.insertionText
        )
        draftController.clearTrigger()
        draftController.text = replaced.text
        bots.setDraftSilently(replaced.text)
        caretUTF16 = replaced.caretUTF16
        requestedCaretUTF16 = replaced.caretUTF16
        MobileHaptics.light()
    }

    private func handleBotHistoryUp() -> Bool {
        let current = draftText
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty || historyNavigator.isBrowsing else { return false }
        let history = followUpStore.history(deviceID: device.id, sessionID: botHistorySessionKey)
        guard let recalled = historyNavigator.stepBackward(currentDraft: current, history: history) else {
            return false
        }
        applyBotDraft(recalled, moveCaretToEnd: true)
        return true
    }

    private func handleBotHistoryDown() -> Bool {
        guard historyNavigator.isBrowsing else { return false }
        let history = followUpStore.history(deviceID: device.id, sessionID: botHistorySessionKey)
        guard let next = historyNavigator.stepForward(history: history) else { return false }
        applyBotDraft(next, moveCaretToEnd: true)
        return true
    }

    private func presentComposerImageLightbox(selected target: CodexMobileComposerAttachment) {
        let imageAttachments = attachmentCoordinator.attachments.filter { $0.isImage && $0.previewImage != nil }
        let items = imageAttachments.enumerated().compactMap { idx, item -> MobileImageLightboxItem? in
            guard let preview = item.previewImage else { return nil }
            return MobileImageLightboxItem.local(
                preview,
                id: item.id.uuidString,
                title: item.attachment.filename,
                ordinal: imageAttachments.count > 1 ? idx + 1 : nil,
                supportsAnnotate: !item.attachment.isUploadedPath
            )
        }
        let idx = imageAttachments.firstIndex(where: { $0.id == target.id }) ?? 0
        guard let next = MobileImageLightboxState(items: items, currentIndex: idx) else {
            return
        }
        composerFocused = false
        withAnimation(.easeOut(duration: 0.16)) {
            imageLightbox = next
        }
    }

    private func presentOptimisticAttachmentsLightbox(for optimisticID: String) {
        let pending = bots.pendingAttachments(forOptimisticMessageID: optimisticID)
        let imageItems = pending.filter { $0.isImage && $0.previewImage != nil }
        guard !imageItems.isEmpty else { return }
        let items = imageItems.enumerated().compactMap { idx, item -> MobileImageLightboxItem? in
            guard let preview = item.previewImage else { return nil }
            return MobileImageLightboxItem.local(
                preview,
                id: item.id.uuidString,
                title: item.attachment.filename,
                ordinal: imageItems.count > 1 ? idx + 1 : nil,
                supportsAnnotate: false
            )
        }
        guard let next = MobileImageLightboxState(items: items, currentIndex: 0) else {
            return
        }
        composerFocused = false
        withAnimation(.easeOut(duration: 0.16)) {
            imageLightbox = next
        }
    }

    private func loadAttachments(from items: [PhotosPickerItem]) async {
        let error = await attachmentCoordinator.loadPhotosAndVideos(
            from: items,
            api: store.api,
            deviceID: device.id,
            transportMode: store.mode
        )
        if let error {
            localNotice = nil
            localError = error
        } else {
            localError = nil
        }
    }

    private func loadFileAttachments(from urls: [URL]) async {
        let error = await attachmentCoordinator.loadFiles(
            from: urls,
            api: store.api,
            deviceID: device.id,
            transportMode: store.mode
        )
        if let error {
            localNotice = nil
            localError = error
        } else {
            localError = nil
        }
    }

    private func attachUIImage(_ image: UIImage) async {
        if let error = await attachmentCoordinator.attachUIImage(image) {
            localError = error
        } else {
            localError = nil
        }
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
        guard !attachmentCoordinator.hasInFlightUploads,
              !attachmentCoordinator.hasFailedUploads else { return false }
        let hasText = draftText.hasNonWhitespaceContent
        guard hasText || !attachmentCoordinator.attachments.isEmpty else { return false }
        if bots.availability == .offline { return true }
        return !bots.inputDisabled
    }

    private func registerBotDictationHandler() {
        dictationToken = dictation.registerLiveFieldHandler(
            read: { draftText },
            write: { next in
                applyBotDraft(next, moveCaretToEnd: true)
            }
        )
    }

    private func submitComposer() {
        if dictation.isListening {
            dictation.stop(commit: false, clearOutput: true)
        }
        guard canSend else { return }
        draftController.clearTrigger()
        historyNavigator.reset()

        let rawDraft = draftText
        let attachmentsSnapshot = attachmentCoordinator.attachments
        let skillToSend = selectedSkill
        let finalText = AgentSkillPrompt.build(
            skillName: skillToSend?.name,
            text: rawDraft,
            imageDefaultText: RemoteAttachmentPromptDefaults.defaultText(for: attachmentsSnapshot.map(\.attachment))
        )

        if bots.availability == .offline {
            if !attachmentsSnapshot.isEmpty {
                localNotice = nil
                localError = String(localized: "Attachments cannot be queued offline. Remove them or wait to reconnect.")
                MobileHaptics.warning()
                return
            }
            bots.setDraft(skillToSend != nil ? finalText : rawDraft)
            if bots.enqueueOfflineMessage() != nil {
                draftController.resetDraft("")
                selectedSkill = nil
                composerFocused = false
                scrollToBottomTrigger &+= 1
                MobileHaptics.light()
                showNotice(String(localized: "Queued offline — will send automatically on reconnect."))
            } else {
                MobileHaptics.error()
                localError = String(localized: "Offline queue is full. Remove a queued message and try again.")
            }
            return
        }

        // Frame-0 commit: clear input, local attachments, and skill synchronously
        // before async handoff so typing latency stays at 0 ms.
        draftController.resetDraft("")
        composerFocused = false
        let attachmentsToSend = attachmentCoordinator.consumeReadyAttachmentsForSubmit()
        selectedPhotos = []
        selectedSkill = nil
        localError = nil
        if rawDraft.hasNonWhitespaceContent {
            followUpStore.recordHistory(rawDraft, deviceID: device.id, sessionID: botHistorySessionKey)
        }
        scrollToBottomTrigger &+= 1
        botStreamReveal.markExpectingLiveReply(sessionIdentity: botStreamSessionIdentity)
        MobileHaptics.light()
        let overrides = bots.executionOverrides(forBotID: activeBot.id)
        let accountID = store.activeAccountID ?? "default"
        Task {
            await bots.submit(
                text: finalText,
                attachments: attachmentsToSend,
                overrides: overrides,
                accountID: accountID
            )
        }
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

/// Tail-isolated Bot assistant/system bubble so 30 Hz reveal ticks only
/// re-render the single actively streaming cell instead of the whole sheet.
private struct BotAssistantBubbleView: View, Equatable {
    let messageKey: String
    let message: BotMessage
    let streamReveal: MobileResponseStreamRevealController?
    var enableInPlaceMenu: Bool = true
    let isConversationRunning: Bool
    let workingDirectory: String?
    let onOpenFile: (String) -> Void

    nonisolated static func == (lhs: BotAssistantBubbleView, rhs: BotAssistantBubbleView) -> Bool {
        lhs.messageKey == rhs.messageKey
            && lhs.message == rhs.message
            && lhs.streamReveal === rhs.streamReveal
            && lhs.enableInPlaceMenu == rhs.enableInPlaceMenu
            && lhs.isConversationRunning == rhs.isConversationRunning
            && lhs.workingDirectory == rhs.workingDirectory
    }

    private func resolvedStreamDisplay() -> (markdown: String, isRevealing: Bool) {
        guard let streamReveal,
              !messageKey.isEmpty,
              streamReveal.activeBlockID == messageKey else {
            return (message.content, false)
        }
        // Only the active streaming Bot bubble observes `activeRevealedChars`.
        let revealedChars = streamReveal.activeRevealedChars
        let fullText = message.content
        guard revealedChars < fullText.count else {
            return (fullText, false)
        }
        let prefix = MobileResponseStreamRevealController.safeMarkdownPrefix(
            fullText,
            maxChars: revealedChars
        )
        return (prefix, true)
    }

    var body: some View {
        let stream = resolvedStreamDisplay()
        let renderedText = stream.markdown
        let hasVisibleText = !renderedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                if message.role == .assistant {
                    BotIcon(size: 14, style: .branded)
                } else {
                    Image(systemName: "info.circle")
                }
                Text(message.role == .assistant ? "Bot" : "System")
                if (message.status == .streaming || stream.isRevealing) && hasVisibleText {
                    ProgressView().controlSize(.mini).tint(Theme.textSecondary)
                }
            }
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(Theme.textTertiary)

            if !hasVisibleText {
                if message.status == .pending
                    || message.status == .streaming
                    || (message.role == .assistant && isConversationRunning) {
                    HStack(spacing: 8) {
                        CodexTypingDotsView()
                    }
                    .frame(minHeight: 24, alignment: .leading)
                }
            } else {
                let richView = RichMarkdownView(
                    markdown: renderedText,
                    workingDirectory: workingDirectory,
                    fontSize: 15,
                    enableInlineTextSelection: false,
                    isStreaming: stream.isRevealing || message.status == .streaming,
                    onOpenFile: onOpenFile
                )
                if enableInPlaceMenu {
                    richView.inPlaceMessageMenu(
                        copyText: message.content,
                        isMarkdown: true
                    )
                } else {
                    richView
                }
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
