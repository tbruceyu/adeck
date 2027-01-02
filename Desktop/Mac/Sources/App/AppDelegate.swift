import AppKit
import SwiftUI
import UserNotifications
import OSLog
import Sparkle
import GhosttyKit
import AdeckCore
import AdeckHUD

class AppDelegate: NSObject,
                    ObservableObject,
                    NSApplicationDelegate,
                    UNUserNotificationCenterDelegate,
                    GhosttyAppDelegate {
    // The application logger. We should probably move this at some point to a dedicated
    // class/struct but for now it lives here! 🤷‍♂️
    static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier!,
        category: String(describing: AppDelegate.self)
    )

    /// Various menu items so that we can programmatically sync the keyboard shortcut with the Ghostty config
    @IBOutlet private var menuAbout: NSMenuItem?
    @IBOutlet private var menuServices: NSMenu?
    @IBOutlet private var menuCheckForUpdates: NSMenuItem?
    @IBOutlet private var menuOpenConfig: NSMenuItem?
    @IBOutlet private var menuOpenAgentConfig: NSMenuItem?
    @IBOutlet private var menuReloadConfig: NSMenuItem?
    @IBOutlet private var menuSecureInput: NSMenuItem?
    @IBOutlet private var menuQuit: NSMenuItem?

    @IBOutlet private var menuNewWindow: NSMenuItem?
    @IBOutlet private var menuNewTab: NSMenuItem?
    @IBOutlet private var menuSplitRight: NSMenuItem?
    @IBOutlet private var menuSplitLeft: NSMenuItem?
    @IBOutlet private var menuSplitDown: NSMenuItem?
    @IBOutlet private var menuSplitUp: NSMenuItem?
    @IBOutlet private var menuClose: NSMenuItem?
    @IBOutlet private var menuCloseTab: NSMenuItem?
    @IBOutlet private var menuCloseWindow: NSMenuItem?
    @IBOutlet private var menuCloseAllWindows: NSMenuItem?

    @IBOutlet private var menuUndo: NSMenuItem?
    @IBOutlet private var menuRedo: NSMenuItem?
    @IBOutlet private var menuCopy: NSMenuItem?
    @IBOutlet private var menuCut: NSMenuItem?
    @IBOutlet private var menuPaste: NSMenuItem?
    @IBOutlet private var menuPasteSelection: NSMenuItem?
    @IBOutlet private var menuSelectAll: NSMenuItem?
    @IBOutlet private var menuFindParent: NSMenuItem?
    @IBOutlet private var menuFind: NSMenuItem?
    @IBOutlet private var menuSelectionForFind: NSMenuItem?
    @IBOutlet private var menuScrollToSelection: NSMenuItem?
    @IBOutlet private var menuFindNext: NSMenuItem?
    @IBOutlet private var menuFindPrevious: NSMenuItem?
    @IBOutlet private var menuHideFindBar: NSMenuItem?

    @IBOutlet private var menuToggleVisibility: NSMenuItem?
    @IBOutlet private var menuToggleFullScreen: NSMenuItem?
    @IBOutlet private var menuBringAllToFront: NSMenuItem?
    @IBOutlet private var menuZoomSplit: NSMenuItem?
    @IBOutlet private var menuPreviousSplit: NSMenuItem?
    @IBOutlet private var menuNextSplit: NSMenuItem?
    @IBOutlet private var menuSelectSplitAbove: NSMenuItem?
    @IBOutlet private var menuSelectSplitBelow: NSMenuItem?
    @IBOutlet private var menuSelectSplitLeft: NSMenuItem?
    @IBOutlet private var menuSelectSplitRight: NSMenuItem?
    @IBOutlet private var menuReturnToDefaultSize: NSMenuItem?
    @IBOutlet private var menuFloatOnTop: NSMenuItem?
    @IBOutlet private var menuUseAsDefault: NSMenuItem?
    @IBOutlet private var menuSetAsDefaultTerminal: NSMenuItem?

    @IBOutlet private var menuIncreaseFontSize: NSMenuItem?
    @IBOutlet private var menuDecreaseFontSize: NSMenuItem?
    @IBOutlet private var menuResetFontSize: NSMenuItem?
    @IBOutlet private var menuChangeTitle: NSMenuItem?
    @IBOutlet private var menuChangeTabTitle: NSMenuItem?
    @IBOutlet private var menuReadonly: NSMenuItem?
    @IBOutlet private var menuQuickTerminal: NSMenuItem?
    @IBOutlet private var menuTerminalInspector: NSMenuItem?
    @IBOutlet private var menuCommandPalette: NSMenuItem?

    @IBOutlet private var menuEqualizeSplits: NSMenuItem?
    @IBOutlet private var menuMoveSplitDividerUp: NSMenuItem?
    @IBOutlet private var menuMoveSplitDividerDown: NSMenuItem?
    @IBOutlet private var menuMoveSplitDividerLeft: NSMenuItem?
    @IBOutlet private var menuMoveSplitDividerRight: NSMenuItem?

    /// The dock menu
    private var dockMenu: NSMenu = NSMenu()

    /// This is only true before application has become active.
    private var applicationHasBecomeActive: Bool = false

    /// True when macOS opened the main app through its registered login item
    /// (or explicit background launch mode). That launch keeps Adeck in
    /// accessory/background mode and starts only always-on background services
    /// (AdeckDaemon, AgenticLauncher, status-bar/hooks/channels) without
    /// restoring or creating terminal windows. Opening Adeck later from the
    /// Dock, Spotlight, Finder, or status-bar menu promotes it into the
    /// foreground terminal application.
    private var launchedAsLoginItem: Bool = false

    /// True while a login-item launch is still running in background-only
    /// accessory mode (no Dock icon, no Cmd+Tab entry, no terminal session
    /// services started yet). Cleared once the user opens the terminal app.
    private(set) var isBackgroundOnlyLoginSession: Bool = false

    /// True when this process is acting solely as an in-process XCTest / Swift
    /// Testing host (`AdeckTests`). Suppresses automatic window creation,
    /// Dock activation, Notch/HUD startup, and background daemons so unit tests
    /// run silently without flashing Debug windows or stealing focus.
    let isRunningUnitTests: Bool

    @MainActor
    var shouldSkipNativeWindowRestoration: Bool {
        isRunningUnitTests
            || isBackgroundOnlyLoginSession
            || Self.isLoginItemLaunch(
                NSAppleEventManager.shared().currentAppleEvent,
                environment: ProcessInfo.processInfo.environment,
                launchAtLoginEnabled: AdeckHUDManager.shared.isLaunchAtLoginEnabled
            )
    }

    /// Detects whether this process is running as an in-process unit test host
    /// (`AdeckTests`). Out-of-process UI tests (`AdeckUITests`) launch
    /// Adeck via `XCUIApplication` without injecting XCTest into the app
    /// process, so they still boot the normal GUI.
    static func isUnitTestHost(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        hasXCTestClass: Bool = NSClassFromString("XCTestCase") != nil
    ) -> Bool {
        if let disabled = environment["ADECK_DISABLE_HEADLESS_TEST_HOST"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           disabled == "1" || disabled == "true" || disabled == "yes" {
            return false
        }
        if let configPath = environment["XCTestConfigurationFilePath"], !configPath.isEmpty {
            return true
        }
        if let bundlePath = environment["XCTestBundlePath"], !bundlePath.isEmpty {
            return true
        }
        return hasXCTestClass
    }

    /// Tracks whether terminal-session-only services (SecureInput, autosave,
    /// tab memory protection, agent hibernation) have been started.
    private var hasStartedTerminalSessionServices: Bool = false

    /// True if we restored a previous session at launch (see SessionPersistence).
    /// Used to suppress the default initial window in `applicationDidBecomeActive`,
    /// since the restored windows may not yet be registered in `NSApp.windows`
    /// when that check runs.
    private var didRestoreSession: Bool = false

    /// This is set in applicationDidFinishLaunching with the system uptime so we can determine the
    /// seconds since the process was launched.
    private var applicationLaunchTime: TimeInterval = 0

    /// Tokens invalidate deferred Enter events when an agent is interrupted,
    /// closed, or replaced before its staged remote message is submitted.
    private var pendingAgentMessageSubmissions: [String: UUID] = [:]

    /// AppKit treats positional command-line arguments as documents to open. This
    /// filter consumes the corresponding open-file events for arguments following
    /// `-e`. It is initialized lazily because most launches never open a file.
    private lazy var commandLineOpenFileFilter = CommandLineOpenFileFilter(
        arguments: CommandLine.arguments,
        workingDirectory: FileManager.default.currentDirectoryPath,
        fileExists: { FileManager.default.fileExists(atPath: $0) }
    )

    /// This is the current configuration from the Ghostty configuration that we need.
    private var derivedConfig: DerivedConfig = DerivedConfig()

    /// The ghostty global state. Only one per process.
    let ghostty: Ghostty.App

    /// The global undo manager for app-level state such as window restoration.
    lazy var undoManager = ExpiringUndoManager()

    /// Manages updates
    let updateController = UpdateController()
    var updateViewModel: UpdateViewModel {
        updateController.viewModel
    }

    /// The elapsed time since the process was started
    var timeSinceLaunch: TimeInterval {
        return ProcessInfo.processInfo.systemUptime - applicationLaunchTime
    }

    /// Tracks the windows that we hid for toggleVisibility.
    private(set) var hiddenState: ToggleVisibilityState?

    /// The observer for the app appearance.
    private var appearanceObserver: NSKeyValueObservation?

    /// Signals
    private var signals: [DispatchSourceSignal] = []

    @MainActor private lazy var menuShortcutManager = Ghostty.MenuShortcutManager()

    /// Whether the Edit menu currently carries the standard text-editing shortcuts because
    /// a native text input (e.g. the search/find field) is the window's first responder.
    private var textInputEditingActive = false

    override init() {
        let runningTests = Self.isUnitTestHost()
        self.isRunningUnitTests = runningTests

        // Migrate/import a legacy config into our own config.adeck before the
        // core loads any configuration below (skipped in unit test host mode).
        if !runningTests {
            ConfigMigration.runIfNeeded()
        }
#if DEBUG
        ghostty = Ghostty.App(configPath: ProcessInfo.processInfo.environment["GHOSTTY_CONFIG_PATH"])
#else
        ghostty = Ghostty.App()
#endif
        super.init()

        ghostty.delegate = self
    }

    // MARK: - NSApplicationDelegate

    func applicationWillFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if
            let suite = UserDefaults.ghosttySuite,
            let clear = ProcessInfo.processInfo.environment["GHOSTTY_CLEAR_USER_DEFAULTS"],
            (clear as NSString).boolValue {
            UserDefaults.ghostty.removePersistentDomain(forName: suite)
        }
        #endif
        UserDefaults.ghostty.register(defaults: [
            // Disable the automatic full screen menu item because we handle
            // it manually.
            "NSFullScreenMenuItemEverywhere": false,

            // On macOS 26 RC1, the autofill heuristic controller causes unusable levels
            // of slowdowns and CPU usage in the terminal window under certain [unknown]
            // conditions. We don't know exactly why/how. This disables the full heuristic
            // controller.
            //
            // Practically, this means things like SMS autofill don't work, but that is
            // a desirable behavior to NOT have happen for a terminal, so this is a win.
            // Manual autofill via the `Edit => AutoFill` menu item still work as expected.
            "NSAutoFillHeuristicControllerEnabled": false,
        ])

        // AppKit does not deliver the initial `kAEOpenApplication` Apple Event
        // until after `applicationWillFinishLaunching` returns, so login-item
        // detection and session restoration are performed in
        // `applicationDidFinishLaunching`.
        if IsolatedPreviewHost.isPreviewInstance {
            didRestoreSession = true
            return
        }

        if isRunningUnitTests {
            NSApp.setActivationPolicy(.accessory)
            didRestoreSession = true
            applicationHasBecomeActive = true
            return
        }
    }

    static func isLoginItemLaunch(
        _ event: NSAppleEventDescriptor?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        launchAtLoginEnabled: @autoclosure () -> Bool = false,
        hasPlannedRelaunchHandover: Bool = false
    ) -> Bool {
        if let raw = environment["ADECK_LAUNCH_BACKGROUND"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           raw == "1" || raw == "true" || raw == "yes" {
            return true
        }

        // Planned in-app relaunches (Sparkle update, local release upgrade,
        // language change) must always restore the foreground terminal app.
        if hasPlannedRelaunchHandover {
            return false
        }

        guard let event,
              event.eventClass == kCoreEventClass,
              event.eventID == kAEOpenApplication else { return false }

        if event.paramDescriptor(forKeyword: keyAELaunchedAsLogInItem) != nil
            || event.attributeDescriptor(forKeyword: keyAELaunchedAsLogInItem) != nil
            || event.paramDescriptor(forKeyword: keyAELaunchedAsServiceItem) != nil
            || event.attributeDescriptor(forKeyword: keyAELaunchedAsServiceItem) != nil {
            return true
        }

        // Some LaunchServices versions encode the launch reason as the open-
        // application event's enum payload instead of as a dedicated parameter.
        if let propCode = event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue,
           propCode == OSType(keyAELaunchedAsLogInItem)
            || propCode == OSType(keyAELaunchedAsServiceItem) {
            return true
        }

        // When macOS automatically relaunches Adeck at login via session
        // restore ("Reopen windows when logging back in") while Launch at Login
        // is enabled, start quietly in background mode instead of opening the
        // full terminal app on boot.
        if (event.paramDescriptor(forKeyword: keyAERestoreAppState)?.enumCodeValue == OSType(kAEYes)
                || event.attributeDescriptor(forKeyword: keyAERestoreAppState)?.enumCodeValue == OSType(kAEYes)),
           launchAtLoginEnabled() {
            return true
        }

        return false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // System settings overrides
        UserDefaults.ghostty.register(defaults: [
            // Disable this so that repeated key events make it through to our terminal views.
            "ApplePressAndHoldEnabled": false,
        ])

        // Store our start time
        applicationLaunchTime = ProcessInfo.processInfo.systemUptime

        if IsolatedPreviewHost.isPreviewInstance {
            localizeMainMenu()
            IsolatedPreviewHost.startHost()
            return
        }

        if isRunningUnitTests {
            NSApp.setActivationPolicy(.accessory)
            didRestoreSession = true
            applicationHasBecomeActive = true
            derivedConfig = DerivedConfig(ghostty.config)
            // Keep core in-process notification observers wired for unit tests
            // that explicitly exercise window/tab/config notifications without
            // spawning default windows, Dock icons, Notch, or background daemons.
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(ghosttyConfigDidChange(_:)),
                name: .ghosttyConfigDidChange,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(ghosttyNewWindow(_:)),
                name: Ghostty.Notification.ghosttyNewWindow,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(ghosttyNewTab(_:)),
                name: Ghostty.Notification.ghosttyNewTab,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(onPresentPreferredTerminal(_:)),
                name: Notification.Name("dev.adeck.mac.presentPreferredTerminal"),
                object: nil
            )
            return
        }

        _ = RecoveryCrashLoopGuard.shared.beginLaunch()
        registerDeskCoreBackends()
        startRemoteSSHChannelBroker()
        let launchHandover = UpdateHandoverCoordinator.shared.consumeRelaunchMetadata()
        let forceRestoreForUpdate = launchHandover?.forceRestoreOnNextLaunch == true
        let allowAutoResumeAgents = launchHandover?.reason.isUpgradeRelaunch == true

        let launchEvent = NSAppleEventManager.shared().currentAppleEvent
        launchedAsLoginItem = TerminalController.all.isEmpty && Self.isLoginItemLaunch(
            launchEvent,
            environment: ProcessInfo.processInfo.environment,
            launchAtLoginEnabled: AdeckHUDManager.shared.isLaunchAtLoginEnabled,
            hasPlannedRelaunchHandover: forceRestoreForUpdate
        )
        isBackgroundOnlyLoginSession = launchedAsLoginItem

        let buildInfo = AppBuildInfo.current
        AppDelegate.logger.info(
            "Launch mode resolved: version=\(buildInfo.shortVersion ?? "unknown", privacy: .public) build=\(buildInfo.build ?? "unknown", privacy: .public) commit=\(buildInfo.commit ?? "unknown", privacy: .public) uuid=\(AppBuildInfo.mainExecutableUUID() ?? "unknown", privacy: .public) backgroundLogin=\(self.isBackgroundOnlyLoginSession, privacy: .public) forceRestore=\(forceRestoreForUpdate, privacy: .public) launchSource=\(String(describing: Ghostty.launchSource), privacy: .public) appleEvent=\(launchEvent?.description ?? "nil", privacy: .public)"
        )

        if isBackgroundOnlyLoginSession {
            // Stay in accessory mode (no Dock icon, no Cmd+Tab entry, no menu
            // bar takeover). Treat the login launch as the initial activation
            // so opening Settings or QuickPalette does not spawn a terminal
            // window; clicking Adeck in Dock/Spotlight/Finder is handled by
            // `applicationShouldHandleReopen`.
            NSApp.setActivationPolicy(.accessory)
            applicationHasBecomeActive = true
        }

        // Run outside this process so a main-thread stall can still be sampled
        // before the user or the system force-quits Adeck. Reports remain
        // local under ~/Library/Logs/Adeck/Hangs.
        HangDiagnostics.shared.start()
        MemoryPressureMonitor.shared.start()

        // Initial config loading (respects `isBackgroundOnlyLoginSession` for
        // activation policy, auto-update checks, and config error presentation).
        localizeMainMenu()
        ghosttyConfigDidChange(config: ghostty.config)

        RemoteAccessController.shared.start()
        AdeckHUDManager.shared.configureRemoteAccess { integration in
            RemoteAccessController.shared.configureSettings(integration)
        }
        RemoteAccessController.shared.configureAgentControl()
        if ghostty.config.agentAPI {
            AgentControlServer.shared.start()
        }
        // Always start the AdeckDaemon core engine and unified Remote SSH/Hook
        // bridge regardless of whether the experimental AdeckDaemon UI surface is
        // enabled. The core daemon serves both unified local/remote status
        // tracking and AdeckDaemon orchestration when the upper layer is enabled.
        AdeckDaemonRemoteBridge.shared.start()

        // Start our update checker (automatic background prompts remain paused
        // while running in background-only login mode).
        updateController.startUpdater(deferAutomaticChecks: isBackgroundOnlyLoginSession)

        // Start the agent dynamic island: hook installation + notch panel.
        AdeckHUDManager.shared.configureTerminalSettings(
            configPathProvider: { [weak self] in
                self?.terminalSettingsConfigPath()
            },
            reloadConfig: { [weak self] in
                self?.ghostty.reloadConfig()
            }
        )
        AdeckHUDManager.shared.configureChannels { [weak self] integration in
            integration.terminalIdentities = { [weak self] in
                guard self != nil else { return [] }
                let surfaces = BaseTerminalController.allLive.flatMap(\.allManagedSurfaces)
                let groupIDs = Set(surfaces.compactMap { $0.surfaceModel?.foregroundPID })
                let processGroups = Ghostty.Surface.processIdentitiesByGroup(groupIDs)
                return surfaces.compactMap { surface in
                    guard let model = surface.surfaceModel,
                          let pid = model.foregroundPID,
                          let rawSurface = surface.surface else { return nil }
                    let processes = (processGroups[pid] ?? []).map { process in
                        ChannelProcessIdentity(
                            pid: process.pid, executablePath: process.executablePath,
                            arguments: process.arguments)
                    }
                    let leader = processes.first { $0.pid == pid }
                    let isRemoteSSH: Bool
                    let remoteHost: String?
                    let effectiveCwd: String?
                    if case .remote(let endpoint) = surface.sshConnectionState {
                        isRemoteSSH = true
                        remoteHost = surface.remoteHostName ?? endpoint.groupLabel
                        effectiveCwd = surface.currentRemoteWorkingDirectory() ?? surface.effectivePwd
                    } else {
                        isRemoteSSH = false
                        remoteHost = nil
                        effectiveCwd = surface.effectivePwd
                    }
                    return ChannelTerminalIdentity(
                        surfaceID: surface.id.uuidString,
                        coreSurfaceID: String(ghostty_surface_id(rawSurface)),
                        foregroundPID: pid, executablePath: model.foregroundExecutablePath,
                        arguments: leader?.arguments ?? [], processes: processes,
                        title: surface.title, cwd: effectiveCwd,
                        isRemoteSSH: isRemoteSSH, remoteHost: remoteHost)
                }
            }
            integration.sendAgentMessage = { [weak self] surfaceID, expectedPID, agentPID, text in
                guard let self else { return false }
                return self.deliverChannelAgentMessage(
                    surfaceID: surfaceID,
                    expectedPID: expectedPID,
                    agentPID: agentPID,
                    text: text,
                    submitKey: .enter
                )
            }
            integration.deliverAgentMessage = { [weak self] surfaceID, expectedPID, agentPID, text, submitKey in
                guard let self else { return false }
                return self.deliverChannelAgentMessage(
                    surfaceID: surfaceID,
                    expectedPID: expectedPID,
                    agentPID: agentPID,
                    text: text,
                    submitKey: submitKey
                )
            }
            integration.readAgentScreen = { [weak self] surfaceID, expectedPID, agentPID in
                guard let self,
                      Self.channelAgentIsCurrent(
                          processGroupID: expectedPID, agentPID: agentPID),
                      let object = self.dispatchChannelCapabilityObject(
                          "read_agent_screen",
                          parameters: ["surface_id": surfaceID,
                                       "expected_foreground_pid": expectedPID]),
                      object["ok"] as? Bool == true else { return nil }
                return object["text"] as? String
            }
            integration.sendAgentKeys = { [weak self] surfaceID, expectedPID, agentPID, keys in
                guard let self,
                      Self.channelAgentIsCurrent(
                          processGroupID: expectedPID, agentPID: agentPID) else { return false }
                return self.dispatchChannelCapability(
                    "send_agent_keys",
                    parameters: ["surface_id": surfaceID,
                                 "expected_foreground_pid": expectedPID,
                                 "text": keys])
            }
            integration.interruptAgent = { [weak self] surfaceID, expectedPID, agentPID in
                guard let self,
                      Self.channelAgentIsCurrent(
                          processGroupID: expectedPID, agentPID: agentPID) else { return false }
                self.pendingAgentMessageSubmissions.removeValue(forKey: surfaceID)
                // Send Escape (never raw Ctrl-C) so interactive CLI Agents such
                // as Antigravity, Claude Code, Codex, Cursor, Gemini, OpenCode,
                // and TraeCLI cancel the active turn/prompt without exiting the CLI.
                if let view = BaseTerminalController.allLive
                    .flatMap(\.allManagedSurfaces)
                    .first(where: { surface in
                        guard let rawSurface = surface.surface else { return false }
                        return String(ghostty_surface_id(rawSurface)) == surfaceID
                    }),
                   let model = view.surfaceModel {
                    model.sendKeyEvent(.init(key: .escape))
                    AdeckHUDManager.shared.noteSurfaceInterruptKey(
                        surfaceId: view.id.uuidString,
                        kind: .escape,
                        isAtIdlePrompt: { [weak view] in
                            view?.surfaceModel?.isAtEmptyPrompt == true
                        }
                    )
                    return true
                }
                return self.dispatchChannelCapability(
                    "send_agent_keys",
                    parameters: ["surface_id": surfaceID,
                                 "expected_foreground_pid": expectedPID,
                                 "text": "\u{1B}"])
            }
            integration.switchPermissionMode = { [weak self, weak integration] surfaceID, expectedPID, agentPID, agentSource, sessionID, rawMode in
                guard let self,
                      Self.channelAgentIsCurrent(
                          processGroupID: expectedPID, agentPID: agentPID),
                      let view = BaseTerminalController.allLive
                          .flatMap(\.allManagedSurfaces)
                          .first(where: { surface in
                              guard let rawSurface = surface.surface else { return false }
                              return String(ghostty_surface_id(rawSurface)) == surfaceID
                          }),
                      let model = view.surfaceModel
                else { return false }

                let caps = AgentComposerCapabilities.forAgent(agentSource)
                if rawMode == "cycle" {
                    guard case .shiftTabCycle = caps.modeSwitching else { return false }
                    model.sendKeyEvent(.init(key: .tab, mods: .shift))
                    return true
                }
                guard let target = AgentLivePermissionMode(rawModeValue: rawMode) else {
                    return false
                }

                switch caps.modeSwitching {
                case .unsupported:
                    return false

                case .traecliDirectPermissions:
                    let command: String? = target == .plan
                        ? "/plan"
                        : target.traecliPermissionsArgument.map { "/permissions \($0)" }
                    guard let command else { return false }
                    let sent = integration?.sendAgentMessage?(surfaceID, expectedPID, agentPID, command) == true
                    if sent {
                        AgentSessionLaunchProfileStore.shared.updatePermissionMode(
                            target.rawValue,
                            agentID: AgentLiveModelCatalogLoader.normalizedID(agentSource),
                            sessionID: sessionID
                        )
                    }
                    return sent

                case .codexPlanAndPermissions:
                    let command = target == .plan ? "/plan" : "/permissions"
                    let sent = integration?.sendAgentMessage?(surfaceID, expectedPID, agentPID, command) == true
                    if sent && target == .plan {
                        AgentSessionLaunchProfileStore.shared.updatePermissionMode(
                            target.rawValue,
                            agentID: AgentLiveModelCatalogLoader.normalizedID(agentSource),
                            sessionID: sessionID
                        )
                    }
                    return sent

                case let .shiftTabCycle(_, planSlashFallback):
                    let normalizedAgentID = AgentLiveModelCatalogLoader.normalizedID(agentSource)
                    Task { @MainActor [weak self, weak view] in
                        guard let self, let view else { return }
                        let initialViewport = view.visibleContentsSnapshot()
                        let initialDetected = initialViewport.flatMap(AgentLivePermissionMode.detectFromViewport)
                        if initialDetected == target {
                            AgentSessionLaunchProfileStore.shared.updatePermissionMode(
                                target.rawValue,
                                agentID: normalizedAgentID,
                                sessionID: sessionID
                            )
                            return
                        }

                        var reached = false
                        for step in 0..<5 {
                            guard Self.channelAgentIsCurrent(
                                processGroupID: expectedPID, agentPID: agentPID),
                                  let currentModel = view.surfaceModel else { return }
                            currentModel.sendKeyEvent(.init(key: .tab, mods: .shift))
                            try? await Task.sleep(for: .milliseconds(115))
                            guard Self.channelAgentIsCurrent(
                                processGroupID: expectedPID, agentPID: agentPID) else { return }
                            if let viewport = view.visibleContentsSnapshot(),
                               let detected = AgentLivePermissionMode.detectFromViewport(viewport) {
                                if detected == target {
                                    reached = true
                                    break
                                }
                                if step >= 1, let initialDetected, detected == initialDetected {
                                    break
                                }
                            }
                        }

                        if reached {
                            AgentSessionLaunchProfileStore.shared.updatePermissionMode(
                                target.rawValue,
                                agentID: normalizedAgentID,
                                sessionID: sessionID
                            )
                        } else if target == .plan, planSlashFallback {
                            _ = self.dispatchChannelCapability(
                                "paste_agent_message",
                                parameters: ["surface_id": surfaceID,
                                             "expected_foreground_pid": expectedPID,
                                             "text": "/plan"])
                            try? await Task.sleep(for: .milliseconds(350))
                            _ = self.dispatchChannelCapability(
                                "submit_agent_message",
                                parameters: ["surface_id": surfaceID,
                                             "expected_foreground_pid": expectedPID])
                            AgentSessionLaunchProfileStore.shared.updatePermissionMode(
                                target.rawValue,
                                agentID: normalizedAgentID,
                                sessionID: sessionID
                            )
                        }
                    }
                    return true
                }
            }
            integration.answerTerminalQuestion = { surfaceID, expectedPID, agentPID, agentSource, sessionID, answers in
                guard Self.channelAgentIsCurrent(
                    processGroupID: expectedPID,
                    agentPID: agentPID
                ) else { return false }
                return AgentSessionActions.submitTerminalQuestionAnswers(
                    answers,
                    agentID: AgentLiveModelCatalogLoader.normalizedID(agentSource),
                    sessionID: sessionID,
                    liveSurfaceID: surfaceID
                )
            }
            integration.answerTerminalQuestionDetailed = { surfaceID, expectedPID, agentPID, agentSource, sessionID, answers in
                guard Self.channelAgentIsCurrent(
                    processGroupID: expectedPID,
                    agentPID: agentPID
                ) else { return .rejected(code: "agent_target_changed") }
                return AgentSessionActions.submitTerminalQuestionAnswersDetailed(
                    answers,
                    agentID: AgentLiveModelCatalogLoader.normalizedID(agentSource),
                    sessionID: sessionID,
                    liveSurfaceID: surfaceID
                )
            }
            integration.closeAgent = { [weak self] surfaceID, expectedPID, agentPID in
                guard let self,
                      Self.channelAgentIsCurrent(
                          processGroupID: expectedPID, agentPID: agentPID),
                      let view = BaseTerminalController.allLive
                          .flatMap(\.allManagedSurfaces)
                          .first(where: { surface in
                              guard let rawSurface = surface.surface else { return false }
                              return String(ghostty_surface_id(rawSurface)) == surfaceID
                          }),
                      let controller = BaseTerminalController.controller(owning: view)
                else { return false }
                self.pendingAgentMessageSubmissions.removeValue(forKey: surfaceID)
                controller.closeSurface(view, withConfirmation: false)
                return true
            }
            integration.onConversationReset = { surfaceID in
                for view in BaseTerminalController.allLive.flatMap(\.allManagedSurfaces) {
                    if view.id.uuidString.caseInsensitiveCompare(surfaceID) == .orderedSame {
                        view.clearResumedAgentSession()
                    }
                }
            }
            integration.availableAgents = {
                ALAgentCatalog.installed().map { agent in
                    let slashCommands = AgentComposerSlashCommand.defaults(for: agent.id).map {
                        ChannelAgentSlashCommandOption(
                            name: $0.name,
                            description: $0.description,
                            insertsSpace: $0.insertsSpace
                        )
                    }
                    return ChannelAgentOption(
                        id: agent.id,
                        displayName: agent.displayName,
                        models: agent.models.map { ChannelAgentModelOption(id: $0.id, displayName: $0.displayName) },
                        slashCommands: slashCommands
                    )
                }
            }
            integration.availableDirectories = {
                Array(Set(BaseTerminalController.allLive.flatMap { controller in
                    controller.allManagedSurfaces.compactMap { $0.effectivePwd }
                })).sorted()
            }
            integration.launchAgent = { [weak self] request in
                try? self?.launchChannelAgentDetailed(request).get()
            }
            integration.launchAgentDetailed = { [weak self] request in
                guard let self else {
                    return .failure(ChannelAgentLaunchError(code: "app_unavailable", detail: "AppDelegate unavailable"))
                }
                return self.launchChannelAgentDetailed(request)
            }
        }
        AdeckHUDManager.shared.configureAdeckDaemonSettingsView {
            AnyView(AdeckDaemonSettingsView())
        }
        AdeckHUDManager.shared.configureScheduledTasksActions(
            openInSettings: {
                AdeckDaemonHubStatus.shared.openSettings(tab: .schedules)
            },
            openInBotsWindow: { [weak self] in
                self?.showScheduledTasks(nil)
            }
        )
        CloudExtensionBootstrap.registerIfAvailable()
        AdeckDaemonSettings.shared.registerInSettingsRegistry()
        AdeckHUDManager.shared.start()
        GlobalStatusStore.shared.start()
        if ExperimentalFeaturesSettings.shared.adeckDaemonEnabled {
            AdeckDaemonStore.shared.acquireEventStream(token: "app-hud-status-sync")
            AdeckDaemonStore.shared.preloadLocalSessionsIfNeeded()
        }
        if CloudExtensionRegistry.shared.isCloudAvailable {
            Task { @MainActor in
                await PersonalAIVaultService.shared.reconcileExperimentalGateWithDaemon()
            }
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onExperimentalFeaturesDidChange(_:)),
            name: ExperimentalFeaturesSettings.didChangeNotification,
            object: nil
        )

        // Start AgenticLauncher: Spotlight-style floating panel (app search,
        // clipboard history, snippets, AI). Triggered by
        // Notification.Name.agenticLauncherToggle.
        ALManager.shared.start(
            ghostty: ghostty,
            checkHotkeyConflict: !isBackgroundOnlyLoginSession
        )
        // AdeckHUD About (and other overlays) forward here so Sparkle runs
        // through Adeck's single UpdateController — not a second updater.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onCheckForUpdatesNotification(_:)),
            name: .checkForUpdates,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onUpgradeToOfficialEditionNotification(_:)),
            name: .upgradeToOfficialEdition,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onRelaunchForLanguageChange(_:)),
            name: AdeckAppLanguage.relaunchRequestedNotification,
            object: nil
        )
        // AdeckHUD Agent Status / island session cards: jump to the Adeck
        // terminal surface hosting that session (surface UUID → TTY → CLI PID).
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onFocusTerminalSurface(_:)),
            name: Notification.Name("dev.adeck.mac.focusTerminalSurface"),
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onPresentPreferredTerminal(_:)),
            name: Notification.Name("dev.adeck.mac.presentPreferredTerminal"),
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onOpenAdeckDaemonBotSession(_:)),
            name: Notification.Name("dev.adeck.mac.adeckDaemon.openSession"),
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onShowTokenUsage(_:)),
            name: Notification.Name("dev.adeck.mac.showTokenUsage"),
            object: nil
        )
        // When a terminal surface is torn down, drop any agent session bound to
        // it so the Agent Status panel doesn't keep showing closed panes.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onSurfaceDidDealloc(_:)),
            name: .ghosttySurfaceDidDealloc,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onSurfaceWorkingDirectory(_:)),
            name: .ghosttySurfaceWorkingDirectory,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onOpenRemoteSessionTerminal(_:)),
            name: AdeckHUDManager.openRemoteSessionTerminalNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onOpenFileURLFromAgentStatus(_:)),
            name: AdeckHUDManager.openFileURLNotification,
            object: nil
        )

        // Start lazily initialized core services once even when no terminal
        // window exists to generate a wakeup. Agent Control then runs entirely
        // through its Unix-domain socket and app mailbox.
        ghostty.appTick()

        // Core services (AdeckHUD, channels, RemoteAccess, updater) are now
        // online: release terminal auto-resume schedulers.
        AppLaunchReadinessGate.shared.markServicesReady()
        RecoveryCrashLoopGuard.shared.scheduleStabilityClear()

        if !isBackgroundOnlyLoginSession {
            startForegroundTerminalServicesIfNeeded()

            // Restore the previous session ourselves. macOS's native window state
            // restoration can be disabled system-wide (e.g. on MDM-managed machines
            // where AppKit encodes restorable state but never persists it), so we
            // can't rely on it.
            if forceRestoreForUpdate || isSessionRestoreEnabled,
               TerminalController.all.isEmpty {
                didRestoreSession = SessionPersistence.restore(
                    ghostty,
                    allowAutoResumeAgents: allowAutoResumeAgents
                )
            }
        }

        // Register our service provider. This must happen after everything is initialized.
        NSApp.servicesProvider = ServiceProvider()

        // This registers the Ghostty => Services menu to exist.
        NSApp.servicesMenu = menuServices

        // Setup a local event monitor for app-level keyboard shortcuts. See
        // localEventHandler for more info why.
        _ = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown],
            handler: localEventHandler)

        // Notifications
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(quickTerminalDidChangeVisibility),
            name: .launcherTerminalDidChangeVisibility,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(ghosttyConfigDidChange(_:)),
            name: .ghosttyConfigDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(keyboardSelectionDidChange(_:)),
            name: NSTextInputContext.keyboardSelectionDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(ghosttyBellDidRing(_:)),
            name: .ghosttyBellDidRing,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(terminalWindowHasBell(_:)),
            name: .terminalWindowBellDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(ghosttyNewWindow(_:)),
            name: Ghostty.Notification.ghosttyNewWindow,
            object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(ghosttyNewTab(_:)),
            name: Ghostty.Notification.ghosttyNewTab,
            object: nil)
        // (Surface-dealloc → Agent Status cleanup is registered above as
        // onSurfaceDidDealloc / .ghosttySurfaceDidDealloc.)

        // Configure user notifications
        let showAction = UNNotificationAction(
            identifier: Ghostty.userNotificationActionShow,
            title: String(localized: "Show"))
        let approveAction = UNNotificationAction(
            identifier: Ghostty.userNotificationActionApprove,
            title: String(localized: "Approve"))
        let rejectAction = UNNotificationAction(
            identifier: Ghostty.userNotificationActionReject,
            title: String(localized: "Reject"),
            options: [.destructive])

        let center = UNUserNotificationCenter.current()

        center.setNotificationCategories([
            // Default category: non-agent notifications and "completed"/"error"
            // agent events. Just a "Show" action to focus the session.
            UNNotificationCategory(
                identifier: Ghostty.userNotificationCategory,
                actions: [showAction],
                intentIdentifiers: [],
                options: [.customDismissAction]
            ),
            // Confirmation category: agent events that need user input. Adds
            // Approve/Reject quick actions so the user can respond without
            // switching to the terminal.
            UNNotificationCategory(
                identifier: Ghostty.userNotificationCategoryConfirm,
                actions: [approveAction, rejectAction, showAction],
                intentIdentifiers: [],
                options: [.customDismissAction]
            ),
            // Agent-completion category: posted by AdeckHUD's
            // AgentCompletionNotifier when a tracked session finishes a turn.
            // A single "Show" action (and default click) jumps to that
            // session's terminal.
            UNNotificationCategory(
                identifier: AdeckHUDManager.completionNotificationCategory,
                actions: [showAction],
                intentIdentifiers: [],
                options: [.customDismissAction]
            )
        ])
        center.delegate = self

        // Observe our appearance so we can report the correct value to libghostty.
        self.appearanceObserver = NSApplication.shared.observe(
            \.effectiveAppearance,
             options: [.new, .initial]
        ) { _, change in
            guard let appearance = change.newValue else { return }
            guard let app = self.ghostty.app else { return }
            let scheme: ghostty_color_scheme_e
            if appearance.isDark {
                scheme = GHOSTTY_COLOR_SCHEME_DARK
            } else {
                scheme = GHOSTTY_COLOR_SCHEME_LIGHT
            }

            ghostty_app_set_color_scheme(app, scheme)
        }

        // Setup our menu
        setupMenuImages()

        // Setup signal handlers
        setupSignals()

        switch Ghostty.launchSource {
        case .app:
            if !isBackgroundOnlyLoginSession {
                // Info.plist sets LSUIElement=true so login launches never bounce
                // the Dock icon; normal user launches explicitly open the initial
                // terminal window (unless a session/file already opened) and
                // activate the regular application.
                if !applicationHasBecomeActive {
                    applicationHasBecomeActive = true
                    if TerminalController.all.isEmpty && derivedConfig.initialWindow && !didRestoreSession {
                        undoManager.disableUndoRegistration()
                        _ = TerminalController.newWindow(ghostty)
                        undoManager.enableUndoRegistration()
                    }
                }
                if ghostty.config.macosHidden == .never {
                    DispatchQueue.main.async {
                        NSApp.activate(ignoringOtherApps: true)
                    }
                }
            }

        case .zig_run, .cli:
            guard !isBackgroundOnlyLoginSession else { break }

            // Part of launch services (clicking an app, using `open`, etc.) activates
            // the application and brings it to the front. When using the CLI we don't
            // get this behavior, so we have to do it manually.

            // This never gets called until we click the dock icon. This forces it
            // activate immediately.
            applicationDidBecomeActive(.init(name: NSApplication.didBecomeActiveNotification))

            // We run in the background, this forces us to the front.
            DispatchQueue.main.async {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
                NSApp.unhide(nil)
                NSApp.arrangeInFront(nil)
            }
        }
    }

    /// Starts subsystems that only apply once the foreground terminal app is
    /// opened (skipped during silent login-item background launches).
    @MainActor
    private func startForegroundTerminalServicesIfNeeded() {
        guard !hasStartedTerminalSessionServices else { return }
        hasStartedTerminalSessionServices = true

        // Check if secure input was enabled when we last quit.
        if UserDefaults.ghostty.bool(forKey: "SecureInput") != SecureInput.shared.enabled {
            toggleSecureInput(self)
        }

        AgentHibernationController.shared.start()

        // Start the periodic session autosave so terminal sessions survive a
        // force-quit or crash (which bypasses applicationWillTerminate).
        SessionPersistence.startAutosave(configProvider: { [weak self] in
            guard let self else { return "never" }
            guard self.ghostty.config.sessionRestore else { return "never" }
            return self.ghostty.config.windowSaveState
        })

        // Start the cross-platform floating guidance bubble coordinator once
        // foreground terminal mode is active (skipped in silent login-item
        // background launches and unit-test hosts).
        FloatingBubbleCoordinator.shared.start()
    }

    /// Whether app-managed session restoration is enabled by the current
    /// Ghostty configuration.
    private var isSessionRestoreEnabled: Bool {
        ghostty.config.windowSaveState != "never" && ghostty.config.sessionRestore
    }

    /// Promotes a silent login-item launch into the foreground terminal app
    /// and restores the persisted terminal session when no terminal windows are
    /// open, falling back to creating a fresh window only if no saved session
    /// can be restored.
    ///
    /// Returns `true` when session restoration was initiated or is already
    /// pending, and `false` when a new window was created or terminal windows
    /// already existed.
    @MainActor
    @discardableResult
    func restorePersistedSessionOrCreateWindow(
        allowAutoResumeAgents: Bool = false
    ) -> Bool {
        promoteFromBackgroundLoginModeIfNeeded(activate: true)
        guard TerminalController.all.isEmpty, !SessionPersistence.hasPendingRestore else {
            return SessionPersistence.hasPendingRestore
        }
        if isSessionRestoreEnabled,
           SessionPersistence.restore(
               ghostty,
               allowAutoResumeAgents: allowAutoResumeAgents
           ) {
            didRestoreSession = true
            return true
        }
        _ = TerminalController.newWindow(ghostty)
        return false
    }

    #if DEBUG
    @MainActor
    func setBackgroundOnlyLoginSessionForTesting(_ enabled: Bool) {
        isBackgroundOnlyLoginSession = enabled
    }
    #endif

    /// Transitions a silent login-item background session into the full
    /// foreground terminal application (Dock icon, Cmd+Tab, menu bar, and
    /// deferred terminal-session services). Idempotent once promoted.
    @MainActor
    func promoteFromBackgroundLoginModeIfNeeded(activate: Bool = true) {
        guard !IsolatedPreviewHost.isPreviewInstance else { return }
        let wasBackgroundOnly = isBackgroundOnlyLoginSession
        if wasBackgroundOnly {
            isBackgroundOnlyLoginSession = false
            AppDelegate.logger.info("Promoting background login session to foreground terminal mode")
        }
        // In unit tests, keep state transitions testable while never promoting
        // the test host into a regular Dock app or stealing focus.
        guard !isRunningUnitTests else { return }

        startForegroundTerminalServicesIfNeeded()

        if wasBackgroundOnly {
            syncActivationPolicy(for: ghostty.config)
            syncAutoUpdate(for: ghostty.config)
            presentConfigErrorsIfNeeded(for: ghostty.config)
            ALManager.shared.runDeferredHotkeyConflictCheckIfNeeded()
        }

        if activate && ghostty.config.macosHidden == .never {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func syncActivationPolicy(for config: Ghostty.Config) {
        if isBackgroundOnlyLoginSession || isRunningUnitTests {
            NSApp.setActivationPolicy(.accessory)
            return
        }
        switch config.macosHidden {
        case .never:
            NSApp.setActivationPolicy(.regular)

        case .always:
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private func syncAutoUpdate(for config: Ghostty.Config) {
        guard !updateController.isHomebrewInstall, !isRunningUnitTests else { return }
        if isBackgroundOnlyLoginSession {
            updateController.updater.automaticallyChecksForUpdates = false
            updateController.updater.automaticallyDownloadsUpdates = false
            return
        }
        let autoUpdate = config.autoUpdate ?? .check
        updateController.updater.automaticallyChecksForUpdates =
            autoUpdate == .check || autoUpdate == .download
        updateController.updater.automaticallyDownloadsUpdates =
            autoUpdate == .download
    }

    private func presentConfigErrorsIfNeeded(for config: Ghostty.Config) {
        let c = ConfigurationErrorsController.sharedInstance
        c.errors = config.errors
        guard !isBackgroundOnlyLoginSession, !isRunningUnitTests, c.errors.count > 0 else { return }
        if c.window == nil || !c.window!.isVisible {
            c.showWindow(self)
        }
    }

    func applicationDidHide(_ notification: Notification) {
        // Keep track of our hidden state to restore properly
        self.hiddenState = .init()

        guard !isBackgroundOnlyLoginSession, !isRunningUnitTests else { return }

        // The app is going to the background — a good checkpoint to persist
        // the current session so it survives a force-quit while hidden.
        SessionPersistence.scheduleSave(configProvider: { [weak self] in
            guard let self else { return "never" }
            guard self.ghostty.config.sessionRestore else { return "never" }
            return self.ghostty.config.windowSaveState
        })
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // If we're back manually then clear the hidden state because macOS handles it.
        self.hiddenState = nil

        if IsolatedPreviewHost.isPreviewInstance || isRunningUnitTests {
            applicationHasBecomeActive = true
            return
        }

        // First launch stuff
        if !applicationHasBecomeActive {
            applicationHasBecomeActive = true

            // Let's launch our first window. We only do this if we have no other windows. It
            // is possible to have other windows in a few scenarios:
            //   - if we're opening a URL since `application(_:openFile:)` is called before this.
            //   - if we're restoring from persisted state
            if !isBackgroundOnlyLoginSession && TerminalController.all.isEmpty && derivedConfig.initialWindow && !didRestoreSession {
                undoManager.disableUndoRegistration()
                _ = TerminalController.newWindow(ghostty)
                undoManager.enableUndoRegistration()
            }
        }

        // Re-sync active window focus and synchronously clear any unseen tab
        // alerts that arrived while Adeck was in the background (`didResignActive`
        // cleared `AdeckHUDManager`'s active surface tracking).
        if let keyWindow = NSApp.keyWindow,
           let controller = keyWindow.windowController as? BaseTerminalController {
            controller.acknowledgeVisibleTabAlertsForViewing(assumingActiveApp: true)
            (controller as? TerminalController)?.tabsModel?.prepareForPresentation(selectedWindow: keyWindow)
            controller.syncFocusToSurfaceTree()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        if IsolatedPreviewHost.isPreviewInstance { return true }
        if isRunningUnitTests { return false }
        return derivedConfig.shouldQuitAfterLastWindowClosed
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if IsolatedPreviewHost.isPreviewInstance || isRunningUnitTests { return .terminateNow }
        let windows = NSApplication.shared.windows
        if windows.isEmpty { return .terminateNow }

        // If we've already accepted to install an update, then we don't need to
        // confirm quit. The user is already expecting the update to happen.
        // Check `pendingRelaunchReason == .sparkleUpdate` as well because Sparkle's
        // Updater sends `kAEQuitApplication` right after `showReady(toInstallAndRelaunch:)`
        // while `viewModel.state` is still `.extracting` rather than `.installing`.
        if updateController.shouldTerminateWithoutWarning
            || UpdateHandoverCoordinator.shared.pendingRelaunchReason == .sparkleUpdate {
            UpdateHandoverCoordinator.shared.markPendingRelaunch(reason: .sparkleUpdate)
            HangDiagnostics.shared.noteExpectedTermination("update-install")
            return .terminateNow
        }

        if UpdateHandoverCoordinator.shared.pendingRelaunchReason == .languageChange {
            HangDiagnostics.shared.noteExpectedTermination("language-change-relaunch")
            return .terminateNow
        }

        // Honor a fresh local release relaunch intent written by `release.sh --relaunch`.
        if UpdateHandoverCoordinator.shared.consumeLocalReleaseIntentIfFresh() {
            HangDiagnostics.shared.noteExpectedTermination("local-release-relaunch")
            return .terminateNow
        }

        // If the user is shutting down, restarting, or logging out, we don't confirm quit.
        why: if let event = NSAppleEventManager.shared().currentAppleEvent {
            // If all Ghostty windows are in the background (i.e. you Cmd-Q from the Cmd-Tab
            // view), then this is null. I don't know why (pun intended) but we have to
            // guard against it.
            guard let keyword = AEKeyword("why?") else { break why }

            if let why = event.attributeDescriptor(forKeyword: keyword) {
                switch why.typeCodeValue {
                case kAEShutDown, kAERestart, kAEReallyLogOut:
                    HangDiagnostics.shared.noteExpectedTermination("system-shutdown-or-logout")
                    return .terminateNow

                default:
                    break
                }
            }
        }

        // If our app says we don't need to confirm, we can exit now.
        if !ghostty.needsConfirmQuit { return .terminateNow }

        return terminate()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if IsolatedPreviewHost.isPreviewInstance || isRunningUnitTests { return }
        SessionPersistence.beginTermination()
        let liveSSHSurfaces = RemoteSSHChannelBroker.shared.snapshotLiveSurfaceIds()
        SSHControlSessionStore.cleanupOwnedControlSockets(forSurfaceIds: liveSSHSurfaces)
        RemoteSSHChannelBroker.shared.stop()
        AgentControlServer.shared.stop()
        AgentHibernationController.shared.shutdown()
        GlobalStatusStore.shared.shutdown()
        MemoryPressureMonitor.shared.stop()
        HangDiagnostics.shared.stop()
        IsolatedPreviewHost.terminateAll()

        let terminationReason = UpdateHandoverCoordinator.shared.resolvedTerminationReason(
            updateController: updateController
        )
        let forceRestoreOnNextLaunch = terminationReason.isPlannedUpdateRelaunch
        let activeWorkSummary = UpdateHandoverCoordinator.shared.captureActiveWorkSummary()

        // Persist the open session ourselves so we can restore it on next
        // launch even when macOS's native window state restoration is disabled
        // system-wide. Planned update relaunches force a one-shot save even if
        // `session-restore` or `window-save-state` is disabled. Do this first,
        // while surfaces (and any running agent processes we detect for resume)
        // are still alive.
        let saveState: String
        if forceRestoreOnNextLaunch {
            saveState = "always"
        } else {
            saveState = ghostty.config.sessionRestore
                ? ghostty.config.windowSaveState
                : "never"
        }
        SessionPersistence.flushTitleMetadata()
        AdeckIndexDatabase.shared.flushSessionIndex()
        AL.commandsFlush()
        if !isBackgroundOnlyLoginSession {
            SessionPersistence.save(windowSaveState: saveState)
        }
        SessionPersistence.stopAutosave()

        if forceRestoreOnNextLaunch {
            let sourceVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
            UpdateHandoverCoordinator.shared.writeRelaunchMetadata(
                RelaunchHandoverMetadata(
                    version: RelaunchHandoverMetadata.currentVersion,
                    reason: terminationReason,
                    forceRestoreOnNextLaunch: forceRestoreOnNextLaunch,
                    createdAt: Date(),
                    sourceVersion: sourceVersion,
                    targetVersion: UpdateHandoverCoordinator.shared.pendingTargetVersion,
                    liveTerminalAgentCount: activeWorkSummary.liveTerminalAgents,
                    activeAdeckDaemonItemCount: activeWorkSummary.totalAdeckDaemonItems
                )
            )
        } else {
            UpdateHandoverCoordinator.shared.clearRelaunchMetadata()
        }

        // We have no notifications we want to persist after death,
        // so remove them all now. In the future we may want to be
        // more selective and only remove surface-targeted notifications.
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()

        // Synchronously terminate any in-flight Coordinator driver process and
        // clean up temporary MCP configs before process exit (no unawaited Task).
        AdeckDaemonRuntime.shared.terminateSyncForShutdown()
        RecoveryCrashLoopGuard.shared.markCleanShutdown()

        AdeckDaemonWindowController.shutdownShared()
        // Tear down the agent dynamic island (closes the bridge socket).
        AdeckHUDManager.shared.stop()

        // Shut down the local `adeck-daemon` background service on normal app
        // quit so no background daemon lingers after closing the main app.
        // Planned update / language-change relaunches keep `adeck-daemon` alive
        // for zero-downtime handover and SHA-256 drain on next launch.
        if !terminationReason.isPlannedUpdateRelaunch {
            AdeckDaemonSupervisor.shared.terminateLocalDaemonForAppExit()
        }

        if terminationReason == .languageChange {
            scheduleBundleRelaunchAfterExit()
        }
    }

    /// Registers cross-platform Rust `Desktop/AdeckDeskCore` backends for shared
    /// `AdeckCore` helpers (`SSHConfigParser` and `AdeckDaemonStoreClient`) so
    /// macOS runs 100% on the unified Rust implementation at runtime.
    private func registerDeskCoreBackends() {
        struct RawSSHHost: Decodable {
            let alias: String
            let host_name: String?
            let user: String?
            let port: Int?
            let identity_file: String?
            let proxy_jump: String?

            func toEntry() -> SSHConfigHostEntry {
                SSHConfigHostEntry(
                    alias: alias,
                    hostName: host_name,
                    user: user,
                    port: port,
                    identityFile: identity_file,
                    proxyJump: proxy_jump
                )
            }
        }

        func decodeHosts(_ rawJSON: String?) -> [SSHConfigHostEntry] {
            guard let rawJSON,
                  let decoded = DeskCoreFFIJSON.decode([RawSSHHost].self, from: rawJSON) else {
                return []
            }
            return decoded.map { $0.toEntry() }
        }

        SSHConfigParser.registerBackend(SSHConfigParser.Backend(
            loadDefault: { homeURL in
                decodeHosts(DeskCoreFFIJSON.takeString(
                    homeURL.path.withCString { adeck_desk_ssh_config_load_default_json($0) }
                ))
            },
            parseFile: { fileURL, sshDir in
                let raw: String? = fileURL.path.withCString { filePtr in
                    if let sshDir {
                        return sshDir.path.withCString { dirPtr in
                            DeskCoreFFIJSON.takeString(
                                adeck_desk_ssh_config_parse_file_json(filePtr, dirPtr)
                            )
                        }
                    }
                    return DeskCoreFFIJSON.takeString(
                        adeck_desk_ssh_config_parse_file_json(filePtr, nil)
                    )
                }
                return decodeHosts(raw)
            },
            parseContents: { contents in
                decodeHosts(DeskCoreFFIJSON.takeString(
                    contents.withCString { adeck_desk_ssh_config_parse_contents_json($0) }
                ))
            }
        ))

        AdeckDaemonStoreClient.registerSyncPostBackend { endpoint, path, bodyData, timeout in
            let res = AdeckDaemonLoopbackTransport.executeSyncOverRust(
                endpoint: endpoint,
                path: path,
                method: "POST",
                bodyData: bodyData,
                timeout: timeout
            )
            if res.status == Int32(ADECK_DESK_OK.rawValue),
               (200..<300).contains(Int(res.httpStatus)) {
                return (res.body, Int(res.httpStatus), false)
            }
            return (nil, res.httpStatus > 0 ? Int(res.httpStatus) : nil, res.httpStatus == 0)
        }
    }

    /// Starts the app-wide reverse-SSH (`-R`) RPC broker with kernel-level
    /// `LOCAL_PEERPID` + process-ancestry + Adeck executable verification so
    /// external same-UID apps can never connect to or hijack remote SSH channels.
    private func startRemoteSSHChannelBroker() {
        let appPID = getpid()
        let expectedAdeckExePath = Bundle.main.executablePath.map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
        }
        RemoteSSHChannelBroker.shared.setPeerSurfaceResolver { peerPID, exePath in
            guard RemoteSSHPeerInspector.isSSHClientExecutable(exePath) else {
                Self.logger.debug("Remote SSH RPC rejected non-ssh peer pid=\(peerPID) exe=\(exePath ?? "<nil>", privacy: .public)")
                return nil
            }
            let ancestors = RemoteSSHPeerInspector.ancestorPIDChain(startingAt: peerPID)
            guard ancestors.contains(appPID) else {
                Self.logger.debug("Remote SSH RPC rejected peer outside app tree pid=\(peerPID) appPID=\(appPID)")
                return nil
            }
            let liveSurfaces = RemoteSSHChannelBroker.shared.snapshotLiveSurfaceIds()
            for surfaceId in liveSurfaces {
                guard let meta = SSHControlSessionStore.load(forSurfaceId: surfaceId) else {
                    continue
                }
                let metaPID = pid_t(meta.localPid)
                guard metaPID > 0, ancestors.contains(metaPID) else {
                    continue
                }
                if let expectedAdeckExePath, metaPID != peerPID,
                   let wrapperExe = RemoteSSHPeerInspector.executablePath(for: metaPID) {
                    let resolvedWrapper = URL(fileURLWithPath: wrapperExe).resolvingSymlinksInPath().path
                    if resolvedWrapper != expectedAdeckExePath {
                        continue
                    }
                }
                Self.logger.debug("Remote SSH RPC authenticated peer pid=\(peerPID) surface=\(surfaceId, privacy: .public)")
                return surfaceId
            }
            Self.logger.warning("Remote SSH RPC peer pid=\(peerPID) matched no live surface metadata (liveSurfaces=\(liveSurfaces.count))")
            return nil
        }
        _ = RemoteSSHChannelBroker.shared.start()
    }

    /// This is called when the application is already open and someone double-clicks the icon
    /// or clicks the dock icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if IsolatedPreviewHost.isPreviewInstance || isRunningUnitTests { return true }

        if #available(macOS 27.0, *) {
            // It seems that with macOS 27, running an App Intent against an already
            // running app (from Shortcuts, Spotlight, the `shortcuts` CLI, ...)
            // opens the app through LaunchServices in the background before the
            // intent is delivered, which we receive as a reopen event.
            //
            // Ignore reopens from the intents runner unless it asked for us to come to
            // the front to prevent creating two windows (#14107).
            let appIntentsRunnerBundleIdentifiers: Set<String> = [
                "com.apple.WorkflowKit.BackgroundShortcutRunner",
                "com.apple.shortcuts",
                "com.apple.siriactionsd",
            ]

            if let event = NSAppleEventManager.shared().currentAppleEvent,
               let sender = event.senderBundleIdentifier,
               appIntentsRunnerBundleIdentifiers.contains(sender),
               !event.expectsActivation {
                AppDelegate.logger.info("reopen triggered by shortcuts (\(sender)), ignoring...")
                return true
            }
        }

        // If Adeck started silently at login (accessory mode) and the user
        // explicitly opens the app from Dock/Finder/Spotlight, promote to the
        // full foreground terminal app even if Settings or QuickPalette is visible.
        if isBackgroundOnlyLoginSession {
            restorePersistedSessionOrCreateWindow()
            return false
        }

        // If we have visible windows then we allow macOS to do its default behavior
        // of focusing one of them.
        guard !flag else { return true }

        // If we have any windows in our terminal manager we don't do anything.
        // This is possible with flag set to false if there a race where the
        // window is still initializing and is not visible but the user clicked
        // the dock icon.
        guard TerminalController.all.isEmpty else { return true }

        // If the application isn't active yet then we don't want to process
        // this because we're not ready. This happens sometimes in Xcode runs
        // but I haven't seen it happen in releases. I'm unsure why.
        guard applicationHasBecomeActive else { return true }

        // Restore the last closed session when session restoration is enabled,
        // or open a new window if no saved session exists.
        restorePersistedSessionOrCreateWindow()
        return false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.host?.lowercased() == "auth" {
                RemoteAccessController.shared.handleIncomingAuthCallbackURL(url)
            }
        }
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        // `-e` makes existing path arguments part of the child command, but
        // AppKit also reports those paths as documents to open. Only consume
        // matching command arguments so unrelated Finder or Dock requests work.
        if commandLineOpenFileFilter.shouldIgnore(filename) {
            Self.logger.debug("ignoring command argument open-file event path=\(filename, privacy: .public)")
            return true
        }

        // Ghostty will validate as well but we can avoid creating an entirely new
        // surface by doing our own validation here. We can also show a useful error
        // this way.

        var isDirectory = ObjCBool(true)
        guard FileManager.default.fileExists(atPath: filename, isDirectory: &isDirectory) else { return false }

        // Set to true if confirmation is required before starting up the
        // new terminal.
        var requiresConfirm: Bool = false

        // Initialize the surface config which will be used to create the tab or window for the opened file.
        var config = Ghostty.SurfaceConfiguration()

        if isDirectory.boolValue {
            // When opening a directory, check the configuration to decide
            // whether to open in a new tab or new window.
            config.workingDirectory = filename
        } else {
            // Unconditionally require confirmation in the file execution case.
            // In the future I have ideas about making this more fine-grained if
            // we can not inherit of unsandboxed state. For now, we need to confirm
            // because there is a sandbox escape possible if a sandboxed application
            // somehow is tricked into `open`-ing a non-sandboxed application.
            requiresConfirm = true

            // Refuse to execute a file whose path contains control characters.
            //
            // We run the file by typing its quoted path into the shell (see
            // `initialInput` below). Quoting can't protect against control
            // characters, because they act as keys while being typed. For
            // example, a file named "Foo<Ctrl-U>ls<Return>" erases the quoted
            // path and runs `ls` instead. These characters are also invisible
            // in the confirmation dialog, so the user would be approving a
            // command they can't see. No legitimate file needs them, so we
            // reject the file outright. See
            // `Ghostty.Shell.containsControlCharacters` for more detail.
            guard !Ghostty.Shell.containsControlCharacters(filename) else {
                // `debugDescription` makes the hidden characters visible in the log.
                Self.logger.warning("refusing to execute file with control characters path=\(filename.debugDescription, privacy: .public)")
                let alert = NSAlert()
                alert.messageText = String(localized: "Cannot Execute File")
                alert.informativeText = String(localized: "This file's path contains hidden control characters, which could make Adeck run a different command than the one shown.")
                alert.addButton(withTitle: String(localized: "OK"))
                alert.alertStyle = .warning
                alert.runModal()
                return false
            }

            // When opening a file, we want to execute the file. To do this, we
            // don't override the command directly, because it won't load the
            // profile/rc files for the shell, which is super important on macOS
            // due to things like Homebrew. Instead, we set the command to
            // `<filename>; exit` which is what Terminal and iTerm2 do.
            config.initialInput = "\(Ghostty.Shell.quote(filename)); exit\n"

            // For commands executed directly, we want to ensure we wait after exit
            // because in most cases scripts don't block on exit and we don't want
            // the window to just flash closed once complete.
            config.waitAfterCommand = true

            // Set the parent directory to our working directory so that relative
            // paths in scripts work.
            config.workingDirectory = (filename as NSString).deletingLastPathComponent
        }

        if requiresConfirm {
            // Confirmation required. We use an app-wide NSAlert for now. In the future we
            // may want to show this as a sheet on the focused window (especially if we're
            // opening a tab). I'm not sure.
            let alert = NSAlert()
            alert.messageText = String(localized: "Allow Adeck to execute \"\(filename)\"?")
            alert.addButton(withTitle: String(localized: "Allow"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.alertStyle = .warning
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                break

            default:
                return false
            }
        }

        promoteFromBackgroundLoginModeIfNeeded(activate: true)

        switch ghostty.config.macosDockDropBehavior {
        case .new_tab:
            _ = TerminalController.newTab(
                ghostty,
                from: TerminalController.preferredParent?.window,
                withBaseConfig: config
            )
        case .new_window: _ = TerminalController.newWindow(ghostty, withBaseConfig: config)
        }

        return true
    }

    /// Setup signal handlers
    private func setupSignals() {
        // Register a signal handler for config reloading. It appears that all
        // of this is required. I've commented each line because its a bit unclear.
        // Warning: signal handlers don't work when run via Xcode. They have to be
        // run on a real app bundle.

        // We need to ignore signals we register with makeSignalSource or they
        // don't seem to handle.
        signal(SIGUSR2, SIG_IGN)

        // Make the signal source and register our event handle. We keep a weak
        // ref to ourself so we don't create a retain cycle.
        let sigusr2 = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        sigusr2.setEventHandler { [weak self] in
            guard let self else { return }
            Ghostty.logger.info("reloading configuration in response to SIGUSR2")
            self.ghostty.reloadConfig()
        }

        // The signal source starts unactivated, so we have to resume it once
        // we setup the event handler.
        sigusr2.resume()

        // We need to keep a strong reference to it so it isn't disabled.
        signals.append(sigusr2)
    }

    // MARK: Notifications and Events

    /// This handles events from the NSEvent.addLocalEventMonitor. We use this so we can get
    /// events without any terminal windows open.
    private func localEventHandler(_ event: NSEvent) -> NSEvent? {
        return switch event.type {
        case .keyDown:
            localEventKeyDown(event)

        default:
            event
        }
    }

    private func localEventKeyDown(_ event: NSEvent) -> NSEvent? {
        // The terminal's performable bindings intentionally leave standard editing
        // shortcuts out of the Edit menu. Route Cmd+C/X/V/A/Z and Shift+Cmd+Z to
        // native text inputs and selectable views across every window, panel, sheet,
        // and alert, while leaving terminal surfaces untouched for Ghostty bindings.
        if MainActor.assumeIsolated({ StandardTextEditingShortcuts.route(event) }) {
            return nil
        }

        // Route ⌘U / ⌥⇧U advertised by the titlebar update pill only while an
        // update state is visible so terminal bindings remain untouched when idle.
        if MainActor.assumeIsolated({ updateController.handleShortcut(event) }) {
            return nil
        }

        // If the tab overview is visible and escape is pressed, close it.
        // This can't POSSIBLY be right and is probably a FirstResponder problem
        // that we should handle elsewhere in our program. But this works and it
        // is guarded by the tab overview currently showing.
        if EscapeClosableWindow.shouldDismiss(for: event),
           let window = NSApp.keyWindow,
           let tabGroup = window.tabGroup,
           tabGroup.isOverviewVisible {
            MainActor.assumeIsolated {
                TabOverviewMetricsCoordinator.shared.prepareForOverviewDismissal(for: tabGroup)
            }
            window.toggleTabOverview(nil)
            return nil
        }

        // If we have a main window then we don't process any of the keys
        // because we let it capture and propagate.
        guard NSApp.mainWindow == nil else { return event }

        // If this event as-is would result in a key binding then we send it.
        if let app = ghostty.app, let config = ghostty.config.config {
            var ghosttyEvent = event.ghosttyKeyEvent(GHOSTTY_ACTION_PRESS)
            let match = (event.characters ?? "").withCString { ptr in
                ghosttyEvent.text = ptr
                if !ghostty_config_key_is_binding(config, ghosttyEvent) {
                    return false
                }

                return ghostty_app_key(app, ghosttyEvent)
            }

            // If the key was handled by Ghostty we stop the event chain. If
            // the key wasn't handled then we let it fall through and continue
            // processing. This is important because some bindings may have no
            // affect at this scope.
            if match {
                return nil
            }
        }

        // If this event would be handled by our menu then we do nothing.
        if let mainMenu = NSApp.mainMenu,
           mainMenu.performKeyEquivalent(with: event) {
            return nil
        }

        // If we reach this point then we try to process the key event
        // through the Ghostty key mechanism.

        // Ghostty must be loaded
        guard let ghostty = self.ghostty.app else { return event }

        // Build our event input and call ghostty
        if ghostty_app_key(ghostty, event.ghosttyKeyEvent(GHOSTTY_ACTION_PRESS)) {
            // The key was used so we want to stop it from going to our Mac app
            Ghostty.logger.debug("local key event handled event=\(event, privacy: .public)")
            return nil
        }

        return event
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        syncFloatOnTopMenu(notification.object as? NSWindow)
    }

    @objc private func quickTerminalDidChangeVisibility(_ notification: Notification) {
        let visible = (notification.userInfo?["visible"] as? Bool) ?? false
        self.menuQuickTerminal?.state = visible ? .on : .off
    }

    func configFileURL() -> URL? {
        guard let path = terminalSettingsConfigPath(), !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path)
    }

    private func terminalSettingsConfigPath() -> String? {
        if let path = ProcessInfo.processInfo.environment["GHOSTTY_CONFIG_PATH"], !path.isEmpty {
            return path
        }

        let cPath = ghostty_config_open_path()
        defer { ghostty_string_free(cPath) }
        guard let ptr = cPath.ptr, cPath.len > 0 else { return nil }
        let data = Data(bytes: ptr, count: Int(cPath.len))
        return String(data: data, encoding: .utf8)
    }

    @objc private func ghosttyConfigDidChange(_ notification: Notification) {
        // We only care if the configuration is a global configuration, not a surface one.
        guard notification.object == nil else { return }

        // Get our managed configuration object out
        guard let config = notification.userInfo?[
            Notification.Name.GhosttyConfigChangeKey
        ] as? Ghostty.Config else { return }

        ghosttyConfigDidChange(config: config)
    }

    @MainActor @objc private func keyboardSelectionDidChange(_ notification: Notification) {
        syncMenuShortcuts(ghostty.config)
        TerminalController.all.forEach { $0.relabelTabs() }
    }

    @objc private func ghosttyBellDidRing(_ notification: Notification) {
        if ghostty.config.bellFeatures.contains(.system) {
            NSSound.beep()
        }

        if ghostty.config.bellFeatures.contains(.audio) {
            if let configPath = ghostty.config.bellAudioPath,
               let sound = NSSound(contentsOfFile: configPath.path, byReference: false) {
                sound.volume = ghostty.config.bellAudioVolume
                sound.play()
            }
        }

        if ghostty.config.bellFeatures.contains(.attention) {
            // Bounce the dock icon if we're not focused.
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    @objc private func terminalWindowHasBell(_ notification: Notification) {
        guard notification.object is BaseTerminalController else { return }
        syncDockBadge()
    }

    private func requestBadgeAuthorizationAndSet(_ center: UNUserNotificationCenter) {
        center.requestAuthorization(options: [.badge]) { granted, error in
            if let error = error {
                Self.logger.warning("Error requesting badge authorization: \(error, privacy: .public)")
                return
            }

            // Permission granted, set the badge
            if granted {
                DispatchQueue.main.async {
                    self.setDockBadge()
                }
            }
        }
    }

    private func syncDockBadge() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized:
                // If we're authorized and allow badges, then set the badge.
                if settings.badgeSetting == .enabled {
                    DispatchQueue.main.async {
                        self.setDockBadge()
                    }
                } else if settings.badgeSetting == .notSupported {
                    // If badge setting is not supported, we may be in a sandbox that doesn't allow it.
                    // We can still attempt to set the badge and hope for the best, but we should also
                    // request authorization just in case it is a permissions issue.
                    self.requestBadgeAuthorizationAndSet(center)
                }

            case .notDetermined:
                // Not determined yet, request authorization for badge
                self.requestBadgeAuthorizationAndSet(center)

            case .denied, .provisional, .ephemeral:
                // In these known non-authorized states, do not attempt to set the badge.
                break

            @unknown default:
                // Handle future unknown states by doing nothing.
                break
            }
        }
    }

    @MainActor
    @objc private func ghosttyNewWindow(_ notification: Notification) {
        let configAny = notification.userInfo?[Ghostty.Notification.NewSurfaceConfigKey]
        let config = configAny as? Ghostty.SurfaceConfiguration
        if isBackgroundOnlyLoginSession, config == nil, TerminalController.all.isEmpty {
            restorePersistedSessionOrCreateWindow()
            return
        }
        _ = TerminalController.newWindow(ghostty, withBaseConfig: config)
    }

    @objc private func ghosttyNewTab(_ notification: Notification) {
        guard let surfaceView = notification.object as? Ghostty.SurfaceView else { return }
        guard let window = surfaceView.window else { return }

        // We only want to listen to new tabs if the focused parent is
        // a regular terminal controller.
        guard window.windowController is TerminalController else { return }

        let configAny = notification.userInfo?[Ghostty.Notification.NewSurfaceConfigKey]
        let config = configAny as? Ghostty.SurfaceConfiguration

        _ = TerminalController.newTab(ghostty, from: window, withBaseConfig: config)
    }

    private func setDockBadge() {
        let bellCount = NSApp.windows
            .compactMap { $0.windowController as? BaseTerminalController }
            .reduce(0) { $0 + ($1.bell ? 1 : 0) }
        let wantsBadge = ghostty.config.bellFeatures.contains(.attention) && bellCount > 0
        let label = wantsBadge ? (bellCount > 99 ? "99+" : String(bellCount)) : nil
        NSApp.dockTile.badgeLabel = label
        NSApp.dockTile.display()
    }

    private func ghosttyConfigDidChange(config: Ghostty.Config) {
        // Update the config we need to store
        self.derivedConfig = DerivedConfig(config)

        // Depending on the "window-save-state" setting we have to set the NSQuitAlwaysKeepsWindows
        // configuration. This is the only way to carefully control whether macOS invokes the
        // state restoration system.
        switch config.windowSaveState {
        case "never": UserDefaults.ghostty.setValue(false, forKey: "NSQuitAlwaysKeepsWindows")
        case "always": UserDefaults.ghostty.setValue(true, forKey: "NSQuitAlwaysKeepsWindows")
        case "default": fallthrough
        default: UserDefaults.ghostty.removeObject(forKey: "NSQuitAlwaysKeepsWindows")
        }

        // Adeck checks for updates in the background, but waits for the
        // user to confirm before downloading. `download` remains an explicit opt-in.
        syncAutoUpdate(for: config)

        // Config could change keybindings, so update everything that depends on that
        DispatchQueue.main.async {
            self.syncMenuShortcuts(config)
        }
        TerminalController.all.forEach { $0.relabelTabs() }

        // Update our badge since config can change what we show.
        syncDockBadge()

        // Config could change window appearance. We wrap this in an async queue because when
        // this is called as part of application launch it can deadlock with an internal
        // AppKit mutex on the appearance.
        DispatchQueue.main.async { self.syncAppearance(config: config) }

        // Decide whether to hide/unhide app from dock and app switcher
        syncActivationPolicy(for: config)

        // If we have configuration errors, we need to show them.
        presentConfigErrorsIfNeeded(for: config)

        // We need to handle our global event tap depending on if there are global
        // events that we care about in Ghostty. Skip in Debug builds by default so
        // Debug doesn't compete with Release for global shortcuts.
        let allowGlobalHotkeys: Bool = {
            if isRunningUnitTests { return false }
            #if DEBUG
            return ProcessInfo.processInfo.environment["ADECK_ENABLE_DEBUG_GLOBAL_HOTKEYS"] == "1"
            #else
            return true
            #endif
        }()
        if allowGlobalHotkeys && ghostty_app_has_global_keybinds(ghostty.app!) {
            if timeSinceLaunch > 5 {
                // If the process has been running for awhile we enable right away
                // because no windows are likely to pop up.
                GlobalEventTap.shared.enable()
            } else {
                // If the process just started, we wait a couple seconds to allow
                // the initial windows and so on to load so our permissions dialog
                // doesn't get buried.
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2)) {
                    GlobalEventTap.shared.enable()
                }
            }
        } else {
            GlobalEventTap.shared.disable()
        }

    }

    /// Sync the appearance of our app with the theme specified in the config.
    private func syncAppearance(config: Ghostty.Config) {
        NSApplication.shared.appearance = .init(ghosttyConfig: config)
        let bg = config.explicitBackgroundRGB
        let fg = config.explicitForegroundRGB
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                AdeckTerminalTheme.shared.apply(backgroundRGB: bg, foregroundRGB: fg)
            }
        } else {
            Task { @MainActor in
                AdeckTerminalTheme.shared.apply(backgroundRGB: bg, foregroundRGB: fg)
            }
        }
    }

    // MARK: - Restorable State

    /// We support NSSecureCoding for restorable state. Required as of macOS Sonoma (14) but a good idea anyways.
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        return true
    }

    func application(_ app: NSApplication, willEncodeRestorableState coder: NSCoder) {
        _ = coder
    }

    func application(_ app: NSApplication, didDecodeRestorableState coder: NSCoder) {
        _ = coder
        Self.logger.debug("application will restore window state")
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive: UNNotificationResponse,
        withCompletionHandler: () -> Void
    ) {
        // Agent-completion banners (posted by AdeckHUD) carry a session id
        // rather than a surface uuid — route them straight to the session's
        // terminal instead of Ghostty's surface-based handler.
        let userInfo = didReceive.notification.request.content.userInfo
        if let sessionId = userInfo[AdeckHUDManager.completionNotificationSessionKey] as? String,
           !sessionId.isEmpty {
            switch didReceive.actionIdentifier {
            case UNNotificationDefaultActionIdentifier, Ghostty.userNotificationActionShow:
                Task { @MainActor in
                    if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
                    AdeckHUDManager.shared.focusSessionTerminal(sessionId: sessionId)
                }
            default:
                break
            }
            withCompletionHandler()
            return
        }

        ghostty.handleUserNotification(response: didReceive)
        withCompletionHandler()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent: UNNotification,
        withCompletionHandler: (UNNotificationPresentationOptions) -> Void
    ) {
        // Always present agent-completion banners, even when Adeck is
        // frontmost: the notifier only fires them when the session's own
        // terminal is not the active surface, so showing the banner is useful.
        if willPresent.request.content.userInfo[AdeckHUDManager.completionNotificationSessionKey] is String {
            withCompletionHandler([.banner, .sound])
            return
        }

        let shouldPresent = ghostty.shouldPresentNotification(notification: willPresent)
        let options: UNNotificationPresentationOptions = shouldPresent ? [.banner, .sound] : []
        withCompletionHandler(options)
    }

    // MARK: - GhosttyAppDelegate

    func findSurface(forUUID uuid: UUID) -> Ghostty.SurfaceView? {
        for c in TerminalController.all {
            for view in c.surfaceTree where view.id == uuid {
                return view
            }
        }

        return nil
    }

    /// Drop Agent Status sessions bound to a surface that just closed.
    @MainActor
    @objc private func onSurfaceDidDealloc(_ notification: Notification) {
        guard let surfaceId = notification.userInfo?["dev.adeck.mac.surfaceID"] as? String,
              !surfaceId.isEmpty else { return }
        let sessionIDs = AdeckHUDManager.shared.sessionIDs(forSurfaceId: surfaceId)
        IsolatedPreviewHost.closeSessionDetails(sessionIDs: sessionIDs)
        AgentSessionTitleStore.shared.forgetSurface(surfaceId)
        TerminalStagedImageStore.shared.forgetSurface(surfaceId)
        AdeckHUDManager.shared.handleSurfaceClosed(surfaceId: surfaceId)
    }

    /// Keep AdeckHUD's surface cwd cache in sync with OSC 7 / pwd changes.
    @MainActor
    @objc private func onSurfaceWorkingDirectory(_ notification: Notification) {
        guard let surfaceId = notification.userInfo?[Notification.Name.SurfaceIDKey] as? String
                ?? notification.userInfo?["dev.adeck.mac.surfaceID"] as? String,
              !surfaceId.isEmpty else { return }
        let cwd = notification.userInfo?[Notification.Name.SurfaceWorkingDirectoryKey] as? String
            ?? notification.userInfo?["dev.adeck.mac.surfaceWorkingDirectory"] as? String
        AdeckHUDManager.shared.updateSurfaceWorkingDirectory(cwd, forSurfaceId: surfaceId)
    }

    /// Focus the Adeck terminal surface for a AdeckHUD session click.
    /// Prefer `ADECK_SURFACE_ID` (exact pane), then controlling TTY, then CLI PID.
    @MainActor
    @objc private func onFocusTerminalSurface(_ notification: Notification) {
        let info = notification.userInfo
        let surfaceId = (info?["surfaceId"] as? String) ?? (info?["surfaceID"] as? String)
        let tty = info?["tty"] as? String
        let cliPid = (info?["cliPid"] as? Int).map { pid_t($0) }
        let isRemote = (info?["isRemote"] as? Bool) == true

        // Deduplicate window controllers across both NSApp.windows and
        // BaseTerminalController.allLive so tabbed/background terminal
        // controllers are always reachable (excluding the launcher's own PTY).
        var seen = Set<ObjectIdentifier>()
        var controllers: [BaseTerminalController] = []
        for window in NSApp.windows {
            guard let controller = window.windowController as? BaseTerminalController,
                  !(controller is ALController) else {
                continue
            }
            let id = ObjectIdentifier(controller)
            if seen.insert(id).inserted {
                controllers.append(controller)
            }
        }
        for controller in BaseTerminalController.allLive where !(controller is ALController) {
            let id = ObjectIdentifier(controller)
            if seen.insert(id).inserted {
                controllers.append(controller)
            }
        }

        for controller in controllers {
            for view in controller.allManagedSurfaces {
                guard Self.surfaceMatchesSession(
                    view,
                    surfaceId: surfaceId,
                    tty: isRemote ? nil : tty,
                    cliPid: isRemote ? nil : cliPid
                ) else { continue }
                controller.focusSurface(view)
                return
            }
        }

        // If a remote SSH tab was closed, fall back to opening a new SSH tab to that host.
        if isRemote, let hostId = info?["remoteHostId"] as? String, !hostId.isEmpty {
            onOpenRemoteSessionTerminal(notification)
            return
        }

        // Session's terminal was closed (or never matched). Nudge rather than
        // silently no-op — same affordance as the old Agent Island jump.
        NSSound.beep()
    }

    /// Opens a file or external link Cmd+clicked inside an Agent Status card.
    @MainActor
    @objc private func onOpenFileURLFromAgentStatus(_ notification: Notification) {
        let info = notification.userInfo ?? [:]
        guard let rawURL = info["rawURL"] as? String, !rawURL.isEmpty else { return }
        let cwd = info["cwd"] as? String
        let anchorWindow = NSApp.keyWindow ?? NSApp.mainWindow

        if let url = URL(string: rawURL), let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            NSWorkspace.shared.open(url)
            return
        }

        func openLocalTarget(_ resolved: URL, lineRange: FileLineRange?) {
            let path = resolved.path(percentEncoded: false)
            guard FileManager.default.fileExists(atPath: path) else {
                NSSound.beep()
                return
            }
            if resolved.pathExtension.lowercased() == "app" {
                NSWorkspace.shared.activateFileViewerSelecting([resolved])
                return
            }
            NSApp.activate(ignoringOtherApps: true)
            FilePreviewController.shared.present(
                url: resolved,
                over: anchorWindow,
                fallbackToSystemOpen: true,
                lineRange: lineRange
            )
        }

        if let url = URL(string: rawURL), url.isFileURL {
            let target = UntrustedURL(rawURL)
            if case .allow(let resolved) = target.decision {
                openLocalTarget(resolved, lineRange: target.lineRange)
                return
            }
        }

        let extracted = FileLineRange.extractFromPath(rawURL)
        let candidatePath = extracted?.path ?? rawURL
        let extractedRange = extracted?.lineRange
        if let resolved = AgentMarkdownFileLinker.resolveExistingFileURL(
            candidatePath,
            workingDirectory: cwd
        ) {
            openLocalTarget(resolved, lineRange: extractedRange)
            return
        }

        if let cwd, !cwd.isEmpty {
            let candidate = URL(
                fileURLWithPath: candidatePath,
                relativeTo: URL(fileURLWithPath: cwd, isDirectory: true)
            ).standardizedFileURL
            openLocalTarget(candidate, lineRange: extractedRange)
        }
    }

    /// Open a new interactive SSH tab targeting a configured `RemoteHost`,
    /// `~/.ssh/config` alias, or headless remote tmux session.
    @MainActor
    @objc private func onOpenRemoteSessionTerminal(_ notification: Notification) {
        let info = notification.userInfo ?? [:]
        let hostId = (info["hostId"] as? String) ?? (info["remoteHostId"] as? String)
        let hostName = (info["hostName"] as? String) ?? (info["remoteHostName"] as? String)
        let explicitTarget = info["sshTarget"] as? String
        let cwd = info["cwd"] as? String
        let tmuxPane = info["tmuxPane"] as? String

        let matchedHost = hostId.flatMap { AdeckHUDManager.shared.remoteHost(matchingHostIdOrAddress: $0) }
            ?? hostName.flatMap { AdeckHUDManager.shared.remoteHost(matchingHostIdOrAddress: $0) }

        let target = explicitTarget
            ?? matchedHost?.sshTarget
            ?? hostName
            ?? hostId
        guard let target, !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            NSSound.beep()
            return
        }

        var sshArgs: [String] = []
        if let port = (info["port"] as? Int) ?? matchedHost?.port, (1...65535).contains(port), port != 22 {
            sshArgs += ["-p", String(port)]
        }
        let identity = ((info["identityFile"] as? String) ?? matchedHost?.identityFile ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !identity.isEmpty {
            sshArgs += ["-i", identity]
        }
        sshArgs.append(target)

        if let tmuxPane, !tmuxPane.isEmpty {
            let quotedPane = Ghostty.Shell.quote(tmuxPane)
            sshArgs.insert("-t", at: 0)
            sshArgs.append("tmux attach -t $(tmux display-message -p -t \(quotedPane) '#S' 2>/dev/null) \\; select-pane -t \(quotedPane) 2>/dev/null || exec \"$SHELL\" -l")
        } else if let cwd, !cwd.isEmpty {
            sshArgs = SSHCloneCommandBuilder.applyRemoteDirectory(cwd, to: sshArgs) ?? sshArgs
        }

        let wrapperPath = Bundle.main.executablePath
        let tokens: [String]
        if let wrapperPath {
            tokens = [wrapperPath, "+ssh", "--"] + sshArgs
        } else {
            tokens = ["/usr/bin/ssh"] + sshArgs
        }

        var config = Ghostty.SurfaceConfiguration()
        config.command = tokens.map(Ghostty.Shell.quote).joined(separator: " ")

        if let parent = TerminalController.preferredParent?.window {
            AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: parent)
            _ = TerminalController.newTab(ghostty, from: parent, withBaseConfig: config)
        } else {
            _ = TerminalController.newWindow(ghostty, withBaseConfig: config)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    @MainActor
    @objc private func onOpenAdeckDaemonBotSession(_ notification: Notification) {
        guard let conversationID = notification.userInfo?["conversationID"] as? String,
              !conversationID.isEmpty else { return }
        promoteFromBackgroundLoginModeIfNeeded(activate: true)
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }

        if let controller = TerminalController.preferredParent,
           let window = controller.window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            if ghostty.config.macosWindowTabs == .left && ExperimentalFeaturesSettings.shared.adeckDaemonEnabled {
                AdeckDaemonRailWorkspaceStore.shared.openSession(
                    conversationID,
                    in: window,
                    adeckDaemonStore: AdeckDaemonStore.shared
                )
            } else {
                AdeckDaemonWindowController.shared(ghostty).present(conversationID: conversationID)
            }
        } else {
            AdeckDaemonWindowController.shared(ghostty).present(conversationID: conversationID)
        }
    }

    @MainActor
    @objc private func onPresentPreferredTerminal(_ notification: Notification) {
        presentPreferredTerminal()
    }

    /// Presents the preferred live terminal window, or restores the persisted
    /// session (promoting from background-only login mode if needed) when no
    /// terminal windows are open yet.
    @MainActor
    func presentPreferredTerminal() {
        guard let controller = TerminalController.preferredParent else {
            restorePersistedSessionOrCreateWindow()
            return
        }

        promoteFromBackgroundLoginModeIfNeeded(activate: true)

        if let window = controller.window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: window)
            AdeckDaemonRailWorkspaceStore.shared.closeHistoryPage(for: window)
        }

        if let surface = controller.focusedSurface ?? controller.surfaceTree.first {
            controller.focusSurface(surface)
        } else {
            controller.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @MainActor
    private static func surfaceMatchesSession(
        _ view: Ghostty.SurfaceView,
        surfaceId: String?,
        tty: String?,
        cliPid: pid_t?
    ) -> Bool {
        if let surfaceId, !surfaceId.isEmpty,
           view.id.uuidString.caseInsensitiveCompare(surfaceId) == .orderedSame {
            return true
        }
        if let tty, !tty.isEmpty,
           let viewTty = view.surfaceModel?.ttyName,
           Self.normalizedTTY(viewTty) == Self.normalizedTTY(tty) {
            return true
        }
        if let cliPid, cliPid > 0,
           let fg = view.surfaceModel?.foregroundPID,
           pid_t(fg) == cliPid {
            return true
        }
        return false
    }

    private static func normalizedTTY(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/dev/") { return trimmed }
        return "/dev/\(trimmed)"
    }

    private static func channelAgentIsCurrent(
        processGroupID: Int,
        agentPID: Int
    ) -> Bool {
        Ghostty.Surface.processIdentitiesByGroup([processGroupID])[processGroupID]?
            .contains { $0.pid == agentPID } == true
    }

    @MainActor
    private func dispatchChannelCapability(_ name: String, parameters: [String: Any]) -> Bool {
        dispatchChannelCapabilityObject(name, parameters: parameters)?["ok"] as? Bool == true
    }

    @MainActor
    private func dispatchChannelCapabilityObject(
        _ name: String,
        parameters: [String: Any]
    ) -> [String: Any]? {
        guard let app = ghostty.app,
              JSONSerialization.isValidJSONObject(parameters),
              let data = try? JSONSerialization.data(withJSONObject: parameters),
              let json = String(data: data, encoding: .utf8) else { return nil }
        let value = name.withCString { namePtr in
            json.withCString { jsonPtr in
                ghostty_app_dispatch_channel_capability(
                    app, namePtr, UInt(name.utf8.count), jsonPtr, UInt(json.utf8.count))
            }
        }
        defer { ghostty_string_free(value) }
        guard let ptr = value.ptr, value.len > 0 else { return nil }
        let responseData = Data(bytes: ptr, count: Int(value.len))
        return try? JSONSerialization.jsonObject(with: responseData) as? [String: Any]
    }

    /// Pastes a prompt into a live Agent surface and dispatches the resolved
    /// submit key (`.enter`, `.tab`, or `.altM`) outside the bracketed-paste
    /// PTY read, followed by Layer 4 post-send consumption verification.
    @MainActor
    private func deliverChannelAgentMessage(
        surfaceID: String,
        expectedPID: Int,
        agentPID: Int,
        text: String,
        submitKey: AgentSubmitKey
    ) -> Bool {
        guard Self.channelAgentIsCurrent(
            processGroupID: expectedPID,
            agentPID: agentPID
        ),
              self.dispatchChannelCapability(
                  "paste_agent_message",
                  parameters: [
                      "surface_id": surfaceID,
                      "expected_foreground_pid": expectedPID,
                      "text": text,
                  ]
              ) else {
            return false
        }

        let token = UUID()
        self.pendingAgentMessageSubmissions[surfaceID] = token
        let initialDelay: TimeInterval = text.utf8.count > 2_048
            ? 0.55
            : (text.utf8.count > 256 ? 0.30 : 0.12)

        DispatchQueue.main.asyncAfter(deadline: .now() + initialDelay) { [weak self] in
            guard let self,
                  self.pendingAgentMessageSubmissions[surfaceID] == token else { return }
            guard Self.channelAgentIsCurrent(
                processGroupID: expectedPID,
                agentPID: agentPID
            ) else {
                self.pendingAgentMessageSubmissions.removeValue(forKey: surfaceID)
                return
            }

            let submitted = self.dispatchChannelSubmitKey(
                submitKey,
                surfaceID: surfaceID,
                expectedPID: expectedPID,
                useLegacyFallback: false
            )
            if !submitted {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self,
                          self.pendingAgentMessageSubmissions[surfaceID] == token else { return }
                    self.pendingAgentMessageSubmissions.removeValue(forKey: surfaceID)
                    guard Self.channelAgentIsCurrent(
                        processGroupID: expectedPID,
                        agentPID: agentPID
                    ) else { return }
                    _ = self.dispatchChannelSubmitKey(
                        submitKey,
                        surfaceID: surfaceID,
                        expectedPID: expectedPID,
                        useLegacyFallback: true
                    )
                }
                return
            }

            self.pendingAgentMessageSubmissions.removeValue(forKey: surfaceID)

            // Layer 4 post-send consumption verification: confirm the pasted text
            // was consumed by the TUI prompt; retry the submit key at most once
            // without re-pasting if the keystroke was swallowed or encoded under
            // legacy Alt mode with `macos-option-as-alt = false`.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
                guard let self,
                      self.pendingAgentMessageSubmissions[surfaceID] == nil,
                      Self.channelAgentIsCurrent(
                          processGroupID: expectedPID,
                          agentPID: agentPID
                      ) else { return }
                let screenObj = self.dispatchChannelCapabilityObject(
                    "read_agent_screen",
                    parameters: [
                        "surface_id": surfaceID,
                        "expected_foreground_pid": expectedPID,
                    ]
                )
                let viewport = (screenObj?["ok"] as? Bool == true)
                    ? (screenObj?["text"] as? String)
                    : nil
                if !TerminalInputGuard.didSubmitConsumeText(
                    afterViewport: viewport,
                    submittedText: text
                ) {
                    _ = self.dispatchChannelSubmitKey(
                        submitKey,
                        surfaceID: surfaceID,
                        expectedPID: expectedPID,
                        useLegacyFallback: true
                    )
                }
            }
        }
        return true
    }

    @MainActor
    private func dispatchChannelSubmitKey(
        _ submitKey: AgentSubmitKey,
        surfaceID: String,
        expectedPID: Int,
        useLegacyFallback: Bool
    ) -> Bool {
        switch submitKey {
        case .enter:
            return self.dispatchChannelCapability(
                "submit_agent_message",
                parameters: [
                    "surface_id": surfaceID,
                    "expected_foreground_pid": expectedPID,
                ]
            )
        case .tab:
            return self.dispatchChannelCapability(
                "send_agent_keys",
                parameters: [
                    "surface_id": surfaceID,
                    "expected_foreground_pid": expectedPID,
                    "text": "\t",
                ]
            )
        case .altM:
            // Write raw ESC+m directly to the PTY instead of `sendKeyEvent` so
            // programmatic Alt+M steering works reliably even when
            // `macos-option-as-alt` is disabled (where Ghostty drops synthetic
            // `.alt` key events when the physical Option key is not held).
            if self.dispatchChannelCapability(
                "send_agent_keys",
                parameters: [
                    "surface_id": surfaceID,
                    "expected_foreground_pid": expectedPID,
                    "text": "\u{1B}m",
                ]
            ) {
                return true
            }
            if !useLegacyFallback,
               let view = BaseTerminalController.allLive
                   .flatMap(\.allManagedSurfaces)
                   .first(where: { surface in
                       guard let rawSurface = surface.surface else { return false }
                       return String(ghostty_surface_id(rawSurface)) == surfaceID
                   }),
               let model = view.surfaceModel {
                return model.perform(action: "text:\\x1bm")
            }
            return false
        }
    }

    @MainActor
    private func launchChannelAgentDetailed(_ request: ChannelAgentLaunchRequest) -> Result<String, ChannelAgentLaunchError> {
        guard let agent = ALAgentCatalog.agent(id: request.agentID) else {
            return .failure(ChannelAgentLaunchError(code: "unknown_agent", detail: "Unknown agent \(request.agentID)"))
        }

        // Remote SSH agent launch: wrap the target CLI command inside `adeck +ssh -t <host>`.
        if let remoteHost = request.remoteHost, !remoteHost.isEmpty {
            let cliName = agent.binaryNames.first ?? agent.id
            let remoteCwd = request.cwd
            let quotedCwd = remoteCwd.hasPrefix("~/")
                ? "\"$HOME\"/\(Ghostty.Shell.quote(String(remoteCwd.dropFirst(2))))"
                : Ghostty.Shell.quote(remoteCwd)
            let remoteArgs = ([cliName] + request.extraArguments).map(Ghostty.Shell.quote).joined(separator: " ")
            let remoteCmd = "cd -- \(quotedCwd) && exec \(remoteArgs)"
            let wrapperPath = Bundle.main.executablePath ?? "/usr/bin/ssh"
            let tokens: [String] = wrapperPath.hasSuffix("/ssh")
                ? [wrapperPath, "-t", remoteHost, remoteCmd]
                : [wrapperPath, "+ssh", "--", "-t", remoteHost, remoteCmd]
            var config = Ghostty.SurfaceConfiguration()
            config.command = tokens.map(Ghostty.Shell.quote).joined(separator: " ")
            for (key, value) in request.environmentVariables where key.hasPrefix("ADECK_") {
                config.environmentVariables[key] = value
            }
            let controller: TerminalController
            if let parent = TerminalController.preferredParent?.window,
               let tab = TerminalController.newTab(ghostty, from: parent, withBaseConfig: config) {
                controller = tab
            } else {
                controller = TerminalController.newWindow(ghostty, withBaseConfig: config)
            }
            guard let surfaceID = controller.surfaceTree.first?.id.uuidString else {
                return .failure(ChannelAgentLaunchError(code: "surface_creation_failed", detail: "Failed to create remote terminal surface"))
            }
            return .success(surfaceID)
        }

        guard let binary = ALAgentCatalog.resolveBinary(agent) else {
            return .failure(ChannelAgentLaunchError(code: "agent_binary_not_found", detail: "\(agent.displayName) CLI is not installed"))
        }
        if let resumeSessionID = request.resumeSessionID {
            let sourceID: String = switch agent.kind {
            case .traeCli: "traecli"
            case .openCode: "opencode"
            default: agent.id
            }
            guard agent.supportsResume,
                  let source = AgentRegistry.shared.source(id: sourceID),
                  let record = AgentSessionScanner.sessions(
                      source: source,
                      cwd: request.cwd,
                      limit: 50
                  ).first(where: { $0.id == resumeSessionID }),
                  !AgentSessionRunning.resolve(record) else {
                return .failure(ChannelAgentLaunchError(
                    code: "resume_session_unavailable",
                    detail: "Session \(resumeSessionID) cannot be resumed or is already running"
                ))
            }
        }
        let workspace = ALAgentCatalog.canonicalWorkspacePath(request.cwd)
        do {
            switch agent.kind {
            case .claude:
                try ALAgentCatalog.persistClaudeWorkspaceTrust(workspace)
            case .traeCli:
                try ALAgentCatalog.persistTraeWorkspaceTrust(workspace)
            case .codex:
                try ALAgentCatalog.persistCodexWorkspaceTrust(workspace)
            default:
                break
            }
        } catch {
            return .failure(ChannelAgentLaunchError(
                code: "workspace_trust_failed",
                detail: error.localizedDescription
            ))
        }
        var arguments: [String]
        if let rawEffort = request.reasoningEffort {
            guard let effort = ALAgentReasoningEffort(rawValue: rawEffort),
                  let managed = try? agent.managedInteractiveArguments(
                    model: request.modelID,
                    resumeSessionID: request.resumeSessionID,
                    executionMode: request.executionMode,
                    reasoningEffort: effort,
                    trustedWorkspace: workspace
                  ) else {
                return .failure(ChannelAgentLaunchError(
                    code: "invalid_reasoning_effort",
                    detail: "Unsupported reasoning effort \(rawEffort) for \(agent.displayName)"
                ))
            }
            arguments = managed
        } else {
            arguments = agent.interactiveArguments(
                model: request.modelID,
                resumeSessionID: request.resumeSessionID,
                executionMode: request.executionMode,
                trustedWorkspace: workspace
            )
        }
        if !request.extraArguments.isEmpty {
            arguments.append(contentsOf: request.extraArguments)
        }
        let command = ([binary] + arguments).map(Ghostty.Shell.quote).joined(separator: " ")
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = workspace
        config.command = command
        if let context = request.runContext {
            config.environmentVariables["ADECK_RUN_ID"] = context.runID
            config.environmentVariables["ADECK_PARENT_RUN_ID"] = context.parentRunID ?? ""
            config.environmentVariables["ADECK_ROOT_RUN_ID"] = context.rootRunID
            config.environmentVariables["ADECK_DEFINITION_ID"] = context.definitionID ?? ""
            config.environmentVariables["ADECK_RUN_ROLE"] = context.role.rawValue
            config.environmentVariables["ADECK_NOTIFICATION_POLICY"] =
                context.notificationPolicy.rawValue
        }
        for (key, value) in request.environmentVariables where key.hasPrefix("ADECK_") {
            config.environmentVariables[key] = value
        }
        if request.hostInAdeckDaemon || request.runContext?.role == .worker {
            guard let app = ghostty.app else {
                return .failure(ChannelAgentLaunchError(code: "ghostty_unavailable", detail: "Terminal runtime unavailable"))
            }
            let surface = Ghostty.SurfaceView(app, baseConfig: config)
            let conversationID = request.conversationID
                ?? AdeckDaemonStore.shared.selectedConversationID
                ?? AdeckDaemonStore.shared.snapshot?.id
                ?? request.runContext?.rootRunID
                ?? "default"
            _ = AdeckDaemonWindowController.shared(ghostty).attachChildTab(
                surface: surface,
                conversationID: conversationID,
                runID: request.runID ?? request.runContext?.rootRunID,
                ticketID: request.ticketID,
                dispatchID: request.dispatchID ?? request.runContext?.runID ?? surface.id.uuidString,
                agentID: agent.id,
                agentDisplayName: agent.displayName,
                workspacePath: workspace,
                title: request.taskTitle
            )
            return .success(surface.id.uuidString)
        }

        let controller: TerminalController
        if let parent = TerminalController.preferredParent?.window,
           let tab = TerminalController.newTab(ghostty, from: parent, withBaseConfig: config) {
            controller = tab
        } else {
            controller = TerminalController.newWindow(ghostty, withBaseConfig: config)
        }
        guard let surfaceID = controller.surfaceTree.first?.id.uuidString else {
            return .failure(ChannelAgentLaunchError(code: "surface_creation_failed", detail: "Failed to create terminal surface"))
        }
        return .success(surfaceID)
    }

    // MARK: - Global State

    func setSecureInput(_ mode: Ghostty.SetSecureInput) {
        let input = SecureInput.shared
        switch mode {
        case .on:
            input.global = true

        case .off:
            input.global = false

        case .toggle:
            input.global.toggle()
        }
        self.menuSecureInput?.state = if input.global { .on } else { .off }
        UserDefaults.ghostty.set(input.global, forKey: "SecureInput")
    }

    // MARK: - IB Actions

    @IBAction func openConfig(_ sender: Any?) {
        AdeckHUDManager.shared.showSettings()
    }

    @IBAction func reloadConfig(_ sender: Any?) {
        ghostty.reloadConfig()
    }

    @IBAction func toggleAgentIsland(_ sender: Any?) {
        // The notch "Agent Island" is permanently retired; agent management is
        // done via the status-bar icon. Kept as a no-op so the legacy menu
        // selector (if any binding still references it) doesn't crash.
    }

    @IBAction func checkForUpdates(_ sender: Any?) {
        updateController.checkForUpdates()
        // UpdateSimulator.happyPath.simulate(with: updateViewModel)
    }

    @objc private func onCheckForUpdatesNotification(_ notification: Notification) {
        updateController.checkForUpdates()
    }

    @objc private func onUpgradeToOfficialEditionNotification(_ notification: Notification) {
        updateController.upgradeStandaloneToOfficial()
    }

    @MainActor
    @objc private func onRelaunchForLanguageChange(_ notification: Notification) {
        relaunchApplicationForLanguageChange()
    }

    @MainActor
    private func relaunchApplicationForLanguageChange() {
        guard UpdateHandoverCoordinator.shared.pendingRelaunchReason != .languageChange else {
            return
        }
        UpdateHandoverCoordinator.shared.markPendingRelaunch(reason: .languageChange)
        HangDiagnostics.shared.noteExpectedTermination("language-change-relaunch")
        NSApp.terminate(nil)
    }

    /// Spawn a detached helper that waits for this process to exit and then
    /// reopens the exact same `.app` bundle so the newly selected language
    /// applies cleanly across every subsystem.
    private func scheduleBundleRelaunchAfterExit(
        bundleURL: URL = Bundle.main.bundleURL,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier
    ) {
        guard bundleURL.pathExtension == "app" else {
            AppDelegate.logger.warning(
                "Skipping language-change relaunch because bundle is not a .app: \(bundleURL.path, privacy: .public)"
            )
            return
        }

        let script = """
        trap '' HUP
        pid="$1"
        bundle="$2"
        attempts=0
        while kill -0 "$pid" 2>/dev/null && [ "$attempts" -lt 100 ]; do
            sleep 0.1
            attempts=$((attempts + 1))
        done
        /usr/bin/open "$bundle"
        """

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "_", String(pid), bundleURL.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            AppDelegate.logger.error(
                "Failed to launch language-change relaunch helper: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    @MainActor
    @IBAction func newWindow(_ sender: Any?) {
        if isBackgroundOnlyLoginSession, TerminalController.all.isEmpty {
            restorePersistedSessionOrCreateWindow()
            return
        }
        _ = TerminalController.newWindow(ghostty)
    }

    @IBAction func newTab(_ sender: Any?) {
        _ = TerminalController.newTab(
            ghostty,
            from: TerminalController.preferredParent?.window
        )
    }

    @MainActor
    @IBAction func newVisualAgentSession(_ sender: Any?) {
        _ = VisualAgentSessionLauncher.openCreationCanvas(
            ghostty: ghostty,
            anchorWindow: TerminalController.preferredParent?.window
        )
    }

    @IBAction func showAdeckDaemon(_ sender: Any?) {
        guard ExperimentalFeaturesSettings.isAdeckDaemonEnabled() else {
            AdeckHUDManager.shared.showExperimentalSettings()
            return
        }
        AdeckDaemonWindowController.shared(ghostty).present()
    }

    @IBAction func showScheduledTasks(_ sender: Any?) {
        guard ExperimentalFeaturesSettings.isAdeckDaemonEnabled() else {
            AdeckHUDManager.shared.showExperimentalSettings()
            return
        }
        AdeckDaemonWindowController.shared(ghostty).present(section: .cron)
    }

    @MainActor
    @objc private func onExperimentalFeaturesDidChange(_ notification: Notification) {
        if ExperimentalFeaturesSettings.isAdeckDaemonEnabled() {
            Task { @MainActor in
                _ = await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 4.0)
                await AdeckDaemonRemoteBridge.shared.syncAllConfiguredHosts()
            }
        } else {
            // Keep the underlying AdeckDaemon core daemon running for unified
            // remote SSH and hook status bridging; only hide the experimental UI.
            AdeckDaemonWindowController.existingShared?.window?.orderOut(nil)
        }
        PersonalAIVaultService.shared.handleExperimentalFeatureToggleChange(
            enabled: ExperimentalFeaturesSettings.isPersonalAIVaultEnabled()
        )
    }

    @IBAction func showAgentSessionHistory(_ sender: Any?) {
        AgentSessionHistoryWindowController.shared.present()
    }

    @IBAction func showTokenUsageDashboard(_ sender: Any?) {
        TokenUsageWindowController.shared.present()
    }

    @MainActor
    @objc private func onShowTokenUsage(_ notification: Notification) {
        TokenUsageWindowController.shared.present()
    }

    private func localizeMainMenu() {
        func localize(_ menu: NSMenu) {
            menu.title = String(localized: String.LocalizationValue(menu.title))
            for item in menu.items {
                item.title = String(localized: String.LocalizationValue(item.title))
                if let submenu = item.submenu {
                    localize(submenu)
                }
            }
        }

        if let mainMenu = NSApp.mainMenu {
            localize(mainMenu)
        }
        menuOpenAgentConfig?.isHidden = true
    }

    @IBAction func closeAllWindows(_ sender: Any?) {
        TerminalController.closeAllWindows()
        AboutController.shared.hide()
    }

    @IBAction func showAbout(_ sender: Any?) {
        AboutController.shared.show()
    }

    @IBAction func showHelp(_ sender: Any) {
        guard let url = URL(string: "https://github.com/tbruceyu/adeck") else { return }
        NSWorkspace.shared.open(url)
    }

    @IBAction func toggleSecureInput(_ sender: Any) {
        setSecureInput(.toggle)
    }

    @IBAction func toggleQuickTerminal(_ sender: Any) {
        ALManager.shared.toggleQuickTerminal(ghostty: ghostty)
    }

    /// Toggles visibility of all Adeck terminal windows. When hidden, activates Adeck as the frontmost application
    @IBAction func toggleVisibility(_ sender: Any) {
        // If we have focus, then we hide all windows.
        if NSApp.isActive {
            // Toggle visibility doesn't do anything if the focused window is native
            // fullscreen. This is only relevant if Ghostty is active.
            guard let keyWindow = NSApp.keyWindow,
                  !keyWindow.styleMask.contains(.fullScreen) else { return }

            NSApp.hide(nil)
            return
        }

        // If we're not active, we want to become active
        NSApp.activate(ignoringOtherApps: true)

        // Bring all windows to the front. Note: we don't use NSApp.unhide because
        // that will unhide ALL hidden windows. We want to only bring forward the
        // ones that we hid.
        hiddenState?.restore()
        hiddenState = nil
    }

    @IBAction func bringAllToFront(_ sender: Any) {
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }

        NSApplication.shared.arrangeInFront(sender)
    }

    @IBAction func undo(_ sender: Any?) {
        undoManager.undo()
    }

    @IBAction func redo(_ sender: Any?) {
        undoManager.redo()
    }

    private struct DerivedConfig {
        let initialWindow: Bool
        let shouldQuitAfterLastWindowClosed: Bool

        init() {
            self.initialWindow = true
            self.shouldQuitAfterLastWindowClosed = false
        }

        init(_ config: Ghostty.Config) {
            self.initialWindow = config.initialWindow
            self.shouldQuitAfterLastWindowClosed = config.shouldQuitAfterLastWindowClosed
        }
    }

    struct ToggleVisibilityState {
        let hiddenWindows: [Weak<NSWindow>]
        let keyWindow: Weak<NSWindow>?

        fileprivate init() {
            // We need to know the key window so that we can bring focus back to the
            // right window if it was hidden.
            self.keyWindow = if let keyWindow = NSApp.keyWindow {
                .init(keyWindow)
            } else {
                nil
            }

            // We need to keep track of the windows that were visible because we only
            // want to bring back these windows if we remove the toggle.
            //
            // We also ignore fullscreen windows because they don't hide anyways.
            var visibleWindows = [Weak<NSWindow>]()
            NSApp.windows.filter {
                $0.isVisible &&
                !$0.styleMask.contains(.fullScreen)
            }.forEach { window in
                // We only keep track of selectedWindow if it's in a tabGroup,
                // so we can keep its selection state when restoring
                let windowToHide = window.tabGroup?.selectedWindow ?? window
                if !visibleWindows.contains(where: { $0.value === windowToHide }) {
                    visibleWindows.append(Weak(windowToHide))
                }
            }
            self.hiddenWindows = visibleWindows
        }

        func restore() {
            hiddenWindows.forEach { $0.value?.orderFrontRegardless() }
            keyWindow?.value?.makeKey()
        }
    }
}

