#if os(macOS)
import AppKit
import AdeckHUD
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

// MARK: - Bot Settings Navigation Models

enum AdeckDaemonBotSettingsTab: String, CaseIterable, Identifiable, Sendable {
    case profile
    case channels
    case schedules
    case sessions

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .profile: return String(localized: "Profile & Soul")
        case .channels: return String(localized: "Channels")
        case .schedules: return String(localized: "Scheduled Tasks")
        case .sessions: return String(localized: "Sessions")
        }
    }
}

struct AdeckDaemonBotSettingsRequest: Identifiable, Equatable {
    let id = UUID()
    /// Existing Bot to edit, or `nil` when creating a new Bot.
    let bot: VaultAgentProfile?
    let initialTab: AdeckDaemonBotSettingsTab

    init(bot: VaultAgentProfile? = nil, initialTab: AdeckDaemonBotSettingsTab = .profile) {
        self.bot = bot
        self.initialTab = initialTab
    }
}

// MARK: - Orca-Style Bot Visual Identity

enum AdeckDaemonBotVisualStyle {
    private static let customColors: [Color] = [
        TabRailAdaptiveColor.adaptiveAccentColor(red: 0.36, green: 0.42, blue: 0.92),
        TabRailAdaptiveColor.adaptiveAccentColor(red: 0.14, green: 0.62, blue: 0.56),
        TabRailAdaptiveColor.adaptiveAccentColor(red: 0.86, green: 0.44, blue: 0.18),
        TabRailAdaptiveColor.adaptiveAccentColor(red: 0.62, green: 0.34, blue: 0.88),
        TabRailAdaptiveColor.adaptiveAccentColor(red: 0.20, green: 0.54, blue: 0.86),
        TabRailAdaptiveColor.adaptiveAccentColor(red: 0.78, green: 0.30, blue: 0.54),
        TabRailAdaptiveColor.adaptiveAccentColor(red: 0.24, green: 0.66, blue: 0.38),
    ]

    private static let assistantColor = TabRailAdaptiveColor.adaptiveAccentColor(red: 0.38, green: 0.44, blue: 0.94)
    private static let devopsColor = TabRailAdaptiveColor.adaptiveAccentColor(red: 0.12, green: 0.64, blue: 0.56)
    private static let feishuColor = TabRailAdaptiveColor.adaptiveAccentColor(red: 0.16, green: 0.52, blue: 0.96)
    private static let wechatColor = TabRailAdaptiveColor.adaptiveAccentColor(red: 0.12, green: 0.72, blue: 0.38)
    private static let webhookColor = TabRailAdaptiveColor.adaptiveAccentColor(red: 0.62, green: 0.42, blue: 0.88)

    static func accentColor(for botID: String) -> Color {
        switch botID.lowercased() {
        case "assistant":
            return assistantColor
        case "coder":
            return AdeckHighlight.accent
        case "devops":
            return devopsColor
        default:
            var hash: UInt64 = 14695981039346656037
            for byte in botID.utf8 {
                hash ^= UInt64(byte)
                hash &*= 1099511628211
            }
            return customColors[Int(hash % UInt64(customColors.count))]
        }
    }

    static func symbolName(for botID: String) -> String? {
        switch botID.lowercased() {
        case "assistant": return "sparkles"
        case "coder": return "chevron.left.forwardslash.chevron.right"
        case "devops": return "server.rack"
        default: return nil
        }
    }

    static func monogram(for bot: VaultAgentProfile) -> String {
        let source = bot.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = source.isEmpty ? bot.name : source
        let words = effective.split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "_" })
        if words.count >= 2, let first = words[0].first, let second = words[1].first,
           first.isASCII && second.isASCII {
            return String([first, second]).uppercased()
        }
        return String(effective.prefix(1)).uppercased()
    }

    static func channelColor(for kind: String) -> Color {
        switch kind.lowercased() {
        case "feishu_cli", "feishu":
            return feishuColor
        case "wechat_claw", "wechat":
            return wechatColor
        case "webhook":
            return webhookColor
        default:
            return .secondary
        }
    }

    static func channelIcon(for kind: String) -> String {
        switch kind.lowercased() {
        case "feishu_cli", "feishu":
            return "paperplane.fill"
        case "wechat_claw", "wechat":
            return "message.fill"
        case "webhook":
            return "link"
        default:
            return "bubble.left.and.bubble.right.fill"
        }
    }

    static func channelShortTitle(for kind: String) -> String {
        switch kind.lowercased() {
        case "feishu_cli", "feishu":
            return String(localized: "Feishu")
        case "wechat_claw", "wechat":
            return String(localized: "WeChat")
        case "webhook":
            return String(localized: "Webhook")
        default:
            return kind
        }
    }

    static func channelStatusColor(for channel: AdeckDaemonChannel) -> Color {
        if !channel.enabled { return .secondary }
        let lowered = channel.status.lowercased()
        if lowered.hasPrefix("error:") || lowered.contains("error") { return TabRailAdaptiveColor.waitingOrangeColor }
        if lowered == "connected" || lowered == "running" { return TabRailAdaptiveColor.runningGreenColor }
        return AdeckHighlight.foreground
    }
}

/// Orca-style rounded square avatar badge for a AdeckDaemon Bot.
struct AdeckDaemonBotAvatar: View {
    let bot: VaultAgentProfile
    var size: CGFloat = 22
    var isRunning: Bool = false
    var hasAttention: Bool = false

    private var accent: Color {
        AdeckDaemonBotVisualStyle.accentColor(for: bot.id)
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: max(5, size * 0.28), style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [accent, accent.opacity(0.76)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: size, height: size)
                .overlay {
                    if let symbol = AdeckDaemonBotVisualStyle.symbolName(for: bot.id) {
                        Image(systemName: symbol)
                            .font(.system(size: size * 0.48, weight: .semibold))
                            .foregroundStyle(.white)
                    } else {
                        Text(AdeckDaemonBotVisualStyle.monogram(for: bot))
                            .font(.system(size: size * 0.46, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: max(5, size * 0.28), style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
                )

            if hasAttention || isRunning {
                let dotSize = max(6, size * 0.30)
                Circle()
                    .fill(hasAttention ? Color.orange : Color.green)
                    .frame(width: dotSize, height: dotSize)
                    .overlay(
                        Circle()
                            .strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.2)
                    )
                    .offset(x: 2, y: 2)
            }
        }
        .frame(width: size, height: size)
    }
}

/// Compact channel indicator badge (Feishu / WeChat / Webhook) shown on Bot rows and Bot headers.
struct AdeckDaemonChannelBadgePill: View {
    let channel: AdeckDaemonChannel
    var compact: Bool = false

    private var tint: Color {
        AdeckDaemonBotVisualStyle.channelColor(for: channel.kind)
    }

    private var statusColor: Color {
        AdeckDaemonBotVisualStyle.channelStatusColor(for: channel)
    }

