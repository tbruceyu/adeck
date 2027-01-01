#if os(macOS)
import AppKit
import AdeckHUD
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Unified Settings → AdeckDaemon hub (Channels, Runtime, and AI Vault).
struct AdeckDaemonSettingsView: View {
    @ObservedObject private var settings = AdeckDaemonSettings.shared
    @ObservedObject private var feishu = AdeckDaemonFeishuSetupController.shared
    @ObservedObject private var hub = AdeckDaemonHubStatus.shared
    @ObservedObject private var store = AdeckDaemonStore.shared
    @ObservedObject private var vault = PersonalAIVaultService.shared
    @ObservedObject private var remote = RemoteAccessController.shared
    @ObservedObject private var experimental = ExperimentalFeaturesSettings.shared
    @ObservedObject private var cloudAccountRegistry = CloudAccountExtensionRegistry.shared
    @ObservedObject private var cloudSyncRegistry = CloudSyncExtensionRegistry.shared
    @ObservedObject private var daemonSupervisor = AdeckDaemonSupervisor.shared

    private var isCloudVaultTabAvailable: Bool {
        cloudAccountRegistry.isCloudAccountAvailable && experimental.personalAIVaultEnabled
    }

    @State private var showWeChatQRSheet = false
    @State private var weChatChannelName = "WeChat Claw"
    @State private var weChatTargetBotID = "assistant"
    @State private var weChatQRImage: NSImage?
    @State private var weChatQRStatus: String?
    @State private var weChatPollTask: Task<Void, Never>?
    @State private var pendingWeChatChannelID: String?
    @State private var isTogglingService = false
    @State private var botSettingsRequest: AdeckDaemonBotSettingsRequest?
    @State private var vaultWhitelistFilter = ""
    @State private var showWorkingDirectoryPopover = false

    var body: some View {
        VStack(spacing: 0) {
            hubHeaderBar
            Divider()
            Group {
                switch hub.selectedSettingsTab {
                case .channels:
                    channelsTab
                case .schedules:
                    schedulesTab
                case .runtime:
                    runtimeTab
                case .vault:
                    if isCloudVaultTabAvailable {
                        vaultTab
                    } else {
                        channelsTab
                    }
                }
            }
        }
        .onAppear {
            store.ensureWorkingDirectory()
            settings.refreshDetectedModels()
            if !isCloudVaultTabAvailable && hub.selectedSettingsTab == .vault {
                hub.selectedSettingsTab = .channels
            }
            Task {
                await daemonSupervisor.refreshStatus()
                let refreshedBots = await store.refreshBotsAsync()
                var refreshedAgents = Set<String>()
                for bot in refreshedBots {
                    if let exec = bot.defaultExecutor?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !exec.isEmpty,
                       let agent = VisualAgentPreferences.catalogAgent(forAnyID: exec),
                       refreshedAgents.insert(agent.id).inserted {
                        settings.refreshDetectedModels(for: agent)
                    }
                }
                store.refreshCronJobs()
                await feishu.refreshProfiles()
                if isCloudVaultTabAvailable {
                    await vault.refreshLocalDaemon()
                }
            }
        }
        .onChange(of: experimental.personalAIVaultEnabled) { _, enabled in
            if !enabled && hub.selectedSettingsTab == .vault {
                hub.selectedSettingsTab = .channels
            }
        }
        .onChange(of: settings.driverEngineID) { _, _ in
            settings.refreshDetectedModels()
        }
        .sheet(isPresented: $showWeChatQRSheet, onDismiss: {
            weChatPollTask?.cancel()
            weChatPollTask = nil
            cleanupPendingWeChatChannel()
        }) {
            weChatQRBindingSheet
        }
        .sheet(item: $botSettingsRequest) { request in
            AdeckDaemonBotSettingsSheet(
                bot: request.bot,
                initialTab: request.initialTab
            )
        }
    }

    // MARK: - Hub Header

