import AdeckMobileCloudBridge
import Foundation
import SwiftUI
import UIKit

enum TerminalInputMode: String, CaseIterable, Sendable {
    case live
    case commandBar = "command_bar"
}

enum TerminalResizePolicy: String, CaseIterable, Sendable {
    case preserveDesktop = "preserve_desktop"
    case fitMobile = "fit_mobile"
}

enum TerminalFontScale {
    static let presets: [Double] = [0.5, 0.75, 0.85, 1.0, 1.15, 1.3, 1.5, 1.75, 2.0]
    static let defaultScale: Double = 1.0
    static let basePointSize: CGFloat = 13.0

    static func snapped(_ value: Double) -> Double {
        presets.min(by: { abs($0 - value) < abs($1 - value) }) ?? defaultScale
    }

    static func pointSize(for scale: Double) -> CGFloat {
        max(7.0, min(28.0, basePointSize * CGFloat(snapped(scale))))
    }
}

/// Completely isolated runtime state for a single signed-in account.
@MainActor
final class AccountSession {
    var account: StoredAccount
    let api: RemoteAPI
    let deviceChannel = MobileDeviceChannelManager()
    let terminal = MobileTerminalConnection()
    let agents = MobileAgentObserver()
    let bots = MobileBotObserver()
    let presence = MobileDevicePresenceObserver()
    let draftStore: MobileDraftStore
    let offlineQueue: MobileOfflineMessageQueue
    let attentionInbox: MobileAttentionInboxStore
    let quickCommands: MobileQuickCommandsStore
    let sessionCache: MobileSessionCache
    var devices: [RemoteDevice] = []
    var hasLoadedDevices = false
    var isLoadingDevices = false
    var refreshSequence: UInt64 = 0
    var email: String?
    var emailVerified = false
    var hasPassword = true
    var accountNeedsAttention = false
    var activeLoginSessions: [RemoteLoginSession] = []
    var isLoadingAccountDetails = false
    var accountDetailsError: String?
    var error: String?
    var preferences: AccountPreferences

    init(
        account: StoredAccount,
        api: RemoteAPI,
        preferences: AccountPreferences,
        defaults: UserDefaults = .standard,
        onUnauthorized: @escaping (String, String) -> Void,
        onPresenceChange: @escaping (String, [String: RemoteDevicePresence]) -> Void,
        onDeviceUpdated: @escaping (String, RemoteDeviceUpdate) -> Void
    ) {
        self.account = account
        self.email = account.login.user.email
        self.emailVerified = account.login.user.email_verified ?? false
        self.accountNeedsAttention = account.login.user.requires_email_binding ?? false
        self.api = api
        self.preferences = preferences
        self.draftStore = MobileDraftStore(accountID: account.id, defaults: defaults)
        self.offlineQueue = MobileOfflineMessageQueue(accountID: account.id, defaults: defaults)
        self.attentionInbox = MobileAttentionInboxStore(accountID: account.id, defaults: defaults)
        self.quickCommands = MobileQuickCommandsStore(accountID: account.id, defaults: defaults)
        self.sessionCache = MobileSessionCache(accountID: account.id)

        let accountID = account.id
        deviceChannel.modeProvider = { [weak self] in self?.preferences.mode ?? "auto" }
        deviceChannel.onUnauthorized = { code in onUnauthorized(accountID, code) }
        api.deviceRPCRouter = { [weak deviceChannel] deviceID, method, params in
            try await deviceChannel?.callRPCData(deviceID: deviceID, method: method, params: params)
        }
        agents.configureDeviceChannel(deviceChannel)
        agents.deviceNameProvider = { [weak self] devID in
            self?.devices.first(where: { $0.id == devID })?.name ?? devID
        }
        bots.configureDeviceChannel(deviceChannel)
        agents.configurePersistence(
            draftStore: draftStore,
            offlineQueue: offlineQueue,
            attentionInbox: attentionInbox,
            quickCommands: quickCommands,
            sessionCache: sessionCache
        )
        bots.configurePersistence(
            draftStore: draftStore,
            offlineQueue: offlineQueue,
            sessionCache: sessionCache
        )
        terminal.modeProvider = { [weak self] in self?.preferences.mode ?? "auto" }
        terminal.resizePolicyProvider = { [weak self] in self?.preferences.terminalResizePolicy ?? .preserveDesktop }
        terminal.onUnauthorized = { code in onUnauthorized(accountID, code) }
        agents.onUnauthorized = { code in onUnauthorized(accountID, code) }
        bots.onUnauthorized = { code in onUnauthorized(accountID, code) }
        presence.onUnauthorized = { code in onUnauthorized(accountID, code) }
        presence.onPresenceChange = { values in onPresenceChange(accountID, values) }
        presence.onDeviceUpdated = { update in onDeviceUpdated(accountID, update) }
    }

    /// Closes live network sockets when switching away from this account while keeping
    /// drafts, selection, and cached state strictly walled off inside this session.
    func suspendConnections() {
        terminal.disconnect()
        agents.stop(clearSnapshots: false)
        bots.stopWatching()
        deviceChannel.disconnect()
        presence.stop(clear: false)
    }

    /// Destroys all connections, drafts, cached state, and callbacks on logout or revocation.
    func teardown() {
        api.deviceRPCRouter = nil
        deviceChannel.onUnauthorized = nil
        terminal.onUnauthorized = nil
        agents.onUnauthorized = nil
        bots.onUnauthorized = nil
        presence.onUnauthorized = nil
        presence.onPresenceChange = nil
        presence.onDeviceUpdated = nil

        terminal.clear()
        agents.stop(clearSnapshots: true)
        agents.clearDrafts()
        bots.stop(clear: true)
        deviceChannel.disconnect()
        presence.stop(clear: true)
        draftStore.clearAll()
        offlineQueue.clearAll()
        attentionInbox.clearAll()
        quickCommands.clearAll()
        agents.clearInMemoryCaches()
        let cacheToClear = sessionCache
        Task { await cacheToClear.clearAll() }
        devices = []
        hasLoadedDevices = false
        isLoadingDevices = false
        email = nil
        emailVerified = false
        hasPassword = true
        accountNeedsAttention = false
        activeLoginSessions = []
        isLoadingAccountDetails = false
        accountDetailsError = nil
        error = nil
    }
}

extension Notification.Name {
    static let adeckDidSuspendBackgroundConnections = Notification.Name(
        "dev.adeck.ios.didSuspendBackgroundConnections"
    )
}