    var body: some View {
        if compact {
            HStack(spacing: 2.5) {
                Image(systemName: AdeckDaemonBotVisualStyle.channelIcon(for: channel.kind))
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(channel.enabled ? tint : .secondary)
                Circle()
                    .fill(statusColor)
                    .frame(width: 4.5, height: 4.5)
            }
            .padding(.horizontal, 4.5)
            .padding(.vertical, 2)
            .background(
                Capsule().fill((channel.enabled ? tint : Color.secondary).opacity(0.13))
            )
            .help("\(AdeckDaemonBotVisualStyle.channelShortTitle(for: channel.kind)): \(channel.displayBotName) (\(channel.status))")
        } else {
            HStack(spacing: 5) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 5.5, height: 5.5)
                Image(systemName: AdeckDaemonBotVisualStyle.channelIcon(for: channel.kind))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(channel.enabled ? tint : .secondary)
                Text(AdeckDaemonBotVisualStyle.channelShortTitle(for: channel.kind))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(channel.enabled ? Color.primary : Color.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 7.5)
            .padding(.vertical, 3)
            .background(
                Capsule().fill((channel.enabled ? tint : Color.secondary).opacity(0.13))
            )
            .overlay(
                Capsule().strokeBorder((channel.enabled ? tint : Color.secondary).opacity(0.24), lineWidth: 0.75)
            )
            .help("\(channel.displayBotName) · \(channel.status)")
        }
    }
}

// MARK: - Per-Bot Configuration & Channel Binding Sheet

/// Orca-style Bot Settings & Channel Binding modal sheet allowing users to:
/// 1. Create or edit a Bot (`LogicalAgent`) including its Soul/Persona, System Prompt,
///    default CLI driver, model, target, and workspace.
/// 2. Bind dedicated Feishu / Lark, WeChat Claw, or Webhook channels directly to this Bot,
///    or move existing channels between Bots without collisions.
/// 3. View and launch concurrent isolated sessions owned by this Bot.
struct AdeckDaemonBotSettingsSheet: View {
    let initialBot: VaultAgentProfile?
    let initialTab: AdeckDaemonBotSettingsTab
    var onOpenSession: ((String) -> Void)? = nil
    var onBotSaved: ((VaultAgentProfile) -> Void)? = nil
    var onBotDeleted: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = AdeckDaemonStore.shared
    @ObservedObject private var settings = AdeckDaemonSettings.shared
    @ObservedObject private var daemon = AdeckDaemonSupervisor.shared

    @State private var selectedTab: AdeckDaemonBotSettingsTab
    @State private var persistedBot: VaultAgentProfile?

    // Profile & Soul form state
    @State private var title: String
    @State private var slug: String
    @State private var descriptionText: String
    @State private var soul: String
    @State private var systemPrompt: String
    @State private var defaultTargetID: String
    @State private var defaultExecutor: String
    @State private var defaultModel: String
    @State private var defaultReasoningEffort: String
    @State private var defaultPermissionMode: String
    @State private var defaultWorkspace: String
    @State private var delegationRules: [VaultBotDelegationRule]
    @State private var isSaving = false
    @State private var formError: String?
    @State private var showDeleteConfirmation = false
    @State private var showModelPopover = false
    @State private var showWorkspacePopover = false
    @FocusState private var titleFocused: Bool

    // Channel binding state
    enum ActiveChannelBinder: Equatable {
        case none
        case feishu
        case wechat
        case webhook
    }

    @State private var activeBinder: ActiveChannelBinder = .none
    @State private var feishuController: AdeckDaemonFeishuSetupController?
    @State private var weChatChannelName = ""
    @State private var weChatQRImage: NSImage?
    @State private var weChatQRStatus: String?
    @State private var weChatPollTask: Task<Void, Never>?
    @State private var pendingWeChatChannelID: String?
    @State private var webhookName = ""
    @State private var webhookURL = ""
    @State private var channelError: String?
    @State private var channelPendingDelete: AdeckDaemonChannel?

    init(
        bot: VaultAgentProfile?,
        initialTab: AdeckDaemonBotSettingsTab = .profile,
        onOpenSession: ((String) -> Void)? = nil,
        onBotSaved: ((VaultAgentProfile) -> Void)? = nil,
        onBotDeleted: ((String) -> Void)? = nil
    ) {
        self.initialBot = bot
        self.initialTab = initialTab
        self.onOpenSession = onOpenSession
        self.onBotSaved = onBotSaved
        self.onBotDeleted = onBotDeleted

        _selectedTab = State(initialValue: bot == nil ? .profile : initialTab)
        _persistedBot = State(initialValue: bot)
        _title = State(initialValue: bot?.title ?? "")
        _slug = State(initialValue: bot?.name ?? "")
        _descriptionText = State(initialValue: bot?.description ?? "")
        _soul = State(initialValue: bot?.soul ?? "")
        _systemPrompt = State(initialValue: bot?.systemPrompt ?? "")
        let sharedSettings = AdeckDaemonSettings.shared
        let resolvedAgent: ALAgent = {
            let exec = bot?.defaultExecutor?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !exec.isEmpty, let matched = VisualAgentPreferences.catalogAgent(forAnyID: exec) {
                return matched
            }
            return sharedSettings.driverAgent
        }()
        let resolvedModel = bot?.defaultModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effectiveModelForEffort = !resolvedModel.isEmpty
            ? resolvedModel
            : (resolvedAgent.id == sharedSettings.driverAgent.id ? sharedSettings.driverModelID : "")
        let initialEffort = sharedSettings.preferredReasoningEffort(
            for: resolvedAgent,
            modelID: effectiveModelForEffort.isEmpty ? nil : effectiveModelForEffort,
            explicit: AdeckDaemonReasoningEffort(rawConfigValue: bot?.defaultReasoningEffort)
        )
        let allowedModes = AdeckDaemonSettings.selectablePermissionModes(for: resolvedAgent)
        let explicitMode = AgentLivePermissionMode(rawModeValue: bot?.defaultPermissionMode)
        let effectiveMode = sharedSettings.effectiveExecutionSettings(for: bot).permissionMode
        let initialPermissionMode: AgentLivePermissionMode = {
            if let explicitMode, allowedModes.contains(explicitMode) {
                return explicitMode
            }
            if allowedModes.contains(effectiveMode) {
                return effectiveMode
            }
            return allowedModes.contains(.fullAccess) ? .fullAccess : (allowedModes.first ?? .defaultMode)
        }()

        let normalizedInitialExecutor: String = {
            let exec = bot?.defaultExecutor?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !exec.isEmpty else { return "" }
            return VisualAgentPreferences.catalogAgent(forAnyID: exec)?.id ?? exec
        }()

        _defaultTargetID = State(initialValue: bot?.defaultTargetID ?? "local")
        _defaultExecutor = State(initialValue: normalizedInitialExecutor)
        _defaultModel = State(initialValue: bot?.defaultModel ?? "")
        _defaultReasoningEffort = State(initialValue: initialEffort?.rawValue ?? "")
        _defaultPermissionMode = State(initialValue: initialPermissionMode.rawValue)
        _defaultWorkspace = State(initialValue: bot?.defaultWorkspace ?? "")
        _delegationRules = State(initialValue: bot?.delegationRules ?? [])
    }