// MARK: Menu

extension AppDelegate {
    /// This is called for the dock right-click menu.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        reloadDockMenu()
        return dockMenu
    }

    private func reloadDockMenu() {
        dockMenu = MainActor.assumeIsolated {
            AdeckHUDManager.shared.makeDockMenu()
        }
    }

    /// Setup all the images for our menu items.
    private func setupMenuImages() {
        // Note: This COULD Be done all in the xib file, but I find it easier to
        // modify this stuff as code.
        self.menuAbout?.setImageIfDesired(systemSymbolName: "info.circle")
        self.menuCheckForUpdates?.setImageIfDesired(systemSymbolName: "square.and.arrow.down")
        self.menuOpenConfig?.setImageIfDesired(systemSymbolName: "gear")
        self.menuReloadConfig?.setImageIfDesired(systemSymbolName: "arrow.trianglehead.2.clockwise.rotate.90")
        self.menuSecureInput?.setImageIfDesired(systemSymbolName: "lock.display")
        self.menuNewWindow?.setImageIfDesired(systemSymbolName: "macwindow.badge.plus")
        self.menuNewTab?.setImageIfDesired(systemSymbolName: "macwindow")
        installVisualAgentMenuItemsIfNeeded()
        self.menuSplitRight?.setImageIfDesired(systemSymbolName: "rectangle.righthalf.inset.filled")
        self.menuSplitLeft?.setImageIfDesired(systemSymbolName: "rectangle.leadinghalf.inset.filled")
        self.menuSplitUp?.setImageIfDesired(systemSymbolName: "rectangle.tophalf.inset.filled")
        self.menuSplitDown?.setImageIfDesired(systemSymbolName: "rectangle.bottomhalf.inset.filled")
        self.menuClose?.setImageIfDesired(systemSymbolName: "xmark")
        self.menuPasteSelection?.setImageIfDesired(systemSymbolName: "doc.on.clipboard.fill")
        self.menuIncreaseFontSize?.setImageIfDesired(systemSymbolName: "textformat.size.larger")
        self.menuResetFontSize?.setImageIfDesired(systemSymbolName: "textformat.size")
        self.menuDecreaseFontSize?.setImageIfDesired(systemSymbolName: "textformat.size.smaller")
        self.menuCommandPalette?.setImageIfDesired(systemSymbolName: "filemenu.and.selection")
        self.menuQuickTerminal?.setImageIfDesired(systemSymbolName: "apple.terminal")
        self.menuChangeTabTitle?.setImageIfDesired(systemSymbolName: "pencil.line")
        self.menuTerminalInspector?.setImageIfDesired(systemSymbolName: "scope")
        self.menuReadonly?.setImageIfDesired(systemSymbolName: "eye.fill")
        self.menuSetAsDefaultTerminal?.setImageIfDesired(systemSymbolName: "star.fill")
        self.menuToggleFullScreen?.setImageIfDesired(systemSymbolName: "square.arrowtriangle.4.outward")
        self.menuToggleVisibility?.setImageIfDesired(systemSymbolName: "eye")
        self.menuZoomSplit?.setImageIfDesired(systemSymbolName: "arrow.up.left.and.arrow.down.right")
        self.menuPreviousSplit?.setImageIfDesired(systemSymbolName: "chevron.backward.2")
        self.menuNextSplit?.setImageIfDesired(systemSymbolName: "chevron.forward.2")
        self.menuEqualizeSplits?.setImageIfDesired(systemSymbolName: "inset.filled.topleft.topright.bottomleft.bottomright.rectangle")
        self.menuSelectSplitLeft?.setImageIfDesired(systemSymbolName: "arrow.left")
        self.menuSelectSplitRight?.setImageIfDesired(systemSymbolName: "arrow.right")
        self.menuSelectSplitAbove?.setImageIfDesired(systemSymbolName: "arrow.up")
        self.menuSelectSplitBelow?.setImageIfDesired(systemSymbolName: "arrow.down")
        self.menuMoveSplitDividerUp?.setImageIfDesired(systemSymbolName: "arrow.up.to.line")
        self.menuMoveSplitDividerDown?.setImageIfDesired(systemSymbolName: "arrow.down.to.line")
        self.menuMoveSplitDividerLeft?.setImageIfDesired(systemSymbolName: "arrow.left.to.line")
        self.menuMoveSplitDividerRight?.setImageIfDesired(systemSymbolName: "arrow.right.to.line")
        self.menuFloatOnTop?.setImageIfDesired(systemSymbolName: "square.filled.on.square")
        self.menuFindParent?.setImageIfDesired(systemSymbolName: "text.page.badge.magnifyingglass")
    }

    private func installVisualAgentMenuItemsIfNeeded() {
        let newAgentID = NSUserInterfaceItemIdentifier("dev.adeck.mac.menuNewVisualAgentSession")
        if let fileMenu = self.menuNewTab?.menu,
           !fileMenu.items.contains(where: { $0.identifier == newAgentID }),
           let newTabItem = self.menuNewTab {
            let item = NSMenuItem(
                title: String(localized: "New Agent Session"),
                action: #selector(TerminalController.newVisualAgentSession(_:)),
                keyEquivalent: "t"
            )
            item.keyEquivalentModifierMask = [.command, .option]
            item.identifier = newAgentID
            item.setImageIfDesired(systemSymbolName: "sparkles")
            let insertIndex = fileMenu.index(of: newTabItem) + 1
            fileMenu.insertItem(item, at: insertIndex)
        }

        let toggleVisualID = NSUserInterfaceItemIdentifier("dev.adeck.mac.menuToggleVisualAgentView")
        if let viewMenu = self.menuCommandPalette?.menu,
           !viewMenu.items.contains(where: { $0.identifier == toggleVisualID }),
           let paletteItem = self.menuCommandPalette {
            let item = NSMenuItem(
                title: String(localized: "View in Terminal"),
                action: #selector(TerminalController.toggleVisualAgentView(_:)),
                keyEquivalent: "e"
            )
            item.keyEquivalentModifierMask = [.command, .shift]
            item.identifier = toggleVisualID
            item.setImageIfDesired(systemSymbolName: "terminal")
            let insertIndex = viewMenu.index(of: paletteItem) + 1
            viewMenu.insertItem(item, at: insertIndex)
        }

        let replayTipsID = NSUserInterfaceItemIdentifier("dev.adeck.mac.menuReplayOnboardingTips")
        if let helpMenu = NSApp.helpMenu,
           !helpMenu.items.contains(where: { $0.identifier == replayTipsID }) {
            let item = NSMenuItem(
                title: String(localized: "Replay Onboarding Tips"),
                action: #selector(replayOnboardingTips(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.identifier = replayTipsID
            item.setImageIfDesired(systemSymbolName: "sparkles")
            helpMenu.addItem(.separator())
            helpMenu.addItem(item)
        }
    }

    @MainActor
    @objc func replayOnboardingTips(_ sender: Any?) {
        FloatingBubbleCoordinator.shared.replayFromHelpMenu()
    }

    /// Sync all of our menu item keyboard shortcuts with the Ghostty configuration.
    @MainActor private func syncMenuShortcuts(_ config: Ghostty.Config) {
        guard ghostty.readiness == .ready else { return }

        menuShortcutManager.reset()

        syncMenuShortcut(config, action: "check_for_updates", menuItem: self.menuCheckForUpdates)
        syncMenuShortcut(config, action: "open_config", menuItem: self.menuOpenConfig)
        syncMenuShortcut(config, action: "reload_config", menuItem: self.menuReloadConfig)
        syncMenuShortcut(config, action: "quit", menuItem: self.menuQuit)

        syncMenuShortcut(config, action: "new_window", menuItem: self.menuNewWindow)
        syncMenuShortcut(config, action: "new_tab", menuItem: self.menuNewTab)
        syncMenuShortcut(config, action: "close_surface", menuItem: self.menuClose)
        syncMenuShortcut(config, action: "close_tab", menuItem: self.menuCloseTab)
        syncMenuShortcut(config, action: "close_window", menuItem: self.menuCloseWindow)
        syncMenuShortcut(config, action: "close_all_windows", menuItem: self.menuCloseAllWindows)
        syncMenuShortcut(config, action: "new_split:right", menuItem: self.menuSplitRight)
        syncMenuShortcut(config, action: "new_split:left", menuItem: self.menuSplitLeft)
        syncMenuShortcut(config, action: "new_split:down", menuItem: self.menuSplitDown)
        syncMenuShortcut(config, action: "new_split:up", menuItem: self.menuSplitUp)

        syncMenuShortcut(config, action: "undo", menuItem: self.menuUndo)
        syncMenuShortcut(config, action: "redo", menuItem: self.menuRedo)
        syncMenuShortcut(config, action: "copy_to_clipboard", menuItem: self.menuCopy)
        syncMenuShortcut(config, action: "paste_from_clipboard", menuItem: self.menuPaste)
        syncMenuShortcut(config, action: "paste_from_selection", menuItem: self.menuPasteSelection)
        syncMenuShortcut(config, action: "select_all", menuItem: self.menuSelectAll)
        syncMenuShortcut(config, action: "start_search", menuItem: self.menuFind)
        syncMenuShortcut(config, action: "end_search", menuItem: self.menuHideFindBar)
        syncMenuShortcut(config, action: "search_selection", menuItem: self.menuSelectionForFind)
        syncMenuShortcut(config, action: "scroll_to_selection", menuItem: self.menuScrollToSelection)
        syncMenuShortcut(config, action: "navigate_search:next", menuItem: self.menuFindNext)
        syncMenuShortcut(config, action: "navigate_search:previous", menuItem: self.menuFindPrevious)

        syncMenuShortcut(config, action: "toggle_split_zoom", menuItem: self.menuZoomSplit)
        syncMenuShortcut(config, action: "goto_split:previous", menuItem: self.menuPreviousSplit)
        syncMenuShortcut(config, action: "goto_split:next", menuItem: self.menuNextSplit)
        syncMenuShortcut(config, action: "goto_split:up", menuItem: self.menuSelectSplitAbove)
        syncMenuShortcut(config, action: "goto_split:down", menuItem: self.menuSelectSplitBelow)
        syncMenuShortcut(config, action: "goto_split:left", menuItem: self.menuSelectSplitLeft)
        syncMenuShortcut(config, action: "goto_split:right", menuItem: self.menuSelectSplitRight)
        syncMenuShortcut(config, action: "resize_split:up,10", menuItem: self.menuMoveSplitDividerUp)
        syncMenuShortcut(config, action: "resize_split:down,10", menuItem: self.menuMoveSplitDividerDown)
        syncMenuShortcut(config, action: "resize_split:right,10", menuItem: self.menuMoveSplitDividerRight)
        syncMenuShortcut(config, action: "resize_split:left,10", menuItem: self.menuMoveSplitDividerLeft)
        syncMenuShortcut(config, action: "equalize_splits", menuItem: self.menuEqualizeSplits)
        syncMenuShortcut(config, action: "reset_window_size", menuItem: self.menuReturnToDefaultSize)

        syncMenuShortcut(config, action: "increase_font_size:1", menuItem: self.menuIncreaseFontSize)
        syncMenuShortcut(config, action: "decrease_font_size:1", menuItem: self.menuDecreaseFontSize)
        syncMenuShortcut(config, action: "reset_font_size", menuItem: self.menuResetFontSize)
        syncMenuShortcut(config, action: "prompt_surface_title", menuItem: self.menuChangeTitle)
        syncMenuShortcut(config, action: "prompt_tab_title", menuItem: self.menuChangeTabTitle)
        syncMenuShortcut(config, action: "toggle_quick_terminal", menuItem: self.menuQuickTerminal)
        syncMenuShortcut(config, action: "toggle_visibility", menuItem: self.menuToggleVisibility)
        syncMenuShortcut(config, action: "toggle_window_float_on_top", menuItem: self.menuFloatOnTop)
        syncMenuShortcut(config, action: "inspector:toggle", menuItem: self.menuTerminalInspector)
        syncMenuShortcut(config, action: "toggle_command_palette", menuItem: self.menuCommandPalette)

        syncMenuShortcut(config, action: "toggle_secure_input", menuItem: self.menuSecureInput)

        // This menu item is NOT synced with the configuration because it disables macOS
        // global fullscreen keyboard shortcut. The shortcut in the Ghostty config will continue
        // to work but it won't be reflected in the menu item.
        //
        // syncMenuShortcut(config, action: "toggle_fullscreen", menuItem: self.menuToggleFullScreen)

        // Dock menu
        reloadDockMenu()
    }

    @MainActor private func syncMenuShortcut(_ config: Ghostty.Config, action: String, menuItem: NSMenuItem?) {
        menuShortcutManager.syncMenuShortcut(config, action: action, menuItem: menuItem)
    }

    @MainActor func performGhosttyBindingMenuKeyEquivalent(with event: NSEvent) -> Bool {
        menuShortcutManager.performGhosttyBindingMenuKeyEquivalent(with: event)
    }

    /// Toggle the Edit menu between terminal mode and text-input editing mode.
    ///
    /// The default `copy_to_clipboard`/`paste_from_clipboard` bindings are `performable`,
    /// so they are intentionally excluded from the action->trigger reverse map and never
    /// become Edit menu key equivalents. When the terminal surface is focused this is fine
    /// because the surface handles Cmd+C/V/X directly, but when a native text input such as
    /// the search/find field is focused the surface yields focus and nothing routes the
    /// standard editing shortcuts to the field editor. While editing we install the
    /// macOS-standard Cmd+X/C/V/A equivalents so cut/copy/paste/select-all work, then
    /// restore the configuration-driven state once the terminal regains focus.
    @MainActor func updateEditMenuForTextInput(_ isTextInput: Bool) {
        guard isTextInput != textInputEditingActive else { return }
        textInputEditingActive = isTextInput

        if isTextInput {
            setEditMenuShortcut(menuUndo, "z")
            setEditMenuShortcut(menuRedo, "z", modifiers: [.command, .shift])
            setEditMenuShortcut(menuCut, "x")
            setEditMenuShortcut(menuCopy, "c")
            setEditMenuShortcut(menuPaste, "v")
            setEditMenuShortcut(menuSelectAll, "a")
        } else {
            // Re-sync Undo/Redo/Copy/Paste/Select All from configuration (which strips
            // the standard equivalents back out) and rebuild the MenuShortcutManager
            // cache. Cut has no Ghostty binding so we clear it explicitly.
            syncMenuShortcuts(ghostty.config)
            menuCut?.keyEquivalent = ""
            menuCut?.keyEquivalentModifierMask = []
        }
    }

    @MainActor private func setEditMenuShortcut(
        _ item: NSMenuItem?,
        _ key: String,
        modifiers: NSEvent.ModifierFlags = .command
    ) {
        item?.keyEquivalent = key
        item?.keyEquivalentModifierMask = modifiers
    }
}

