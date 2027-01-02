import AppKit
import Combine
import SwiftUI
import os.log
import AdeckCore

public enum WeChatChannelStatus: Equatable, Sendable {
    case disabled
    case unbound
    case waitingForScan
    case connected
    case reconnecting
    case failed(String)
}

/// Embedded entry point for the AdeckHUD dynamic island, vendored into
/// Adeck. Mirrors the lifecycle the standalone app's `AppDelegate` used to
/// drive, but as a singleton that Adeck's own `AppDelegate` starts/stops.
///
/// Differences from the upstream standalone app:
/// - No `NSApplicationDelegate` / `@main`: Adeck owns the app lifecycle.
/// - Updates run through Adeck's own Sparkle updater, so AdeckHUD's
///   `UpdateChecker` is never started here.
/// - The app icon is left as Adeck's bundle icon (no override).
/// Validated local or remote CLI hook event mirrored from `HookServer` to the
/// always-on AdeckDaemon core service so both Adeck UI and AdeckDaemon share one
/// canonical status stream without duplicate hooks or SSH tunnels.
public struct AgentHookMirrorEvent: Sendable {
    public let event: String
    public let source: String
    public let sessionID: String
    public let cwd: String
    public let targetID: String
    public let targetName: String?
    public let toolName: String?
    public let tty: String?

    public init(
        event: String,
        source: String,
        sessionID: String,
        cwd: String,
        targetID: String,
        targetName: String?,
        toolName: String?,
        tty: String?
    ) {
        self.event = event
        self.source = source
        self.sessionID = sessionID
        self.cwd = cwd
        self.targetID = targetID
        self.targetName = targetName
        self.toolName = toolName
        self.tty = tty
    }
}

/// Callback surface allowing the host app to connect `RemoteManager` and
/// `HookServer` directly into the always-on AdeckDaemon engine.
@MainActor
public final class AdeckDaemonCoreBridgeIntegration {
    public var onRemoteHostUpserted: ((RemoteHost) -> Void)?
    public var onRemoteHostRemoved: ((String) -> Void)?
    public var onRemoteHostHooksInstalled: ((RemoteHost) -> Void)?
    public var onRemoteHostHooksUninstalled: ((RemoteHost) -> Void)?
    public var onHookEventObserved: (@Sendable (AgentHookMirrorEvent) -> Void)?
}

@MainActor
public final class AdeckHUDManager {
    public static let shared = AdeckHUDManager()

    private static let log = Logger(subsystem: "dev.adeck.hud", category: "Manager")

    private var hookServer: HookServer?
    private var hookRecoveryTimer: Timer?
    private var workspaceActivationObserver: NSObjectProtocol?
    private var appDeactivationObserver: NSObjectProtocol?
    private var hookServicesRunning = false
    private var lastHookCheck: Date = .distantPast
    private var lastSocketHealthCheck: Date = .distantPast
    private let hotKeyManager = GlobalHotKeyManager()
    private var localShortcutMonitor: Any?
    private var started = false
    private var coreServicesRunning = false
    private var statusItemRunning = false
    private struct SessionPresentationSnapshot: Equatable {
        let status: AgentStatus
        let turnEndedAt: Date?
        let interrupted: Bool
        let lastActivity: Date
    }

    private var sessionObservationGeneration = 0
    private var sessionSignalSurfaceIDs: Set<String> = []
    private var sessionPresentationSnapshots: [String: SessionPresentationSnapshot] = [:]
    private var presentedCompletionTurnBySession: [String: Date] = [:]
    private var focusedTerminalSurfaceId: String?
    private var visibleTerminalSurfaceIds: Set<String> = []
    private var visibleAgentConversationId: String?
    private var visibleBotConversationId: String?
    private var presentationSettingsObserver: NSObjectProtocol?
    let appState = AppState()

    /// Whether the notch/status-item UI is currently shown. Read by `HookServer`
    /// to decide whether a blocking `PermissionRequest` can be surfaced to the
    /// user: when the island UI is off there is no approval surface, so the
    /// request is short-circuited to let the CLI fall back to its own native
    /// terminal approval instead of hanging on a continuation nothing can resume.
    var isIslandUIActive: Bool { statusItemRunning }

    // MARK: - Enable toggle
    //
    // The notch "Agent Island" panel and its menu toggle are permanently
    // disabled. Agent management is now done exclusively via the status-bar
    // icon (left click opens the agent panel). These are kept as no-ops / hard
    // `false` so any lingering callers behave deterministically.

    public var isEnabled: Bool { false }

    public func setEnabled(_ enabled: Bool) {
        // Intentionally a no-op: the notch island is always off.
    }

    public func configureTerminalSettings(
        configPathProvider: @escaping @MainActor () -> String?,
        reloadConfig: @escaping @MainActor () -> Void
    ) {
        let integration = SettingsWindowController.shared.terminalSettings
        integration.configPathProvider = configPathProvider
        integration.reloadConfig = reloadConfig
    }

    public func configureRemoteAccess(_ configure: (RemoteAccessIntegration) -> Void) {
        configure(SettingsWindowController.shared.remoteAccess)
    }

    public func configureChannels(_ configure: (ChannelIntegration) -> Void) {
        configure(ChannelCoordinator.shared.integration)
    }

    public func configureAdeckDaemonSettingsView(_ provider: @escaping @MainActor () -> AnyView) {
        SettingsWindowController.shared.adeckDaemonSettingsViewProvider = provider
    }

    public func configureScheduledTasksActions(
        openInSettings: @escaping @MainActor () -> Void,
        openInBotsWindow: @escaping @MainActor () -> Void
    ) {
        SettingsWindowController.shared.openScheduledTasksInSettings = openInSettings
        SettingsWindowController.shared.openScheduledTasksInBotsWindow = openInBotsWindow
    }

    public func sendWeChatText(_ text: String) async {
        await ChannelCoordinator.shared.sendWeChatText(text)
    }

    public func setWeChatTyping(_ active: Bool) async {
        await ChannelCoordinator.shared.setWeChatTyping(active)
    }

    public var isWeChatConnected: Bool {
        ChannelCoordinator.shared.state == .connected
    }

    public var isWeChatEnabled: Bool {
        ChannelCoordinator.shared.enabled
    }

    public var isLaunchAtLoginEnabled: Bool {
        SettingsManager.shared.launchAtLogin
    }

    public var weChatChannelStatus: WeChatChannelStatus {
        Self.mapWeChatStatus(ChannelCoordinator.shared.state)
    }