    private var isCreatingNew: Bool {
        persistedBot == nil
    }

    private var currentBotPreview: VaultAgentProfile {
        let effectiveSlug = sanitizedSlug
        return VaultAgentProfile(
            id: persistedBot?.id ?? (effectiveSlug.isEmpty ? "new-bot" : effectiveSlug),
            name: persistedBot?.name ?? (effectiveSlug.isEmpty ? "new-bot" : effectiveSlug),
            title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? String(localized: "New Bot")
                : title.trimmingCharacters(in: .whitespacesAndNewlines),
            description: descriptionText,
            systemPrompt: systemPrompt,
            soul: soul,
            defaultTargetID: defaultTargetID.isEmpty ? nil : defaultTargetID,
            defaultExecutor: defaultExecutor.isEmpty ? nil : defaultExecutor,
            defaultModel: defaultModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : defaultModel.trimmingCharacters(in: .whitespacesAndNewlines),
            defaultReasoningEffort: defaultReasoningEffort.isEmpty ? nil : defaultReasoningEffort,
            defaultPermissionMode: defaultPermissionMode.isEmpty ? nil : defaultPermissionMode,
            defaultWorkspace: defaultWorkspace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : defaultWorkspace.trimmingCharacters(in: .whitespacesAndNewlines),
            delegationRules: delegationRules
        )
    }

    private var sanitizedSlug: String {
        let raw = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = raw.isEmpty ? title : raw
        let lowered = source.lowercased()
        var out = ""
        var lastWasDash = false
        for ch in lowered {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                out.append(ch)
                lastWasDash = false
            } else if !lastWasDash && !out.isEmpty {
                out.append("-")
                lastWasDash = true
            }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if !trimmed.isEmpty {
            return trimmed
        }
        return raw.isEmpty ? "" : raw.lowercased()
    }

    private var activeBotID: String? {
        persistedBot?.id
    }

    private var boundChannels: [AdeckDaemonChannel] {
        guard let botID = activeBotID else { return [] }
        return store.channels(forBotID: botID)
    }

    private var reassignableOtherChannels: [AdeckDaemonChannel] {
        guard let botID = activeBotID else { return [] }
        let boundIDs = Set(boundChannels.map(\.id))
        return store.daemonChannels.filter { !boundIDs.contains($0.id) }
    }

    private var botSessions: [AdeckDaemonConversationSummary] {
        guard let botID = activeBotID else { return [] }
        return store.sessions(forBotID: botID)
    }

    private var botScheduledTasks: [AdeckDaemonClient.DaemonCronJob] {
        guard let botID = activeBotID else { return [] }
        return store.cronJobs(forBotID: botID)
    }

    private var peerBotsForDelegation: [VaultAgentProfile] {
        let selfID = (persistedBot?.id ?? sanitizedSlug).lowercased()
        return store.sortedBots.filter { $0.id.lowercased() != selfID && $0.enabled }
    }

    private var selectedDriverAgent: ALAgent {
        let id = defaultExecutor.isEmpty ? settings.driverEngineID : defaultExecutor
        return VisualAgentPreferences.catalogAgent(forAnyID: id)
            ?? ALAgentCatalog.agent(id: id)
            ?? settings.driverAgent
    }