@MainActor
final class MobileStore: ObservableObject {
    @Published private(set) var accounts: [StoredAccount] = []
    @Published private(set) var activeAccountID: String?
    @Published var server: String
    @Published private(set) var login: RemoteLogin?
    @Published var devices: [RemoteDevice] = [] {
        didSet {
            guard !isApplyingSession else { return }
            activeSession?.devices = devices
        }
    }
    @Published var selectedDeviceID: String? {
        didSet {
            guard !isApplyingSession else { return }
            persistActivePreferences { $0.selectedDeviceID = selectedDeviceID }
            if let session = activeSession {
                session.deviceChannel.updateDevices(
                    session.devices,
                    selectedDeviceID: selectedDeviceID,
                    api: session.api
                )
            }
        }
    }
    @Published var error: String? {
        didSet {
            guard !isApplyingSession else { return }
            activeSession?.error = error
        }
    }
    @Published var accountNotice: String?
    @Published var mode = "auto" {
        didSet {
            guard !isApplyingSession else { return }
            persistActivePreferences { $0.mode = mode }
            activeSession?.deviceChannel.reconnectForModeChange(mode: mode)
        }
    }
    @Published var terminalFontScale: Double = TerminalFontScale.defaultScale {
        didSet {
            let snapped = TerminalFontScale.snapped(terminalFontScale)
            if snapped != terminalFontScale {
                terminalFontScale = snapped
                return
            }
            guard !isApplyingSession else { return }
            persistActivePreferences { $0.terminalFontScale = snapped }
        }
    }
    @Published var terminalFontChoice: TerminalFontChoice = .system {
        didSet {
            guard !isApplyingSession else { return }
            persistActivePreferences { $0.terminalFontChoice = terminalFontChoice }
        }
    }
    @Published var terminalInputMode: TerminalInputMode = .live {
        didSet {
            guard !isApplyingSession else { return }
            persistActivePreferences { $0.terminalInputMode = terminalInputMode }
        }
    }
    @Published var terminalCommandBarAutocorrect: Bool = false {
        didSet {
            guard !isApplyingSession else { return }
            persistActivePreferences { $0.terminalCommandBarAutocorrect = terminalCommandBarAutocorrect }
        }
    }
    @Published var terminalResizePolicy: TerminalResizePolicy = .preserveDesktop {
        didSet {
            guard !isApplyingSession else { return }
            persistActivePreferences { $0.terminalResizePolicy = terminalResizePolicy }
        }
    }
    private static let appearanceModeKey = "adeck.mobile.appearanceMode"

    @Published var appearanceMode: MobileAppearanceMode = .system {
        didSet {
            defaults.set(appearanceMode.rawValue, forKey: Self.appearanceModeKey)
        }
    }
    @Published var busy = false
    @Published private(set) var isLoadingDevices = false
    @Published private(set) var hasLoadedDevices = false
    @Published private(set) var email: String?
    @Published private(set) var emailVerified = false
    @Published private(set) var hasPassword = true
    @Published private(set) var accountNeedsAttention = false
    @Published private(set) var activeLoginSessions: [RemoteLoginSession] = []
    @Published private(set) var isLoadingAccountDetails = false
    @Published private(set) var accountDetailsError: String?
    /// True briefly (~1.5s) right after resuming from a suspended background state so
    /// fast automatic reconnects do not flash transient offline/reconnecting banners.
    @Published private(set) var isForegroundRecovering = false

    var activeAccount: StoredAccount? {
        guard let activeAccountID else { return nil }
        return vault.account(id: activeAccountID)
    }

    var activeCloudAccountSessionContext: MobileCloudAccountSessionContext? {
        guard let account = activeAccount else { return nil }
        return MobileCloudAccountSessionContext(
            accountID: account.id,
            server: account.server,
            token: account.login.token,
            authSessionID: account.login.auth_session_id,
            userID: account.login.user.id,
            username: account.login.user.username,
            email: email ?? account.login.user.email,
            emailVerified: emailVerified
        )
    }

    var api: RemoteAPI? { activeSession?.api }
    var deviceChannel: MobileDeviceChannelManager { activeSession?.deviceChannel ?? fallbackDeviceChannel }
    var terminal: MobileTerminalConnection { activeSession?.terminal ?? fallbackTerminal }
    var agents: MobileAgentObserver { activeSession?.agents ?? fallbackAgents }
    var bots: MobileBotObserver { activeSession?.bots ?? fallbackBots }
    var presence: MobileDevicePresenceObserver { activeSession?.presence ?? fallbackPresence }
    var draftStore: MobileDraftStore { activeSession?.draftStore ?? fallbackDraftStore }
    var offlineQueue: MobileOfflineMessageQueue { activeSession?.offlineQueue ?? fallbackOfflineQueue }
    var attentionInbox: MobileAttentionInboxStore { activeSession?.attentionInbox ?? fallbackAttentionInbox }
    var quickCommands: MobileQuickCommandsStore { activeSession?.quickCommands ?? fallbackQuickCommands }
    var sessionCache: MobileSessionCache? { activeSession?.sessionCache }

    func sessionCacheStats() async -> MobileSessionCacheStats {
        guard let cache = activeSession?.sessionCache else { return .empty }
        return await cache.usageStats()
    }

    func clearSessionCache() async {
        guard let session = activeSession else { return }
        session.agents.clearInMemoryCaches()
        await session.sessionCache.clearAll()
    }

    private let vaultStorage: AccountVaultStorage
    private let defaults: UserDefaults
    private let preferencesStore: AccountPreferencesStore
    private var vault = AccountVault()
    private var sessions: [String: AccountSession] = [:]
    private var presenceRefreshTasks: [String: Task<Void, Never>] = [:]
    private var syncedSessionDeviceNameKeys: Set<String> = []
    private let backgroundKeepAlive = MobileBackgroundKeepAliveController()
    private var foregroundRecoveryTask: Task<Void, Never>?
    private var foregroundRecoveryChannelToken: UUID?
    private weak var foregroundRecoveryChannel: MobileDeviceChannelManager?
    private var isApplyingSession = false

    private let fallbackDeviceChannel = MobileDeviceChannelManager()
    private let fallbackTerminal = MobileTerminalConnection()
    private let fallbackAgents = MobileAgentObserver()
    private let fallbackBots = MobileBotObserver()
    private let fallbackPresence = MobileDevicePresenceObserver()
    private let fallbackDraftStore: MobileDraftStore
    private let fallbackOfflineQueue: MobileOfflineMessageQueue
    private let fallbackAttentionInbox: MobileAttentionInboxStore
    private let fallbackQuickCommands: MobileQuickCommandsStore

    private var activeSession: AccountSession? {
        guard let activeAccountID else { return nil }
        return sessions[activeAccountID]
    }