    public var weChatChannelStatusPublisher: AnyPublisher<WeChatChannelStatus, Never> {
        ChannelCoordinator.shared.$state
            .map(Self.mapWeChatStatus)
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    private static func mapWeChatStatus(_ state: ChannelCoordinator.ConnectionState) -> WeChatChannelStatus {
        switch state {
        case .disabled: .disabled
        case .unbound: .unbound
        case .waitingForScan: .waitingForScan
        case .connected: .connected
        case .reconnecting: .reconnecting
        case .failed(let message): .failed(message)
        }
    }

    public func setRemoteAgentSnapshotHandler(
        _ handler: @escaping (Int, [[String: Any]], [[String: Any]], [String: Any]) -> Void
    ) {
        ChannelCoordinator.shared.remoteSnapshotHandler = handler
        ChannelCoordinator.shared.replayRemoteSnapshot()
    }

    public func performRemoteAgentAction(
        _ action: String,
        payload: [String: Any]
    ) -> ChannelRemoteActionOutcome {
        ChannelCoordinator.shared.performRemoteAction(action, payload: payload)
    }

    public func deliverOrStageLocalAgentMessage(
        _ text: String,
        surfaceID: String,
        mode: AgentDeliveryMode
    ) -> HostAgentDeliveryResult {
        ChannelCoordinator.shared.deliverOrStageLocalMessage(
            text,
            surfaceID: surfaceID,
            mode: mode
        )
    }

    /// Resets the live conversation state bound to `surfaceId` after a bare
    /// `/clear`, `/new`, or `/reset` command is delivered to its backing PTY.
    public func resetConversationOnSurface(_ surfaceId: String) {
        guard !surfaceId.isEmpty else { return }
        appState.resetConversationOnSurface(surfaceId)
        ChannelCoordinator.shared.noteConversationReset(
            forSurfaceID: surfaceId,
            refreshImmediately: true
        )
        NotificationCenter.default.post(
            name: .agentSessionStateDidChange,
            object: self,
            userInfo: [Notification.Name.agentSessionSurfaceIDsKey: [surfaceId]]
        )
    }

    /// Monotonic reset/switch generation counter for `surfaceId`.
    public func conversationResetGeneration(forSurfaceId surfaceId: String) -> UInt64 {
        appState.conversationResetGeneration(forSurfaceId: surfaceId)
    }

    /// Returns `true` when `surfaceId` was explicitly cleared and has not yet
    /// started a new hooked conversation.
    public func isSurfaceConversationCleared(_ surfaceId: String) -> Bool {
        appState.isSurfaceConversationCleared(surfaceId)
    }

    @discardableResult
    public func dismissOverlayAndFlushHostQueue(surfaceID: String) -> ChannelRemoteActionOutcome {
        ChannelCoordinator.shared.dismissOverlayAndFlushHostQueue(forSurfaceID: surfaceID)
    }

    @discardableResult
    public func removeHostQueuedItem(surfaceID: String, id: UUID?) -> ChannelRemoteActionOutcome {
        ChannelCoordinator.shared.removeHostQueuedItem(surfaceID: surfaceID, id: id)
    }

    @discardableResult
    public func promoteTerminalQueue(surfaceID: String) -> ChannelRemoteActionOutcome {
        ChannelCoordinator.shared.promoteTerminalQueue(forSurfaceID: surfaceID)
    }

    public func pendingRemoteLaunchSnapshots() -> [String: ChannelPendingLaunchSnapshot] {
        ChannelCoordinator.shared.pendingRemoteLaunchSnapshots()
    }

    public func mobileSessionBindingsSnapshot() -> [String: String] {
        ChannelCoordinator.shared.mobileSessionBindingsSnapshot()
    }

    @discardableResult
    public func cancelPendingRemoteLaunch(
        remoteSessionID: String,
        surfaceID: String? = nil
    ) -> Bool {
        ChannelCoordinator.shared.cancelPendingRemoteLaunch(
            remoteSessionID: remoteSessionID,
            surfaceID: surfaceID
        )
    }

    public func restorePinnedAdeckDaemonSurface(
        surfaceID: String,
        remoteSessionID: String,
        agentID: String,
        pendingTask: String?,
        allowPermissionAutoApproval: Bool = false
    ) {
        ChannelCoordinator.shared.restorePinnedAdeckDaemonSurface(
            surfaceID: surfaceID,
            remoteSessionID: remoteSessionID,
            agentID: agentID,
            pendingTask: pendingTask,
            allowPermissionAutoApproval: allowPermissionAutoApproval
        )
    }

    public func showAdeckDaemonSettings() {
        SettingsWindowController.shared.show(initialPage: .adeckDaemon)
    }

    public func showScheduledTasksSettings() {
        if let open = SettingsWindowController.shared.openScheduledTasksInSettings {
            open()
        } else {
            SettingsWindowController.shared.show(initialPage: .adeckDaemon)
        }
    }

    public func showExperimentalSettings() {
        SettingsWindowController.shared.show(initialPage: .experimental)
    }

    public func showChannelSettings() {
        showAdeckDaemonSettings()
    }

    public func showSettings() {
        SettingsWindowController.shared.show()
    }

    public func showPerformanceSettings() {
        SettingsWindowController.shared.show(initialPage: .performance)
    }

    public func showAccountSettings() {
        SettingsWindowController.shared.show(initialPage: .account)
    }

    public func showRemoteAccessSettings() {
        SettingsWindowController.shared.show(initialPage: .account)
    }

    public func showRemoteHostsSettings() {
        SettingsWindowController.shared.show(initialPage: .remoteHosts)
    }

    public func showFilePreviewSettings(format: String) {
        let controller = SettingsWindowController.shared
        controller.navigation.filePreviewFormat = format
        controller.show(initialPage: .terminalFilePreview)
    }

    public func showAgentSettings() {
        SettingsWindowController.shared.show(initialPage: .terminalAgent)
    }

    /// Presents the Agent Hooks configuration onboarding dialog.
    public func showAgentHooksOnboarding() {
        AgentHooksOnboardingWindowController.shared.present()
    }

    /// Presents the Agent Hooks onboarding dialog once on launch when Hooks have
    /// not yet been enabled and the user has not previously dismissed onboarding.
    public func presentAgentHooksOnboardingIfNeeded() {
        guard AgentHooksSettings.shouldPresentOnboardingOnLaunch() else { return }
        AgentHooksOnboardingWindowController.shared.present()
    }

    /// One-click enable Agent Hooks: starts the HookServer, installs managed
    /// CLI hooks off the main thread, and begins session discovery.
    @discardableResult
    public func enableAgentHooks(markOnboardingCompleted: Bool = true) async -> Bool {
        let settings = AgentHooksSettings.shared
        guard !settings.isApplying else { return settings.isEnabled }
        settings.isApplying = true
        settings.lastError = nil
        if markOnboardingCompleted {
            settings.hasCompletedOnboarding = true
        }
        settings.isEnabled = true

        // Start HookServer BEFORE writing hook entries to disk so live CLIs
        // never hit an unopened socket.
        startHookServices(installHooksInBackground: false)

        let installed = await Task.detached(priority: .userInitiated) {
            ConfigInstaller.install()
        }.value

        if installed {
            Self.log.info("Hooks installed via user enable")
            settings.lastError = nil
        } else {
            Self.log.warning("One or more CLI hooks failed to install")
            settings.lastError = L10n.shared["agent_hooks_install_partial_error"]
        }

        if settings.isEnabled {
            appState.requestDiscoveryScanIfNeeded()
        }
        settings.isApplying = false
        NotificationCenter.default.post(
            name: .agentSessionStateDidChange,
            object: self,
            userInfo: [Notification.Name.agentSessionSurfaceIDsKey: []]
        )
        return installed
    }

    /// Fire-and-forget convenience wrapper for SwiftUI buttons.
    public func enableAgentHooksInBackground(markOnboardingCompleted: Bool = true) {
        Task { @MainActor in
            _ = await self.enableAgentHooks(markOnboardingCompleted: markOnboardingCompleted)
        }
    }

    /// Disables Agent Hooks, stops monitoring services, clears live sessions,
    /// and uninstalls managed CLI hooks off the main thread.
    public func disableAgentHooks() async {
        let settings = AgentHooksSettings.shared
        guard !settings.isApplying else { return }
        settings.isApplying = true
        settings.lastError = nil
        settings.isEnabled = false

        stopHookServices(saveSessions: false, clearSessions: true)

        await Task.detached(priority: .userInitiated) {
            ConfigInstaller.uninstall()
        }.value

        settings.isApplying = false
        NotificationCenter.default.post(
            name: .agentSessionStateDidChange,
            object: self,
            userInfo: [Notification.Name.agentSessionSurfaceIDsKey: []]
        )
    }

    public func disableAgentHooksInBackground() {
        Task { @MainActor in
            await self.disableAgentHooks()
        }
    }

    func setHandlesApprovalsInAgentStatus(_ enabled: Bool) {
        SettingsManager.shared.handleApprovalsInAgentStatus = enabled
        if !enabled {
            appState.deferPendingPromptsToTerminal()
        }
    }

    // MARK: - Lifecycle

    public func start() {
        guard !started else { return }
        started = true
        startCoreServices()
        startStatusItem()
    }

    /// Core services that must keep running regardless of whether the island
    /// UI is shown: the HookServer (so CLI hook events keep flowing and
    /// `appState.sessions` stays populated for `TerminalAgentIndicator`),
    /// session discovery, and CLI hook installation/repair. Decoupling these
    /// from the `isEnabled` toggle means turning the island off only hides the
    /// notch — the per-terminal agent status indicator and hook transport keep
    /// working.
    private func startCoreServices() {
        guard !coreServicesRunning else { return }
        coreServicesRunning = true
        startSessionSignalObservation()

        appState.isLocalAgentHooksEnabled = {
            AgentHooksSettings.isEnabled()
        }
        appState.isRemoteHostBridgeInjected = { hostId, hostName in
            RemoteManager.shared.hasHooksInstalled(matchingIdentifiers: [hostId, hostName])
        }
        RemoteManager.shared.onDisconnect = { [weak appState] hostId in
            appState?.removeRemoteSessions(hostId: hostId)
        }
        RemoteManager.shared.onHooksUninstalled = { [weak appState] identifiers in
            appState?.removeRemoteSessions(matchingIdentifiers: identifiers)
        }
        wireRemoteManagerToAdeckDaemonBridge()

        ChannelCoordinator.shared.attach(appState: appState)

        if AgentHooksSettings.shared.isEnabled {
            startHookServices(installHooksInBackground: true)
        }

        appDeactivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.focusedTerminalSurfaceId = nil
                self?.visibleTerminalSurfaceIds = []
                self?.visibleAgentConversationId = nil
                self?.visibleBotConversationId = nil
            }
        }
        presentationSettingsObserver = NotificationCenter.default.addObserver(
            forName: AgentStatusPresentationSettings.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.appState.refreshDerivedState()
            }
        }
    }

    private func startHookServices(installHooksInBackground: Bool) {
        guard !hookServicesRunning else { return }
        hookServicesRunning = true

        // Start HookServer BEFORE installing hooks into CLI configs.
        // If we write settings.json first, Claude Code picks up the new hooks
        // immediately but the socket isn't listening yet — PermissionRequest
        // hooks get no response and Claude Code denies them.
        hookServer = HookServer(appState: appState)
        hookServer?.onHookEventObserved = adeckDaemonBridgeIntegration.onHookEventObserved
        hookServer?.start()

        if installHooksInBackground {
            // Hook installation does subprocess version detection plus disk I/O —
            // keep it off the main thread so app launch isn't blocked even when a
            // CLI binary hangs.
            Task.detached(priority: .userInitiated) {
                if ConfigInstaller.install() {
                    Self.log.info("Hooks installed")
                } else {
                    Self.log.warning("Failed to install hooks")
                }
            }
        }

        appState.startSessionDiscovery()
        appState.startCodexAppServerWatcher()
        RemoteManager.shared.startup()

        // Hooks auto-recovery: periodic + app activation trigger
        hookRecoveryTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkAndRepairHooks()
            }
        }
        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.checkAndRepairHooks()
            }
        }
    }

    private func stopHookServices(saveSessions: Bool, clearSessions: Bool) {
        hookRecoveryTimer?.invalidate()
        hookRecoveryTimer = nil
        if let workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceActivationObserver)
            self.workspaceActivationObserver = nil
        }
        if hookServicesRunning {
            hookServicesRunning = false
            if saveSessions {
                appState.saveSessions()
            }
            RemoteManager.shared.shutdown()
            hookServer?.stop()
            hookServer = nil
            appState.stopCodexAppServerWatcher()
            appState.stopSessionDiscovery()
        }
        if clearSessions {
            appState.clearAllSessionsForHooksDisabled()
        }
    }

    /// Tear down core services. Only called on full app termination — the
    /// `setEnabled(false)` toggle path uses `stopIslandUI()` instead so hook
    /// events keep flowing while the island UI is hidden.
    private func stopCoreServices() {
        guard coreServicesRunning else { return }
        coreServicesRunning = false
        stopSessionSignalObservation()

        if let appDeactivationObserver {
            NotificationCenter.default.removeObserver(appDeactivationObserver)
            self.appDeactivationObserver = nil
        }
        if let presentationSettingsObserver {
            NotificationCenter.default.removeObserver(presentationSettingsObserver)
            self.presentationSettingsObserver = nil
        }
        focusedTerminalSurfaceId = nil
        visibleTerminalSurfaceIds = []
        visibleAgentConversationId = nil
        visibleBotConversationId = nil
        ChannelCoordinator.shared.shutdown()
        stopHookServices(saveSessions: true, clearSessions: false)
    }

    private func startSessionSignalObservation() {
        sessionObservationGeneration &+= 1
        sessionSignalSurfaceIDs = currentSessionSurfaceIDs()
        sessionPresentationSnapshots = currentSessionPresentationSnapshots()
        armSessionSignalObservation(generation: sessionObservationGeneration)
    }

    private func stopSessionSignalObservation() {
        sessionObservationGeneration &+= 1
        sessionSignalSurfaceIDs = []
        sessionPresentationSnapshots = [:]
        presentedCompletionTurnBySession = [:]
    }

    private func armSessionSignalObservation(generation: Int) {
        guard coreServicesRunning, generation == sessionObservationGeneration else { return }
        withObservationTracking {
            _ = appState.sessions
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.coreServicesRunning,
                      generation == self.sessionObservationGeneration else { return }
                self.armSessionSignalObservation(generation: generation)
                self.markCurrentlyViewedSessions(postChangeNotification: false)
                self.presentRelevantSessionTransitions()
                let currentSurfaceIDs = self.currentSessionSurfaceIDs()
                let affectedSurfaceIDs = self.sessionSignalSurfaceIDs.union(currentSurfaceIDs)
                self.sessionSignalSurfaceIDs = currentSurfaceIDs
                NotificationCenter.default.post(
                    name: .agentSessionStateDidChange,
                    object: self,
                    userInfo: [
                        Notification.Name.agentSessionSurfaceIDsKey:
                            Array(affectedSurfaceIDs),
                    ]
                )
            }
        }
    }

    private func currentSessionSurfaceIDs() -> Set<String> {
        Set(appState.sessions.values.compactMap { session in
            let surfaceID = session.adeckSurfaceId?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return surfaceID?.isEmpty == false ? surfaceID : nil
        })
    }

    private func currentSessionPresentationSnapshots() -> [String: SessionPresentationSnapshot] {
        appState.sessions.mapValues { session in
            SessionPresentationSnapshot(
                status: session.status,
                turnEndedAt: session.turnEndedAt,
                interrupted: session.interrupted,
                lastActivity: session.lastActivity
            )
        }
    }

    private func presentRelevantSessionTransitions() {
        let previous = sessionPresentationSnapshots
        let current = currentSessionPresentationSnapshots()
        sessionPresentationSnapshots = current

        let liveIds = Set(current.keys)
        presentedCompletionTurnBySession = presentedCompletionTurnBySession.filter { liveIds.contains($0.key) }

        let changed = current.compactMap { sessionId, snapshot -> (String, SessionPresentationSnapshot)? in
            previous[sessionId] == snapshot ? nil : (sessionId, snapshot)
        }.sorted { $0.1.lastActivity < $1.1.lastActivity }

        // Only notify on genuine turn completions; non-completion states
        // (waiting for approval/question, running, processing) never pop up.
        for (sessionId, snapshot) in changed {
            guard let session = appState.sessions[sessionId],
                  AgentNotificationAggregationPolicy.presentation(for: session.runContext)
                    != .suppressChild else { continue }

            let prevStatus = previous[sessionId]?.status
            let isBot = AgentStatusPresentationSettings.isBotSource(session.source)

            // Bot sessions that transition into waitingApproval / waitingQuestion
            // surface an attention notification in Status Bar when Bot notifications are on.
            if isBot,
               (snapshot.status == .waitingApproval || snapshot.status == .waitingQuestion),
               prevStatus != snapshot.status {
                if !isSessionFocusedByUser(sessionId: sessionId, session: session) {
                    _ = presentAgentStatus(sessionId: sessionId, reason: .inputRequired)
                }
                continue
            }

            guard AgentStatusPresentationPolicy.reason(
                    previous: prevStatus,
                    current: snapshot.status,
                    previousTurnEndedAt: previous[sessionId]?.turnEndedAt,
                    currentTurnEndedAt: snapshot.turnEndedAt,
                    interrupted: snapshot.interrupted
                  ) == .completed,
                  let turnEndedAt = snapshot.turnEndedAt else { continue }

            // Deduplicate repeated transitions for the same or older turn-end stamp.
            if let lastPresented = presentedCompletionTurnBySession[sessionId],
               turnEndedAt <= lastPresented {
                continue
            }

            // Suppress immediately when the user's attention is already in this
            // agent's Adeck terminal pane, launcher conversation, or Bot tab.
            if isSessionFocusedByUser(sessionId: sessionId, session: session) {
                presentedCompletionTurnBySession[sessionId] = turnEndedAt
                appState.markSessionTurnViewed(sessionId: sessionId)
                continue
            }

            // For external terminals (no Adeck surface), check tab-level
            // visibility off the main thread when that terminal app is frontmost.
            if !isBot,
               session.adeckSurfaceId == nil,
               !session.isRemote,
               AgentStatusPresentationSettings.isSmartSuppressEnabled(),
               TerminalVisibilityDetector.isTerminalFrontmostForSession(session) {
                let sessionCopy = session
                Task.detached(priority: .userInitiated) {
                    let tabVisible = TerminalVisibilityDetector.isSessionTabVisible(sessionCopy)
                    await MainActor.run { [weak self] in
                        guard let self,
                              let latest = self.appState.sessions[sessionId],
                              latest.status == .idle,
                              !latest.interrupted,
                              latest.turnEndedAt == turnEndedAt else { return }
                        if let lastPresented = self.presentedCompletionTurnBySession[sessionId],
                           turnEndedAt <= lastPresented {
                            return
                        }
                        self.presentedCompletionTurnBySession[sessionId] = turnEndedAt
                        if tabVisible || self.isSessionFocusedByUser(sessionId: sessionId, session: latest) {
                            self.appState.markSessionTurnViewed(sessionId: sessionId)
                            return
                        }
                        _ = self.presentAgentStatus(sessionId: sessionId, reason: .completed)
                    }
                }
                continue
            }

            presentedCompletionTurnBySession[sessionId] = turnEndedAt
            _ = presentAgentStatus(sessionId: sessionId, reason: .completed)
        }
    }

    @discardableResult
    func presentAgentStatus(
        sessionId: String,
        reason: AgentStatusAttentionReason
    ) -> Bool {
        guard statusItemRunning,
              let session = appState.sessions[sessionId] else { return false }

        let isBot = AgentStatusPresentationSettings.isBotSource(session.source)
        if isBot {
            guard reason == .completed || reason == .inputRequired else { return false }
        } else {
            guard reason == .completed, AgentHooksSettings.shared.isEnabled else { return false }
        }
        guard AgentStatusPresentationSettings.isNotificationEnabled(source: session.source),
              !isSessionFocusedByUser(sessionId: sessionId, session: session) else { return false }

        appState.setAgentStatusAttention(sessionId: sessionId, reason: reason)
        let shown = StatusItemAgentPanelController.shared.showPassively(
            anchor: StatusItemController.shared.currentAnchorFrame(),
            spotlightSessionId: sessionId
        )
        guard shown else {
            appState.clearAgentStatusAttention()
            return false
        }
        return true
    }

    func isSessionFocusedByUser(sessionId: String, session: SessionSnapshot) -> Bool {
        AgentStatusPresentationPolicy.isFocusedInAdeck(
            sessionId: sessionId,
            session: session,
            isAppActive: NSApp.isActive,
            focusedTerminalSurfaceId: focusedTerminalSurfaceId,
            visibleTerminalSurfaceIds: visibleTerminalSurfaceIds,
            visibleAgentConversationId: visibleAgentConversationId,
            visibleBotConversationId: visibleBotConversationId
        )
    }

    public func shouldSuppressTerminalAgentNotification(
        surfaceId: String,
        isAgentEvent: Bool,
        isAgentIdentified: Bool,
        isCompletionEvent: Bool,
        isFromTerminalOSC: Bool,
        isSurfaceFocused: Bool
    ) -> Bool {
        let matchingSessions = appState.sessions.values.filter {
            $0.adeckSurfaceId == surfaceId
        }
        let isSuppressedChild = matchingSessions.contains {
            AgentNotificationAggregationPolicy.presentation(for: $0.runContext) == .suppressChild
        }
        let isFocusedInAdeck = isSurfaceFocused
            || (NSApp.isActive && (
                focusedTerminalSurfaceId == surfaceId
                    || visibleTerminalSurfaceIds.contains(surfaceId)
            ))
        return TerminalAgentNotificationPolicy.shouldSuppress(
            isSuppressedChild: isSuppressedChild,
            isAgentEvent: isAgentEvent,
            isAgentIdentified: isAgentIdentified,
            isCompletionEvent: isCompletionEvent,
            isFromTerminalOSC: isFromTerminalOSC,
            hasTrackedSessionOnSurface: !matchingSessions.isEmpty,
            isSurfaceFocused: isFocusedInAdeck,
            agentStatusPresentationEnabled: AgentStatusPresentationSettings.notifiesTerminal(),
            agentHooksEnabled: AgentHooksSettings.shared.isEnabled
        )
    }

    /// The status-bar icon and the agent panel it opens on click. This is the
    /// sole agent management surface now; the notch panel, global shortcuts,
    /// and boot sound are retired. Runs alongside core services, which are
    /// independent and always on once `start()` is called.
    private func startStatusItem() {
        guard !statusItemRunning else { return }
        statusItemRunning = true

        SettingsManager.shared.ensureLaunchAtLoginDefault()
        StatusItemController.shared.startObserving()
        StatusItemController.shared.setForcedVisible(true)
    }

    private func stopStatusItem() {
        guard statusItemRunning else { return }
        statusItemRunning = false

        StatusItemAgentPanelController.shared.hide()
        StatusItemController.shared.setForcedVisible(false)
    }

    public func stop() {
        guard started else { return }
        started = false
        stopStatusItem()
        stopCoreServices()
    }

    /// Builds a fresh Dock icon right-click menu aligned with the status bar
    /// context menu (excluding Launch at Login and macOS Dock's native Quit).
    public func makeDockMenu() -> NSMenu {
        StatusItemController.shared.makeDockMenu()
    }

    /// Whether the terminal running the active session is the foreground app.
    /// Used to be driven by the notch panel's "smart suppress" hover; with the
    /// notch retired this is always false (the status-bar panel has no such
    /// behavior).
    func isActiveTerminalForeground() -> Bool { false }

    /// The hook-tracked session currently bound to the given Adeck terminal
    /// surface (matched by the `ADECK_SURFACE_ID` injected into every hook
    /// event). Returns the session id (AppState key) and snapshot of the most
    /// recently active session on that surface. The session may briefly outlive
    /// its CLI process; callers showing "current agent" must also verify its
    /// `cliPid` against the surface's foreground process. Exposed so terminal UI
    /// can access exact hook metadata without exposing `appState` itself.
    public func session(forSurfaceId surfaceId: String) -> (sessionId: String, session: SessionSnapshot)? {
        guard AgentHooksSettings.shared.isEnabled else { return nil }
        return appState.sessions
            .filter { _, s in s.adeckSurfaceId == surfaceId }
            .max { $0.value.lastActivity < $1.value.lastActivity }
            .map { (sessionId: $0.key, session: $0.value) }
    }

    /// Look up a live session snapshot by either its internal routing key or
    /// its provider session id (used as fallback when a remote transcript cannot
    /// be downloaded over SSH).
    public func session(forSessionId sessionId: String) -> SessionSnapshot? {
        guard AgentHooksSettings.shared.isEnabled else { return nil }
        if let direct = appState.sessions[sessionId] {
            return direct
        }
        return appState.sessions.values
            .filter { $0.providerSessionId == sessionId }
            .max { $0.lastActivity < $1.lastActivity }
    }

    /// Triggers a throttled process/transcript discovery scan so heuristic
    /// agents (such as Codex CLI running via `codex app-server`) attach to
    /// their terminal surface promptly when inspected.
    public func requestDiscoveryScanIfNeeded() {
        guard AgentHooksSettings.shared.isEnabled else { return }
        appState.requestDiscoveryScanIfNeeded()
    }

    /// Returns the latest normalized single-line user prompt for the live agent
    /// session occupying the foreground of the given Adeck terminal surface.
    public func currentAgentPrompt(
        forSurfaceId surfaceId: String,
        foregroundProcess: () -> (pid: Int?, executablePath: String?)
    ) -> String? {
        currentAgentTitleContext(
            forSurfaceId: surfaceId,
            foregroundProcess: foregroundProcess
        )?.userPrompt
    }

    /// Returns the live user prompt and explicit rename context for the foreground
    /// agent session bound to the given Adeck terminal surface.
    public func currentAgentTitleContext(
        forSurfaceId surfaceId: String,
        foregroundProcess: () -> (pid: Int?, executablePath: String?)
    ) -> AgentTerminalTitleContext? {
        let matchingSessions = appState.sessions.values.filter {
            $0.adeckSurfaceId == surfaceId
        }
        guard !matchingSessions.isEmpty else { return nil }
        let foreground = foregroundProcess()
        return TerminalAgentSessionResolver.currentTitleContext(
            forSurfaceId: surfaceId,
            sessions: matchingSessions,
            foregroundPID: foreground.pid,
            foregroundExecutablePath: foreground.executablePath,
            processGroupIDForPID: { pid in
                guard pid > 0 else { return nil }
                let pgid = getpgid(pid)
                return pgid > 0 ? pgid : nil
            }
        )
    }

    /// Returns a presentation-ready live summary for a tracked session matching
    /// either its routing key or its provider session ID.
    public func liveSummary(forSessionId sessionId: String) -> AgentLiveSessionSummary? {
        guard AgentHooksSettings.shared.isEnabled else { return nil }
        if let direct = appState.sessions[sessionId] {
            return AgentLiveSessionSummary(session: direct)
        }
        if let match = appState.sessions.values.first(where: {
            $0.providerSessionId == sessionId
        }) {
            return AgentLiveSessionSummary(session: match)
        }
        return nil
    }

    /// Returns live summaries keyed by both routing key and provider session ID
    /// for all currently tracked sessions.
    public func liveSummariesBySessionID() -> [String: AgentLiveSessionSummary] {
        guard AgentHooksSettings.shared.isEnabled else { return [:] }
        var result: [String: AgentLiveSessionSummary] = [:]
        for (key, session) in appState.sessions {
            let summary = AgentLiveSessionSummary(session: session)
            result[key] = summary
            if let providerID = session.providerSessionId, !providerID.isEmpty {
                result[providerID] = summary
            }
        }
        return result
    }

    /// Startup's saved identity, including sessions whose CLI has already exited.
    /// This lookup never discovers processes or reads agent transcripts.
    public func restoredSession(forSurfaceId surfaceId: String) -> RestoredAgentSession? {
        appState.restoredAgentSessions[surfaceId]
    }

    /// Every hook-tracked session bound to this Adeck pane. Used to close
    /// Agent details windows when the pane is torn down.
    public func sessionIDs(forSurfaceId surfaceId: String) -> [String] {
        appState.sessions.flatMap { key, session -> [String] in
            guard session.adeckSurfaceId == surfaceId else { return [] }
            var ids = [key]
            if let provider = session.providerSessionId, provider != key, !provider.isEmpty {
                ids.append(provider)
            }
            return ids
        }
    }

    public func liveSessionIDs() -> Set<String> {
        guard AgentHooksSettings.shared.isEnabled else { return [] }
        var result = Set<String>()
        result.reserveCapacity(appState.sessions.count * 2)
        for (key, session) in appState.sessions {
            result.insert(key)
            if let providerID = session.providerSessionId, !providerID.isEmpty {
                result.insert(providerID)
            }
        }
        return result
    }

    /// Number of tracked sessions currently in an active working turn
    /// (`.running` or `.processing`), excluding idle and waiting-for-user states.
    public var activeWorkingAgentCount: Int {
        appState.sessions.values.reduce(into: 0) { count, session in
            if session.status == .running || session.status == .processing {
                count += 1
            }
        }
    }

    /// Number of non-idle tracked sessions derived by `AppState`.
    public var activeAgentSessionCount: Int {
        appState.activeSessionCount
    }

    /// Point-in-time read-only copy of all tracked agent sessions keyed by routing ID.
    public func trackedSessionsSnapshot() -> [String: SessionSnapshot] {
        appState.sessions
    }

    /// Live status for a hook-tracked session id, if still present in AppState.
    /// Used by Agent history rows so "执行中" follows Stop/idle rather than
    /// transcript mtime alone.
    public func status(forSessionId sessionId: String) -> AgentStatus? {
        if let session = appState.sessions[sessionId] {
            return session.status
        }
        return appState.sessions.values
            .first(where: { $0.providerSessionId == sessionId })?
            .status
    }

    public func turnStartedAt(forSessionId sessionId: String) -> Date? {
        if let session = appState.sessions[sessionId] {
            return session.turnStartedAt
        }
        return appState.sessions.values
            .first(where: { $0.providerSessionId == sessionId })?
            .turnStartedAt
    }

    /// Live active and recently completed hook-tracked subagents for a session.
    public func subagents(forSessionId sessionId: String) -> [SubagentState] {
        guard let session = appState.sessions[sessionId]
            ?? appState.sessions.values.first(where: { $0.providerSessionId == sessionId }) else {
            return []
        }
        var combined = session.completedSubagents
        for (id, active) in session.subagents {
            combined[id] = active
        }
        return combined.values.sorted { $0.startTime < $1.startTime }
    }

    /// True when any hook-tracked agent session on this Adeck surface finished a
    /// turn in the background and has not yet been viewed by the user.
    public func hasUnseenCompletion(forSurfaceId surfaceId: String) -> Bool {
        guard AgentHooksSettings.shared.isEnabled else { return false }
        return appState.hasUnseenCompletion(forSurfaceId: surfaceId)
    }

    /// Publish exact terminal focus from an Adeck window. A nil focus only
    /// clears the current surface when it belongs to the reporting controller.
    ///
    /// Pass `forceActiveApp: true` when the user explicitly selects a tab in an
    /// Adeck window right before `NSApp.activate` finishes flipping `NSApp.isActive`,
    /// so unseen completion dots clear on frame 0 without waiting for a second pass.
    public func updateTerminalFocus(
        focusedSurfaceId: String?,
        surfaceIds: [String],
        visibleSurfaceIds: [String]? = nil,
        forceActiveApp: Bool = false
    ) {
        let isAppActive = forceActiveApp || (NSApp?.isActive == true)
        let trimmedFocus = focusedSurfaceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validFocus = (trimmedFocus?.isEmpty == false) ? trimmedFocus : nil
        let nonEmptyVisible = (visibleSurfaceIds ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if isAppActive, (validFocus != nil || !nonEmptyVisible.isEmpty) {
            self.focusedTerminalSurfaceId = validFocus ?? nonEmptyVisible.first
            var visible = Set(nonEmptyVisible)
            if let validFocus {
                visible.insert(validFocus)
            }
            self.visibleTerminalSurfaceIds = visible
        } else {
            if let current = self.focusedTerminalSurfaceId, surfaceIds.contains(current) {
                self.focusedTerminalSurfaceId = nil
            }
            self.visibleTerminalSurfaceIds.subtract(surfaceIds)
        }
        markCurrentlyViewedSessions()
    }

    /// Publish the Agentic Launcher conversation that is currently visible in
    /// its key panel. Passing nil means no conversation is actually being read.
    public func updateVisibleAgentConversation(id: UUID?) {
        visibleAgentConversationId = NSApp.isActive ? id?.uuidString : nil
        markCurrentlyViewedSessions()
    }

    /// Publish the inline AdeckDaemon Bot conversation currently presented in
    /// the key window so notifications for that exact conversation are suppressed
    /// while the user is actively reading it.
    public func updateVisibleBotConversation(id: String?) {
        let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines)
        visibleBotConversationId = (NSApp.isActive && trimmed?.isEmpty == false) ? trimmed : nil
        markCurrentlyViewedSessions()
    }

    private func markCurrentlyViewedSessions(postChangeNotification: Bool = true) {
        var clearedSurfaceIDs: Set<String> = []
        if let focusedTerminalSurfaceId {
            clearedSurfaceIDs.formUnion(
                appState.markCompletedSessionsViewed(surfaceId: focusedTerminalSurfaceId)
            )
        }
        if !visibleTerminalSurfaceIds.isEmpty {
            clearedSurfaceIDs.formUnion(
                appState.markCompletedSessionsViewed(surfaceIds: visibleTerminalSurfaceIds)
            )
        }
        if let visibleAgentConversationId {
            appState.markAgentTaskViewed(id: visibleAgentConversationId)
        }
        if let visibleBotConversationId {
            appState.markBotSessionViewed(conversationID: visibleBotConversationId)
        }
        if postChangeNotification, !clearedSurfaceIDs.isEmpty {
            NotificationCenter.default.post(
                name: .agentSessionStateDidChange,
                object: self,
                userInfo: [
                    Notification.Name.agentSessionSurfaceIDsKey:
                        Array(clearedSurfaceIDs),
                ]
            )
        }
    }

    /// Record the Adeck pane's live working directory (surface create + OSC 7).
    /// Hook payloads and process discovery prefer this over the agent process cwd.
    public func updateSurfaceWorkingDirectory(_ cwd: String?, forSurfaceId surfaceId: String) {
        TerminalWorkingDirectoryStore.update(cwd, forSurfaceId: surfaceId)
        appState.applyTerminalWorkingDirectory(forSurfaceId: surfaceId)
    }

    /// Called by Adeck when a terminal surface (split / tab / window) is torn
    /// down for good. Drops any agent session bound to that surface so a
    /// finished session's card leaves the Agent Status panel immediately instead
    /// of waiting for the idle-timeout sweep.
    ///
    /// No-op once core services have stopped (app termination): on quit we want
    /// the sessions persisted for restore-on-relaunch, and surface `deinit`s
    /// fire during teardown.
    public func handleSurfaceClosed(surfaceId: String) {
        TerminalWorkingDirectoryStore.remove(surfaceId: surfaceId)
        guard coreServicesRunning else { return }
        appState.removeSessions(forSurfaceId: surfaceId)
    }

    public func handleProgramStatus(
        surfaceId: String,
        report: ProgramStatusReport,
        remoteHostId: String?,
        remoteHostName: String?,
        workingDirectory: String?,
        foregroundPid: Int32? = nil,
        foregroundExecutablePath: String? = nil
    ) {
        guard coreServicesRunning else { return }
        appState.handleProgramStatus(
            surfaceId: surfaceId,
            report: report,
            remoteHostId: remoteHostId,
            remoteHostName: remoteHostName,
            workingDirectory: workingDirectory,
            foregroundPid: foregroundPid,
            foregroundExecutablePath: foregroundExecutablePath
        )
    }

    public func handlePromptStart(surfaceId: String) {
        guard coreServicesRunning else { return }
        appState.handlePromptStart(surfaceId: surfaceId)
    }

    public func handleRemoteSSHExited(surfaceId: String) {
        guard coreServicesRunning else { return }
        appState.handleRemoteSSHExited(surfaceId: surfaceId)
    }

    public static let remoteBridgeStateDidChangeNotification = RemoteManager.bridgeStateDidChangeNotification

    public func hasEnhancedHooksInstalled(forHost hostKeyOrAlias: String) -> Bool {
        RemoteManager.shared.hasHooksInstalled(forHostKeyOrAlias: hostKeyOrAlias)
    }

    public func hasEnhancedHooksInstalled(matchingIdentifiers identifiers: [String?]) -> Bool {
        RemoteManager.shared.hasHooksInstalled(matchingIdentifiers: identifiers)
    }

    public var hasAnyRemoteHooksInstalled: Bool {
        !RemoteManager.shared.hooksInstalled.isEmpty
    }

    /// Runs off the main thread to count hook-capable CLI Agents currently installed
    /// on this Mac without blocking UI interaction.
    public nonisolated static func detectedInstalledHookCLICount() -> Int {
        ConfigInstaller.manageableCLIs().filter(\.isInstalledOnMachine).count
    }

    @discardableResult
    public func enableEnhancedHooksOverControlSocket(
        alias: String,
        hostKey: String,
        user: String,
        hostname: String,
        port: Int?,
        controlSocketPath: String?
    ) async -> (ok: Bool, message: String) {
        let result = await RemoteManager.shared.enableEnhancedHooksOverControlSocket(
            alias: alias,
            hostKey: hostKey,
            user: user,
            hostname: hostname,
            port: port,
            controlSocketPath: controlSocketPath
        )
        return (result.ok, result.message)
    }

    @discardableResult
    public func uninstallEnhancedHooks(
        matchingIdentifiers identifiers: [String?],
        controlSocketPath: String? = nil
    ) async -> (ok: Bool, message: String) {
        let result = await RemoteManager.shared.uninstallHooks(
            matchingIdentifiers: identifiers,
            controlSocketPath: controlSocketPath
        )
        return (result.ok, result.message)
    }

    public static let openRemoteSessionTerminalNotification = TerminalActivator.openRemoteSessionTerminalNotification
    public static let openFileURLNotification = Notification.Name("dev.adeck.mac.openFileURL")

    public func remoteHost(matchingHostIdOrAddress identifier: String) -> RemoteHost? {
        RemoteManager.shared.host(matchingHostIdOrAddress: identifier)
    }

    private let adeckDaemonBridgeIntegration = AdeckDaemonCoreBridgeIntegration()

    /// Configures host-app callbacks bridging `RemoteManager` and `HookServer`
    /// into the always-on AdeckDaemon core service.
    public func configureAdeckDaemonBridge(_ configure: (AdeckDaemonCoreBridgeIntegration) -> Void) {
        configure(adeckDaemonBridgeIntegration)
        hookServer?.onHookEventObserved = adeckDaemonBridgeIntegration.onHookEventObserved
        wireRemoteManagerToAdeckDaemonBridge()
    }

    private func wireRemoteManagerToAdeckDaemonBridge() {
        RemoteManager.shared.onHostUpserted = { [weak self] host in
            self?.adeckDaemonBridgeIntegration.onRemoteHostUpserted?(host)
        }
        RemoteManager.shared.onHostRemoved = { [weak self] id in
            self?.adeckDaemonBridgeIntegration.onRemoteHostRemoved?(id)
        }
        RemoteManager.shared.onHostHooksInstalled = { [weak self] host in
            self?.adeckDaemonBridgeIntegration.onRemoteHostHooksInstalled?(host)
        }
        RemoteManager.shared.onHostHooksUninstalled = { [weak self] host in
            self?.adeckDaemonBridgeIntegration.onRemoteHostHooksUninstalled?(host)
        }
    }

    /// Snapshot of all remote SSH hosts configured in Settings → Remote SSH.
    public var configuredRemoteHosts: [RemoteHost] {
        RemoteManager.shared.hosts
    }

    /// Adds or updates a remote SSH host in Settings → Remote SSH.
    public func addOrUpdateRemoteHost(_ host: RemoteHost) {
        RemoteManager.shared.addHost(host)
    }

    /// Removes a remote SSH host from Settings → Remote SSH.
    public func removeRemoteHost(id: String) {
        RemoteManager.shared.removeHost(id: id)
    }

    /// Returns active and waiting agent counts grouped by remote host display name
    /// (plus `"local"` for local sessions) for tab rail headers and badges.
    public func remoteHostAgentCounts(forHostLabel hostLabel: String) -> (active: Int, waiting: Int, total: Int) {
        let needle = hostLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return (0, 0, 0) }
        var active = 0
        var waiting = 0
        var total = 0
        for session in appState.sessions.values where session.isRemote {
            let matchesName = session.remoteHostName?.lowercased() == needle
            let matchesId = session.remoteHostId?.lowercased() == needle
            guard matchesName || matchesId else { continue }
            total += 1
            switch session.status {
            case .waitingApproval, .waitingQuestion:
                waiting += 1
                active += 1
            case .running, .processing:
                active += 1
            case .idle, .errored:
                break
            }
        }
        return (active, waiting, total)
    }

    func hideIslandToStatusItem() {
        // No-op: the notch panel is retired; there's nothing to hide into the
        // status item anymore.
    }

    func revealIslandFromStatusItem() {
        // No-op: with the notch retired there's nothing to reveal. Kept so the
        // status-item menu's "Open Agent Island" legacy path compiles; the
        // menu entry itself is removed.
        StatusItemAgentPanelController.shared.toggle(anchor: nil)
    }

    // MARK: - Completion notifications

    /// `UNNotificationCategory` id for "agent finished a turn" notifications
    /// posted by `AgentCompletionNotifier`. The host `AppDelegate` registers a
    /// matching category and routes clicks back to `focusSessionTerminal(...)`.
    public nonisolated static let completionNotificationCategory = "dev.adeck.mac.agentComplete"

    /// `userInfo` key carrying the AppState session id in a completion
    /// notification so a click can jump straight to that session's terminal.
    public nonisolated static let completionNotificationSessionKey = "adeck_session_id"

    /// Bring the terminal (surface / tab / window) hosting the given AppState
    /// session id to the front. Called by the host `AppDelegate` when the user
    /// clicks a completion notification. No-op if the session is gone.
    public func focusSessionTerminal(sessionId: String) {
        guard let session = appState.sessions[sessionId] else { return }
        TerminalActivator.activate(session: session, sessionId: sessionId)
    }

    func toggleStatusItemAgentPanel(anchor: NSRect?) {
        guard statusItemRunning else { return }
        StatusItemAgentPanelController.shared.toggle(anchor: anchor)
    }

    // MARK: - Global Shortcuts

    func setupGlobalShortcut() {
        teardownGlobalShortcut()

        // Collect all enabled shortcut bindings, skip duplicates (first wins)
        var bindings: [(keyCode: UInt16, mods: NSEvent.ModifierFlags, action: ShortcutAction)] = []
        var seen: Set<String> = []
        for action in ShortcutAction.allCases {
            guard action.isEnabled else { continue }
            let b = action.binding
            let key = "\(b.keyCode)-\(b.modifiers.rawValue)"
            guard seen.insert(key).inserted else { continue }
            bindings.append((b.keyCode, b.modifiers, action))
        }
        guard !bindings.isEmpty else { return }

        // Global path: Carbon RegisterEventHotKey fires from any frontmost app
        // and — unlike an NSEvent global keyboard monitor — needs no
        // Accessibility permission. Debug builds skip global hotkey registration
        // by default so they do not steal shortcuts from a running Release app.
        let allowGlobalHotkeys: Bool
        #if DEBUG
        allowGlobalHotkeys = ProcessInfo.processInfo.environment["ADECK_ENABLE_DEBUG_GLOBAL_HOTKEYS"] == "1"
        #else
        allowGlobalHotkeys = true
        #endif
        if allowGlobalHotkeys {
            for b in bindings {
                hotKeyManager.register(keyCode: b.keyCode, modifiers: b.mods) { [weak self] in
                    Task { @MainActor in self?.executeShortcut(b.action) }
                }
            }
        }

        // Local monitor: same-app fallback so the shortcut still works (and is
        // swallowed) while AdeckHUD's own panel/settings window is focused.
        let localHandler: (NSEvent) -> Bool = { [weak self] event in
            let eventMods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            for b in bindings where event.keyCode == b.keyCode && eventMods == b.mods {
                Task { @MainActor in self?.executeShortcut(b.action) }
                return true
            }
            return false
        }
        localShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            localHandler(event) ? nil : event
        }
    }

    private func teardownGlobalShortcut() {
        hotKeyManager.unregisterAll()
        if let m = localShortcutMonitor { NSEvent.removeMonitor(m) }
        localShortcutMonitor = nil
    }

    private func executeShortcut(_ action: ShortcutAction) {
        switch action {
        case .togglePanel:
            // The notch panel is retired; toggling surfaces the status-bar
            // agent panel instead so the global shortcut still does something.
            toggleStatusItemAgentPanel(anchor: nil)
        case .approve:
            appState.approvePermission()
        case .approveAlways:
            appState.approvePermission(always: true)
        case .deny:
            appState.denyPermission()
        case .skipQuestion:
            appState.skipQuestion()
        case .jumpToTerminal:
            if let id = appState.activeSessionId, let session = appState.sessions[id] {
                TerminalActivator.activate(session: session, sessionId: id)
            }
        }
    }

    private func checkAndRepairHooks() {
        guard AgentHooksSettings.shared.isEnabled else { return }
        let now = Date()
        if now.timeIntervalSince(lastSocketHealthCheck) > 10 {
            lastSocketHealthCheck = now
            Task { @MainActor [weak self] in
                guard let self else { return }
                if await self.hookServer?.ensureSocketHealthy() == true {
                    Self.log.info("Auto-recovered HookServer socket listener")
                }
            }
        }
        guard now.timeIntervalSince(lastHookCheck) > 60 else { return }
        lastHookCheck = now
        // verifyAndRepair walks every enabled CLI and rewrites settings on
        // disk — keep it off the main thread so the activation observer (fires
        // on every app switch) can't stutter the UI.
        Task.detached(priority: .background) {
            let repaired = ConfigInstaller.verifyAndRepair()
            if !repaired.isEmpty {
                Self.log.info("Auto-repaired hooks for: \(repaired.joined(separator: ", "))")
            }
        }
    }

    /// Notify AdeckHUD that an interactive interrupt key (`Ctrl+C` or `Esc`) was
    /// sent to a terminal surface, enabling graceful convergence if the agent CLI
    /// drops its `Stop` hook on cancellation.
    public func noteSurfaceInterruptKey(
        surfaceId: String,
        kind: AgentLifecyclePolicy.InterruptKeyKind,
        isAtIdlePrompt: @escaping @MainActor () -> Bool
    ) {
        guard AgentHooksSettings.shared.isEnabled else { return }
        appState.noteSurfaceInterruptKey(
            surfaceId: surfaceId,
            kind: kind,
            isAtIdlePrompt: isAtIdlePrompt
        )
    }

    /// Returns a diagnostic snapshot of hook installation status, detected CLI
    /// binaries/versions, recent hook activity, and policy conflicts.
    public func hooksDiagnostics() -> HookDiagnosticReport {
        ConfigInstaller.inspectHookDiagnostics(recentHookEvents: appState.recentHookEvents)
    }

    /// Verifies and repairs hooks (including rebinding a dead or displaced
    /// `HookServer` socket) for all detected & enabled Agent CLIs, returning
    /// the display names of any components repaired.
    public func repairHooks() async -> [String] {
        let reboundSocket = await hookServer?.ensureSocketHealthy(rebindOverLivePeer: true) == true
        var repaired = await Task.detached(priority: .userInitiated) {
            ConfigInstaller.verifyAndRepair()
        }.value
        if reboundSocket {
            repaired.insert("HookServer", at: 0)
        }
        return repaired
    }

    // MARK: - AgenticLauncher "Ask AI" tasks

    /// Session-id namespace for background AgenticLauncher agent tasks so they
    /// never collide with hook-discovered CLI sessions.
    private func agentTaskKey(_ id: String) -> String { "\(Self.agentTaskSource):\(id)" }

    /// Source id for panel-run "Ask AI" tasks. Deliberately not the id of the CLI
    /// doing the work: these sessions belong to the launcher panel, not to a
    /// terminal, so the notch has to route a click back to the panel.
    nonisolated public static let agentTaskSource = "askai"

    /// Register a background "Ask AI" task as a notch session so its status shows
    /// in the island. Called by `ALAgentRunner` when a task starts.
    public func startAgentTask(id: String, prompt: String, model: String?) {
        let key = agentTaskKey(id)
        let now = Date()
        var snap = SessionSnapshot(startTime: now)
        snap.source = Self.agentTaskSource
        snap.status = .processing
        snap.model = model
        snap.lastUserPrompt = prompt
        snap.lastUserPromptAt = now
        snap.toolDescription = "Thinking\u{2026}"
        snap.addRecentMessage(ChatMessage(isUser: true, text: prompt))
        appState.sessions[key] = snap
        appState.activeSessionId = key
        appState.refreshDerivedState()
        if appState.surface == .collapsed {
            withAnimation(NotchAnimation.pop) { appState.surface = .sessionList }
        }
    }

    /// Optional streaming update while a task is running (latest output snippet).
    public func updateAgentTask(id: String, chunk: String) {
        let key = agentTaskKey(id)
        guard var snap = appState.sessions[key], snap.status != .idle else { return }
        let trimmed = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            snap.toolDescription = String(trimmed.suffix(140))
        }
        snap.lastActivity = Date()
        appState.sessions[key] = snap
    }

    /// Mark a task finished, recording its result as the session's assistant
    /// message so the notch shows the reply.
    public func finishAgentTask(
        id: String,
        success: Bool,
        interrupted: Bool = false,
        message: String
    ) {
        let key = agentTaskKey(id)
        guard var snap = appState.sessions[key] else { return }
        let finishedAt = Date()
        snap.status = .idle
        snap.currentTool = nil
        snap.toolDescription = nil
        snap.interrupted = interrupted
        snap.turnEndedAt = finishedAt
        snap.lastActivity = finishedAt
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            snap.lastAssistantMessage = text
            snap.addRecentMessage(ChatMessage(isUser: false, text: text))
        }
        appState.sessions[key] = snap
        SoundManager.shared.handleEvent(success ? "Stop" : "PostToolUseFailure")
        appState.activeSessionId = key
        appState.refreshDerivedState()
        if appState.surface == .collapsed {
            withAnimation(NotchAnimation.pop) { appState.surface = .sessionList }
        }
    }

    /// Bring the notch panel forward focused on the given task (from the launcher).
    public func revealAgentTask(id: String) {
        let key = agentTaskKey(id)
        guard appState.sessions[key] != nil else { return }
        appState.activeSessionId = key
        withAnimation(NotchAnimation.open) { appState.surface = .sessionList }
    }

    // MARK: - AdeckDaemon Bot Sessions

    /// Canonical source identifier for AdeckDaemon Bot sessions surfaced in the
    /// Status Bar and Agent Status panel.
    nonisolated public static let botTaskSource = "adeck-daemon"

    private func botTaskKey(_ conversationID: String) -> String {
        "\(Self.botTaskSource):\(conversationID)"
    }

    /// Snapshot payload pushed from `AdeckDaemonStore` into `AdeckHUDManager` so
    /// Bot sessions share the exact same canonical `AppState` as Terminal agents.
    public struct BotSessionStatusInput: Sendable, Equatable {
        public let conversationID: String
        public let botID: String
        public let botName: String
        public let sessionTitle: String
        public let workspacePath: String?
        public let model: String?
        public let status: AgentStatus
        public let statusText: String?
        public let lastUserPrompt: String?
        public let lastUserPromptAt: Date?
        public let lastAssistantMessage: String?
        public let turnEndedAt: Date?
        public let lastActivity: Date
        public let interrupted: Bool

        public init(
            conversationID: String,
            botID: String,
            botName: String,
            sessionTitle: String,
            workspacePath: String? = nil,
            model: String? = nil,
            status: AgentStatus,
            statusText: String? = nil,
            lastUserPrompt: String? = nil,
            lastUserPromptAt: Date? = nil,
            lastAssistantMessage: String? = nil,
            turnEndedAt: Date? = nil,
            lastActivity: Date = Date(),
            interrupted: Bool = false
        ) {
            self.conversationID = conversationID
            self.botID = botID
            self.botName = botName
            self.sessionTitle = sessionTitle
            self.workspacePath = workspacePath
            self.model = model
            self.status = status
            self.statusText = statusText
            self.lastUserPrompt = lastUserPrompt
            self.lastUserPromptAt = lastUserPromptAt
            self.lastAssistantMessage = lastAssistantMessage
            self.turnEndedAt = turnEndedAt
            self.lastActivity = lastActivity
            self.interrupted = interrupted
        }
    }

    /// Reconciles live AdeckDaemon Bot sessions into `AppState.sessions` so the
    /// Status Bar icon, Agent Status dropdown panel, and completion/attention
    /// notifications reflect Bot activity in real time without duplicating state.
    public func syncBotSessions(_ inputs: [BotSessionStatusInput]) {
        let prefix = "\(Self.botTaskSource):"
        var activeKeys = Set<String>()
        var didChange = false

        for input in inputs {
            let trimmedID = input.conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty else { continue }
            let key = botTaskKey(trimmedID)
            activeKeys.insert(key)

            let existing = appState.sessions[key]
            var snap = existing ?? SessionSnapshot(startTime: input.lastActivity)
            snap.source = Self.botTaskSource
            snap.cwd = input.workspacePath ?? snap.cwd
            let cleanBotName = input.botName.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanTitle = input.sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let combinedTitle: String
            if !cleanBotName.isEmpty && !cleanTitle.isEmpty && cleanTitle.caseInsensitiveCompare(cleanBotName) != .orderedSame {
                combinedTitle = "\(cleanBotName) · \(cleanTitle)"
            } else if !cleanTitle.isEmpty {
                combinedTitle = cleanTitle
            } else if !cleanBotName.isEmpty {
                combinedTitle = cleanBotName
            } else {
                combinedTitle = "Bot"
            }
            snap.sessionTitle = combinedTitle
            snap.customTitleSupersedesPrompt = true
            if let model = input.model, !model.isEmpty {
                snap.model = model
            }
            let previousStatus = existing?.status
            snap.status = input.status
            snap.interrupted = input.interrupted
            snap.toolDescription = input.status == .idle ? nil : input.statusText
            if input.status != .idle {
                snap.currentTool = input.status == .waitingApproval
                    ? "Approval"
                    : (input.status == .waitingQuestion ? "Question" : nil)
                if previousStatus == nil || previousStatus == .idle {
                    snap.turnStartedAt = input.lastActivity
                }
            } else {
                snap.currentTool = nil
            }
            if let prompt = input.lastUserPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
               !prompt.isEmpty {
                let promptChanged = existing?.lastUserPrompt != prompt
                snap.lastUserPrompt = prompt
                if let promptAt = input.lastUserPromptAt {
                    snap.lastUserPromptAt = promptAt
                } else if promptChanged || snap.lastUserPromptAt == nil {
                    snap.lastUserPromptAt = input.lastActivity
                }
            } else {
                snap.lastUserPrompt = nil
                if let promptAt = input.lastUserPromptAt {
                    snap.lastUserPromptAt = promptAt
                }
            }
            if let reply = input.lastAssistantMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
               !reply.isEmpty {
                snap.lastAssistantMessage = reply
            } else {
                snap.lastAssistantMessage = nil
            }
            if input.status != .idle {
                snap.turnEndedAt = nil
            } else if !input.interrupted, let turnEndedAt = input.turnEndedAt {
                snap.turnEndedAt = turnEndedAt
            } else {
                snap.turnEndedAt = nil
            }
            snap.lastActivity = max(snap.lastActivity, input.lastActivity)

            let snapshotChanged = existing == nil
                || existing?.status != snap.status
                || existing?.cwd != snap.cwd
                || existing?.sessionTitle != snap.sessionTitle
                || existing?.toolDescription != snap.toolDescription
                || existing?.lastUserPrompt != snap.lastUserPrompt
                || existing?.lastUserPromptAt != snap.lastUserPromptAt
                || existing?.lastAssistantMessage != snap.lastAssistantMessage
                || existing?.turnEndedAt != snap.turnEndedAt
                || existing?.interrupted != snap.interrupted
                || existing?.model != snap.model
            if snapshotChanged {
                appState.sessions[key] = snap
                didChange = true
            }
        }

        for key in Array(appState.sessions.keys) where key.hasPrefix(prefix) && !activeKeys.contains(key) {
            appState.sessions.removeValue(forKey: key)
            presentedCompletionTurnBySession.removeValue(forKey: key)
            didChange = true
        }

        if didChange {
            appState.refreshDerivedState()
        }
    }
}