    var body: some View {
        VStack(spacing: 0) {
            sheetHeader
            Divider()

            Group {
                switch selectedTab {
                case .profile:
                    profileTab
                case .channels:
                    channelsTab
                case .schedules:
                    schedulesTab
                case .sessions:
                    sessionsTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            sheetFooter
        }
        .frame(minWidth: 680, idealWidth: 740, minHeight: 520, idealHeight: 600)
        .onAppear {
            store.refreshTargets()
            store.refreshDaemonChannels()
            store.refreshBots()
            store.refreshCronJobs()
            settings.refreshDetectedModels(for: selectedDriverAgent)
            if isCreatingNew {
                DispatchQueue.main.async {
                    titleFocused = true
                }
            }
        }
        .onDisappear {
            cancelWeChatQRBinding()
            feishuController?.cancelQRBotSetup()
        }
        .alert(String(localized: "Delete Bot?"), isPresented: $showDeleteConfirmation) {
            Button(String(localized: "Cancel"), role: .cancel) {}
            Button(String(localized: "Delete"), role: .destructive) {
                deleteCurrentBot()
            }
        } message: {
            Text(String(localized: "This removes the Bot profile. Bound channels and scheduled tasks will fall back to the default Assistant until reassigned."))
        }
        .alert(
            String(localized: "Remove Channel?"),
            isPresented: Binding(
                get: { channelPendingDelete != nil },
                set: { if !$0 { channelPendingDelete = nil } }
            )
        ) {
            Button(String(localized: "Cancel"), role: .cancel) { channelPendingDelete = nil }
            Button(String(localized: "Remove"), role: .destructive) {
                if let ch = channelPendingDelete {
                    store.deleteDaemonChannel(id: ch.id)
                }
                channelPendingDelete = nil
            }
        } message: {
            if let ch = channelPendingDelete {
                Text(String(format: String(localized: "Disconnect and remove \"%@\" from this Bot?"), ch.displayBotName))
            }
        }
    }

    // MARK: - Header & Footer

    private var sheetHeader: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                AdeckDaemonBotAvatar(
                    bot: currentBotPreview,
                    size: 34,
                    isRunning: activeBotID.map { store.activeSessionCount(forBotID: $0) > 0 } ?? false,
                    hasAttention: activeBotID.map { !store.openAttentions(forBotID: $0).isEmpty } ?? false
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(isCreatingNew
                         ? String(localized: "Create New Bot")
                         : currentBotPreview.title)
                        .font(.headline)
                        .lineLimit(1)
                    if let bot = persistedBot {
                        HStack(spacing: 6) {
                            Text(verbatim: "@\(bot.name)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            if !boundChannels.isEmpty {
                                Text("·")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                Text(String(format: String(localized: "%lld channels"), Int64(boundChannels.count)))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if !botScheduledTasks.isEmpty {
                                Text("·")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                Text(String(format: String(localized: "%lld schedules"), Int64(botScheduledTasks.count)))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Text("·")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                            Text(String(format: String(localized: "%lld sessions"), Int64(botSessions.count)))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(String(localized: "Give your Bot a dedicated persona, workspace, scheduled tasks, and Feishu/WeChat channels."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Picker(String(localized: "Bot Settings Tab"), selection: $selectedTab) {
                    ForEach(AdeckDaemonBotSettingsTab.allCases) { tab in
                        Text(tab.localizedTitle).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var sheetFooter: some View {
        HStack(spacing: 10) {
            if let bot = persistedBot, bot.id != "assistant" {
                Button(String(localized: "Delete Bot…"), role: .destructive) {
                    showDeleteConfirmation = true
                }
                .controlSize(.regular)
            }

            if let formError, !formError.isEmpty {
                Text(formError)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }

            Spacer()

            Button(String(localized: "Close")) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)

            if selectedTab == .profile || isCreatingNew {
                Button {
                    saveBot(closeAfterSave: !isCreatingNew && selectedTab == .profile)
                } label: {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(isCreatingNew ? String(localized: "Create Bot") : String(localized: "Save Changes"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSaving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: - Tab 1: Profile & Soul

    private var profileTab: some View {
        Form {
            Section {
                TextField(String(localized: "Bot Display Name"), text: $title, prompt: Text(String(localized: "e.g. Ops Bot, Code Reviewer, Research Assistant")))
                    .focused($titleFocused)
                    .onChange(of: title) { _, newValue in
                        if isCreatingNew && slug.isEmpty {
                            // Keep slug preview automatic until the user customizes it.
                            _ = newValue
                        }
                    }

                HStack {
                    Text(String(localized: "Bot ID"))
                    Spacer()
                    if isCreatingNew {
                        TextField(
                            String(localized: "Identifier"),
                            text: $slug,
                            prompt: Text(sanitizedSlug.isEmpty ? "my-bot" : sanitizedSlug)
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .frame(maxWidth: 220)
                    } else {
                        Text(verbatim: persistedBot?.id ?? slug)
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                TextField(
                    String(localized: "Short Description"),
                    text: $descriptionText,
                    prompt: Text(String(localized: "What this Bot specializes in"))
                )
            } header: {
                Text(String(localized: "Identity"))
            }

            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "Soul / Persona"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextEditor(text: $soul)
                        .font(.callout)
                        .frame(minHeight: 54, maxHeight: 72)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                        )
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "System Instructions"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextEditor(text: $systemPrompt)
                        .font(.callout)
                        .frame(minHeight: 76, maxHeight: 110)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                        )
                }
            } header: {
                Text(String(localized: "Soul & Instructions"))
            } footer: {
                Text(String(localized: "Injected automatically into every desktop, Feishu, WeChat, and scheduled session handled by this Bot."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                if delegationRules.isEmpty {
                    Text(String(localized: "No delegation rules configured. Add a rule to route matching tasks to another Bot automatically."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach($delegationRules) { $rule in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Toggle("", isOn: $rule.enabled)
                                    .toggleStyle(.switch)
                                    .controlSize(.mini)
                                    .labelsHidden()

                                Picker(String(localized: "Delegate to"), selection: $rule.targetBotID) {
                                    ForEach(peerBotsForDelegation) { peer in
                                        Text("\(peer.title) (@\(peer.name))").tag(peer.id)
                                    }
                                    if !rule.targetBotID.isEmpty,
                                       !peerBotsForDelegation.contains(where: { $0.id == rule.targetBotID }) {
                                        Text(verbatim: "@\(rule.targetBotID)").tag(rule.targetBotID)
                                    }
                                }
                                .frame(maxWidth: 240)

                                Spacer()

                                Button(role: .destructive) {
                                    let targetID = rule.id
                                    delegationRules.removeAll { $0.id == targetID }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .help(String(localized: "Remove Rule"))
                            }

                            TextField(
                                String(localized: "When to delegate"),
                                text: $rule.when,
                                prompt: Text(String(localized: "e.g. Coding, debugging, code review, or running tests")),
                                axis: .vertical
                            )
                            .lineLimit(1...3)
                            .font(.callout)

                            TextField(
                                String(localized: "Handoff instructions (optional)"),
                                text: $rule.instructions,
                                prompt: Text(String(localized: "e.g. Pass repo path and summarize the result")),
                                axis: .vertical
                            )
                            .lineLimit(1...2)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                }
            } header: {
                HStack {
                    Text(String(localized: "Task Delegation"))
                    Spacer()
                    if let firstPeer = peerBotsForDelegation.first {
                        Button {
                            delegationRules.append(
                                VaultBotDelegationRule(
                                    id: "rule-\(UUID().uuidString.prefix(6).lowercased())",
                                    targetBotID: firstPeer.id,
                                    when: "",
                                    instructions: "",
                                    enabled: true
                                )
                            )
                        } label: {
                            Label(String(localized: "Add Rule"), systemImage: "plus")
                        }
                        .controlSize(.small)
                    }
                }
            } footer: {
                Text(String(localized: "Matched tasks are automatically routed to the target Bot using its own model and workspace."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker(String(localized: "Default Target"), selection: $defaultTargetID) {
                    Text(String(localized: "Local Mac (local)")).tag("local")
                    ForEach(store.targets.filter { $0.id != "local" }) { target in
                        Text("\(target.name) (\(target.host))").tag(target.id)
                    }
                }

                Picker(String(localized: "Agent"), selection: $defaultExecutor) {
                    Text(String(format: String(localized: "Use Global Default (%@)"), settings.driverAgent.displayName)).tag("")
                    ForEach(ALAgentCatalog.all) { agent in
                        Text(agent.displayName).tag(agent.id)
                    }
                }
                .onChange(of: defaultExecutor) { _, _ in
                    settings.refreshDetectedModels(for: selectedDriverAgent)
                    let effectiveModel = effectiveModelIDForCurrentSelection
                    let nextEffort = settings.preferredReasoningEffort(
                        for: selectedDriverAgent,
                        modelID: effectiveModel,
                        catalog: settings.detectedCatalog(for: selectedDriverAgent),
                        explicit: AdeckDaemonReasoningEffort(rawConfigValue: defaultReasoningEffort)
                    )
                    defaultReasoningEffort = nextEffort?.rawValue ?? ""
                    let allowedModes = AdeckDaemonSettings.selectablePermissionModes(for: selectedDriverAgent)
                    if let mode = AgentLivePermissionMode(rawModeValue: defaultPermissionMode) {
                        if !allowedModes.contains(mode) {
                            defaultPermissionMode = (allowedModes.contains(.defaultMode)
                                ? AgentLivePermissionMode.defaultMode
                                : (allowedModes.first ?? .fullAccess)).rawValue
                        }
                    } else if let fallback = allowedModes.contains(.fullAccess) ? .fullAccess : allowedModes.first {
                        defaultPermissionMode = fallback.rawValue
                    }
                }

                HStack {
                    Text(String(localized: "Default Model"))
                    Spacer()
                    Button {
                        showModelPopover.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Text(defaultModel.isEmpty
                                 ? String(localized: "Use Global Default")
                                 : settings.modelDisplayName(for: defaultModel, agent: selectedDriverAgent))
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                        }
                    }
                    .popover(isPresented: $showModelPopover) {
                        AdeckDaemonModelPickerPopover(
                            agent: selectedDriverAgent,
                            catalog: settings.detectedCatalog(for: selectedDriverAgent),
                            selectedModelID: defaultModel,
                            onSelect: { selected in
                                let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
                                var cleanedModel = trimmed
                                var extractedEffort: AdeckDaemonReasoningEffort?
                                if selectedDriverAgent.kind == .agy, !trimmed.isEmpty {
                                    let split = ALAgent.agyModelAndEffort(from: trimmed)
                                    if !split.modelID.isEmpty {
                                        cleanedModel = split.modelID
                                    }
                                    if let eff = split.effort {
                                        extractedEffort = AdeckDaemonReasoningEffort(rawValue: eff.rawValue)
                                    }
                                }
                                defaultModel = cleanedModel
                                let effectiveModel = cleanedModel.isEmpty
                                    ? (selectedDriverAgent.id == settings.driverAgent.id && !settings.driverModelID.isEmpty ? settings.driverModelID : nil)
                                    : cleanedModel
                                let nextEffort = settings.preferredReasoningEffort(
                                    for: selectedDriverAgent,
                                    modelID: effectiveModel,
                                    catalog: settings.detectedCatalog(for: selectedDriverAgent),
                                    explicit: extractedEffort ?? AdeckDaemonReasoningEffort(rawConfigValue: defaultReasoningEffort)
                                )
                                defaultReasoningEffort = nextEffort?.rawValue ?? ""
                                showModelPopover = false
                            },
                            onRefresh: {
                                settings.refreshDetectedModels(for: selectedDriverAgent)
                            }
                        )
                    }
                }

                let supportedEfforts = currentSupportedReasoningEfforts
                if !supportedEfforts.isEmpty {
                    let resolvedEffort = currentResolvedReasoningEffort(from: supportedEfforts)
                    Picker(String(localized: "Default Reasoning Effort"), selection: Binding(
                        get: { resolvedEffort.rawValue },
                        set: { newValue in
                            defaultReasoningEffort = newValue
                            if let effort = AdeckDaemonReasoningEffort(rawConfigValue: newValue) {
                                settings.recordLastSelectedReasoningEffort(effort)
                            }
                        }
                    )) {
                        ForEach(supportedEfforts) { effort in
                            Text(effort.localizedTitle).tag(effort.rawValue)
                        }
                    }
                }

                let selectableModes = AdeckDaemonSettings.selectablePermissionModes(for: selectedDriverAgent)
                if !selectableModes.isEmpty {
                    let resolvedMode = currentResolvedPermissionMode(from: selectableModes)
                    Picker(String(localized: "Default Permission Mode"), selection: Binding(
                        get: { resolvedMode.rawValue },
                        set: { defaultPermissionMode = $0 }
                    )) {
                        ForEach(selectableModes) { mode in
                            Text(mode.localizedTitle).tag(mode.rawValue)
                        }
                    }
                }

                HStack(spacing: 8) {
                    Text(String(localized: "Default Workspace"))
                    Spacer()
                    Text(
                        defaultWorkspace.isEmpty
                            ? String(localized: "Global Default")
                            : VisualAgentDirectoryCandidate(
                                url: URL(fileURLWithPath: defaultWorkspace),
                                path: defaultWorkspace,
                                sessionCount: 0,
                                isOpenTab: false
                            ).abbreviatedPath()
                    )
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 220, alignment: .trailing)
                    .help(defaultWorkspace.isEmpty ? settings.effectiveWorkingDirectoryURL.path : defaultWorkspace)

                    Button(String(localized: "Choose…")) {
                        showWorkspacePopover.toggle()
                    }
                    .controlSize(.small)
                    .popover(isPresented: $showWorkspacePopover, arrowEdge: .bottom) {
                        RecommendedWorkspaceDirectoryPopover(
                            selectedPath: defaultWorkspace,
                            inheritedDefaultTitle: String(localized: "Global Default"),
                            inheritedDefaultSubtitle: settings.effectiveWorkingDirectoryDisplayPath,
                            onSelect: { selectedPath in
                                defaultWorkspace = selectedPath
                                showWorkspacePopover = false
                            },
                            onChooseFolder: {
                                showWorkspacePopover = false
                                DispatchQueue.main.async {
                                    chooseDefaultWorkspaceViaPanel()
                                }
                            }
                        )
                    }

                    if !defaultWorkspace.isEmpty {
                        Button(String(localized: "Clear")) {
                            defaultWorkspace = ""
                        }
                        .controlSize(.small)
                    }
                }
                .contextMenu {
                    let activePath = defaultWorkspace.isEmpty
                        ? settings.effectiveWorkingDirectoryURL.path
                        : defaultWorkspace
                    Button(String(localized: "Copy Path")) {
                        WorkspaceProjectActions.copyPath(activePath)
                    }
                    Button(String(localized: "Reveal in Finder")) {
                        WorkspaceProjectActions.revealInFinder(URL(fileURLWithPath: activePath))
                    }
                    if !defaultWorkspace.isEmpty {
                        Divider()
                        Button(String(localized: "Clear")) {
                            defaultWorkspace = ""
                        }
                    }
                }
            } header: {
                Text(String(localized: "Execution Defaults"))
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 2: Channels

    private var channelsTab: some View {
        Group {
            if let bot = persistedBot {
                Form {
                    Section {
                        if boundChannels.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(String(localized: "No channels bound to this Bot yet"))
                                    .font(.callout.weight(.medium))
                                Text(String(localized: "Bind a Feishu / Lark bot, WeChat Claw bot, or Webhook below so incoming chats route directly to this Bot with isolated sessions."))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        } else {
                            ForEach(boundChannels) { channel in
                                boundChannelRow(channel, currentBot: bot)
                            }
                        }
                    } header: {
                        HStack {
                            Text(String(localized: "Bound Channels"))
                            Spacer()
                            if !reassignableOtherChannels.isEmpty {
                                Menu(String(localized: "Attach Existing…")) {
                                    ForEach(reassignableOtherChannels) { ch in
                                        let ownerName = store.resolvedBot(forID: ch.agentID).title
                                        Button {
                                            reassignChannel(ch, toBotID: bot.id)
                                        } label: {
                                            Text("\(ch.displayBotName) (\(AdeckDaemonBotVisualStyle.channelShortTitle(for: ch.kind)) · \(ownerName))")
                                        }
                                    }
                                }
                                .fixedSize()
                                .controlSize(.small)
                            }
                            Button(String(localized: "Refresh")) {
                                store.refreshDaemonChannels()
                            }
                            .controlSize(.small)
                        }
                    }

                    Section {
                        HStack(spacing: 8) {
                            channelBindActionButton(
                                title: String(localized: "Bind Feishu / Lark"),
                                icon: "paperplane.fill",
                                tint: AdeckDaemonBotVisualStyle.channelColor(for: "feishu_cli"),
                                active: activeBinder == .feishu
                            ) {
                                openFeishuBinder(for: bot)
                            }

                            channelBindActionButton(
                                title: String(localized: "Bind WeChat"),
                                icon: "message.fill",
                                tint: AdeckDaemonBotVisualStyle.channelColor(for: "wechat_claw"),
                                active: activeBinder == .wechat
                            ) {
                                openWeChatBinder(for: bot)
                            }

                            channelBindActionButton(
                                title: String(localized: "Bind Webhook"),
                                icon: "link",
                                tint: AdeckDaemonBotVisualStyle.channelColor(for: "webhook"),
                                active: activeBinder == .webhook
                            ) {
                                openWebhookBinder(for: bot)
                            }
                        }

                        if let channelError, !channelError.isEmpty {
                            Text(channelError)
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .textSelection(.enabled)
                        }

                        switch activeBinder {
                        case .none:
                            EmptyView()
                        case .feishu:
                            if let controller = feishuController {
                                Divider()
                                AdeckDaemonFeishuChannelContent(controller: controller)
                                    .padding(.top, 4)
                            }
                        case .wechat:
                            Divider()
                            weChatInlineBinder(for: bot)
                        case .webhook:
                            Divider()
                            webhookInlineBinder(for: bot)
                        }
                    } header: {
                        Text(String(format: String(localized: "Add Channel to %@"), bot.title))
                    } footer: {
                        Text(String(localized: "Each channel maintains its own independent long connection and creates isolated sessions under this Bot."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .formStyle(.grouped)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "bubble.left.and.exclamationmark.bubble.right")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text(String(localized: "Save this Bot before binding channels"))
                        .font(.headline)
                    Text(String(localized: "Enter a display name in Profile & Soul and create the Bot first. Then you can bind dedicated Feishu, WeChat, or Webhook channels to it."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                    Button(String(localized: "Create Bot & Continue to Channels")) {
                        saveBot(closeAfterSave: false, switchToTab: .channels)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSaving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            }
        }
    }

    private func boundChannelRow(
        _ channel: AdeckDaemonChannel,
        currentBot: VaultAgentProfile
    ) -> some View {
        let isImplicitAssistant = (channel.agentID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && currentBot.id == "assistant"
        return HStack(spacing: 10) {
            AdeckDaemonChannelBadgePill(channel: channel, compact: false)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(channel.displayBotName)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    if isImplicitAssistant {
                        Text(String(localized: "Default"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                }
                HStack(spacing: 6) {
                    Text(channel.status)
                        .font(.caption)
                        .foregroundStyle(channel.status.lowercased().hasPrefix("error") ? Color.orange : Color.secondary)
                        .lineLimit(1)
                    if let profile = channel.config?.profile, !profile.isEmpty {
                        Text(verbatim: "· \(profile)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Spacer(minLength: 8)

            Toggle("", isOn: Binding(
                get: { channel.enabled },
                set: { nextValue in
                    Task {
                        do {
                            _ = try await store.toggleChannelEnabled(id: channel.id, enabled: nextValue)
                            channelError = nil
                        } catch {
                            channelError = error.localizedDescription
                        }
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)

            Menu {
                ForEach(store.sortedBots.filter { $0.id != currentBot.id }) { targetBot in
                    Button {
                        reassignChannel(channel, toBotID: targetBot.id)
                    } label: {
                        Label(
                            String(format: String(localized: "Move to %@"), targetBot.title),
                            systemImage: "arrow.right.circle"
                        )
                    }
                }
                Divider()
                Button(String(localized: "Copy Channel ID")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(channel.id, forType: .string)
                }
                Divider()
                Button(String(localized: "Remove Channel…"), role: .destructive) {
                    channelPendingDelete = channel
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.vertical, 2)
    }

    private func channelBindActionButton(
        title: String,
        icon: String,
        tint: Color,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(active ? .white : tint)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(active ? .white : .primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(active ? tint : tint.opacity(0.11))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(tint.opacity(active ? 0.0 : 0.25), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func weChatInlineBinder(for bot: VaultAgentProfile) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                TextField(String(localized: "WeChat Channel Name"), text: $weChatChannelName)
                    .textFieldStyle(.roundedBorder)
                Button(weChatQRImage == nil ? String(localized: "Generate QR Code") : String(localized: "Regenerate QR")) {
                    startWeChatQRBinding(for: bot)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            if let image = weChatQRImage {
                HStack(alignment: .top, spacing: 14) {
                    Image(nsImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 156, height: 156)
                        .padding(8)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(Color.black.opacity(0.08), lineWidth: 1)
                        )
                        .contextMenu {
                            Button {
                                _ = AdeckImageClipboard.copyImage(image)
                            } label: {
                                Label(String(localized: "Copy Image"), systemImage: "doc.on.doc")
                            }
                        }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(String(format: String(localized: "Scan with WeChat to bind to %@"), bot.title))
                            .font(.subheadline.weight(.semibold))
                        if let status = weChatQRStatus {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Button(String(localized: "Cancel"), role: .destructive) {
                            cancelWeChatQRBinding()
                        }
                        .controlSize(.small)
                    }
                    Spacer()
                }
                .padding(10)
                .background(Color.green.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            } else if let status = weChatQRStatus {
                HStack(spacing: 8) {
                    if weChatPollTask != nil {
                        ProgressView().controlSize(.small)
                    }
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.top, 4)
    }

    private func webhookInlineBinder(for bot: VaultAgentProfile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(String(localized: "Webhook Name"), text: $webhookName, prompt: Text("\(bot.title) Webhook"))
                .textFieldStyle(.roundedBorder)
            TextField(String(localized: "Webhook URL"), text: $webhookURL, prompt: Text(verbatim: "https://open.feishu.cn/open-apis/bot/v2/hook/..."))
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) {
                    activeBinder = .none
                }
                .controlSize(.small)
                Button(String(localized: "Bind Webhook")) {
                    bindWebhook(for: bot)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(webhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.top, 4)
    }

    // MARK: - Tab 3: Scheduled Tasks

    private var schedulesTab: some View {
        Group {
            if let bot = persistedBot {
                AdeckDaemonScheduledTasksManagerView(
                    scopedBot: bot,
                    compactHeader: true,
                    autoFocusSearch: false,
                    onOpenSession: { sessionID in
                        onOpenSession?(sessionID)
                        dismiss()
                    }
                )
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "clock.badge.checkmark")
                        .font(.title)
                        .foregroundStyle(.secondary)
                    Text(String(localized: "Create this Bot first to configure its scheduled tasks."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button(String(localized: "Save Bot & Configure Schedules")) {
                        saveBot(closeAfterSave: false, switchToTab: .schedules)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AdeckHighlight.solidFill)
                    .controlSize(.regular)
                    .disabled(isSaving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Tab 4: Sessions

    private var sessionsTab: some View {
        Group {
            if let bot = persistedBot {
                VStack(spacing: 0) {
                    HStack {
                        Text(String(format: String(localized: "%lld sessions for %@"), Int64(botSessions.count), bot.title))
                            .font(.callout.weight(.medium))
                        Spacer()
                        Button {
                            store.createNewSession(agentID: bot.id) { createdID in
                                onOpenSession?(createdID)
                                dismiss()
                            }
                        } label: {
                            Label(String(localized: "New Parallel Session"), systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)

                    Divider()

                    if botSessions.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "bubble.left.and.bubble.right")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                            Text(String(localized: "No sessions yet"))
                                .font(.callout.weight(.medium))
                            Text(String(localized: "Start multiple parallel sessions for this Bot — each keeps its own isolated context and runs concurrently."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 320)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        List(botSessions) { session in
                            let isRunning = store.isConversationActivelyRunning(session.id)
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(isRunning ? Color.green : Color.secondary.opacity(0.35))
                                    .frame(width: 7, height: 7)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(session.resolvedTitle)
                                            .font(session.hasExplicitTitle ? .callout.weight(.medium) : .callout)
                                            .foregroundStyle(session.hasExplicitTitle ? Color.primary : Color.secondary.opacity(0.8))
                                            .lineLimit(1)
                                        if let channel = session.channelBadgeLabel {
                                            Text(channel)
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.primary.opacity(0.07), in: Capsule())
                                        }
                                    }
                                    Text(session.workspaceDisplayName ?? session.shortID)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                Spacer()

                                if isRunning {
                                    ProgressView().controlSize(.mini)
                                }

                                Button(String(localized: "Open")) {
                                    onOpenSession?(session.id)
                                    dismiss()
                                }
                                .controlSize(.small)

                                Button {
                                    AdeckDaemonRailWorkspaceStore.shared.handleSessionDeleted(session.id)
                                    store.deleteSession(session.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                                .help(String(localized: "Delete Session"))
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            } else {
                VStack(spacing: 10) {
                    Text(String(localized: "Create this Bot first to start parallel sessions."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Execution Default Helpers

    private var effectiveModelIDForCurrentSelection: String? {
        let trimmed = defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if selectedDriverAgent.id == settings.driverAgent.id {
            let globalModel = settings.driverModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            return globalModel.isEmpty ? nil : globalModel
        }
        return nil
    }

    private var currentSupportedReasoningEfforts: [AdeckDaemonReasoningEffort] {
        AdeckDaemonSettings.supportedReasoningEfforts(
            for: selectedDriverAgent,
            modelID: effectiveModelIDForCurrentSelection,
            catalog: settings.detectedCatalog(for: selectedDriverAgent)
        )
    }

    private func currentResolvedReasoningEffort(
        from supportedEfforts: [AdeckDaemonReasoningEffort]
    ) -> AdeckDaemonReasoningEffort {
        if let explicit = AdeckDaemonReasoningEffort(rawConfigValue: defaultReasoningEffort),
           supportedEfforts.contains(explicit) {
            return explicit
        }
        if let preferred = settings.preferredReasoningEffort(
            for: selectedDriverAgent,
            modelID: effectiveModelIDForCurrentSelection,
            catalog: settings.detectedCatalog(for: selectedDriverAgent)
        ), supportedEfforts.contains(preferred) {
            return preferred
        }
        return supportedEfforts.contains(.high) ? .high : supportedEfforts[0]
    }

    private func currentResolvedPermissionMode(
        from selectableModes: [AgentLivePermissionMode]
    ) -> AgentLivePermissionMode {
        if let explicit = AgentLivePermissionMode(rawModeValue: defaultPermissionMode),
           selectableModes.contains(explicit) {
            return explicit
        }
        if selectableModes.contains(.fullAccess) {
            return .fullAccess
        }
        return selectableModes[0]
    }

    private func chooseDefaultWorkspaceViaPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        let seedPath = defaultWorkspace.isEmpty
            ? VisualAgentSessionLauncher.defaultWorkingDirectory()
            : defaultWorkspace
        panel.directoryURL = URL(fileURLWithPath: seedPath, isDirectory: true)
        panel.prompt = String(localized: "Choose")
        if panel.runModal() == .OK, let url = panel.url {
            let normalized = VisualAgentDirectoryCandidate.normalizedPath(url.path(percentEncoded: false))
            defaultWorkspace = normalized
            ALDirectoryHistory.record(normalized)
        }
    }

    // MARK: - Actions

    private func saveBot(closeAfterSave: Bool, switchToTab: AdeckDaemonBotSettingsTab? = nil) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else {
            formError = String(localized: "Bot display name is required.")
            return
        }
        let resolvedName = persistedBot?.name ?? {
            let candidate = sanitizedSlug
            if !candidate.isEmpty { return candidate }
            return "bot-\(UUID().uuidString.prefix(6).lowercased())"
        }()

        let supportedEfforts = currentSupportedReasoningEfforts
        let resolvedEffortToSave: String?
        if !supportedEfforts.isEmpty {
            let effort = currentResolvedReasoningEffort(from: supportedEfforts)
            settings.recordLastSelectedReasoningEffort(effort)
            resolvedEffortToSave = effort.rawValue
        } else {
            resolvedEffortToSave = nil
        }

        let selectableModes = AdeckDaemonSettings.selectablePermissionModes(for: selectedDriverAgent)
        let resolvedPermissionToSave: String? = selectableModes.isEmpty
            ? nil
            : currentResolvedPermissionMode(from: selectableModes).rawValue

        let cleanedDelegationRules: [VaultBotDelegationRule] = delegationRules.compactMap { rule in
            let target = rule.targetBotID.trimmingCharacters(in: .whitespacesAndNewlines)
            let when = rule.when.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !target.isEmpty, !when.isEmpty else { return nil }
            return VaultBotDelegationRule(
                id: rule.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "rule-\(UUID().uuidString.prefix(6).lowercased())"
                    : rule.id,
                targetBotID: target,
                when: when,
                instructions: rule.instructions.trimmingCharacters(in: .whitespacesAndNewlines),
                enabled: rule.enabled
            )
        }

        let profile = VaultAgentProfile(
            id: persistedBot?.id ?? resolvedName,
            name: resolvedName,
            title: trimmedTitle,
            description: descriptionText.trimmingCharacters(in: .whitespacesAndNewlines),
            systemPrompt: systemPrompt,
            soul: soul,
            defaultTargetID: defaultTargetID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : defaultTargetID,
            defaultExecutor: defaultExecutor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : defaultExecutor,
            defaultModel: defaultModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : defaultModel.trimmingCharacters(in: .whitespacesAndNewlines),
            defaultReasoningEffort: resolvedEffortToSave,
            defaultPermissionMode: resolvedPermissionToSave,
            defaultWorkspace: defaultWorkspace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : defaultWorkspace.trimmingCharacters(in: .whitespacesAndNewlines),
            delegationRules: cleanedDelegationRules,
            enabled: true
        )

        isSaving = true
        formError = nil
        Task {
            defer { isSaving = false }
            do {
                let saved = try await store.saveBot(profile)
                persistedBot = saved
                slug = saved.name
                onBotSaved?(saved)
                if let switchToTab {
                    selectedTab = switchToTab
                } else if closeAfterSave {
                    dismiss()
                }
            } catch {
                formError = error.localizedDescription
            }
        }
    }

    private func deleteCurrentBot() {
        guard let bot = persistedBot, bot.id != "assistant" else { return }
        Task {
            do {
                let deleted = try await store.deleteBot(id: bot.id)
                if deleted {
                    onBotDeleted?(bot.id)
                    dismiss()
                }
            } catch {
                formError = error.localizedDescription
            }
        }
    }

    private func reassignChannel(_ channel: AdeckDaemonChannel, toBotID targetID: String) {
        Task {
            do {
                _ = try await store.assignChannel(id: channel.id, toBotID: targetID)
                channelError = nil
            } catch {
                channelError = error.localizedDescription
            }
        }
    }

    private func openFeishuBinder(for bot: VaultAgentProfile) {
        cancelWeChatQRBinding()
        channelError = nil
        if activeBinder == .feishu {
            activeBinder = .none
            return
        }
        let usedProfiles = Set(
            store.daemonChannels
                .filter { $0.kind == "feishu_cli" }
                .compactMap { $0.config?.profile?.lowercased() }
        )
        var suggested = bot.id == "assistant" ? "adeck-daemon" : "adeck-\(bot.id)"
        if usedProfiles.contains(suggested.lowercased()) {
            var n = 2
            while usedProfiles.contains("\(suggested)-\(n)".lowercased()) {
                n += 1
            }
            suggested = "\(suggested)-\(n)"
        }
        feishuController = AdeckDaemonFeishuSetupController(
            targetBotID: bot.id,
            initialProfile: suggested,
            strictProfileMatch: true
        )
        activeBinder = .feishu
    }

    private func openWeChatBinder(for bot: VaultAgentProfile) {
        feishuController?.cancelQRBotSetup()
        channelError = nil
        if activeBinder == .wechat {
            cancelWeChatQRBinding()
            activeBinder = .none
            return
        }
        weChatChannelName = Self.uniqueChannelName(
            base: "\(bot.title) · WeChat",
            existing: store.daemonChannels
        )
        weChatQRImage = nil
        weChatQRStatus = nil
        activeBinder = .wechat
    }

    private func openWebhookBinder(for bot: VaultAgentProfile) {
        cancelWeChatQRBinding()
        feishuController?.cancelQRBotSetup()
        channelError = nil
        if activeBinder == .webhook {
            activeBinder = .none
            return
        }
        webhookName = Self.uniqueChannelName(
            base: "\(bot.title) · Webhook",
            existing: store.daemonChannels
        )
        webhookURL = ""
        activeBinder = .webhook
    }

    private func bindWebhook(for bot: VaultAgentProfile) {
        let cleanURL = webhookURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanURL.isEmpty else { return }
        let baseName = webhookName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "\(bot.title) · Webhook"
            : webhookName.trimmingCharacters(in: .whitespacesAndNewlines)
        let uniqueName = Self.uniqueChannelName(base: baseName, existing: store.daemonChannels)
        Task {
            guard await daemon.ensureRunning(timeout: 5.0) else {
                channelError = String(localized: "Adeck Daemon service is unavailable.")
                return
            }
            do {
                _ = try await AdeckDaemonClient.shared.createChannel(
                    name: uniqueName,
                    kind: "webhook",
                    enabled: true,
                    config: ["url": cleanURL],
                    agentID: bot.id,
                    defaultTargetID: bot.defaultTargetID ?? "local",
                    defaultExecutor: bot.defaultExecutor ?? settings.driverEngineID
                )
                await store.refreshDaemonChannelsAsync()
                channelError = nil
                activeBinder = .none
                store.flashBanner(String(localized: "Webhook bound to Bot."))
            } catch {
                channelError = error.localizedDescription
            }
        }
    }

    private func cancelWeChatQRBinding() {
        weChatPollTask?.cancel()
        weChatPollTask = nil
        if let pendingID = pendingWeChatChannelID {
            pendingWeChatChannelID = nil
            Task {
                try? await AdeckDaemonClient.shared.deleteChannel(id: pendingID)
                await store.refreshDaemonChannelsAsync()
            }
        }
        weChatQRImage = nil
        weChatQRStatus = nil
    }

    private func startWeChatQRBinding(for bot: VaultAgentProfile) {
        cancelWeChatQRBinding()
        weChatQRStatus = String(localized: "Requesting WeChat QR code…")
        let desiredName = Self.uniqueChannelName(
            base: weChatChannelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "\(bot.title) · WeChat"
                : weChatChannelName.trimmingCharacters(in: .whitespacesAndNewlines),
            existing: store.daemonChannels
        )

        weChatPollTask = Task {
            guard await daemon.ensureRunning(timeout: 5.0) else {
                weChatQRStatus = String(localized: "Adeck Daemon service is unavailable.")
                return
            }
            let client = AdeckDaemonClient.shared
            do {
                let qr = try await client.requestWeChatQR()
                try Task.checkCancellation()
                let qrPayload = qr.qrcodeImgContent ?? qr.qrcode
                weChatQRImage = Self.makeQRImage(from: qrPayload)
                weChatQRStatus = String(localized: "Scan this QR code with WeChat to bind.")
                let baseURL = qr.baseURL ?? "https://ilinkai.weixin.qq.com"

                let channel = try await client.createChannel(
                    name: desiredName,
                    kind: "wechat_claw",
                    config: [:],
                    agentID: bot.id,
                    defaultTargetID: bot.defaultTargetID ?? "local",
                    defaultExecutor: bot.defaultExecutor ?? settings.driverEngineID
                )
                pendingWeChatChannelID = channel.id

                let outcome = await AdeckDaemonWeChatQRBindingPolicy.runPollLoop(
                    poll: {
                        try await client.pollWeChatQR(
                            channelID: channel.id,
                            baseURL: baseURL,
                            qrcode: qr.qrcode
                        )
                    },
                    onStatusChange: { status in
                        if status == .scanned {
                            weChatQRStatus = String(localized: "QR code scanned — confirm on your phone.")
                        }
                    }
                )
                switch outcome {
                case .confirmed:
                    pendingWeChatChannelID = nil
                    weChatPollTask = nil
                    weChatQRImage = nil
                    weChatQRStatus = String(localized: "WeChat bot connected.")
                    await store.refreshDaemonChannelsAsync()
                    activeBinder = .none
                    store.flashBanner(String(localized: "WeChat bot connected."))
                case .expired:
                    cancelWeChatQRBinding()
                    weChatQRStatus = String(localized: "QR code expired. Click Regenerate QR to try again.")
                case .timedOut:
                    cancelWeChatQRBinding()
                    weChatQRStatus = String(localized: "Timed out waiting for QR confirmation.")
                case .cancelled:
                    return
                case .failed(let message):
                    if !Task.isCancelled {
                        cancelWeChatQRBinding()
                        weChatQRStatus = message
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled {
                    cancelWeChatQRBinding()
                    weChatQRStatus = error.localizedDescription
                }
            }
        }
    }

    static func uniqueChannelName(
        base: String,
        existing: [AdeckDaemonChannel]
    ) -> String {
        let taken = Set(existing.map { $0.name.lowercased() })
        if !taken.contains(base.lowercased()) {
            return base
        }
        var n = 2
        while taken.contains("\(base) #\(n)".lowercased()) {
            n += 1
        }
        return "\(base) #\(n)"
    }

    private static func makeQRImage(from text: String) -> NSImage? {
        guard let data = text.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: 156, height: 156))
    }
}

#endif