    private var hubHeaderBar: some View {
        HStack(spacing: 12) {
            Picker(String(localized: "Bots Section"), selection: $hub.selectedSettingsTab) {
                Text(String(localized: "Channels")).tag(AdeckDaemonSettingsTab.channels)
                Text(String(localized: "Scheduled Tasks")).tag(AdeckDaemonSettingsTab.schedules)
                Text(String(localized: "Runtime")).tag(AdeckDaemonSettingsTab.runtime)
                if isCloudVaultTabAvailable {
                    Text(String(localized: "Adeck Cloud")).tag(AdeckDaemonSettingsTab.vault)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Spacer(minLength: 0)

            Button {
                NSApp.sendAction(#selector(AppDelegate.showAdeckDaemon(_:)), to: nil, from: nil)
            } label: {
                Label(String(localized: "Open Bots"), systemImage: "sparkles")
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Scheduled Tasks Tab

    private var schedulesTab: some View {
        AdeckDaemonScheduledTasksManagerView(
            scopedBot: nil,
            compactHeader: true,
            autoFocusSearch: false,
            onOpenSession: { sessionID in
                AdeckDaemonStore.shared.selectSession(sessionID)
                NSApp.sendAction(#selector(AppDelegate.showAdeckDaemon(_:)), to: nil, from: nil)
            },
            onOpenBotSettings: { bot, tab in
                botSettingsRequest = AdeckDaemonBotSettingsRequest(bot: bot, initialTab: tab)
            }
        )
    }

    // MARK: - Channels Tab

    private var channelsTab: some View {
        let customChannels = store.daemonChannels.filter {
            $0.kind != "feishu_cli" && $0.kind != "wechat_claw"
        }

        return Form {
            Section {
                ForEach(store.sortedBots) { bot in
                    let botChannels = store.channels(forBotID: bot.id)
                    let botSchedules = store.cronJobs(forBotID: bot.id)
                    HStack(spacing: 10) {
                        AdeckDaemonBotAvatar(
                            bot: bot,
                            size: 28,
                            isRunning: store.activeSessionCount(forBotID: bot.id) > 0,
                            hasAttention: !store.openAttentions(forBotID: bot.id).isEmpty
                        )

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(bot.title)
                                    .font(.callout.weight(.semibold))
                                Text(verbatim: "@\(bot.name)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Text(verbatim: "· \(settings.effectiveDriverSummary(for: bot))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if !botSchedules.isEmpty {
                                    HStack(spacing: 3) {
                                        Image(systemName: "clock.badge.checkmark")
                                            .font(.system(size: 9))
                                        Text("\(botSchedules.count)")
                                            .font(.caption2.monospacedDigit())
                                    }
                                    .foregroundStyle(AdeckHighlight.foreground)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(AdeckHighlight.accent.opacity(0.14), in: Capsule())
                                }
                            }
                            if botChannels.isEmpty {
                                Text(String(localized: "No Feishu / WeChat channels bound"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                HStack(spacing: 4) {
                                    ForEach(botChannels.prefix(3)) { ch in
                                        AdeckDaemonChannelBadgePill(channel: ch, compact: false)
                                    }
                                    if botChannels.count > 3 {
                                        Text("+\(botChannels.count - 3)")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }

                        Spacer()

                        Button(String(localized: "Schedules…")) {
                            botSettingsRequest = AdeckDaemonBotSettingsRequest(bot: bot, initialTab: .schedules)
                        }
                        .controlSize(.small)

                        Button(String(localized: "Bind Channels…")) {
                            botSettingsRequest = AdeckDaemonBotSettingsRequest(bot: bot, initialTab: .channels)
                        }
                        .controlSize(.small)

                        Button(String(localized: "Edit")) {
                            botSettingsRequest = AdeckDaemonBotSettingsRequest(bot: bot, initialTab: .profile)
                        }
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                HStack {
                    Text(String(localized: "Bots & Bound Channels"))
                    Spacer()
                    Button {
                        botSettingsRequest = AdeckDaemonBotSettingsRequest(bot: nil, initialTab: .profile)
                    } label: {
                        Label(String(localized: "New Bot"), systemImage: "plus")
                    }
                    .controlSize(.small)
                }
            } footer: {
                Text(String(localized: "Each Bot has its own persona, workspace defaults, Feishu/WeChat channel bindings, and concurrent sessions."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                ForEach(hub.channels) { descriptor in
                    AdeckDaemonChannelCard(
                        descriptor: descriptor,
                        isExpanded: hub.expandedChannelID == descriptor.id,
                        onToggleExpand: {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                if hub.expandedChannelID == descriptor.id {
                                    hub.expandedChannelID = nil
                                } else {
                                    hub.expandedChannelID = descriptor.id
                                }
                            }
                        },
                        detail: {
                            channelDetailContent(for: descriptor.id)
                        }
                    )
                }
            } header: {
                HStack {
                    Text(String(localized: "Connected Channels"))
                    Spacer()
                    Button(String(localized: "Refresh")) {
                        Task {
                            await feishu.refreshProfiles()
                        }
                    }
                    .controlSize(.small)
                }
            } footer: {
                Text(String(localized: "Connect channels to control Bots remotely from Adeck Mobile, Feishu, or WeChat."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !customChannels.isEmpty {
                Section {
                    ForEach(customChannels) { channel in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(channel.displayBotName)
                                    .font(.callout.weight(.medium))
                                Text(verbatim: "\(channel.kind) · \(channel.status)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(String(localized: "Delete"), role: .destructive) {
                                store.deleteDaemonChannel(id: channel.id)
                            }
                            .controlSize(.small)
                        }
                    }
                } header: {
                    Text(String(localized: "Other Bot Channels"))
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func channelDetailContent(for channelID: AdeckDaemonChannelID) -> some View {
        switch channelID {
        case .mobileApp:
            RemoteAccessSettingsContent()
        case .feishu:
            AdeckDaemonFeishuChannelContent()
        case .weChat:
            weChatChannelContent
        }
    }

    private var weChatChannelContent: some View {
        let weChatChannels = store.daemonChannels.filter { $0.kind == "wechat_claw" }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "WeChat Claw Bot"))
                        .font(.callout.weight(.medium))
                    Text(String(localized: "Bind a WeChat bot channel by scanning a QR code."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(String(localized: "Supports interactive chat and active-session replies. Unattended scheduled notifications are not supported by WeChat iLink."))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(String(localized: "Bind via QR Code")) {
                    weChatTargetBotID = store.selectedBotID
                    let bot = store.resolvedBot(forID: weChatTargetBotID)
                    weChatChannelName = AdeckDaemonBotSettingsSheet.uniqueChannelName(
                        base: "\(bot.title) · WeChat",
                        existing: store.daemonChannels
                    )
                    startWeChatQRBinding()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            if !weChatChannels.isEmpty {
                Divider()
                ForEach(weChatChannels) { channel in
                    let owner = store.resolvedBot(forID: channel.agentID)
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(channel.displayBotName)
                                    .font(.callout.weight(.medium))
                                Text(owner.title)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(AdeckDaemonBotVisualStyle.accentColor(for: owner.id))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(
                                        AdeckDaemonBotVisualStyle.accentColor(for: owner.id).opacity(0.12),
                                        in: Capsule()
                                    )
                            }
                            Text(verbatim: channel.status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Menu(String(localized: "Bot")) {
                            ForEach(store.sortedBots) { bot in
                                Button {
                                    Task { _ = try? await store.assignChannel(id: channel.id, toBotID: bot.id) }
                                } label: {
                                    if bot.id == owner.id {
                                        Label(bot.title, systemImage: "checkmark")
                                    } else {
                                        Text(bot.title)
                                    }
                                }
                            }
                        }
                        .fixedSize()
                        .controlSize(.small)

                        Button(String(localized: "Delete"), role: .destructive) {
                            store.deleteDaemonChannel(id: channel.id)
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private func cleanupPendingWeChatChannel() {
        guard let pendingID = pendingWeChatChannelID else { return }
        pendingWeChatChannelID = nil
        Task {
            try? await AdeckDaemonClient.shared.deleteChannel(id: pendingID)
            await store.refreshDaemonChannelsAsync()
        }
    }

    private func startWeChatQRBinding() {
        weChatPollTask?.cancel()
        cleanupPendingWeChatChannel()
        weChatQRImage = nil
        weChatQRStatus = String(localized: "Requesting WeChat QR code…")
        showWeChatQRSheet = true

        weChatPollTask = Task {
            guard await daemonSupervisor.ensureRunning(timeout: 5.0) else {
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

                let baseName = weChatChannelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "WeChat Claw"
                    : weChatChannelName.trimmingCharacters(in: .whitespacesAndNewlines)
                let uniqueName = AdeckDaemonBotSettingsSheet.uniqueChannelName(
                    base: baseName,
                    existing: store.daemonChannels
                )
                let channel = try await client.createChannel(
                    name: uniqueName,
                    kind: "wechat_claw",
                    config: [:],
                    agentID: weChatTargetBotID,
                    defaultTargetID: "local",
                    defaultExecutor: settings.driverEngineID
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
                weChatPollTask = nil
                switch outcome {
                case .confirmed:
                    pendingWeChatChannelID = nil
                    weChatQRStatus = String(localized: "WeChat bot connected.")
                    store.refreshDaemonChannels()
                    try? await Task.sleep(for: .seconds(1))
                    showWeChatQRSheet = false
                case .expired:
                    cleanupPendingWeChatChannel()
                    weChatQRStatus = String(localized: "QR code expired. Click Retry to generate a new code.")
                case .timedOut:
                    cleanupPendingWeChatChannel()
                    weChatQRStatus = String(localized: "Timed out waiting for QR confirmation.")
                case .cancelled:
                    return
                case .failed(let message):
                    if !Task.isCancelled {
                        cleanupPendingWeChatChannel()
                        weChatQRStatus = message
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled {
                    weChatPollTask = nil
                    cleanupPendingWeChatChannel()
                    weChatQRStatus = error.localizedDescription
                }
            }
        }
    }

    private var weChatQRBindingSheet: some View {
        VStack(spacing: 14) {
            Text(String(localized: "Bind WeChat Claw Bot"))
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Picker(String(localized: "Bind to Bot"), selection: $weChatTargetBotID) {
                    ForEach(store.sortedBots) { bot in
                        Text(bot.title).tag(bot.id)
                    }
                }
                TextField(String(localized: "WeChat Channel Name"), text: $weChatChannelName)
                    .textFieldStyle(.roundedBorder)
            }

            if let image = weChatQRImage {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 210, height: 210)
                    .padding(10)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                    .contextMenu {
                        Button {
                            _ = AdeckImageClipboard.copyImage(image)
                        } label: {
                            Label(String(localized: "Copy Image"), systemImage: "doc.on.doc")
                        }
                    }
            } else {
                ProgressView()
                    .frame(width: 210, height: 210)
            }

            if let status = weChatQRStatus {
                Text(status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            HStack {
                Button(String(localized: "Retry")) {
                    startWeChatQRBinding()
                }
                Spacer()
                Button(String(localized: "Close")) {
                    showWeChatQRSheet = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 340)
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
        return NSImage(cgImage: cgImage, size: NSSize(width: 210, height: 210))
    }

    // MARK: - Runtime Tab

    private var runtimeTab: some View {
        Form {
            Section {
                HStack(spacing: 8) {
                    Text(String(localized: "Service Status"))
                    Spacer()
                    HStack(spacing: 6) {
                        Circle()
                            .fill(daemonStatusColor)
                            .frame(width: 7, height: 7)
                        Text(daemonStatusLabel)
                            .foregroundStyle(.secondary)
                    }
                    .help(daemonStatusTooltip)

                    if daemonSupervisor.status.isRunning {
                        Button(String(localized: "Restart")) {
                            isTogglingService = true
                            Task {
                                defer { isTogglingService = false }
                                await daemonSupervisor.restart()
                                await vault.refreshLocalDaemon()
                            }
                        }
                        .controlSize(.small)
                        .disabled(isTogglingService)

                        Button(String(localized: "Stop")) {
                            isTogglingService = true
                            Task {
                                defer { isTogglingService = false }
                                await daemonSupervisor.stopLocalDaemon()
                                await vault.refreshLocalDaemon()
                            }
                        }
                        .controlSize(.small)
                        .disabled(isTogglingService)
                    } else {
                        Button(String(localized: "Start")) {
                            isTogglingService = true
                            Task {
                                defer { isTogglingService = false }
                                _ = await daemonSupervisor.ensureRunning(timeout: 5.0)
                                await vault.refreshLocalDaemon()
                            }
                        }
                        .controlSize(.small)
                        .disabled(isTogglingService || daemonSupervisor.status == .starting)
                    }
                }

                HStack(spacing: 8) {
                    Text(String(localized: "Data & Logs"))
                    Spacer()
                    Button(String(localized: "Reveal Data Folder")) {
                        let url = daemonSupervisor.dataDirectoryURL
                        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    .controlSize(.small)

                    Button(String(localized: "View Logs")) {
                        let logURL = daemonSupervisor.logFileURL
                        if FileManager.default.fileExists(atPath: logURL.path) {
                            NSWorkspace.shared.open(logURL)
                        } else {
                            let logsDir = logURL.deletingLastPathComponent()
                            try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
                            NSWorkspace.shared.activateFileViewerSelecting([logsDir])
                        }
                    }
                    .controlSize(.small)
                }

                if let pendingUpgrade = daemonSupervisor.pendingUpgradeRestart {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .foregroundStyle(.orange)
                        Text(
                            String(
                                format: String(
                                    localized: "An updated Adeck Daemon is ready and will restart automatically once %lld active Bot task(s) finish."
                                ),
                                Int64(pendingUpgrade.activeWorkCount)
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button(String(localized: "Restart Now")) {
                            isTogglingService = true
                            Task {
                                defer { isTogglingService = false }
                                await daemonSupervisor.applyPendingUpgradeNow()
                                await vault.refreshLocalDaemon()
                            }
                        }
                        .controlSize(.small)
                        .disabled(isTogglingService)
                        .help(String(localized: "Immediately restart Adeck Daemon with the new version (interrupts active Bot tasks)."))
                    }
                    .padding(.vertical, 2)
                }

                if let errorMessage = daemonSupervisor.lastErrorMessage, !errorMessage.isEmpty {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
            } header: {
                Text(String(localized: "Adeck Daemon Service"))
            } footer: {
                Text(String(localized: "Runs Bot conversations, messaging channels, SSH targets, and scheduled tasks locally over a private Unix socket under ~/.adeck/daemon/."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker(String(localized: "Default Driver CLI"), selection: Binding(
                    get: { settings.driverEngineID },
                    set: { settings.driverEngineID = $0 }
                )) {
                    ForEach(ALAgentCatalog.all) { agent in
                        Text(agent.displayName).tag(agent.id)
                    }
                }

                AdeckDaemonModelField(
                    agent: settings.driverAgent,
                    modelID: Binding(
                        get: { settings.driverModelID },
                        set: { settings.driverModelID = $0 }
                    )
                )

                let supportedEfforts = AdeckDaemonSettings.supportedReasoningEfforts(
                    for: settings.driverAgent,
                    modelID: settings.driverModelID.isEmpty ? nil : settings.driverModelID,
                    catalog: settings.detectedCatalog(for: settings.driverAgent)
                )
                if !supportedEfforts.isEmpty {
                    let activeEffort = settings.preferredReasoningEffort(
                        for: settings.driverAgent,
                        modelID: settings.driverModelID.isEmpty ? nil : settings.driverModelID,
                        catalog: settings.detectedCatalog(for: settings.driverAgent)
                    ) ?? supportedEfforts[0]
                    Picker(String(localized: "Reasoning Effort"), selection: Binding(
                        get: { activeEffort.rawValue },
                        set: { raw in
                            if let effort = AdeckDaemonReasoningEffort(rawValue: raw) {
                                settings.driverReasoningEffort = effort
                            }
                        }
                    )) {
                        ForEach(supportedEfforts) { effort in
                            Text(effort.localizedTitle).tag(effort.rawValue)
                        }
                    }
                }

                let selectableModes = AdeckDaemonSettings.selectablePermissionModes(for: settings.driverAgent)
                if !selectableModes.isEmpty {
                    Picker(String(localized: "Permission Mode"), selection: $settings.driverPermissionMode) {
                        ForEach(selectableModes) { mode in
                            Text(mode.localizedTitle).tag(mode)
                        }
                    }
                }

                Picker(String(localized: "Permission Policy"), selection: $settings.permissionPolicy) {
                    ForEach(AdeckDaemonPermissionPolicy.allCases) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "Turn Timeout"))
                        Text(String(localized: "Set to 0 for no timeout (in minutes)."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    TextField(
                        "",
                        value: Binding(
                            get: { settings.turnTimeoutMinutes },
                            set: { settings.turnTimeoutMinutes = AdeckDaemonSettings.clampedTurnTimeoutMinutes($0) }
                        ),
                        format: .number
                    )
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 64)

                    Stepper(
                        "",
                        value: $settings.turnTimeoutMinutes,
                        in: 0...AdeckDaemonSettings.maxTurnTimeoutMinutes,
                        step: 5
                    )
                    .labelsHidden()

                    Text(
                        settings.turnTimeoutMinutes == 0
                            ? String(localized: "No timeout")
                            : String(localized: "min")
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 64, alignment: .leading)
                }
            } header: {
                Text(String(localized: "Coordinator Driver"))
            } footer: {
                Text(String(localized: "Applied across Bot chats, Feishu/WeChat channels, and scheduled automations."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(String(localized: "Default Working Directory"))
                            if settings.isUsingDefaultWorkingDirectory {
                                Text(String(localized: "Default"))
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.secondary.opacity(0.14), in: Capsule())
                            }
                        }
                        Text(verbatim: settings.effectiveWorkingDirectoryDisplayPath)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(settings.effectiveWorkingDirectoryURL.path)
                    }

                    Spacer(minLength: 8)

                    Button {
                        let dirURL = settings.effectiveWorkingDirectoryURL
                        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([dirURL])
                    } label: {
                        Image(systemName: "folder")
                    }
                    .controlSize(.small)
                    .help(String(localized: "Reveal in Finder"))

                    Button(String(localized: "Choose…")) {
                        showWorkingDirectoryPopover.toggle()
                    }
                    .controlSize(.small)
                    .popover(isPresented: $showWorkingDirectoryPopover, arrowEdge: .bottom) {
                        RecommendedWorkspaceDirectoryPopover(
                            selectedPath: settings.customWorkingDirectory,
                            inheritedDefaultTitle: String(localized: "Default"),
                            inheritedDefaultSubtitle: AdeckDaemonWorkspace.displayPath(
                                for: AdeckDaemonWorkspace.defaultDirectoryURL()
                            ),
                            onSelect: { selectedPath in
                                settings.customWorkingDirectory = selectedPath
                                showWorkingDirectoryPopover = false
                            },
                            onChooseFolder: {
                                showWorkingDirectoryPopover = false
                                DispatchQueue.main.async {
                                    let panel = NSOpenPanel()
                                    panel.canChooseDirectories = true
                                    panel.canChooseFiles = false
                                    panel.allowsMultipleSelection = false
                                    let currentURL = settings.effectiveWorkingDirectoryURL
                                    try? FileManager.default.createDirectory(at: currentURL, withIntermediateDirectories: true)
                                    panel.directoryURL = currentURL
                                    panel.prompt = String(localized: "Choose")
                                    if panel.runModal() == .OK, let url = panel.url {
                                        let normalized = VisualAgentDirectoryCandidate.normalizedPath(url.path(percentEncoded: false))
                                        settings.customWorkingDirectory = normalized
                                        ALDirectoryHistory.record(normalized)
                                    }
                                }
                            }
                        )
                    }

                    if !settings.isUsingDefaultWorkingDirectory {
                        Button(String(localized: "Reset")) {
                            settings.resetWorkingDirectoryToDefault()
                        }
                        .controlSize(.small)
                    }
                }
                .contextMenu {
                    Button(String(localized: "Copy Path")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(
                            settings.effectiveWorkingDirectoryURL.path,
                            forType: .string
                        )
                    }
                    Button(String(localized: "Reveal in Finder")) {
                        let dirURL = settings.effectiveWorkingDirectoryURL
                        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([dirURL])
                    }
                    if !settings.isUsingDefaultWorkingDirectory {
                        Divider()
                        Button(String(localized: "Reset to Default")) {
                            settings.resetWorkingDirectoryToDefault()
                        }
                    }
                }
            } header: {
                Text(String(localized: "Workspace"))
            } footer: {
                Text(String(localized: "Used as the base root for isolated per-session Bot workspaces (`bot/<Bot>/Session<N>-...`), channels, and cron jobs."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle(isOn: $settings.debugPanelEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "Show Adeck Daemon Debug Panel"))
                        Text(String(localized: "Inspect internal coordinator turns, dispatched sub-agents, active tools, live output tails, and daemon events inside Adeck Daemon."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if settings.debugPanelEnabled {
                    HStack {
                        Text(String(localized: "Debug Inspector"))
                        Spacer()
                        Button {
                            NSApp.sendAction(#selector(AppDelegate.showAdeckDaemon(_:)), to: nil, from: nil)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                                NotificationCenter.default.post(
                                    name: AdeckDaemonDebugNotificationKeys.openDebugPanelNotification,
                                    object: nil
                                )
                            }
                        } label: {
                            Label(String(localized: "Open Debug Panel"), systemImage: "ladybug")
                        }
                        .controlSize(.small)
                    }
                }
            } header: {
                Text(String(localized: "Debugging"))
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - AI Vault Tab

    private var vaultTab: some View {
        Form {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "Adeck Cloud"))
                            .font(.subheadline.weight(.semibold))
                        Text(String(localized: "Manage memories, agent profiles, portable configs, and cross-device interaction archives."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(String(localized: "Open Adeck Cloud")) {
                        NSApp.sendAction(#selector(AppDelegate.showAdeckDaemon(_:)), to: nil, from: nil)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                            NotificationCenter.default.post(
                                name: PersonalAIVaultNotificationKeys.openVaultNotification,
                                object: nil
                            )
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AdeckHighlight.solidFill)
                    .controlSize(.small)
                }

                Toggle(String(localized: "Auto-sync changes to Adeck Cloud"), isOn: $vault.autoSyncEnabled)
                Toggle(String(localized: "Redact secrets before upload"), isOn: $vault.redactSecrets)

                VStack(alignment: .leading, spacing: 6) {
                    Text(String(localized: "Cloud Upload Categories"))
                        .font(.subheadline.weight(.medium))
                    Toggle(String(localized: "Personal Memories"), isOn: $vault.uploadScope.memories)
                    Toggle(String(localized: "Agent Profiles"), isOn: $vault.uploadScope.agents)
                    Toggle(String(localized: "Portable Configs"), isOn: $vault.uploadScope.configs)
                    Toggle(String(localized: "Interaction Archive"), isOn: $vault.uploadScope.sessions)
                    Text(String(localized: "Unchecked categories remain strictly local on this device and are never uploaded to the cloud."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)

                if let whitelistView = cloudSyncRegistry.service.makeProjectWhitelistSection(
                    bridge: PersonalAIVaultCloudSyncBridge.shared.bridge,
                    searchQuery: $vaultWhitelistFilter,
                    compact: false,
                    maxListHeight: 220
                ) {
                    whitelistView
                        .padding(.vertical, 4)
                }

                HStack {
                    Text(String(localized: "Cloud Sync Status"))
                    Spacer()
                    if vault.isCloudSignedIn {
                        Text(vault.effectiveLastSyncedAt != nil
                             ? String(localized: "Synced · rev \(vault.effectiveSyncRevision)")
                             : String(localized: "Signed In"))
                            .foregroundStyle(.secondary)
                        Button(String(localized: "Sync Now")) {
                            Task { await vault.syncWithCloud() }
                        }
                        .controlSize(.small)
                        .disabled(vault.effectiveIsSyncing)
                    } else if let signInView = cloudAccountRegistry.service.makeCompactCloudSignInView(
                        context: remote.makeCloudLoginContext(),
                        includeOtherButton: false,
                        showNotSignedInPrefix: true
                    ) {
                        signInView
                    } else {
                        Text(String(localized: "Not Signed In"))
                            .foregroundStyle(.secondary)
                    }
                }
                .task(id: vault.isCloudSignedIn) {
                    if !vault.isCloudSignedIn {
                        await remote.refreshServerCapabilities()
                    }
                }

                if vault.daemonReachable && vault.isCloudSignedIn {
                    HStack {
                        Text(String(localized: "Sync Local Engine with Cloud"))
                        Spacer()
                        Button(
                            vault.daemonCloudStatus?.configured == true
                                ? String(localized: "Re-sync Local Engine")
                                : String(localized: "Link Cloud Account to Engine")
                        ) {
                            Task { await vault.linkCloudAccountToLocalDaemon() }
                        }
                        .controlSize(.small)
                    }
                }
            } header: {
                Text(String(localized: "Adeck Cloud"))
            } footer: {
                Text(String(localized: "Reuses your Adeck Remote Access account. Sensitive credentials (API keys, bot tokens, SSH private keys) are never uploaded."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var daemonStatusColor: Color {
        switch daemonSupervisor.status {
        case .running: return .green
        case .starting: return .orange
        case .failed, .binaryMissing: return .red
        case .offline, .unknown: return .secondary
        }
    }

    private var daemonStatusLabel: String {
        switch daemonSupervisor.status {
        case .running:
            return String(localized: "Running")
        case .starting:
            return String(localized: "Starting...")
        case .binaryMissing:
            return String(localized: "Unavailable")
        case .failed:
            return String(localized: "Error")
        case .offline, .unknown:
            return String(localized: "Stopped")
        }
    }

    private var daemonStatusTooltip: String {
        if case .running(_, let pid) = daemonSupervisor.status, let pid {
            return "PID \(pid) · \(AdeckDaemonClient.controlSocketPath)"
        }
        return AdeckDaemonClient.controlSocketPath
    }
}

/// Reusable model field + picker popover shared by Settings and AdeckDaemon composer.
struct AdeckDaemonModelField: View {
    let agent: ALAgent
    @Binding var modelID: String

    @ObservedObject private var settings = AdeckDaemonSettings.shared
    @State private var showPopover = false

    var body: some View {
        HStack {
            Text(String(localized: "Model"))
            Spacer()
            Button {
                showPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text(modelID.isEmpty
                         ? settings.defaultModelPlaceholder(for: agent)
                         : settings.modelDisplayName(for: modelID, agent: agent))
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                }
            }
            .popover(isPresented: $showPopover) {
                AdeckDaemonModelPickerPopover(
                    agent: agent,
                    catalog: settings.detectedCatalog(for: agent),
                    selectedModelID: modelID,
                    onSelect: { selected in
                        modelID = selected
                        showPopover = false
                    },
                    onRefresh: {
                        settings.refreshDetectedModels(for: agent)
                    }
                )
            }
        }
        .onAppear {
            settings.refreshDetectedModels(for: agent)
        }
        .onChange(of: agent.id) { _, _ in
            settings.refreshDetectedModels(for: agent)
        }
    }
}

struct AdeckDaemonModelPickerPopover: View {
    let agent: ALAgent
    let catalog: AgentLiveModelCatalogSnapshot
    let selectedModelID: String
    let onSelect: (String) -> Void
    let onRefresh: () -> Void
    var onCustomModel: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var searchQuery = ""
    @FocusState private var isSearchFocused: Bool

    private var trimmedSelectedID: String {
        selectedModelID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerQuery = query.lowercased()
        let matches: (AgentLiveModelOption) -> Bool = { option in
            guard !lowerQuery.isEmpty else { return true }
            return option.displayName.lowercased().contains(lowerQuery)
                || option.id.lowercased().contains(lowerQuery)
        }
        let primary = catalog.primaryOptions.filter {
            $0.id.caseInsensitiveCompare("default") != .orderedSame && matches($0)
        }
        let gateway = catalog.gatewayOptions.filter(matches)
        let gatewaySectionTitle = agent.kind == .claude
            ? String(localized: "Gateway Models")
            : String(localized: "Available Models")

        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField(String(localized: "Search models…"), text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($isSearchFocused)
                    .autoFocusOnAppear($isSearchFocused)
                    .onSubmit {
                        if !query.isEmpty, primary.isEmpty, gateway.isEmpty {
                            onSelect(query)
                        }
                    }
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                        isSearchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Refresh detected models"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    modelRow(
                        title: ALAgentModel.cliDefault.displayName,
                        subtitle: AdeckDaemonSettings.configuredDefaultLabel(from: catalog),
                        isCurrent: trimmedSelectedID.isEmpty
                    ) {
                        onSelect("")
                    }

                    if !trimmedSelectedID.isEmpty,
                       !catalog.options.contains(where: { $0.id.caseInsensitiveCompare(trimmedSelectedID) == .orderedSame }),
                       lowerQuery.isEmpty || trimmedSelectedID.lowercased().contains(lowerQuery) {
                        modelRow(
                            title: trimmedSelectedID,
                            subtitle: nil,
                            isCurrent: true
                        ) {
                            onSelect(trimmedSelectedID)
                        }
                    }

                    if !primary.isEmpty {
                        sectionHeader(String(localized: "Recommended"))
                        ForEach(primary) { option in
                            modelRow(
                                title: option.displayName,
                                subtitle: option.subtitle,
                                isCurrent: option.id.caseInsensitiveCompare(trimmedSelectedID) == .orderedSame
                            ) {
                                onSelect(option.id)
                            }
                        }
                    }

                    if !gateway.isEmpty {
                        sectionHeader("\(gatewaySectionTitle) (\(gateway.count))")
                        ForEach(gateway) { option in
                            modelRow(
                                title: option.displayName,
                                subtitle: option.subtitle,
                                isCurrent: option.id.caseInsensitiveCompare(trimmedSelectedID) == .orderedSame
                            ) {
                                onSelect(option.id)
                            }
                        }
                    }

                    if primary.isEmpty && gateway.isEmpty && !lowerQuery.isEmpty {
                        Text(String(localized: "No matching models"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 14)
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 270)

            if let onCustomModel {
                Divider()
                Button(action: onCustomModel) {
                    HStack(spacing: 7) {
                        Image(systemName: "pencil")
                            .font(.system(size: 11))
                        Text(String(localized: "Custom Model…"))
                            .font(.system(size: 11.5, weight: .medium))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: 296)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }

    private func modelRow(
        title: String,
        subtitle: String?,
        isCurrent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let subtitle,
                       !subtitle.isEmpty,
                       subtitle.caseInsensitiveCompare(title) != .orderedSame {
                        Text(subtitle)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 4)
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                isCurrent ? AdeckHighlight.softFill(for: colorScheme) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Expandable Channel Card

private struct AdeckDaemonChannelCard<Detail: View>: View {
    let descriptor: AdeckDaemonChannelDescriptor
    let isExpanded: Bool
    let onToggleExpand: () -> Void
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggleExpand) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(descriptor.tintColor.opacity(0.14))
                            .frame(width: 32, height: 32)
                        Image(systemName: descriptor.icon)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(descriptor.tintColor)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(descriptor.title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                        Text(descriptor.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 5) {
                        Circle()
                            .fill(descriptor.status.color)
                            .frame(width: 7, height: 7)
                        Text(descriptor.statusSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        descriptor.status.color.opacity(0.1),
                        in: Capsule()
                    )

                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
                .padding(.vertical, 4)
            }
            .buttonStyle(.plain)

            if isExpanded {
                Divider()
                    .padding(.vertical, 10)
                detail()
                    .padding(.bottom, 4)
            }
        }
    }
}

#endif