// MARK: Floating Windows

extension AppDelegate {
    func syncFloatOnTopMenu(_ window: NSWindow?) {
        guard let window = (window ?? NSApp.keyWindow) as? TerminalWindow else {
            // If some other window became key we always turn this off
            self.menuFloatOnTop?.state = .off
            return
        }

        self.menuFloatOnTop?.state = window.level == .floating ? .on : .off
    }

    @IBAction func floatOnTop(_ menuItem: NSMenuItem) {
        menuItem.state = menuItem.state == .on ? .off : .on
        guard let window = NSApp.keyWindow else { return }
        window.level = menuItem.state == .on ? .floating : .normal
    }

    @IBAction func useAsDefault(_ sender: NSMenuItem) {
        let ud = UserDefaults.ghostty
        let key = TerminalWindow.defaultLevelKey
        if menuFloatOnTop?.state == .on {
            ud.set(NSWindow.Level.floating, forKey: key)
        } else {
            ud.removeObject(forKey: key)
        }
    }

    @IBAction func setAsDefaultTerminal(_ sender: NSMenuItem) {
        NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: .unixExecutable) { error in
            guard let error else { return }
            Task { @MainActor in
                let alert = NSAlert()
                alert.messageText = String(localized: "Failed to Set Default Terminal")
                alert.informativeText = String(localized: """
                Adeck could not be set as the default terminal application.

                Error: \(error.localizedDescription)
                """)
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }
}

// MARK: NSMenuItemValidation

extension AppDelegate: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(showAdeckDaemon(_:)):
            let enabled = ExperimentalFeaturesSettings.isAdeckDaemonEnabled()
            item.isHidden = !enabled
            return enabled

