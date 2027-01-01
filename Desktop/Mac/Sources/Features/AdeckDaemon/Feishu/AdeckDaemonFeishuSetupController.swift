#if os(macOS)
import Combine
import Foundation
import os.log

/// Coordinates `lark-cli` detection/installation, QR-code automatic bot creation,
/// profile discovery, bot identity lookup (bot name & open_id), permission/slash-command
/// sync, and channel registration/updates against the headless Rust `adeck-daemon` daemon.
@MainActor
final class AdeckDaemonFeishuSetupController: ObservableObject {
    static let shared = AdeckDaemonFeishuSetupController()

    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "AdeckDaemonFeishuSetup"
    )
    private static let profileKey = "adeck_daemon.feishu.profile"
    private static let brandKey = "adeck_daemon.feishu.brand"
    private static let cliPathKey = "adeck_daemon.feishu.cliPath"
    private static let groupMentionEnabledKey = "adeck_daemon.feishu.groupMentionEnabled"

    @Published var profile: String {
        didSet {
            let trimmed = profile.trimmingCharacters(in: .whitespacesAndNewlines)
            if persistsDefaults, !trimmed.isEmpty {
                defaults.set(trimmed, forKey: Self.profileKey)
            }
        }
    }

    @Published var brand: AdeckDaemonFeishuBrand {
        didSet {
            guard brand != oldValue else { return }
            if persistsDefaults {
                defaults.set(brand.rawValue, forKey: Self.brandKey)
            }
        }
    }

    @Published var groupMentionEnabled: Bool {
        didSet {
            guard groupMentionEnabled != oldValue else { return }
            if persistsDefaults {
                defaults.set(groupMentionEnabled, forKey: Self.groupMentionEnabledKey)
            }
            if !isSyncingFromDaemon, daemonChannel != nil {
                Task { await syncExistingDaemonChannel(enabled: nil) }
            }
        }
    }

    /// Optional Bot (`LogicalAgent`) ID this setup controller binds its Feishu
    /// channel to. When `nil`, preserves the existing channel's `agent_id` (or
    /// defaults to the built-in Assistant on creation).
    let targetBotID: String?
    /// When `true`, only matches a daemon channel whose configured profile
    /// equals `profile` (preventing a new Bot's setup from overwriting another
    /// Bot's Feishu channel).
    let strictProfileMatch: Bool
    private let persistsDefaults: Bool

    @Published private(set) var cliPath: String?
    @Published private(set) var cliVersion: String?
    @Published private(set) var npmAvailable: Bool
    @Published private(set) var cliInstallState: AdeckDaemonFeishuCLIInstallState = .idle
    @Published private(set) var botIdentity: AdeckDaemonFeishuBotIdentity?
    @Published private(set) var activeAppID: String?
    @Published private(set) var statusMessage: String?
    @Published private(set) var qrSetupState: AdeckDaemonFeishuQRSetupState = .idle
    @Published private(set) var availableProfiles: [AdeckDaemonFeishuProfileSummary] = []
    @Published private(set) var latestProvisioning: AdeckDaemonFeishuProvisioningResult?
    @Published private(set) var isApplyingDaemonChange = false

    private let defaults: UserDefaults
    private var qrSetupSession: AdeckDaemonFeishuQRSetupSession?
    private var isSyncingFromDaemon = false

    init(
        defaults: UserDefaults = .standard,
        targetBotID: String? = nil,
        initialProfile: String? = nil,
        strictProfileMatch: Bool = false
    ) {
        self.defaults = defaults
        self.targetBotID = targetBotID
        self.strictProfileMatch = strictProfileMatch
        self.persistsDefaults = (targetBotID == nil && initialProfile == nil && !strictProfileMatch)
        let explicitProfile = initialProfile?.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedProfile = defaults.string(forKey: Self.profileKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let explicitProfile, !explicitProfile.isEmpty {
            self.profile = explicitProfile
        } else if let savedProfile, !savedProfile.isEmpty {
            self.profile = savedProfile
        } else {
            self.profile = AdeckDaemonLarkCLI.defaultProfile
        }
        if let savedBrand = defaults.string(forKey: Self.brandKey),
           let parsed = AdeckDaemonFeishuBrand(rawValue: savedBrand.lowercased()) {
            self.brand = parsed
        } else {
            self.brand = .feishu
        }
        if defaults.object(forKey: Self.groupMentionEnabledKey) != nil {
            self.groupMentionEnabled = defaults.bool(forKey: Self.groupMentionEnabledKey)
        } else {
            self.groupMentionEnabled = true
        }
        let savedCLIPath = defaults.string(forKey: Self.cliPathKey)
        self.cliPath = AdeckDaemonLarkCLI.resolveExecutable(preferredPath: savedCLIPath)?.path
        self.npmAvailable = AdeckDaemonLarkCLI.resolveNPMExecutable() != nil
    }

    /// Matching `feishu_cli` channel currently registered in the Rust AdeckDaemon daemon.
    var daemonChannel: AdeckDaemonChannel? {
        let feishuChannels = AdeckDaemonStore.shared.daemonChannels.filter { $0.kind == "feishu_cli" }
        let activeProfile = resolvedProfileName()
        if let exact = feishuChannels.first(where: { $0.config?.profile == activeProfile }) {
            return exact
        }
        if strictProfileMatch {
            return nil
        }
        return feishuChannels.first
    }

    var isDaemonChannelEnabled: Bool {
        daemonChannel?.enabled == true
    }

    var displayBotName: String? {
        if let live = botIdentity?.appName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !live.isEmpty {
            return live
        }
        if let daemonBotName = daemonChannel?.config?.botName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !daemonBotName.isEmpty {
            return daemonBotName
        }
        if let channelName = daemonChannel?.name.trimmingCharacters(in: .whitespacesAndNewlines),
           !channelName.isEmpty,
           channelName != "Feishu Bot" {
            return channelName
        }
        return nil
    }

    var resolvedAppID: String? {
        if let activeAppID, !activeAppID.isEmpty {
            return activeAppID
        }
        let activeProfile = resolvedProfileName()
        if let matched = availableProfiles.first(where: { $0.name == activeProfile })?.appID,
           !matched.isEmpty {
            return matched
        }
        if let configured = daemonChannel?.config?.appID, !configured.isEmpty {
            return configured
        }
        return nil
    }

    func refreshCLI() {
        npmAvailable = AdeckDaemonLarkCLI.resolveNPMExecutable() != nil
        if let executable = AdeckDaemonLarkCLI.resolveExecutable(preferredPath: cliPath) {
            cliPath = executable.path
            defaults.set(executable.path, forKey: Self.cliPathKey)
            Task { await refreshProfiles() }
        } else {
            cliPath = nil
            cliVersion = nil
            availableProfiles = []
        }
    }

    func installLarkCLI() async {
        guard !cliInstallState.isInstalling else { return }
        guard let npm = AdeckDaemonLarkCLI.resolveNPMExecutable() else {
            npmAvailable = false
            cliInstallState = .failed(
                String(localized: "npm was not found. Install Node.js first, then run npm install -g @larksuite/cli in Terminal.")
            )
            return
        }
        cliInstallState = .installing
        statusMessage = nil
        do {
            try await AdeckDaemonLarkCLI.installLarkCLI(npmExecutable: npm)
            if let executable = AdeckDaemonLarkCLI.resolveExecutable(preferredPath: nil) {
                cliPath = executable.path
                defaults.set(executable.path, forKey: Self.cliPathKey)
                cliInstallState = .installed
                await refreshProfiles()
            } else {
                cliInstallState = .failed(
                    String(localized: "Installation finished, but lark-cli could not be found in PATH. Click Check Again or install it in Terminal.")
                )
            }
        } catch {
            Self.log.error("lark-cli npm install failed: \(error.localizedDescription, privacy: .public)")
            let detail = error.localizedDescription
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .last
            if let detail, !detail.isEmpty {
                let clipped = String(detail.prefix(160))
                cliInstallState = .failed(
                    String(localized: "Failed to install lark-cli (\(clipped)).")
                )
            } else {
                cliInstallState = .failed(
                    String(localized: "Failed to install lark-cli. Run npm install -g @larksuite/cli in Terminal and click Check Again.")
                )
            }
        }
    }

    func refreshProfiles() async {
        npmAvailable = AdeckDaemonLarkCLI.resolveNPMExecutable() != nil

        // Sync canonical settings from the matching Rust daemon channel if one exists.
        await AdeckDaemonStore.shared.refreshDaemonChannelsAsync()
        let syncTarget: AdeckDaemonChannel?
        if strictProfileMatch {
            syncTarget = daemonChannel
        } else {
            syncTarget = AdeckDaemonStore.shared.daemonChannels.first(where: { $0.kind == "feishu_cli" })
        }
        if let existing = syncTarget {
            isSyncingFromDaemon = true
            if !strictProfileMatch, let cfgProfile = existing.config?.profile, !cfgProfile.isEmpty {
                profile = cfgProfile
            }
            if let cfgBrand = existing.config?.brand,
               let parsed = AdeckDaemonFeishuBrand(rawValue: cfgBrand.lowercased()) {
                brand = parsed
            }
            if let cfgGroupEnabled = existing.config?.groupEnabled {
                groupMentionEnabled = cfgGroupEnabled
            }
            if let cfgAppID = existing.config?.appID, !cfgAppID.isEmpty {
                activeAppID = cfgAppID
            }
            isSyncingFromDaemon = false
        }

        guard let executable = AdeckDaemonLarkCLI.resolveExecutable(preferredPath: cliPath) else {
            cliVersion = nil
            availableProfiles = []
            return
        }
        cliPath = executable.path
        defaults.set(executable.path, forKey: Self.cliPathKey)

        async let profilesTask = AdeckDaemonLarkCLI.listProfiles(executable: executable)
        async let versionTask = AdeckDaemonLarkCLI.fetchCLIVersion(executable: executable)
        let loadedProfiles = await profilesTask
        availableProfiles = loadedProfiles
        cliVersion = await versionTask

        let activeProfile = resolvedProfileName()
        let matched = loadedProfiles.first(where: { $0.name == activeProfile })
        if let matchedAppID = matched?.appID, !matchedAppID.isEmpty {
            activeAppID = matchedAppID
        }

        let identity = await AdeckDaemonLarkCLI.fetchBotIdentity(
            executable: executable,
            profile: activeProfile,
            appID: matched?.appID
        )
        if resolvedProfileName() == activeProfile, let identity {
            botIdentity = identity
            // Keep the Rust daemon channel metadata synced with the resolved bot name/open_id.
            if let existing = daemonChannel,
               existing.config?.profile == activeProfile {
                let liveName = identity.appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let liveOpenID = identity.openID.trimmingCharacters(in: .whitespacesAndNewlines)
                let needsNameSync = !liveName.isEmpty
                    && (existing.config?.botName != liveName || existing.name == "Feishu Bot")
                let needsOpenIDSync = !liveOpenID.isEmpty
                    && existing.config?.botOpenID != liveOpenID
                if needsNameSync || needsOpenIDSync {
                    await syncExistingDaemonChannel(enabled: nil)
                }
            }
        }
    }

    func selectProfile(_ summary: AdeckDaemonFeishuProfileSummary) {
        profile = summary.name
        botIdentity = nil
        activeAppID = summary.appID.isEmpty ? nil : summary.appID
        statusMessage = nil
        if let parsedBrand = AdeckDaemonFeishuBrand(rawValue: summary.brand.lowercased()) {
            brand = parsedBrand
        }
        guard let executable = AdeckDaemonLarkCLI.resolveExecutable(preferredPath: cliPath) else {
            return
        }
        let selectedProfile = summary.name
        let selectedAppID = summary.appID
        Task { [weak self] in
            let identity = await AdeckDaemonLarkCLI.fetchBotIdentity(
                executable: executable,
                profile: selectedProfile,
                appID: selectedAppID
            )
            guard let self, self.resolvedProfileName() == selectedProfile else { return }
            self.botIdentity = identity
            if self.daemonChannel != nil {
                await self.syncExistingDaemonChannel(enabled: nil)
            }
        }
    }

    func setChannelEnabled(_ enabled: Bool) async {
        guard !isApplyingDaemonChange else { return }
        isApplyingDaemonChange = true
        defer { isApplyingDaemonChange = false }
        statusMessage = nil

        guard await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 5.0) else {
            statusMessage = String(localized: "Local Adeck Daemon service is unavailable.")
            return
        }

        if enabled {
            guard let executable = AdeckDaemonLarkCLI.resolveExecutable(preferredPath: cliPath) else {
                statusMessage = String(localized: "lark-cli was not found. Install it before enabling Feishu.")
                return
            }
            cliPath = executable.path
            defaults.set(executable.path, forKey: Self.cliPathKey)
            let activeProfile = resolvedProfileName()
            if botIdentity == nil {
                let config = await AdeckDaemonLarkCLI.fetchProfileConfig(
                    executable: executable,
                    profile: activeProfile
                )
                if let appID = config?.appID, !appID.isEmpty {
                    activeAppID = appID
                }
                botIdentity = await AdeckDaemonLarkCLI.fetchBotIdentity(
                    executable: executable,
                    profile: activeProfile,
                    appID: config?.appID ?? resolvedAppID
                )
            }
            await upsertDaemonChannel(enabled: true)
        } else {
            await syncExistingDaemonChannel(enabled: false)
        }
    }

    func removeDaemonChannel() async {
        guard let existing = daemonChannel else { return }
        isApplyingDaemonChange = true
        defer { isApplyingDaemonChange = false }
        do {
            try await AdeckDaemonClient.shared.deleteChannel(id: existing.id)
            await AdeckDaemonStore.shared.refreshDaemonChannelsAsync()
            statusMessage = nil
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func startQRBotSetup() {
        guard let executable = AdeckDaemonLarkCLI.resolveExecutable(preferredPath: cliPath) else {
            let message = String(localized: "lark-cli was not found. Install it before enabling Feishu.")
            qrSetupState = .failed(message)
            statusMessage = message
            return
        }
        cliPath = executable.path
        defaults.set(executable.path, forKey: Self.cliPathKey)

        cancelQRBotSetup()
        statusMessage = nil

        let activeProfile = resolvedProfileName()
        profile = activeProfile
        if persistsDefaults {
            defaults.set(activeProfile, forKey: Self.profileKey)
        }

        let preferredLang = Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
            ? "zh"
            : "en"
        let activeBrand = brand
        qrSetupState = .starting

        let session = AdeckDaemonFeishuQRSetupSession(
            executable: executable,
            profile: activeProfile,
            brand: activeBrand,
            language: preferredLang
        )
        qrSetupSession = session
        session.start(
            onURL: { [weak self, weak session] url in
                Task { @MainActor [weak self, weak session] in
                    guard let self, let session, self.qrSetupSession === session else { return }
                    let userCode = AdeckDaemonLarkCLI.extractUserCode(from: url)
                    self.qrSetupState = .awaitingScan(url: url, userCode: userCode)
                }
            },
            onFinish: { [weak self, weak session] status, output in
                Task { @MainActor [weak self, weak session] in
                    guard let self, let session, self.qrSetupSession === session else { return }
                    self.qrSetupSession = nil
                    if status == 0 {
                        await self.completeProvisioning(
                            executable: executable,
                            profile: activeProfile,
                            autoEnableInDaemon: true
                        )
                    } else {
                        let message = self.friendlyQRSetupFailure(status: status, output: output)
                        self.qrSetupState = .failed(message)
                        self.statusMessage = message
                    }
                }
            }
        )
    }

    func cancelQRBotSetup() {
        qrSetupSession?.cancel()
        qrSetupSession = nil
        if qrSetupState.isInProgress {
            qrSetupState = .idle
        }
    }

    func verifyAndSyncPermissions() async {
        guard let executable = AdeckDaemonLarkCLI.resolveExecutable(preferredPath: cliPath) else {
            let message = String(localized: "lark-cli was not found. Install it before enabling Feishu.")
            qrSetupState = .failed(message)
            statusMessage = message
            return
        }
        cliPath = executable.path
        defaults.set(executable.path, forKey: Self.cliPathKey)
        await completeProvisioning(
            executable: executable,
            profile: resolvedProfileName(),
            autoEnableInDaemon: isDaemonChannelEnabled
        )
    }

    func initializeProfile(appID: String, appSecret: String) async -> Bool {
        let cleanAppID = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeProfile = resolvedProfileName()
        guard !cleanAppID.isEmpty, !appSecret.isEmpty,
              let executable = AdeckDaemonLarkCLI.resolveExecutable(preferredPath: cliPath) else {
            statusMessage = String(localized: "lark-cli was not found. Install it before enabling Feishu.")
            return false
        }
        statusMessage = nil
        if persistsDefaults {
            defaults.set(activeProfile, forKey: Self.profileKey)
        }
        do {
            try await AdeckDaemonLarkCLI.initializeProfile(
                executable: executable,
                profile: activeProfile,
                appID: cleanAppID,
                appSecret: appSecret,
                brand: brand
            )
            cliPath = executable.path
            defaults.set(executable.path, forKey: Self.cliPathKey)
            activeAppID = cleanAppID
            await completeProvisioning(
                executable: executable,
                profile: activeProfile,
                autoEnableInDaemon: true
            )
            return true
        } catch {
            Self.log.error("Feishu profile init failed: \(error.localizedDescription, privacy: .public)")
            let message = String(localized: "Feishu profile or authorization failed. Check App credentials, permissions, event subscription, and app publication.")
            statusMessage = message
            return false
        }
    }

    func resolvedProfileName() -> String {
        let trimmed = profile.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? AdeckDaemonLarkCLI.defaultProfile : trimmed
    }

    // MARK: - Provisioning & Rust Daemon Sync

    private func completeProvisioning(
        executable: URL,
        profile activeProfile: String,
        autoEnableInDaemon: Bool
    ) async {
        qrSetupState = .provisioning(step: String(localized: "Fetching bot profile and identity…"))

        let config = await AdeckDaemonLarkCLI.fetchProfileConfig(
            executable: executable,
            profile: activeProfile
        )
        if let appID = config?.appID, !appID.isEmpty {
            activeAppID = appID
        }
        let fetchedIdentity = await AdeckDaemonLarkCLI.fetchBotIdentity(
            executable: executable,
            profile: activeProfile,
            appID: config?.appID
        )
        if let fetchedIdentity {
            botIdentity = fetchedIdentity
        }
        if let configBrand = config.flatMap({ AdeckDaemonFeishuBrand(rawValue: $0.brand.lowercased()) }) {
            brand = configBrand
        }

        qrSetupState = .provisioning(step: String(localized: "Checking and applying bot permissions…"))
        var audit = await AdeckDaemonLarkCLI.fetchScopeAudit(
            executable: executable,
            profile: activeProfile
        )
        var appliedPendingScopes = false
        if let currentAudit = audit,
           !currentAudit.pendingTenantScopes.isEmpty || !currentAudit.allRequiredGranted {
            appliedPendingScopes = await AdeckDaemonLarkCLI.applyPendingScopes(
                executable: executable,
                profile: activeProfile
            )
            if appliedPendingScopes {
                audit = await AdeckDaemonLarkCLI.fetchScopeAudit(
                    executable: executable,
                    profile: activeProfile
                ) ?? currentAudit
            }
        }

        let totalCommands = AdeckDaemonFeishuSlashCommandSpec.adeckDaemonDefaults.count
        var registeredCommands = 0
        if audit?.canRegisterSlashCommands ?? true {
            qrSetupState = .provisioning(step: String(localized: "Registering Bot slash commands…"))
            registeredCommands = await AdeckDaemonLarkCLI.registerAdeckDaemonSlashCommands(
                executable: executable,
                profile: activeProfile
            )
        }

        if autoEnableInDaemon || daemonChannel != nil {
            qrSetupState = .provisioning(step: String(localized: "Connecting bot channel to Adeck Daemon…"))
            await upsertDaemonChannel(enabled: autoEnableInDaemon ? true : isDaemonChannelEnabled)
        }

        let resolvedBrand = config.flatMap { AdeckDaemonFeishuBrand(rawValue: $0.brand.lowercased()) } ?? brand
        let consoleAuthURL = config.flatMap { resolvedBrand.authConsoleURL(appID: $0.appID) }
        let result = AdeckDaemonFeishuProvisioningResult(
            profile: activeProfile,
            appID: config?.appID ?? resolvedAppID,
            botName: fetchedIdentity?.appName ?? displayBotName,
            scopeAudit: audit,
            appliedPendingScopes: appliedPendingScopes,
            registeredCommandCount: registeredCommands,
            totalCommandCount: totalCommands,
            consoleAuthURL: consoleAuthURL
        )
        latestProvisioning = result
        qrSetupState = .completed(result)
        statusMessage = nil

        await refreshProfiles()
    }

    private func buildDaemonConfig() -> [String: Any] {
        let activeProfile = resolvedProfileName()
        var cfg: [String: Any] = [
            "cli_path": cliPath ?? "lark-cli",
            "profile": activeProfile,
            "brand": brand.rawValue,
            "group_enabled": groupMentionEnabled,
            "group_mention_only": true,
        ]
        if let appID = resolvedAppID, !appID.isEmpty {
            cfg["app_id"] = appID
        }
        if let botName = displayBotName, !botName.isEmpty {
            cfg["bot_name"] = botName
        }
        if let openID = botIdentity?.openID, !openID.isEmpty {
            cfg["bot_open_id"] = openID
        } else if let existingOpenID = daemonChannel?.config?.botOpenID, !existingOpenID.isEmpty {
            cfg["bot_open_id"] = existingOpenID
        }
        if let defaultChatID = daemonChannel?.config?.defaultChatID, !defaultChatID.isEmpty {
            cfg["default_chat_id"] = defaultChatID
        }
        return cfg
    }

    private func uniqueChannelName(base: String, excludingID: String?) -> String {
        let existingNames = Set(
            AdeckDaemonStore.shared.daemonChannels
                .filter { $0.id != excludingID }
                .map { $0.name.lowercased() }
        )
        if !existingNames.contains(base.lowercased()) {
            return base
        }
        let profileSuffix = "\(base) (\(resolvedProfileName()))"
        if !existingNames.contains(profileSuffix.lowercased()) {
            return profileSuffix
        }
        var index = 2
        while existingNames.contains("\(base) #\(index)".lowercased()) {
            index += 1
        }
        return "\(base) #\(index)"
    }

    private func upsertDaemonChannel(enabled: Bool) async {
        guard await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 5.0) else {
            statusMessage = String(localized: "Local Adeck Daemon service is unavailable.")
            return
        }
        let client = AdeckDaemonClient.shared
        let existing = daemonChannel
        let baseName = displayBotName ?? "Feishu Bot"
        let channelName = uniqueChannelName(base: baseName, excludingID: existing?.id)
        let config = buildDaemonConfig()
        let bot = targetBotID.flatMap { AdeckDaemonStore.shared.bot(forID: $0) }
        let targetID = bot?.defaultTargetID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let executor = bot?.defaultExecutor?.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if let existing {
                _ = try await client.updateChannel(
                    id: existing.id,
                    name: channelName,
                    enabled: enabled,
                    config: config,
                    agentID: targetBotID,
                    defaultTargetID: (targetID?.isEmpty == false ? targetID : nil) ?? "local",
                    defaultExecutor: (executor?.isEmpty == false ? executor : nil) ?? AdeckDaemonSettings.shared.driverEngineID
                )
            } else {
                _ = try await client.createChannel(
                    name: channelName,
                    kind: "feishu_cli",
                    enabled: enabled,
                    config: config,
                    agentID: targetBotID,
                    defaultTargetID: (targetID?.isEmpty == false ? targetID : nil) ?? "local",
                    defaultExecutor: (executor?.isEmpty == false ? executor : nil) ?? AdeckDaemonSettings.shared.driverEngineID
                )
            }
            await AdeckDaemonStore.shared.refreshDaemonChannelsAsync()
        } catch {
            Self.log.error("Failed to sync Feishu channel to Rust daemon: \(error.localizedDescription, privacy: .public)")
            statusMessage = error.localizedDescription
        }
    }

    private func syncExistingDaemonChannel(enabled: Bool?) async {
        guard let existing = daemonChannel else { return }
        guard await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 5.0) else {
            statusMessage = String(localized: "Local Adeck Daemon service is unavailable.")
            return
        }
        let client = AdeckDaemonClient.shared
        let baseName = displayBotName ?? existing.name
        let channelName = uniqueChannelName(base: baseName, excludingID: existing.id)
        let config = buildDaemonConfig()
        do {
            _ = try await client.updateChannel(
                id: existing.id,
                name: channelName,
                enabled: enabled ?? existing.enabled,
                config: config,
                agentID: targetBotID,
                defaultTargetID: "local",
                defaultExecutor: AdeckDaemonSettings.shared.driverEngineID
            )
            await AdeckDaemonStore.shared.refreshDaemonChannelsAsync()
        } catch {
            Self.log.error("Failed to update Feishu channel in Rust daemon: \(error.localizedDescription, privacy: .public)")
            statusMessage = error.localizedDescription
        }
    }

    private func friendlyQRSetupFailure(status: Int32, output: String) -> String {
        Self.log.error(
            "Feishu QR setup exited with status \(status, privacy: .public): \(output.prefix(500), privacy: .public)"
        )
        let lower = output.lowercased()
        if lower.contains("expired") || lower.contains("timeout") || lower.contains("过期") || lower.contains("超时") {
            return String(localized: "The QR code expired before setup completed. Click Retry to generate a new QR code.")
        }
        if lower.contains("cancel") || lower.contains("denied") || lower.contains("取消") || lower.contains("拒绝") {
            return String(localized: "Feishu bot creation was canceled.")
        }
        let detailLine = output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.contains("█") && !$0.contains("▄") && !$0.contains("▀") }
            .last
        if let detailLine, !detailLine.isEmpty {
            let clipped = String(detailLine.prefix(160))
            return String(localized: "Automatic Feishu bot creation failed (\(clipped)).")
        }
        return String(localized: "Automatic Feishu bot creation did not finish. Check your network connection and try again.")
    }
}
#endif
