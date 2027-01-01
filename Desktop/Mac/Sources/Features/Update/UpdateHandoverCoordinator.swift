import AdeckCore
import Cocoa
import AdeckHUD
import Foundation
import OSLog

/// Metadata written right before app exit so the relaunched process knows why
/// the previous instance terminated and whether to force a one-shot session
/// restore even if the user disabled persistent session restore.
struct RelaunchHandoverMetadata: Codable, Equatable, Sendable {
    static let currentVersion = 1

    enum Reason: String, Codable, Equatable, Sendable {
        case sparkleUpdate = "sparkle_update"
        case localReleaseRelaunch = "local_release_relaunch"
        case languageChange = "language_change"
        case normalQuit = "normal_quit"

        var isPlannedUpdateRelaunch: Bool {
            switch self {
            case .sparkleUpdate, .localReleaseRelaunch, .languageChange:
                return true
            case .normalQuit:
                return false
            }
        }

        /// True only for app upgrade relaunches (Sparkle update or local release upgrade),
        /// where previously running coding agents and AdeckDaemon tasks should auto-resume.
        var isUpgradeRelaunch: Bool {
            switch self {
            case .sparkleUpdate, .localReleaseRelaunch:
                return true
            case .languageChange, .normalQuit:
                return false
            }
        }
    }

    let version: Int
    let reason: Reason
    let forceRestoreOnNextLaunch: Bool
    let createdAt: Date
    let sourceVersion: String?
    let targetVersion: String?
    let liveTerminalAgentCount: Int
    let activeAdeckDaemonItemCount: Int
}

/// Intent file written externally by `release.sh --relaunch` before sending
/// AppleScript quit so Adeck knows the incoming quit is a planned local update.
struct LocalReleaseRelaunchIntent: Codable, Equatable, Sendable {
    let version: Int
    let reason: String
    let requestedAt: Date
    let targetBundlePath: String?
}