    init(
        vaultStorage: AccountVaultStorage = KeychainAccountVaultStorage(),
        defaults: UserDefaults = .standard
    ) {
        self.vaultStorage = vaultStorage
        self.defaults = defaults
        self.fallbackDraftStore = MobileDraftStore(accountID: "fallback", defaults: defaults)
        self.fallbackOfflineQueue = MobileOfflineMessageQueue(accountID: "fallback", defaults: defaults)
        self.fallbackAttentionInbox = MobileAttentionInboxStore(accountID: "fallback", defaults: defaults)
        self.fallbackQuickCommands = MobileQuickCommandsStore(accountID: "fallback", defaults: defaults)
        if let rawAppearance = defaults.string(forKey: Self.appearanceModeKey),
           let parsed = MobileAppearanceMode(rawValue: rawAppearance) {
            self.appearanceMode = parsed
        }
        self.preferencesStore = AccountPreferencesStore(defaults: defaults)
        self.server = preferencesStore.lastUsedServer()

        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("-uitest") }) {
            let demoUser = RemoteUser(id: "demo", username: "admin")
            let demoLogin = RemoteLogin(token: "demo", auth_session_id: "demo", user: demoUser)
            let demoServer = MobileCloudAccountRegistry.shared.service.defaultCloudServerURL
                ?? "https://relay.example.com"
            let demoAccount = StoredAccount(server: demoServer, login: demoLogin)
            vault = AccountVault(version: 1, activeAccountID: demoAccount.id, accounts: [demoAccount])
            accounts = vault.accounts
            if let session = ensureSession(for: demoAccount, allowLegacyMigration: false) {
                session.devices = [
                    RemoteDevice(id: "1", name: "Production", online: true, last_seen: ISO8601DateFormatter().string(from: Date()), terminal_count: 3),
                    RemoteDevice(id: "2", name: "Database", online: true, last_seen: ISO8601DateFormatter().string(from: Date()), terminal_count: 2),
                    RemoteDevice(id: "3", name: "Gateway", online: true, last_seen: ISO8601DateFormatter().string(from: Date()), terminal_count: 1),
                    RemoteDevice(id: "4", name: "Test Cluster", online: false, last_seen: ISO8601DateFormatter().string(from: Date().addingTimeInterval(-7200)), terminal_count: 0),
                ]
                session.hasLoadedDevices = true
                applySession(session)
            }
            return
        }
        #endif

        let loaded = vaultStorage.load()
        vault = loaded.vault
        accounts = vault.accounts
        if let active = vault.activeAccount,
           let session = ensureSession(for: active, allowLegacyMigration: loaded.migratedFromLegacy) {
            preferencesStore.saveLastUsedServer(active.server)
            applySession(session)
        }
    }

    /// Registers a new user on the specified server (or current `server`).
    /// Returns `nil` on success or a localized error message on failure.
    @discardableResult
    func register(
        username: String,
        password: String,
        server serverOverride: String? = nil,
        reportErrorToStore: Bool = true
    ) async -> String? {
        if reportErrorToStore { busy = true }
        defer { if reportErrorToStore { busy = false } }
        let targetServer = serverOverride ?? server
        do {
            let url = try RemoteAPI.serverURL(RemoteServerDefaults.migrated(targetServer))
            let client = RemoteAPI(baseURL: url)
            let _: RemoteUser = try await client.request(
                "auth/register",
                method: "POST",
                body: ["username": username, "password": password]
            )
            if reportErrorToStore { error = nil }
            return nil
        } catch {
            if reportErrorToStore { handle(error) }
            return RemoteAPI.userFacingErrorMessage(for: error)
        }
    }

    /// Signs into an account on the specified server (or current `server`) and activates it.
    /// When another account is already active, a failed sign-in leaves the active account untouched.
    /// Returns `nil` on success or a localized error message on failure.
    @discardableResult
    func signIn(
        username: String,
        password: String,
        server serverOverride: String? = nil,
        reportErrorToStore: Bool = true
    ) async -> String? {
        if reportErrorToStore { busy = true }
        defer { if reportErrorToStore { busy = false } }
        let targetServer = serverOverride ?? server
        do {
            let url = try RemoteAPI.serverURL(RemoteServerDefaults.migrated(targetServer))
            let client = RemoteAPI(baseURL: url)
            let result: RemoteLogin = try await client.request(
                "auth/login",
                method: "POST",
                body: [
                    "username": username,
                    "password": password,
                    "platform": "ios",
                    "device_name": MobileDeviceIdentity.displayName,
                ]
            )
            let account = StoredAccount(server: url.absoluteString, login: result)
            try activateSignedInAccount(account)
            await refresh()
            return nil
        } catch {
            if reportErrorToStore { handle(error) }
            return RemoteAPI.userFacingErrorMessage(for: error)
        }
    }

    struct RemoteServerCapabilities: Equatable, Sendable {
        let isStandalone: Bool
        let registrationEnabled: Bool
    }

    /// True when the active account is connected to a self-hosted standalone relay
    /// rather than an optional managed Cloud extension server.
    var isActiveAccountStandalone: Bool {
        guard MobileCloudAccountRegistry.shared.isCloudAccountAvailable else {
            return true
        }
        guard let account = activeAccount else { return false }
        return !MobileCloudAccountRegistry.shared.service.isCloudServer(account.server)
    }

    /// Queries server mode and registration availability from a standalone server.
    func fetchServerCapabilities(server serverOverride: String? = nil) async -> RemoteServerCapabilities {
        let targetServer = serverOverride ?? server
        guard let url = try? RemoteAPI.serverURL(RemoteServerDefaults.migrated(targetServer)) else {
            return RemoteServerCapabilities(
                isStandalone: true,
                registrationEnabled: true
            )
        }
        let client = RemoteAPI(baseURL: url)
        guard let payload: RemoteServerProvidersPayload = try? await client.request("auth/providers") else {
            return RemoteServerCapabilities(
                isStandalone: !MobileCloudAccountRegistry.shared.service.isCloudServer(url.absoluteString),
                registrationEnabled: true
            )
        }
        let isStandalone = payload.mode?.lowercased() == "standalone"
            || !MobileCloudAccountRegistry.shared.service.isCloudServer(url.absoluteString)
        return RemoteServerCapabilities(
            isStandalone: isStandalone,
            registrationEnabled: payload.registration_enabled ?? true
        )
    }

    /// Persists and activates a session authenticated by an optional external Cloud extension.
    func activateExternalAccount(_ external: MobileCloudAuthenticatedSession) async throws {
        let normalizedServer = try RemoteAPI.serverURL(RemoteServerDefaults.migrated(external.server)).absoluteString
        let remoteUser = RemoteUser(
            id: external.userID,
            username: external.username,
            email: external.email,
            email_verified: external.emailVerified,
            requires_email_binding: external.requiresEmailBinding
        )
        let remoteLogin = RemoteLogin(
            token: external.token,
            auth_session_id: external.authSessionID,
            user: remoteUser
        )
        let account = StoredAccount(server: normalizedServer, login: remoteLogin)
        try activateSignedInAccount(account)
        await refresh()
    }

    /// Applies profile updates produced by an optional external Cloud account UI extension.
    func applyExternalAccountProfileUpdate(
        accountID: String,
        username: String,
        email updatedEmail: String?,
        emailVerified updatedVerified: Bool
    ) {
        guard let current = sessions[accountID] else { return }
        let updatedUser = RemoteUser(
            id: current.account.login.user.id,
            username: username,
            email: updatedEmail,
            email_verified: updatedVerified,
            requires_email_binding: !updatedVerified
        )
        let updatedLogin = RemoteLogin(
            token: current.account.login.token,
            auth_session_id: current.account.login.auth_session_id,
            user: updatedUser
        )
        let updatedAccount = StoredAccount(server: current.account.server, login: updatedLogin)
        current.account = updatedAccount
        current.email = updatedEmail
        current.emailVerified = updatedVerified
        if let idx = vault.accounts.firstIndex(where: { $0.id == accountID }) {
            vault.accounts[idx] = updatedAccount
            try? vaultStorage.save(vault)
        }
        accounts = vault.accounts
        if activeAccountID == accountID {
            login = updatedLogin
            email = current.email
            emailVerified = current.emailVerified
        }
    }

    /// Updates the account attention indicator reported by an optional external Cloud extension.
    func setAccountAttention(_ needsAttention: Bool, for accountID: String) {
        guard let current = sessions[accountID] else { return }
        current.accountNeedsAttention = needsAttention
        if activeAccountID == accountID {
            accountNeedsAttention = needsAttention
        }
    }

    /// Handles a 401/revoked response detected inside an optional external Cloud UI extension.
    func handleExternalUnauthorized(accountID: String, code: String) {
        handleUnauthorized(accountID: accountID, code: code)
    }

    /// Loads active login sessions and standalone/extension account status for the active account.
    func refreshAccountDetails(accountID explicitAccountID: String? = nil) async {
        guard let accountID = explicitAccountID ?? activeAccountID,
              let session = sessions[accountID] else { return }
        session.isLoadingAccountDetails = true
        session.accountDetailsError = nil
        if activeAccountID == accountID {
            isLoadingAccountDetails = true
            accountDetailsError = nil
        }
        defer {
            session.isLoadingAccountDetails = false
            if activeAccountID == accountID {
                isLoadingAccountDetails = false
            }
        }

        let api = session.api
        let isCloudAccount = MobileCloudAccountRegistry.shared.service.isCloudServer(session.account.server)
        do {
            async let sessionsReq: [RemoteLoginSession] = api.request("auth/sessions")
            async let identitiesReq: RemoteIdentitiesResponse? = isCloudAccount
                ? nil
                : (try? await api.request("auth/identities"))
            let (sessionRows, identitiesPayload) = try await (sessionsReq, identitiesReq)
            guard let current = sessions[accountID], current.api === api else { return }
            if let identitiesPayload {
                current.hasPassword = identitiesPayload.has_password
            }
            current.activeLoginSessions = sessionRows
            current.accountDetailsError = nil
            if activeAccountID == accountID {
                hasPassword = current.hasPassword
                activeLoginSessions = current.activeLoginSessions
                accountDetailsError = nil
            }
            if isCloudAccount {
                let extContext = MobileCloudAccountSessionContext(
                    accountID: current.account.id,
                    server: current.account.server,
                    token: current.account.login.token,
                    authSessionID: current.account.login.auth_session_id,
                    userID: current.account.login.user.id,
                    username: current.account.login.user.username,
                    email: current.email ?? current.account.login.user.email,
                    emailVerified: current.emailVerified
                )
                if let cloudStatus = await MobileCloudAccountRegistry.shared.service.refreshAccountStatus(
                    session: extContext
                ), let refreshed = sessions[accountID], refreshed.api === api {
                    refreshed.email = cloudStatus.email ?? refreshed.email
                    refreshed.emailVerified = cloudStatus.emailVerified
                    refreshed.accountNeedsAttention = cloudStatus.needsAttention
                    if activeAccountID == accountID {
                        email = refreshed.email
                        emailVerified = refreshed.emailVerified
                        accountNeedsAttention = refreshed.accountNeedsAttention
                    }
                }
            } else {
                current.accountNeedsAttention = false
                if activeAccountID == accountID {
                    accountNeedsAttention = false
                }
            }
            let expectedName = MobileDeviceIdentity.displayName
            if let activeRow = sessionRows.first(where: { $0.is_current }),
               activeRow.device_name != expectedName {
                await syncCurrentSessionDeviceNameIfNeeded(accountID: accountID, force: true)
            }
        } catch let apiError as RemoteAPIError where apiError.unauthorized {
            handleUnauthorized(accountID: accountID, code: apiError.code)
        } catch {
            guard let current = sessions[accountID], current.api === api else { return }
            let message = RemoteAPI.userFacingErrorMessage(for: error)
            current.accountDetailsError = message
            if activeAccountID == accountID {
                accountDetailsError = message
            }
        }
    }

    /// Checks whether a candidate username is valid and globally unique on the active server.
    func checkUsernameAvailability(_ rawUsername: String) async -> RemoteUsernameAvailability? {
        guard let accountID = activeAccountID,
              let session = sessions[accountID] else { return nil }
        let trimmed = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return nil
        }
        let api = session.api
        do {
            let result: RemoteUsernameAvailability = try await api.request(
                "auth/username-availability?username=\(encoded)"
            )
            guard let current = sessions[accountID], current.api === api else { return nil }
            return result
        } catch {
            return nil
        }
    }

    /// Sets or updates the active account's globally unique username and/or password.
    /// Returns `nil` on success, or a localized error message on failure.
    func updateAccountCredentials(
        username newUsername: String?,
        currentPassword: String?,
        newPassword: String?
    ) async -> String? {
        guard let accountID = activeAccountID,
              let session = sessions[accountID] else {
            return RemoteAPIError(code: "unauthorized", status: 401).errorDescription
        }
        var payloadBody: [String: Any] = [:]
        if let newUsername {
            let normalized = newUsername.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalized.isEmpty {
                payloadBody["username"] = normalized
            }
        }
        if let currentPassword, !currentPassword.isEmpty {
            payloadBody["current_password"] = currentPassword
        }
        if let newPassword, !newPassword.isEmpty {
            payloadBody["new_password"] = newPassword
        }

        let api = session.api
        do {
            let payload: RemoteUpdateCredentialsResponse = try await api.request(
                "auth/credentials",
                method: "PUT",
                body: payloadBody
            )
            guard let current = sessions[accountID], current.api === api else { return nil }

            let updatedLogin = RemoteLogin(
                token: current.account.login.token,
                auth_session_id: current.account.login.auth_session_id,
                user: payload.user
            )
            let updatedAccount = StoredAccount(server: current.account.server, login: updatedLogin)
            current.account = updatedAccount
            current.hasPassword = payload.has_password
            current.accountDetailsError = nil

            if let idx = vault.accounts.firstIndex(where: { $0.id == accountID }) {
                vault.accounts[idx] = updatedAccount
                try? vaultStorage.save(vault)
            }
            accounts = vault.accounts
            if activeAccountID == accountID {
                login = updatedLogin
                hasPassword = payload.has_password
                accountDetailsError = nil
            }
            return nil
        } catch let apiError as RemoteAPIError where apiError.unauthorized && apiError.code != "invalid_current_password" {
            handleUnauthorized(accountID: accountID, code: apiError.code)
            return apiError.errorDescription
        } catch {
            return RemoteAPI.userFacingErrorMessage(for: error)
        }
    }

    /// Revokes another signed-in device session for the active account.
    @discardableResult
    func revokeLoginSession(id sessionID: String) async -> Bool {
        guard let accountID = activeAccountID,
              let session = sessions[accountID] else { return false }
        let trimmed = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return false
        }
        session.accountDetailsError = nil
        accountDetailsError = nil

        let api = session.api
        do {
            let _: [String: Bool] = try await api.request("auth/sessions/\(encoded)", method: "DELETE")
            session.activeLoginSessions.removeAll { $0.id == trimmed }
            if activeAccountID == accountID {
                activeLoginSessions = session.activeLoginSessions
            }
            await refreshAccountDetails(accountID: accountID)
            return true
        } catch let apiError as RemoteAPIError where apiError.unauthorized {
            handleUnauthorized(accountID: accountID, code: apiError.code)
            return false
        } catch {
            let message = RemoteAPI.userFacingErrorMessage(for: error)
            session.accountDetailsError = message
            if activeAccountID == accountID {
                accountDetailsError = message
            }
            return false
        }
    }

    /// Best-effort sync of the current login session's `device_name` so existing sessions
    /// created with legacy generic `"iPhone"` names upgrade automatically without re-login.
    private func syncCurrentSessionDeviceNameIfNeeded(
        accountID: String,
        force: Bool = false
    ) async {
        guard let session = sessions[accountID] else { return }
        let deviceName = MobileDeviceIdentity.displayName
        let sessionID = session.account.login.auth_session_id
        let syncKey = "\(accountID)|\(sessionID)|\(deviceName)"
        if !force && syncedSessionDeviceNameKeys.contains(syncKey) {
            return
        }
        syncedSessionDeviceNameKeys.insert(syncKey)
        let api = session.api
        do {
            let updated: RemoteLoginSession = try await api.request(
                "auth/sessions/current",
                method: "PATCH",
                body: ["device_name": deviceName]
            )
            guard let current = sessions[accountID], current.api === api else { return }
            if let index = current.activeLoginSessions.firstIndex(where: { $0.id == updated.id || $0.is_current }) {
                current.activeLoginSessions[index] = updated
                if activeAccountID == accountID {
                    activeLoginSessions = current.activeLoginSessions
                }
            }
        } catch let apiError as RemoteAPIError where apiError.unauthorized {
            syncedSessionDeviceNameKeys.remove(syncKey)
            handleUnauthorized(accountID: accountID, code: apiError.code)
        } catch let apiError as RemoteAPIError where apiError.status == 404 || apiError.status == 405 {
            // Older standalone servers do not expose `PATCH /api/auth/sessions/current`.
        } catch {
            syncedSessionDeviceNameKeys.remove(syncKey)
        }
    }

    /// Persists and activates a newly authenticated account while suspending any prior active session.
    func activateSignedInAccount(_ account: StoredAccount) throws {
        var nextVault = vault
        let superseded = nextVault.upsertAndActivate(account)
        try vaultStorage.save(nextVault)

        if let previousID = activeAccountID, previousID != account.id {
            sessions[previousID]?.suspendConnections()
        }

        if let superseded {
            syncedSessionDeviceNameKeys = syncedSessionDeviceNameKeys.filter { !$0.hasPrefix("\(superseded.id)|") }
            sessions.removeValue(forKey: superseded.id)?.teardown()
            if superseded.login.auth_session_id != account.login.auth_session_id,
               let oldURL = try? RemoteAPI.serverURL(superseded.server) {
                let oldClient = RemoteAPI(baseURL: oldURL, token: superseded.login.token)
                Task {
                    let _: [String: Bool]? = try? await oldClient.request("auth/logout", method: "POST")
                }
            }
        }

        vault = nextVault
        accounts = vault.accounts
        accountNotice = nil
        preferencesStore.saveLastUsedServer(account.server)

        guard let session = ensureSession(for: account, allowLegacyMigration: false) else {
            throw RemoteAPIError(code: "invalid_server", status: 0)
        }
        session.error = nil
        applySession(session)
    }

    /// Switches the active account to another already signed-in account,
    /// suspending the previous account's sockets while keeping both accounts strictly isolated.
    func switchAccount(to accountID: String) {
        guard accountID != activeAccountID,
              let target = vault.account(id: accountID),
              let session = ensureSession(for: target, allowLegacyMigration: false) else { return }

        if let previousID = activeAccountID {
            sessions[previousID]?.suspendConnections()
            presenceRefreshTasks.removeValue(forKey: previousID)?.cancel()
        }

        vault.activate(accountID: accountID)
        try? vaultStorage.save(vault)
        accounts = vault.accounts
        accountNotice = nil
        preferencesStore.saveLastUsedServer(target.server)
        applySession(session)
    }

    func dismissAccountNotice() {
        accountNotice = nil
    }

    func restore() async {
        guard let accountID = activeAccountID,
              let session = sessions[accountID] else { return }
        let api = session.api

        // Hydrate cached devices & last selected remote host immediately so the UI
        // never blocks on two serial HTTP round-trips (`auth/me` -> `devices`) at cold launch.
        if session.devices.isEmpty {
            await hydrateSessionFromCache(accountID: accountID)
        }

        // Start presence & cached encrypted device channel in parallel with HTTP validation
        // so threads start syncing immediately instead of waiting behind serial REST calls.
        session.presence.start(api: api)
        if let selectedID = session.preferences.selectedDeviceID,
           let cachedSelected = session.devices.first(where: { $0.id == selectedID }),
           cachedSelected.capabilities?.contains("device_e2ee_v2") == true {
            session.deviceChannel.updateDevices(session.devices, selectedDeviceID: selectedID, api: api)
        }

        async let identityTask: Result<RemoteIdentity, Error> = {
            do {
                let value: RemoteIdentity = try await api.request("auth/me")
                return .success(value)
            } catch {
                return .failure(error)
            }
        }()
        async let refreshTask: Void = refresh(accountID: accountID)

        let (identityResult, _) = await (identityTask, refreshTask)
        guard activeAccountID == accountID, sessions[accountID]?.api === api else { return }
        switch identityResult {
        case .success(let identity):
            syncUsernameIfNeeded(identity.user.username, for: accountID)
            Task { [weak self] in
                await self?.syncCurrentSessionDeviceNameIfNeeded(accountID: accountID)
            }
        case .failure(let error):
            if let apiError = error as? RemoteAPIError, apiError.unauthorized {
                handle(apiError, for: accountID)
            } else if session.devices.isEmpty {
                handle(error, for: accountID)
            }
        }
    }

    private func hydrateSessionFromCache(accountID: String) async {
        guard let session = sessions[accountID] else { return }
        guard let cachedDevices = await session.sessionCache.loadDevices(), !cachedDevices.isEmpty else { return }
        guard let currentSession = sessions[accountID], currentSession.devices.isEmpty else { return }
        // Preserve capabilities for optimistic E2EE bootstrap while marking online status as
        // unconfirmed until live presence/REST confirms, except when presence already reported online.
        let hydrated = cachedDevices.map { dev -> RemoteDevice in
            if let livePresence = currentSession.presence.state(deviceID: dev.id) {
                return applyingPresence(dev, in: currentSession)
            }
            return dev
        }
        currentSession.devices = hydrated
        if activeAccountID == accountID {
            isApplyingSession = true
            devices = hydrated
            isApplyingSession = false
        }
        if let selectedID = currentSession.preferences.selectedDeviceID {
            currentSession.agents.hydrateFromCache(deviceID: selectedID)
        }
    }

    /// Keeps active connections alive during a bounded iOS background grace window
    /// (~25s) for quick app switches, and gracefully suspends sockets right before
    /// iOS freezes the process.
    func handleAppDidEnterBackground() {
        clearForegroundRecoveryGrace()
        guard activeSession != nil else { return }
        backgroundKeepAlive.enterBackground { [weak self] in
            self?.suspendActiveSessionForBackground()
        }
    }

    /// Unified foreground recovery entry point preventing competing reconnect storms
    /// between `ContentView` and `AgentRootView`.
    func handleAppDidBecomeActive() {
        let wasSuspended = backgroundKeepAlive.becomeActive()
        guard let session = activeSession else { return }
        if wasSuspended {
            RemoteTransport.resetSession()
            beginForegroundRecoveryGrace(for: session.deviceChannel)
            resumeActiveSessionStreams(session)
        } else {
            let needsFreshTransport = session.deviceChannel.state != .connected || !session.presence.connected
            if needsFreshTransport {
                RemoteTransport.resetSession()
            }
            if session.presence.connected {
                session.presence.probeNow()
            } else {
                session.presence.forceReconnect()
            }
            if session.deviceChannel.activeDeviceID == nil,
               session.preferences.selectedDeviceID != nil {
                resumeActiveSessionStreams(session)
            } else if session.deviceChannel.state != .connected {
                session.deviceChannel.forceReconnect()
            } else {
                session.deviceChannel.probeNow()
            }
            session.agents.probeNow()
            if !session.bots.connected {
                session.bots.handleNetworkRestored()
            }
        }
        Task { await restore() }
    }

    private func suspendActiveSessionForBackground() {
        activeSession?.suspendConnections()
        MobileImagePipeline.shared.disconnectBackgroundTransfers()
        NotificationCenter.default.post(name: .adeckDidSuspendBackgroundConnections, object: nil)
    }

    private func resumeActiveSessionStreams(_ session: AccountSession) {
        session.presence.start(api: session.api)
        guard let selectedDeviceID = session.preferences.selectedDeviceID else {
            session.deviceChannel.disconnect()
            session.agents.stop()
            session.bots.stop(clear: false)
            return
        }
        session.deviceChannel.updateDevices(
            session.devices,
            selectedDeviceID: selectedDeviceID,
            api: session.api
        )
        session.bots.start(api: session.api, deviceID: selectedDeviceID)
        if session.devices.first(where: { $0.id == selectedDeviceID })?.online == true {
            session.agents.start(api: session.api, deviceIDs: [selectedDeviceID])
        } else {
            session.agents.markDeviceOfflinePreservingCache(deviceID: selectedDeviceID)
        }
    }

    private func beginForegroundRecoveryGrace(for channel: MobileDeviceChannelManager) {
        clearForegroundRecoveryGrace()
        guard channel.state != .connected else { return }
        isForegroundRecovering = true
        foregroundRecoveryChannel = channel
        foregroundRecoveryChannelToken = channel.addStateListener { [weak self, weak channel] in
            guard let self, let channel else { return }
            if channel.state == .connected {
                self.clearForegroundRecoveryGrace()
            }
        }
        foregroundRecoveryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1_500))
            guard !Task.isCancelled, let self else { return }
            self.clearForegroundRecoveryGrace()
        }
    }

    private func clearForegroundRecoveryGrace() {
        foregroundRecoveryTask?.cancel()
        foregroundRecoveryTask = nil
        if let token = foregroundRecoveryChannelToken {
            foregroundRecoveryChannel?.removeStateListener(token)
        }
        foregroundRecoveryChannelToken = nil
        foregroundRecoveryChannel = nil
        if isForegroundRecovering {
            isForegroundRecovering = false
        }
    }

    /// Rebinds transports cleanly on Wi-Fi <-> 5G cellular interface handoffs and
    /// offline-to-online network outages (including returning to the same interface).
    func handleNetworkPathChanged(signature: String, recoveredFromOutage: Bool = false) {
        guard let session = activeSession else { return }
        if recoveredFromOutage || session.deviceChannel.state != .connected || !session.presence.connected {
            RemoteTransport.resetSession()
        }
        if recoveredFromOutage || !session.presence.connected {
            session.presence.forceReconnect()
        } else {
            session.presence.probeNow()
        }
        if session.deviceChannel.activeDeviceID == nil,
           session.preferences.selectedDeviceID != nil {
            resumeActiveSessionStreams(session)
        } else {
            session.deviceChannel.handleNetworkPathChanged(
                signature: signature,
                recoveredFromOutage: recoveredFromOutage
            )
        }
        session.agents.probeNow()
        session.bots.handleNetworkRestored()
        Task { await restore() }
    }

    func refresh() async {
        guard let accountID = activeAccountID else { return }
        await refresh(accountID: accountID)
    }

    private func refresh(accountID: String) async {
        guard let session = sessions[accountID] else { return }
        let api = session.api
        session.refreshSequence &+= 1
        let sequence = session.refreshSequence
        session.isLoadingDevices = true
        if activeAccountID == accountID {
            isLoadingDevices = true
        }
        defer {
            if sessions[accountID]?.refreshSequence == sequence {
                sessions[accountID]?.isLoadingDevices = false
                if activeAccountID == accountID {
                    isLoadingDevices = false
                }
            }
        }
        do {
            let values: [RemoteDevice] = try await api.request("devices")
            guard let currentSession = sessions[accountID],
                  currentSession.api === api,
                  currentSession.refreshSequence == sequence else { return }
            let merged = values.map { applyingPresence($0, in: currentSession) }
            currentSession.devices = merged
            currentSession.hasLoadedDevices = true
            currentSession.error = nil
            let cache = currentSession.sessionCache
            Task { await cache.saveDevices(merged) }

            if let selected = currentSession.preferences.selectedDeviceID,
               !merged.contains(where: { $0.id == selected }) {
                currentSession.preferences.selectedDeviceID = nil
                preferencesStore.save(currentSession.preferences, for: accountID)
            }

            if activeAccountID == accountID {
                isApplyingSession = true
                if devices != merged {
                    devices = merged
                }
                if !hasLoadedDevices {
                    hasLoadedDevices = true
                }
                if selectedDeviceID != currentSession.preferences.selectedDeviceID {
                    selectedDeviceID = currentSession.preferences.selectedDeviceID
                }
                if error != nil {
                    error = nil
                }
                isApplyingSession = false
                currentSession.deviceChannel.updateDevices(
                    merged,
                    selectedDeviceID: currentSession.preferences.selectedDeviceID,
                    api: currentSession.api
                )
                if let selectedID = currentSession.preferences.selectedDeviceID,
                   merged.first(where: { $0.id == selectedID })?.online == true {
                    currentSession.agents.start(api: currentSession.api, deviceIDs: [selectedID])
                    currentSession.bots.start(api: currentSession.api, deviceID: selectedID)
                }
            }
        } catch {
            guard let currentSession = sessions[accountID],
                  currentSession.api === api,
                  currentSession.refreshSequence == sequence else { return }
            currentSession.hasLoadedDevices = true
            if activeAccountID == accountID {
                hasLoadedDevices = true
            }
            handle(error, for: accountID)
        }
    }

    func startPresence() {
        guard let session = activeSession else { return }
        session.presence.start(api: session.api)
    }

    func probePresence() {
        activeSession?.presence.probeNow()
    }

    private func applyPresence(_ values: [String: RemoteDevicePresence], for accountID: String) {
        guard let session = sessions[accountID] else { return }
        session.devices = session.devices.map { device in
            guard let value = values[device.id] else { return device }
            let resolvedKey = value.host_public_key_b64 ?? device.e2ee_public_key
            let resolvedFP: String? = if let resolvedKey,
                                         let raw = try? RemoteE2EECrypto.decodePublicKeyBase64(resolvedKey) {
                RemoteE2EECrypto.shortFingerprint(publicKey: raw)
            } else {
                device.e2ee_key_fingerprint
            }
            return RemoteDevice(
                id: device.id,
                name: device.name,
                host_name: device.host_name,
                label: device.label,
                e2ee_public_key: resolvedKey,
                e2ee_key_fingerprint: resolvedFP,
                online: value.online,
                last_seen: device.last_seen,
                terminal_count: device.terminal_count,
                capabilities: value.capabilities
            )
        }
        if activeAccountID == accountID {
            isApplyingSession = true
            if devices != session.devices {
                devices = session.devices
            }
            isApplyingSession = false
            session.deviceChannel.updateDevices(
                session.devices,
                selectedDeviceID: session.preferences.selectedDeviceID,
                api: session.api
            )
            if let deviceID = session.bots.selectedDeviceID, let presence = values[deviceID] {
                let supportsBots = presence.capabilities.contains("bots_v1")
                    || presence.capabilities.contains("adeck_daemon_v1")
                let currentSnapshot = session.bots.snapshot
                if currentSnapshot == nil
                    || currentSnapshot?.hostOnline != presence.online
                    || currentSnapshot?.supportsBots != supportsBots {
                    session.bots.refresh()
                }
            }
        }
    }

    private func applyingPresence(_ device: RemoteDevice, in session: AccountSession) -> RemoteDevice {
        guard let value = session.presence.state(deviceID: device.id) else { return device }
        let resolvedKey = value.host_public_key_b64 ?? device.e2ee_public_key
        let resolvedFP: String? = if let resolvedKey,
                                     let raw = try? RemoteE2EECrypto.decodePublicKeyBase64(resolvedKey) {
            RemoteE2EECrypto.shortFingerprint(publicKey: raw)
        } else {
            device.e2ee_key_fingerprint
        }
        return RemoteDevice(
            id: device.id,
            name: device.name,
            host_name: device.host_name,
            label: device.label,
            e2ee_public_key: resolvedKey,
            e2ee_key_fingerprint: resolvedFP,
            online: value.online,
            last_seen: device.last_seen,
            terminal_count: device.terminal_count,
            capabilities: value.capabilities
        )
    }

    func applyDeviceUpdate(_ update: RemoteDeviceUpdate) {
        if let activeAccountID {
            applyDeviceUpdate(update, for: activeAccountID)
            return
        }
        devices = Self.updating(devices: devices, with: update)
    }

    func applyDeviceUpdate(_ update: RemoteDeviceUpdate, for accountID: String) {
        guard let session = sessions[accountID] else { return }
        session.devices = Self.updating(devices: session.devices, with: update)
        if activeAccountID == accountID {
            isApplyingSession = true
            if devices != session.devices {
                devices = session.devices
            }
            isApplyingSession = false
        }
    }

    private static func updating(devices: [RemoteDevice], with update: RemoteDeviceUpdate) -> [RemoteDevice] {
        devices.map { device in
            guard device.id == update.device_id else { return device }
            return RemoteDevice(
                id: device.id,
                name: update.name,
                host_name: update.host_name ?? device.host_name,
                label: update.label,
                e2ee_public_key: device.e2ee_public_key,
                e2ee_key_fingerprint: device.e2ee_key_fingerprint,
                online: device.online,
                last_seen: device.last_seen,
                terminal_count: device.terminal_count,
                capabilities: device.capabilities
            )
        }
    }

    @discardableResult
    func updateDeviceLabel(deviceID: String, label rawValue: String) async -> Bool {
        guard let accountID = activeAccountID,
              let session = sessions[accountID] else { return false }
        let api = session.api
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let payloadValue: Any = trimmed.isEmpty ? NSNull() : trimmed
        do {
            let updated: RemoteDeviceSummary = try await api.request(
                "devices/" + deviceID,
                method: "PATCH",
                body: ["label": payloadValue]
            )
            guard sessions[accountID]?.api === api else { return false }
            applyDeviceUpdate(
                RemoteDeviceUpdate(
                    device_id: updated.id,
                    name: updated.name,
                    host_name: updated.host_name,
                    label: updated.label
                ),
                for: accountID
            )
            session.error = nil
            if activeAccountID == accountID {
                error = nil
            }
            return true
        } catch {
            if sessions[accountID]?.api === api {
                handle(error, for: accountID)
            }
            return false
        }
    }

    /// Removes an offline remote host registration from the server and clears any
    /// local TOFU pin and selection state referencing it.
    @discardableResult
    func deleteDevice(deviceID: String) async -> Bool {
        guard let accountID = activeAccountID,
              let session = sessions[accountID] else { return false }
        let api = session.api
        struct DeleteResponse: Decodable { let deleted: Bool }
        do {
            let _: DeleteResponse = try await api.request(
                "devices/" + deviceID,
                method: "DELETE"
            )
            guard sessions[accountID]?.api === api else { return false }
            RemoteHostKeyPinStore.clearPin(
                serverOrigin: api.baseURL.absoluteString,
                deviceID: deviceID
            )
            session.devices.removeAll { $0.id == deviceID }
            if session.preferences.selectedDeviceID == deviceID {
                let fallback = session.devices.first(where: \.online)?.id ?? session.devices.first?.id
                session.preferences.selectedDeviceID = fallback
            }
            session.error = nil
            if activeAccountID == accountID {
                isApplyingSession = true
                devices = session.devices
                selectedDeviceID = session.preferences.selectedDeviceID
                error = nil
                isApplyingSession = false
                session.deviceChannel.updateDevices(
                    session.devices,
                    selectedDeviceID: session.preferences.selectedDeviceID,
                    api: session.api
                )
            }
            let cache = session.sessionCache
            let snapshot = session.devices
            Task { await cache.saveDevices(snapshot) }
            return true
        } catch {
            if sessions[accountID]?.api === api {
                handle(error, for: accountID)
            }
            return false
        }
    }

    /// Logs out a specific account (defaults to the active account).
    /// Logging out an inactive account leaves the active account completely untouched.
    /// Logging out the active account automatically switches to the next signed-in account if any exist.
    func logout(accountID targetID: String? = nil) async {
        guard let accountID = targetID ?? activeAccountID,
              let account = vault.account(id: accountID) else { return }

        let logoutClient: RemoteAPI? = sessions[accountID]?.api
            ?? (try? RemoteAPI.serverURL(account.server)).map {
                RemoteAPI(baseURL: $0, token: account.login.token)
            }

        removeAccountLocally(accountID: accountID, loggedOutError: nil)

        do {
            let _: [String: Bool]? = try await logoutClient?.request("auth/logout", method: "POST")
        } catch {
            let message = String(localized: "Logged out locally. Server revocation could not be confirmed.")
            if activeAccountID == nil {
                self.error = message
            } else {
                accountNotice = message
            }
        }
    }

    /// Permanently deletes the specified account on the server and removes all
    /// local sessions, cached history, drafts, and Keychain credentials.
    /// Returns `nil` on success or a user-facing error message on failure.
    func deleteAccount(accountID targetID: String? = nil) async -> String? {
        guard let accountID = targetID ?? activeAccountID,
              let account = vault.account(id: accountID) else {
            return RemoteAPIError(code: "unauthorized", status: 401).errorDescription
        }
        guard let client: RemoteAPI = sessions[accountID]?.api
            ?? (try? RemoteAPI.serverURL(account.server)).map({
                RemoteAPI(baseURL: $0, token: account.login.token)
            }) else {
            return RemoteAPIError(code: "invalid_server", status: 0).errorDescription
        }

        do {
            let _: [String: Bool] = try await client.request("auth/account", method: "DELETE")
            removeAccountLocally(accountID: accountID, loggedOutError: nil)
            if activeAccountID != nil {
                accountNotice = String(localized: "Account permanently deleted.")
            }
            return nil
        } catch let apiError as RemoteAPIError where apiError.unauthorized {
            removeAccountLocally(accountID: accountID, loggedOutError: nil)
            return nil
        } catch {
            return RemoteAPI.userFacingErrorMessage(for: error)
        }
    }

    func handle(_ error: Error, for accountID: String? = nil) {
        let targetID = accountID ?? activeAccountID
        if let apiError = error as? RemoteAPIError, apiError.unauthorized, let targetID {
            handleUnauthorized(accountID: targetID, code: apiError.code)
            return
        }
        let description = RemoteAPI.userFacingErrorMessage(for: error)
        if let targetID, let session = sessions[targetID] {
            session.error = description
            if activeAccountID == targetID {
                self.error = description
            }
        } else {
            self.error = description
        }
    }

    /// Handles `401` session-revocation errors without polluting the global
    /// `store.error` banner for views that already render their own local error UI.
    func handleUnauthorizedIfNeeded(_ error: Error, for accountID: String? = nil) {
        guard let apiError = error as? RemoteAPIError, apiError.unauthorized else { return }
        handle(apiError, for: accountID)
    }

    /// Clears a previously recorded offline/permission error once iOS grants network access.
    func clearNetworkAccessErrorIfNeeded() {
        let networkMessage = String(localized: "Unable to access the network. Allow Wireless Data for Adeck in Settings and try again.")
        if error == networkMessage {
            error = nil
        }
    }

    func handleUnauthorized(accountID: String, code: String) {
        guard let removedAccount = vault.account(id: accountID) else { return }
        let reason = RemoteAPIError(code: code, status: 401).localizedDescription
        let wasActive = (accountID == activeAccountID)

        removeAccountLocally(accountID: accountID, loggedOutError: wasActive ? reason : nil)

        if activeAccountID != nil {
            let username = removedAccount.login.user.username
            accountNotice = String(localized: "Signed out of @\(username): \(reason)")
        }
    }

    // MARK: - Internal helpers

    private func removeAccountLocally(accountID: String, loggedOutError: String?) {
        let wasActive = (accountID == activeAccountID)
        presenceRefreshTasks.removeValue(forKey: accountID)?.cancel()
        syncedSessionDeviceNameKeys = syncedSessionDeviceNameKeys.filter { !$0.hasPrefix("\(accountID)|") }
        if let removedSession = sessions.removeValue(forKey: accountID) {
            let cacheToClear = removedSession.sessionCache
            removedSession.teardown()
            Task {
                await cacheToClear.clearAll()
            }
        } else {
            MobileSessionCache.purgeAccount(accountID: accountID)
        }
        preferencesStore.removeAll(for: accountID)
        RemoteFileTempStorage.cleanupAccountDirectory(accountID: accountID)
        vault.remove(accountID: accountID)
        MobileImagePipeline.shared.purgeAccountCaches(
            accountID: accountID,
            isLastAccount: vault.accounts.isEmpty
        )

        var saveError: String?
        do {
            try vaultStorage.save(vault)
        } catch {
            saveError = error.localizedDescription
        }
        accounts = vault.accounts

        guard wasActive else {
            if let saveError { accountNotice = saveError }
            return
        }

        if let nextAccount = vault.activeAccount,
           let nextSession = ensureSession(for: nextAccount, allowLegacyMigration: false) {
            preferencesStore.saveLastUsedServer(nextAccount.server)
            applySession(nextSession)
            if let saveError { accountNotice = saveError }
        } else {
            applyLoggedOutState(errorMessage: saveError ?? loggedOutError)
        }
    }

    private func ensureSession(
        for account: StoredAccount,
        allowLegacyMigration: Bool
    ) -> AccountSession? {
        if let existing = sessions[account.id] {
            return existing
        }
        guard let url = try? RemoteAPI.serverURL(RemoteServerDefaults.migrated(account.server)) else {
            return nil
        }
        let api = RemoteAPI(baseURL: url, token: account.login.token)
        let prefs = preferencesStore.load(for: account, allowLegacyMigration: allowLegacyMigration)
        let session = AccountSession(
            account: account,
            api: api,
            preferences: prefs,
            defaults: defaults,
            onUnauthorized: { [weak self] id, code in
                self?.handleUnauthorized(accountID: id, code: code)
            },
            onPresenceChange: { [weak self] id, values in
                guard let self else { return }
                self.applyPresence(values, for: id)
                if self.activeAccountID == id {
                    self.schedulePresenceRefresh(for: id)
                }
            },
            onDeviceUpdated: { [weak self] id, update in
                self?.applyDeviceUpdate(update, for: id)
            }
        )
        sessions[account.id] = session
        return session
    }

    private func applySession(_ session: AccountSession) {
        isApplyingSession = true
        defer { isApplyingSession = false }

        activeAccountID = session.account.id
        login = session.account.login
        server = session.account.server
        devices = session.devices
        hasLoadedDevices = session.hasLoadedDevices
        isLoadingDevices = session.isLoadingDevices
        email = session.email
        emailVerified = session.emailVerified
        hasPassword = session.hasPassword
        accountNeedsAttention = session.accountNeedsAttention
        activeLoginSessions = session.activeLoginSessions
        isLoadingAccountDetails = session.isLoadingAccountDetails
        accountDetailsError = session.accountDetailsError
        selectedDeviceID = session.preferences.selectedDeviceID
        error = session.error
        mode = session.preferences.mode
        terminalFontScale = session.preferences.terminalFontScale
        terminalFontChoice = session.preferences.terminalFontChoice
        terminalInputMode = session.preferences.terminalInputMode
        terminalCommandBarAutocorrect = session.preferences.terminalCommandBarAutocorrect
        terminalResizePolicy = session.preferences.terminalResizePolicy
    }

    private func applyLoggedOutState(errorMessage: String?) {
        isApplyingSession = true
        defer { isApplyingSession = false }

        activeAccountID = nil
        login = nil
        server = preferencesStore.lastUsedServer()
        devices = []
        hasLoadedDevices = false
        isLoadingDevices = false
        email = nil
        emailVerified = false
        hasPassword = true
        accountNeedsAttention = false
        activeLoginSessions = []
        isLoadingAccountDetails = false
        accountDetailsError = nil
        selectedDeviceID = nil
        error = errorMessage
        accountNotice = nil
        mode = "auto"
        terminalFontScale = TerminalFontScale.defaultScale
        terminalFontChoice = .system
        terminalInputMode = .live
        terminalCommandBarAutocorrect = false
        terminalResizePolicy = .preserveDesktop
    }

    private func persistActivePreferences(_ mutate: (inout AccountPreferences) -> Void) {
        guard let accountID = activeAccountID, let session = sessions[accountID] else { return }
        mutate(&session.preferences)
        preferencesStore.save(session.preferences, for: accountID)
    }

    private func syncUsernameIfNeeded(_ latestUsername: String, for accountID: String) {
        guard let current = vault.account(id: accountID),
              current.login.user.username != latestUsername else { return }
        let updatedLogin = RemoteLogin(
            token: current.login.token,
            auth_session_id: current.login.auth_session_id,
            user: RemoteUser(id: current.login.user.id, username: latestUsername)
        )
        let updatedAccount = StoredAccount(server: current.server, login: updatedLogin)
        var nextVault = vault
        if let idx = nextVault.accounts.firstIndex(where: { $0.id == accountID }) {
            nextVault.accounts[idx] = updatedAccount
            vault = nextVault
            accounts = vault.accounts
            sessions[accountID]?.account = updatedAccount
            try? vaultStorage.save(vault)
            if activeAccountID == accountID {
                login = updatedLogin
            }
        }
    }

    private func schedulePresenceRefresh(for accountID: String) {
        presenceRefreshTasks[accountID]?.cancel()
        presenceRefreshTasks[accountID] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, self.activeAccountID == accountID else { return }
            self.presenceRefreshTasks[accountID] = nil
            await self.refresh(accountID: accountID)
        }
    }
}