        case #selector(setAsDefaultTerminal(_:)):
            return NSWorkspace.shared.defaultTerminal != Bundle.main.bundleURL

        case #selector(floatOnTop(_:)),
            #selector(useAsDefault(_:)):
            // Float on top items only active if the key window is a primary
            // terminal window (not quick terminal).
            return NSApp.keyWindow is TerminalWindow

        case #selector(undo(_:)):
            if undoManager.canUndo {
                item.title = String(localized: "Undo \(undoManager.undoActionName)")
            } else {
                item.title = String(localized: "Undo")
            }
            return undoManager.canUndo

        case #selector(redo(_:)):
            if undoManager.canRedo {
                item.title = String(localized: "Redo \(undoManager.redoActionName)")
            } else {
                item.title = String(localized: "Redo")
            }
            return undoManager.canRedo

        default:
            return true
        }
    }
}

// MARK: - Termination Flow

extension AppDelegate {
    @MainActor
    func terminate() -> NSApplication.TerminateReply {
        let controllersNeedConfirmation = NSApplication.shared.windows
            .compactMap { $0.windowController as? BaseTerminalController }
            .filter { !$0.windowCanBeClosedWithoutConfirmation() }

        guard !controllersNeedConfirmation.isEmpty else {
            return .terminateNow
        }

        if controllersNeedConfirmation.count == 1 {
            Task {
                let response = await controllersNeedConfirmation[0].confirmCloseAsync(
                    messageText: String(localized: "Quit Adeck?"),
                    informativeText: String(localized: "The terminal still has a running process. If you quit, the process will be killed."),
                    confirmButtonTitle: String(localized: "Terminate"),
                )

                if [.OK, .alertFirstButtonReturn].contains(response) {
                    await NSApp.reply(toApplicationShouldTerminate: true)
                } else {
                    await NSApp.reply(toApplicationShouldTerminate: false)
                }
            }

            return .terminateLater
        } else {
            let alert = NSAlert.reviewWindowsAlert(
                messageText: String(localized: "You have \(controllersNeedConfirmation.count) windows with running processes. Do you want to review these windows before quitting?")
            )

            switch alert.runModal() {
            case .alertFirstButtonReturn:
                reviewWindows(controllersNeedConfirmation)
                return .terminateLater
            case .alertSecondButtonReturn:
                return .terminateNow
            default:
                return .terminateCancel
            }
        }
    }

    @MainActor
    private func reviewWindows(_ controllers: [BaseTerminalController]) {
        // Capture the full open session before closing reviewed windows one by
        // one; if the user cancels mid-review, resume normal persistence for
        // whichever windows remain open.
        let saveState = ghostty.config.sessionRestore ? ghostty.config.windowSaveState : "never"
        SessionPersistence.flushTitleMetadata()
        SessionPersistence.save(windowSaveState: saveState)
        SessionPersistence.beginTermination()

        Task { @MainActor in
            for controller in controllers {
                let response = await controller.confirmCloseAsync(
                    messageText: "Quit Adeck?",
                    informativeText: "The terminal still has a running process. If you quit, the process will be killed.",
                    confirmButtonTitle: "Terminate",
                )

                if [.OK, .alertFirstButtonReturn].contains(response) {
                    // Close this window and until next review is cancelled
                    controller.window?.close()
                    continue
                } else {
                    SessionPersistence.cancelTermination(configProvider: { [weak self] in
                        guard let self, self.ghostty.config.sessionRestore else { return "never" }
                        return self.ghostty.config.windowSaveState
                    })
                    NSApp.reply(toApplicationShouldTerminate: false)
                    // Cancel the review
                    return
                }
            }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }
}