/// Coordinates update handover signals between Sparkle, `release.sh --relaunch`,
/// `AppDelegate`, terminal session persistence, and AdeckDaemon handover recovery.
@MainActor
final class UpdateHandoverCoordinator {
    static let shared = UpdateHandoverCoordinator()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "UpdateHandoverCoordinator"
    )

    static let localIntentFreshnessWindow: TimeInterval = 30
    static let handoverForceRestoreTTL: TimeInterval = 15 * 60

    struct ActiveWorkSummary: Equatable, Sendable {
        /// Live terminal agents that satisfy every auto-resume prerequisite
        /// (setting enabled, crash-loop guard clear, CLI supports resume, valid
        /// session ID) and are currently idle.
        let autoResumableIdleTerminalAgents: Int
        /// Live terminal agents that can reopen via `--resume`, but are
        /// currently busy / awaiting approval (restart interrupts the active
        /// turn; only session history reopens).
        let autoResumableBusyTerminalAgents: Int
        /// Live terminal agents that cannot auto-resume (auto-resume disabled,
        /// crash-loop guard tripped, CLI unsupported, or no session ID yet).
        let manualOnlyTerminalAgents: Int

        let isAutoResumeSettingEnabled: Bool
        let isCrashLoopSuppressed: Bool

        let activeAdeckDaemonChildTabs: Int
        let activeDAGProjects: Int
        let activeCoordinatorRuns: Int
        let activeDaemonDispatches: Int
        let daemonSurvivesAppRestart: Bool

        init(
            autoResumableIdleTerminalAgents: Int = 0,
            autoResumableBusyTerminalAgents: Int = 0,
            manualOnlyTerminalAgents: Int = 0,
            isAutoResumeSettingEnabled: Bool = true,
            isCrashLoopSuppressed: Bool = false,
            activeAdeckDaemonChildTabs: Int = 0,
            activeDAGProjects: Int = 0,
            activeCoordinatorRuns: Int = 0,
            activeDaemonDispatches: Int = 0,
            daemonSurvivesAppRestart: Bool = true
        ) {
            self.autoResumableIdleTerminalAgents = autoResumableIdleTerminalAgents
            self.autoResumableBusyTerminalAgents = autoResumableBusyTerminalAgents
            self.manualOnlyTerminalAgents = manualOnlyTerminalAgents
            self.isAutoResumeSettingEnabled = isAutoResumeSettingEnabled
            self.isCrashLoopSuppressed = isCrashLoopSuppressed
            self.activeAdeckDaemonChildTabs = activeAdeckDaemonChildTabs
            self.activeDAGProjects = activeDAGProjects
            self.activeCoordinatorRuns = activeCoordinatorRuns
            self.activeDaemonDispatches = activeDaemonDispatches
            self.daemonSurvivesAppRestart = daemonSurvivesAppRestart
        }

        var liveTerminalAgents: Int {
            autoResumableIdleTerminalAgents
                + autoResumableBusyTerminalAgents
                + manualOnlyTerminalAgents
        }

        var autoResumableTerminalAgents: Int {
            autoResumableIdleTerminalAgents + autoResumableBusyTerminalAgents
        }

        var activeBotTasks: Int {
            activeCoordinatorRuns + activeDaemonDispatches + activeDAGProjects
        }

        var totalAdeckDaemonItems: Int {
            activeAdeckDaemonChildTabs + activeBotTasks
        }

        var hasActiveWork: Bool {
            liveTerminalAgents > 0 || totalAdeckDaemonItems > 0
        }
    }

    struct HandoverNotice: Equatable, Sendable {
        enum Tone: Equatable, Sendable {
            case info
            case warning
        }

        let title: String
        let message: String
        let tone: Tone
    }

    private let baseDirectoryURL: URL
    private(set) var pendingRelaunchReason: RelaunchHandoverMetadata.Reason?
    private(set) var pendingTargetVersion: String?
    private(set) var consumedLaunchMetadata: RelaunchHandoverMetadata?

    init(baseDirectoryURL: URL? = nil) {
        if let baseDirectoryURL {
            self.baseDirectoryURL = baseDirectoryURL
        } else {
            let bundleID = Bundle.main.bundleIdentifier ?? "dev.adeck.mac"
            self.baseDirectoryURL = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(bundleID, isDirectory: true)
        }
    }

    var relaunchIntentURL: URL {
        baseDirectoryURL.appendingPathComponent("relaunch-intent.json")
    }

    var relaunchHandoverURL: URL {
        baseDirectoryURL.appendingPathComponent("relaunch-handover.json")
    }

    /// Mark that the running process is about to quit for an update relaunch.
    func markPendingRelaunch(
        reason: RelaunchHandoverMetadata.Reason,
        targetVersion: String? = nil
    ) {
        pendingRelaunchReason = reason
        if let targetVersion, !targetVersion.isEmpty {
            pendingTargetVersion = targetVersion
        }
    }

    /// Clear any pending update relaunch marker (for example if an update is canceled).
    func clearPendingRelaunch() {
        pendingRelaunchReason = nil
        pendingTargetVersion = nil
    }

    /// Read and delete `relaunch-intent.json` written by `release.sh --relaunch`.
    /// Returns `true` only if the intent exists and was created within `maxAge`.
    @discardableResult
    func consumeLocalReleaseIntentIfFresh(
        maxAge: TimeInterval = UpdateHandoverCoordinator.localIntentFreshnessWindow,
        now: Date = Date()
    ) -> Bool {
        let url = relaunchIntentURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return false
        }
        defer {
            try? FileManager.default.removeItem(at: url)
        }

        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let intent = try decoder.decode(LocalReleaseRelaunchIntent.self, from: data)
            let age = abs(now.timeIntervalSince(intent.requestedAt))
            guard intent.version == 1, age <= maxAge else {
                Self.logger.info("Ignoring stale local relaunch intent (age=\(age, privacy: .public)s)")
                return false
            }
            markPendingRelaunch(reason: .localReleaseRelaunch)
            Self.logger.info("Accepted local release relaunch intent")
            return true
        } catch {
            Self.logger.warning("Failed to decode relaunch-intent.json: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Resolve the effective termination reason for the current shutdown.
    func resolvedTerminationReason(updateController: UpdateController?) -> RelaunchHandoverMetadata.Reason {
        if let pendingRelaunchReason {
            return pendingRelaunchReason
        }
        if updateController?.shouldTerminateWithoutWarning == true {
            return .sparkleUpdate
        }
        return .normalQuit
    }

    /// Refresh live `adeck-daemon` health (including background Feishu/WeChat/Cron
    /// Bot turns and dispatches) before capturing an accurate pre-upgrade summary.
    func captureActiveWorkSummaryRefreshingDaemon() async -> ActiveWorkSummary {
        await AdeckDaemonSupervisor.shared.refreshStatus()
        return captureActiveWorkSummary()
    }

    /// Count active coding agents (classified by actual auto-resume capability
    /// and in-flight busy status) and AdeckDaemon Bot tasks across open windows
    /// and the background `adeck-daemon` service.
    func captureActiveWorkSummary() -> ActiveWorkSummary {
        let isAutoResumeSettingEnabled = RecoveryCrashLoopGuard.shared.isAutoResumeAgentsEnabled
        let isCrashLoopSuppressed = !RecoveryCrashLoopGuard.shared.allowAutoContinue
        let globalAutoResumeAllowed = isAutoResumeSettingEnabled && !isCrashLoopSuppressed

        let terminalSurfaces = TerminalController.all.flatMap { $0.surfaceTree.map { $0 } }
        let groupIDs = Set(terminalSurfaces.compactMap { $0.surfaceModel?.foregroundPID })
        let processGroups = Ghostty.Surface.processIdentitiesByGroup(groupIDs)

        var autoResumableIdle = 0
        var autoResumableBusy = 0
        var manualOnly = 0

        for surface in terminalSurfaces {
            let fgPID = surface.surfaceModel?.foregroundPID
            let processes = fgPID.flatMap { processGroups[$0] } ?? []
            let extracted = AgentLaunchFlagsExtractor.extract(from: processes)
            let hookMatch = AdeckHUDManager.shared.session(forSurfaceId: surface.id.uuidString)
            let hookAgentID = hookMatch.map {
                AgentResumeCommand.canonicalAgentID(
                    AgentSessionRecord.source(forSessionSource: $0.session.source).id
                )
            }
            let hookMatchesForeground: Bool = {
                guard let hookMatch, let cliPid = hookMatch.session.cliPid, cliPid > 0 else {
                    return false
                }
                if processes.contains(where: { $0.pid == Int(cliPid) }) {
                    return true
                }
                return Ghostty.Surface.processIdentity(forPID: Int(cliPid)) != nil
            }()

            guard let liveAgentID = extracted?.agentID ?? (hookMatchesForeground ? hookAgentID : nil) else {
                continue
            }

            // Mirror `SurfaceView_AppKit.resolveResumeHintForSave` priority order
            // (without blocking the main thread on disk scans) to check whether
            // a valid resumable session ID + command exists right now.
            var resolvedSessionID: String?
            if let hookMatch, hookAgentID == liveAgentID,
               let sid = hookMatch.session.realProviderSessionId(sessionId: hookMatch.sessionId) {
                resolvedSessionID = sid
            }
            if resolvedSessionID == nil,
               let argvSID = extracted?.sessionIDFromArgv,
               !SessionSnapshot.isSyntheticSessionId(argvSID) {
                resolvedSessionID = argvSID
            }
            if resolvedSessionID == nil,
               let existing = surface.restoredAgentSession,
               existing.agentID == liveAgentID,
               !SessionSnapshot.isSyntheticSessionId(existing.sessionID) {
                resolvedSessionID = existing.sessionID
            }

            let canBuildResumeCommand = TerminalRestoredAgentSession(
                agentID: liveAgentID,
                sessionID: resolvedSessionID,
                wasAgentRunningAtSave: true,
                launchArguments: extracted?.safeArguments ?? [],
                executableOverride: extracted?.executableOverride
            ) != nil

            let isBusyInFlight: Bool = {
                guard let status = hookMatch?.session.status else { return false }
                switch status {
                case .idle, .errored:
                    return false
                case .processing, .running, .waitingApproval, .waitingQuestion:
                    return true
                }
            }()

            if globalAutoResumeAllowed && canBuildResumeCommand {
                if isBusyInFlight {
                    autoResumableBusy += 1
                } else {
                    autoResumableIdle += 1
                }
            } else {
                manualOnly += 1
            }
        }

        let activeAdeckDaemonChildTabs = AdeckDaemonWindowController.activeChildTabCount
        let activeDAGProjects = 0
        let daemonHealth = AdeckDaemonSupervisor.shared.health
        let activeCoordinatorRuns = max(
            AdeckDaemonRuntime.shared.activeRunCountSync,
            daemonHealth?.activeCoordinatorTurns ?? 0,
            AdeckDaemonDebugStore.shared.activeCoordinatorCount
        )
        let activeDaemonDispatches = max(
            daemonHealth?.activeDispatches ?? 0,
            AdeckDaemonStore.shared.dispatches.filter(\.isActiveState).count
        )
        let daemonSurvivesAppRestart = AdeckDaemonSupervisor.shared.status.isRunning

        return ActiveWorkSummary(
            autoResumableIdleTerminalAgents: autoResumableIdle,
            autoResumableBusyTerminalAgents: autoResumableBusy,
            manualOnlyTerminalAgents: manualOnly,
            isAutoResumeSettingEnabled: isAutoResumeSettingEnabled,
            isCrashLoopSuppressed: isCrashLoopSuppressed,
            activeAdeckDaemonChildTabs: activeAdeckDaemonChildTabs,
            activeDAGProjects: activeDAGProjects,
            activeCoordinatorRuns: activeCoordinatorRuns,
            activeDaemonDispatches: activeDaemonDispatches,
            daemonSurvivesAppRestart: daemonSurvivesAppRestart
        )
    }

    /// Atomically persist handover metadata for the next launch.
    func writeRelaunchMetadata(_ metadata: RelaunchHandoverMetadata) {
        let url = relaunchHandoverURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(metadata)
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            Self.logger.error("Failed to write relaunch-handover.json: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Remove any stale handover metadata file (for example on a normal quit).
    func clearRelaunchMetadata() {
        try? FileManager.default.removeItem(at: relaunchHandoverURL)
    }

    /// Read and delete `relaunch-handover.json` once on startup.
    @discardableResult
    func consumeRelaunchMetadata(now: Date = Date()) -> RelaunchHandoverMetadata? {
        let url = relaunchHandoverURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            consumedLaunchMetadata = nil
            return nil
        }
        defer {
            try? FileManager.default.removeItem(at: url)
        }

        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let metadata = try decoder.decode(RelaunchHandoverMetadata.self, from: data)
            guard metadata.version == RelaunchHandoverMetadata.currentVersion else {
                consumedLaunchMetadata = nil
                return nil
            }
            let age = abs(now.timeIntervalSince(metadata.createdAt))
            if (metadata.forceRestoreOnNextLaunch || metadata.reason.isUpgradeRelaunch)
                && age > Self.handoverForceRestoreTTL {
                Self.logger.info("Ignoring stale relaunch handover metadata (age=\(age, privacy: .public)s)")
                consumedLaunchMetadata = nil
                return nil
            }
            consumedLaunchMetadata = metadata
            return metadata
        } catch {
            Self.logger.warning("Failed to decode relaunch-handover.json: \(error.localizedDescription, privacy: .public)")
            consumedLaunchMetadata = nil
            return nil
        }
    }

    /// Whether the consumed startup handover requests a one-shot forced session restore.
    var shouldForceRestoreOnLaunch: Bool {
        consumedLaunchMetadata?.forceRestoreOnNextLaunch == true
    }

    /// Whether the consumed startup handover is an upgrade relaunch that may
    /// automatically resume previously running agents.
    var shouldAutoResumeAgentsOnLaunch: Bool {
        consumedLaunchMetadata?.reason.isUpgradeRelaunch == true
    }

    /// Structured, honest pre-restart notice describing what will reopen, what
    /// will be interrupted, and how background Bot tasks behave across restart.
    func activeWorkHandoverNotice(summary: ActiveWorkSummary? = nil) -> HandoverNotice {
        let stats = summary ?? captureActiveWorkSummary()

        var parts: [String] = []
        if stats.autoResumableBusyTerminalAgents > 0 {
            parts.append(
                String(
                    format: String(
                        localized: "%lld running coding agent(s) will be interrupted by restart; sessions will reopen via resume afterward, but in-progress turns will not auto-continue."
                    ),
                    Int64(stats.autoResumableBusyTerminalAgents)
                )
            )
        }
        if stats.autoResumableIdleTerminalAgents > 0 {
            parts.append(
                String(
                    format: String(
                        localized: "%lld idle coding agent session(s) will automatically reopen after restart."
                    ),
                    Int64(stats.autoResumableIdleTerminalAgents)
                )
            )
        }
        if stats.manualOnlyTerminalAgents > 0 {
            if !stats.isAutoResumeSettingEnabled {
                parts.append(
                    String(
                        format: String(
                            localized: "%lld coding agent(s) will not auto-resume because automatic resume is disabled in Settings."
                        ),
                        Int64(stats.manualOnlyTerminalAgents)
                    )
                )
            } else if stats.isCrashLoopSuppressed {
                parts.append(
                    String(
                        format: String(
                            localized: "%lld coding agent(s) will not auto-resume because crash-loop protection is active."
                        ),
                        Int64(stats.manualOnlyTerminalAgents)
                    )
                )
            } else {
                parts.append(
                    String(
                        format: String(
                            localized: "%lld coding agent(s) cannot auto-resume (no resumable session ID detected) and will need manual recovery."
                        ),
                        Int64(stats.manualOnlyTerminalAgents)
                    )
                )
            }
        }

        if stats.activeBotTasks > 0 {
            if stats.daemonSurvivesAppRestart {
                parts.append(
                    String(
                        format: String(
                            localized: "%lld active Bot task(s) run in the background Adeck Daemon and will keep running across app restart (daemon updates wait until active tasks finish)."
                        ),
                        Int64(stats.activeBotTasks)
                    )
                )
            } else {
                parts.append(
                    String(
                        format: String(
                            localized: "%lld active Bot task(s) may be interrupted by restart; interrupted tasks will offer a Continue action afterward."
                        ),
                        Int64(stats.activeBotTasks)
                    )
                )
            }
        } else if stats.activeAdeckDaemonChildTabs > 0 {
            parts.append(
                String(
                    format: String(
                        localized: "%lld Bot terminal tab(s) will close on restart."
                    ),
                    Int64(stats.activeAdeckDaemonChildTabs)
                )
            )
        }

        let hasInterruptionRisk = stats.autoResumableBusyTerminalAgents > 0
            || stats.manualOnlyTerminalAgents > 0
            || (!stats.daemonSurvivesAppRestart && stats.activeBotTasks > 0)
        let tone: HandoverNotice.Tone = hasInterruptionRisk ? .warning : .info

        if parts.isEmpty {
            let idleMessage = stats.isAutoResumeSettingEnabled
                ? String(localized: "Terminal windows and scrollback will be restored after restart.")
                : String(localized: "Terminal windows and scrollback will be restored after restart. Automatic agent resume is turned off in Settings.")
            return HandoverNotice(
                title: String(localized: "Terminal Windows Will Restore"),
                message: idleMessage,
                tone: .info
            )
        }

        let title: String
        if hasInterruptionRisk {
            title = String(localized: "Active Work Before Restart")
        } else if stats.autoResumableIdleTerminalAgents > 0 && stats.activeBotTasks > 0 {
            title = String(localized: "Sessions & Bots Ready for Restart")
        } else if stats.autoResumableIdleTerminalAgents > 0 {
            title = String(localized: "Idle Agent Sessions Will Reopen")
        } else if stats.activeBotTasks > 0 {
            title = String(localized: "Bots Keep Running in Background")
        } else {
            title = String(localized: "Session Handover Before Restart")
        }

        return HandoverNotice(
            title: title,
            message: parts.joined(separator: " "),
            tone: tone
        )
    }

    /// Localized callout text for update dialogs when active agents or Bot
    /// tasks are running and will be affected by the restart.
    func activeWorkHandoverMessage(summary: ActiveWorkSummary? = nil) -> String? {
        let stats = summary ?? captureActiveWorkSummary()
        guard stats.hasActiveWork else { return nil }
        return activeWorkHandoverNotice(summary: stats).message
    }
}
