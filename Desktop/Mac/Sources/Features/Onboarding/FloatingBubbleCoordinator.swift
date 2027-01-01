#if os(macOS)
import AdeckCore
import AdeckHUD
import AppKit
import Carbon.HIToolbox
import Combine
import OSLog
import SwiftUI

/// Immutable presentation snapshot rendered by `FloatingBubbleCapsuleView` in
/// either the main workspace slot (`TerminalWorkspaceHostView`) or an on-demand
/// secondary page slot (`.floatingBubbleHost(...)`).
struct FloatingBubblePresentation: Equatable {
    let bubbleID: String
    let priority: FloatingBubblePriority
    let surfaceScope: FloatingBubbleSurfaceScope
    let targetWindowID: ObjectIdentifier
    let icon: String
    let iconTint: Color?
    let prefixText: String?
    let shortcutBadge: String?
    let bodyText: String
    let primaryHelp: String
    let accessibilityLabel: String
    let autoDismissMs: UInt64?
    let hoverResumeGraceMs: UInt64
}

/// Thin macOS `@MainActor` coordinator driving the cross-platform Rust
/// `adeck-protocol::floating_bubble` engine (`DeskBubbleEngineHandle`).
///
/// All scheduling, priority arbitration (P0 guaranteed & preempts P1; P1
/// install-age gated & capped to at most 1 per launch), surface scoping,
/// and pre-emptive/retroactive permanent graduation live in Rust.
@MainActor
final class FloatingBubbleCoordinator: ObservableObject {
    static let shared = FloatingBubbleCoordinator()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "FloatingBubbleCoordinator"
    )

    @Published private(set) var activePresentation: FloatingBubblePresentation?

    private let defaults: UserDefaults
    private let environment: [String: String]
    private var engine: DeskBubbleEngineHandle
    private var started = false
    private var observers: [NSObjectProtocol] = []

    // Off-main-thread CLI installation count (cached once per launch).
    private var cliScanTask: Task<Void, Never>?
    private var detectedInstalledCLICount: UInt32 = 0
    private var didCompleteCLIScan = false

    // Transient runtime context signals.
    private var foregroundAgentByWindow: [ObjectIdentifier: String] = [:]
    private var remoteSSHHostNeedingHooksByWindow: [ObjectIdentifier: String] = [:]
    private var surfacePillSuppressedWindows: Set<ObjectIdentifier> = []
    private var hasTerminalInteraction = false
    private weak var lastTableSelectionSurface: Ghostty.SurfaceView?
    private var lastTableSelectionTopLeftPoint: NSPoint?

    // Secondary-page on-demand registrations (e.g. WincWorkspaceView / DiffReviewWindow).
    private struct SecondaryPageRegistration {
        let token: UUID
        let scope: FloatingBubbleSurfaceScope
        let windowID: ObjectIdentifier
        let supportsReviewAnnotations: Bool
    }
    private var secondaryPagesByWindow: [ObjectIdentifier: [SecondaryPageRegistration]] = [:]

    // Scheduled trigger delay & auto-dismiss timers (always cancelled cleanly).
    private var pendingScheduleBubbleID: String?
    private var pendingScheduleTargetWindowID: ObjectIdentifier?
    private var scheduledDelayTask: Task<Void, Never>?
    private var autoDismissTask: Task<Void, Never>?
    private var isPointerHoveringBubble = false

    init(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.defaults = defaults
        self.environment = environment
        let savedJSON = defaults.string(forKey: FloatingBubbleSettings.stateJSONKey)
        let nowEpochMs = Int64(Date().timeIntervalSince1970 * 1000)
        self.engine = DeskBubbleEngineHandle(
            platform: "macos",
            stateJSON: savedJSON,
            wallClockEpochMs: nowEpochMs
        )
        migrateLegacyPreferencesIfNeeded()
        syncEnabledStateWithEngine(enabled: FloatingBubbleSettings.isEnabled(defaults: defaults))
    }

    // MARK: - Lifecycle

    /// Starts observing app/window/settings signals and kicks off the one-time
    /// off-main-thread CLI probe. Safe to call multiple times (idempotent).
    func start() {
        guard !started else { return }
        started = true
        persistExportedEngineStateIfNeeded()
        installNotificationObservers()
        startBackgroundCLIScanIfNeeded()

        DispatchQueue.main.async { [weak self] in
            self?.evaluateCurrentKeyWindow()
        }
    }

    func stopForTesting() {
        scheduledDelayTask?.cancel()
        scheduledDelayTask = nil
        autoDismissTask?.cancel()
        autoDismissTask = nil
        cliScanTask?.cancel()
        cliScanTask = nil
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        observers.removeAll()
        activePresentation = nil
        started = false
    }

    // MARK: - Synchronous Immediate P0 Support (`@` Bot Mention & `^P` Resume Recall)

    /// Synchronous check used by raw Ghostty terminal surfaces before displaying
    /// an instant keystroke-driven P0 bubble (`bot_mention`, `resume_quick_recall`).
    func canShowImmediateP0(
        _ bubbleID: String,
        activeSurface: FloatingBubbleActiveSurface = .rawTerminal
    ) -> Bool {
        guard FloatingBubbleSettings.shouldRunAutomatically(
            defaults: defaults,
            environment: environment
        ) else {
            return false
        }
        return engine.canShowImmediateP0(
            bubbleID: bubbleID,
            activeSurface: activeSurface,
            nowMs: currentMonotonicMs()
        )
    }

    /// Reports that a surface-owned immediate P0 pill (e.g. `@` Bot mention or
    /// `^P` resume recall) or high-priority surface overlay (e.g. SSH image upload)
    /// is visible so the workspace slot immediately yields (single-slot arbitration).
    func setSurfacePillSuppression(_ suppressed: Bool, for window: NSWindow?) {
        guard let window else { return }
        let windowID = ObjectIdentifier(window)
        let changed: Bool
        if suppressed {
            changed = surfacePillSuppressedWindows.insert(windowID).inserted
        } else {
            changed = surfacePillSuppressedWindows.remove(windowID) != nil
        }
        guard changed else { return }
        if suppressed, activePresentation?.targetWindowID == windowID {
            hideActiveWithoutConsumingCooldown()
        }
        evaluateCurrentKeyWindow()
    }

    func noteImmediateP0Shown(_ bubbleID: String, in window: NSWindow?) {
        _ = applyAndPersist(.shown(bubbleID: bubbleID))
        setSurfacePillSuppression(true, for: window)
    }

    func noteImmediateP0Dismissed(_ bubbleID: String, in window: NSWindow?) {
        _ = applyAndPersist(.dismissed(bubbleID: bubbleID))
        setSurfacePillSuppression(false, for: window)
    }

    func noteImmediateP0NeverShowAgain(_ bubbleID: String, in window: NSWindow?) {
        _ = applyAndPersist(.neverShowAgain(bubbleID: bubbleID))
        if bubbleID == FloatingBubbleID.botMention {
            TerminalBotMentionHintPreferences.dismissPermanently(defaults: defaults)
        }
        setSurfacePillSuppression(false, for: window)
    }

    func noteImmediateP0AutoDismissed(_ bubbleID: String, in window: NSWindow?) {
        _ = applyAndPersist(.autoDismissed(bubbleID: bubbleID))
        setSurfacePillSuppression(false, for: window)
    }

    // MARK: - Pre-Emptive & Live Feature Graduation

    /// Permanently retires `bubbleID` whenever the user naturally triggers or
    /// completes its feature — even BEFORE the bubble was ever shown or eligible.
    func noteFeatureUsed(_ bubbleID: String) {
        let outcome = applyAndPersist(.featureGraduated(bubbleID: bubbleID))
        if bubbleID == FloatingBubbleID.botMention {
            TerminalBotMentionHintPreferences.markUsedShortcut(defaults: defaults)
        }
        if outcome?.shouldHideActive == true || activePresentation?.bubbleID == bubbleID {
            clearActivePresentation()
            evaluateCurrentKeyWindow()
        } else if pendingScheduleBubbleID == bubbleID {
            cancelPendingSchedule()
            evaluateCurrentKeyWindow()
        }
    }

    // MARK: - Contextual Signals from Host Views

    func noteForegroundAgentObserved(_ agentID: String?, in controller: TerminalController?) {
        guard let window = controller?.window else { return }
        let windowID = ObjectIdentifier(window)
        let normalized = agentID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = foregroundAgentByWindow[windowID]
        if let normalized, !normalized.isEmpty {
            foregroundAgentByWindow[windowID] = normalized
        } else {
            foregroundAgentByWindow.removeValue(forKey: windowID)
        }
        if previous != foregroundAgentByWindow[windowID] {
            evaluate(for: window)
        }
    }

    func noteRemoteSSHStateObserved(hostNeedingHooks: String?, in controller: TerminalController?) {
        guard let window = controller?.window else { return }
        let windowID = ObjectIdentifier(window)
        let normalized = hostNeedingHooks?.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = remoteSSHHostNeedingHooksByWindow[windowID]
        if let normalized, !normalized.isEmpty {
            remoteSSHHostNeedingHooksByWindow[windowID] = normalized
        } else {
            remoteSSHHostNeedingHooksByWindow.removeValue(forKey: windowID)
        }
        if previous != remoteSSHHostNeedingHooksByWindow[windowID] {
            evaluate(for: window)
        }
    }

    func noteTerminalInteraction(in controller: TerminalController?) {
        guard !hasTerminalInteraction else { return }
        hasTerminalInteraction = true
        evaluate(for: controller?.window)
    }

    func noteTerminalTableSelected(in surface: Ghostty.SurfaceView, topLeftPoint: NSPoint) {
        lastTableSelectionSurface = surface
        lastTableSelectionTopLeftPoint = topLeftPoint
        evaluate(for: surface.window)
    }

    // MARK: - Secondary Page On-Demand Registration

    func enterSecondaryPage(
        token: UUID,
        scope: FloatingBubbleSurfaceScope,
        windowID: ObjectIdentifier,
        supportsReviewAnnotations: Bool
    ) {
        var list = secondaryPagesByWindow[windowID] ?? []
        list.removeAll { $0.token == token }
        list.append(SecondaryPageRegistration(
            token: token,
            scope: scope,
            windowID: windowID,
            supportsReviewAnnotations: supportsReviewAnnotations
        ))
        secondaryPagesByWindow[windowID] = list
        evaluateCurrentKeyWindow()
    }

    func leaveSecondaryPage(token: UUID, windowID: ObjectIdentifier) {
        guard var list = secondaryPagesByWindow[windowID] else { return }
        list.removeAll { $0.token == token }
        if list.isEmpty {
            secondaryPagesByWindow.removeValue(forKey: windowID)
        } else {
            secondaryPagesByWindow[windowID] = list
        }
        if activePresentation?.targetWindowID == windowID,
           activePresentation?.surfaceScope == .codeOrDiffPreview {
            clearActivePresentation()
        }
        evaluateCurrentKeyWindow()
    }

    // MARK: - Standardized 3-Action User Interactions

    /// Action 1: Clicking the main capsule body directly triggers the entry event.
    func triggerPrimaryEntry(for presentation: FloatingBubblePresentation, in controller: TerminalController?) {
        let bubbleID = presentation.bubbleID
        clearActivePresentation()
        _ = applyAndPersist(.entryTriggered(bubbleID: bubbleID, graduate: true))

        switch bubbleID {
        case FloatingBubbleID.agentHooks:
            AdeckHUDManager.shared.showAgentHooksOnboarding()

        case FloatingBubbleID.remoteSSHInject:
            AdeckHUDManager.shared.showRemoteHostsSettings()

        case FloatingBubbleID.visualAgent:
            if let controller {
                _ = controller.toggleVisualAgentAndTerminal()
            }

        case FloatingBubbleID.quickPaletteSearch:
            NotificationCenter.default.post(name: .agenticLauncherToggle, object: nil)

        case FloatingBubbleID.terminalTableCopy:
            if let surface = lastTableSelectionSurface,
               let point = lastTableSelectionTopLeftPoint {
                _ = surface.copyTableAsMarkdown(atTopLeftPoint: point)
                lastTableSelectionSurface = nil
                lastTableSelectionTopLeftPoint = nil
            } else if let surface = controller?.focusedSurface {
                surface.window?.makeFirstResponder(surface)
            }

        case FloatingBubbleID.commandPaletteSearch:
            controller?.toggleCommandPalette(nil)

        case FloatingBubbleID.accountSignIn:
            AdeckHUDManager.shared.showAccountSettings()

        default:
            break
        }
    }

    /// Called by secondary-page hosts after executing their page-local entry callback.
    func noteEntryTriggeredFromSecondaryPage(_ bubbleID: String) {
        clearActivePresentation()
        _ = applyAndPersist(.entryTriggered(bubbleID: bubbleID, graduate: true))
    }

    /// Action 2: Temporary Dismiss (`×`) — hides for cooldown / current session
    /// without permanently muting this bubble.
    func dismissActiveTemporarily(restoreTerminalFocus: Bool = true) {
        guard let presentation = activePresentation else { return }
        let targetWindowID = presentation.targetWindowID
        clearActivePresentation()
        _ = applyAndPersist(.dismissed(bubbleID: presentation.bubbleID))
        if restoreTerminalFocus {
            restoreFocusIfNeeded(for: targetWindowID)
        }
        evaluateCurrentKeyWindow()
    }

    /// Action 3: Never Show Again (`不再出现`) — permanently suppresses this bubble.
    func neverShowActiveAgain(restoreTerminalFocus: Bool = true) {
        guard let presentation = activePresentation else { return }
        let targetWindowID = presentation.targetWindowID
        clearActivePresentation()
        _ = applyAndPersist(.neverShowAgain(bubbleID: presentation.bubbleID))
        if restoreTerminalFocus {
            restoreFocusIfNeeded(for: targetWindowID)
        }
        evaluateCurrentKeyWindow()
    }

    /// Context-menu escape hatch disabling all floating guidance bubbles globally.
    func muteAllBubbles() {
        clearActivePresentation()
        FloatingBubbleSettings.shared.isEnabled = false
        syncEnabledStateWithEngine(enabled: false)
    }

    func setHovering(_ hovering: Bool) {
        guard isPointerHoveringBubble != hovering else { return }
        isPointerHoveringBubble = hovering
        guard let presentation = activePresentation else { return }
        if hovering {
            autoDismissTask?.cancel()
            autoDismissTask = nil
        } else if presentation.autoDismissMs != nil {
            scheduleAutoDismiss(
                bubbleID: presentation.bubbleID,
                durationMs: presentation.hoverResumeGraceMs
            )
        }
    }

    // MARK: - Reset & Replay (Help Menu / Settings)

    func resetAllBubbles(replayImmediately: Bool, anchorWindow: NSWindow? = nil) {
        clearActivePresentation()
        cancelPendingSchedule()
        lastTableSelectionSurface = nil
        lastTableSelectionTopLeftPoint = nil
        TerminalBotMentionHintPreferences.reset(defaults: defaults)
        _ = applyAndPersist(.resetAll(preserveInstallDate: true))
        if replayImmediately {
            let target = anchorWindow ?? NSApp.keyWindow ?? TerminalController.all.first?.window
            evaluate(for: target, forceImmediate: true)
        }
    }

    func replayFromHelpMenu(anchorWindow: NSWindow? = nil) {
        if !FloatingBubbleSettings.shared.isEnabled {
            FloatingBubbleSettings.shared.isEnabled = true
        }
        resetAllBubbles(replayImmediately: true, anchorWindow: anchorWindow)
    }

    // MARK: - Core Evaluation & Scheduling

    func evaluateCurrentKeyWindow(forceImmediate: Bool = false) {
        let target = NSApp.keyWindow ?? NSApp.mainWindow ?? TerminalController.all.first?.window
        evaluate(for: target, forceImmediate: forceImmediate)
    }

    func evaluate(for window: NSWindow?, forceImmediate: Bool = false) {
        guard started || forceImmediate else { return }
        guard FloatingBubbleSettings.shouldRunAutomatically(
            defaults: defaults,
            environment: environment
        ) || forceImmediate else {
            clearActivePresentation()
            cancelPendingSchedule()
            return
        }
        guard let window, window.isVisible else {
            clearActivePresentation()
            cancelPendingSchedule()
            return
        }

        let windowID = ObjectIdentifier(window)
        let context = buildContext(for: window, forceImmediate: forceImmediate)
        let nowMs = currentMonotonicMs()
        let wallClockMs = Int64(Date().timeIntervalSince1970 * 1000)

        guard let outcome = engine.evaluate(
            context: context,
            nowMs: nowMs,
            wallClockEpochMs: wallClockMs
        ) else {
            return
        }

        if outcome.stateChanged, let json = outcome.persistentStateJSON {
            savePersistentStateJSON(json)
        }

        handleDecision(outcome.decision, targetWindow: window, targetWindowID: windowID)
    }

    private func handleDecision(
        _ decision: FloatingBubbleDecisionPayload,
        targetWindow: NSWindow,
        targetWindowID: ObjectIdentifier
    ) {
        switch decision.kind {
        case "none":
            cancelPendingSchedule()
            clearActivePresentation()

        case "suspend":
            cancelPendingSchedule()
            hideActiveWithoutConsumingCooldown()

        case "keep_current":
            cancelPendingSchedule()
            if let bubbleID = decision.bubbleID,
               let current = activePresentation,
               current.bubbleID == bubbleID,
               current.targetWindowID != targetWindowID,
               let refreshed = makePresentation(
                   bubbleID: bubbleID,
                   priority: current.priority,
                   surfaceScope: current.surfaceScope,
                   targetWindow: targetWindow,
                   autoDismissMs: current.autoDismissMs,
                   hoverResumeGraceMs: current.hoverResumeGraceMs
               ) {
                activePresentation = refreshed
            }

        case "show_now":
            cancelPendingSchedule()
            guard let bubbleID = decision.bubbleID,
                  let priority = decision.priority,
                  let scope = decision.surfaceScope else { return }
            presentBubble(
                bubbleID: bubbleID,
                priority: priority,
                surfaceScope: scope,
                targetWindow: targetWindow,
                autoDismissMs: decision.autoDismissMs,
                hoverResumeGraceMs: decision.hoverResumeGraceMs ?? 5_000
            )

        case "schedule":
            guard let bubbleID = decision.bubbleID,
                  let priority = decision.priority,
                  let scope = decision.surfaceScope else { return }
            let delayMs = decision.delayMs ?? 0
            if pendingScheduleBubbleID == bubbleID && pendingScheduleTargetWindowID == targetWindowID {
                return
            }
            cancelPendingSchedule()
            pendingScheduleBubbleID = bubbleID
            pendingScheduleTargetWindowID = targetWindowID

            let autoDismissMs = decision.autoDismissMs
            let hoverGraceMs = decision.hoverResumeGraceMs ?? 5_000
            scheduledDelayTask = Task { @MainActor [weak self, weak targetWindow] in
                do {
                    try await Task.sleep(for: .milliseconds(delayMs))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self, let targetWindow else { return }
                self.pendingScheduleBubbleID = nil
                self.pendingScheduleTargetWindowID = nil
                // Re-validate against live state at trigger instant to prevent stale flashes.
                let latestContext = self.buildContext(for: targetWindow, forceImmediate: true)
                let latestNow = self.currentMonotonicMs()
                let latestWall = Int64(Date().timeIntervalSince1970 * 1000)
                guard let recheck = self.engine.evaluate(
                    context: latestContext,
                    nowMs: latestNow,
                    wallClockEpochMs: latestWall
                ) else { return }
                if recheck.stateChanged, let json = recheck.persistentStateJSON {
                    self.savePersistentStateJSON(json)
                }
                guard recheck.decision.kind == "show_now",
                      recheck.decision.bubbleID == bubbleID else { return }
                self.presentBubble(
                    bubbleID: bubbleID,
                    priority: priority,
                    surfaceScope: scope,
                    targetWindow: targetWindow,
                    autoDismissMs: autoDismissMs,
                    hoverResumeGraceMs: hoverGraceMs
                )
            }

        default:
            break
        }
    }

    private func presentBubble(
        bubbleID: String,
        priority: FloatingBubblePriority,
        surfaceScope: FloatingBubbleSurfaceScope,
        targetWindow: NSWindow,
        autoDismissMs: UInt64?,
        hoverResumeGraceMs: UInt64
    ) {
        guard let presentation = makePresentation(
            bubbleID: bubbleID,
            priority: priority,
            surfaceScope: surfaceScope,
            targetWindow: targetWindow,
            autoDismissMs: autoDismissMs,
            hoverResumeGraceMs: hoverResumeGraceMs
        ) else {
            return
        }

        isPointerHoveringBubble = false
        activePresentation = presentation
        _ = applyAndPersist(.shown(bubbleID: bubbleID))
        Self.logger.debug("Presented floating bubble id=\(bubbleID, privacy: .public) priority=\(priority.rawValue, privacy: .public)")

        if let autoDismissMs {
            scheduleAutoDismiss(bubbleID: bubbleID, durationMs: autoDismissMs)
        }
    }

    private func scheduleAutoDismiss(bubbleID: String, durationMs: UInt64) {
        autoDismissTask?.cancel()
        autoDismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(durationMs))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            guard !self.isPointerHoveringBubble,
                  self.activePresentation?.bubbleID == bubbleID else { return }
            self.clearActivePresentation()
            _ = self.applyAndPersist(.autoDismissed(bubbleID: bubbleID))
        }
    }

    // MARK: - Context Building

    private func buildContext(
        for window: NSWindow,
        forceImmediate: Bool
    ) -> FloatingBubbleContextPayload {
        let windowID = ObjectIdentifier(window)
        let controller = window.windowController as? TerminalController
        let activeSurface = resolveActiveSurface(for: window, controller: controller)
        let secondaryReg = secondaryPagesByWindow[windowID]?.last

        let isBlockingOverlay: Bool = {
            if surfacePillSuppressedWindows.contains(windowID) { return true }
            if let controller {
                if controller.commandPaletteIsShowing { return true }
                if controller.agentSessionDrawer != nil { return true }
                if AdeckDaemonRailWorkspaceStore.shared.isPresentingAdeckDaemon(for: window) {
                    return true
                }
            }
            return false
        }()

        let isTableSelectionActive: Bool = {
            guard let surface = lastTableSelectionSurface,
                  surface.window === window,
                  lastTableSelectionTopLeftPoint != nil else { return false }
            return activeSurface == .rawTerminal
        }()

        let tabCount = window.tabGroup?.windows.count ?? 1
        let splitCount = controller?.surfaceTree.root?.leaves().count ?? 1

        var preGraduated: [String] = []
        if TerminalBotMentionHintPreferences.isPermanentlyDismissed(defaults: defaults) {
            preGraduated.append(FloatingBubbleID.botMention)
        }

        let simulatedDays: UInt32? = environment["ADECK_ONBOARDING_SIMULATED_INSTALL_DAYS"]
            .flatMap { UInt32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }

        let activeAgentID = foregroundAgentByWindow[windowID]
        let remoteHostNeedingHooks = resolveRemoteHostNeedingHooks(
            for: windowID,
            controller: controller
        )

        return FloatingBubbleContextPayload(
            activeSurface: activeSurface,
            isActiveWindow: NSApp.isActive && (NSApp.keyWindow === window || forceImmediate),
            isBlockingOverlayActive: isBlockingOverlay,
            agentHooksEnabled: AgentHooksSettings.shared.isEnabled,
            hooksOnboardingCompleted: AgentHooksSettings.shared.hasCompletedOnboarding,
            installedAgentCLICount: detectedInstalledCLICount,
            activeForegroundAgentID: activeAgentID,
            hasAnyRemoteHooksInstalled: AdeckHUDManager.shared.hasAnyRemoteHooksInstalled,
            remoteSSHHostNeedingHooks: remoteHostNeedingHooks,
            previewSupportsReviewAnnotations: secondaryReg?.supportsReviewAnnotations ?? false,
            hasExistingReviewAnnotations: !DiffReviewAnnotationStore.shared.annotations.isEmpty,
            isCloudAvailable: CloudExtensionRegistry.shared.isCloudAvailable,
            isAccountSignedIn: RemoteAccessController.shared.signedIn,
            hasMultipleTabsOrSplits: tabCount > 1 || splitCount > 1,
            hasTerminalInteraction: hasTerminalInteraction,
            tableSelectionDetected: isTableSelectionActive,
            preGraduatedIDs: preGraduated,
            simulatedInstallDaysOverride: simulatedDays,
            forceImmediate: forceImmediate
        )
    }

    private func resolveActiveSurface(
        for window: NSWindow,
        controller: TerminalController?
    ) -> FloatingBubbleActiveSurface {
        let windowID = ObjectIdentifier(window)
        if let secondary = secondaryPagesByWindow[windowID]?.last {
            if secondary.scope == .codeOrDiffPreview {
                if let controller {
                    // For TerminalWindow, only treat as code/diff preview when the tool tab
                    // is actually covering the terminal canvas.
                    if controller.isTerminalCoveredByToolTab {
                        return .codeOrDiffPreview
                    }
                } else {
                    // Standalone FilePreview / DiffReview secondary window.
                    return .codeOrDiffPreview
                }
            }
        }

        guard let controller else {
            return .otherOverlay
        }
        if AdeckDaemonRailWorkspaceStore.shared.isPresentingAdeckDaemon(for: window) {
            return .botsWorkspace
        }
        if controller.visualAgentPresentation != nil {
            return .visualAgent
        }
        if controller.isTerminalCoveredByToolTab {
            return .otherOverlay
        }
        return .rawTerminal
    }

    private func resolveRemoteHostNeedingHooks(
        for windowID: ObjectIdentifier,
        controller: TerminalController?
    ) -> String? {
        if let cached = remoteSSHHostNeedingHooksByWindow[windowID], !cached.isEmpty {
            if AdeckHUDManager.shared.hasEnhancedHooksInstalled(matchingIdentifiers: [cached]) {
                remoteSSHHostNeedingHooksByWindow.removeValue(forKey: windowID)
                return nil
            }
            return cached
        }
        guard let surface = controller?.focusedSurface,
              case .remote(let endpoint) = surface.sshConnectionState else {
            return nil
        }
        let hostName = surface.remoteHostName ?? endpoint.groupLabel
        let identifiers: [String?] = [endpoint.host, endpoint.groupLabel, surface.remoteHostName]
        if AdeckHUDManager.shared.hasEnhancedHooksInstalled(matchingIdentifiers: identifiers) {
            return nil
        }
        return hostName
    }

    // MARK: - Localized Presentation Builder

    func makePresentation(
        bubbleID: String,
        priority: FloatingBubblePriority,
        surfaceScope: FloatingBubbleSurfaceScope,
        targetWindow: NSWindow,
        autoDismissMs: UInt64?,
        hoverResumeGraceMs: UInt64
    ) -> FloatingBubblePresentation? {
        let targetWindowID = ObjectIdentifier(targetWindow)
        let config = (NSApp.delegate as? AppDelegate)?.ghostty.config

        switch bubbleID {
        case FloatingBubbleID.agentHooks:
            let count = Int(detectedInstalledCLICount)
            let body: String = count > 0
                ? String(
                    format: String(localized: "Connect %d detected Agent CLIs for live status & approvals"),
                    count
                )
                : String(localized: "Enable Agent Hooks for live status & approvals")
            return FloatingBubblePresentation(
                bubbleID: bubbleID,
                priority: priority,
                surfaceScope: surfaceScope,
                targetWindowID: targetWindowID,
                icon: "bolt.horizontal.circle.fill",
                iconTint: nil,
                prefixText: nil,
                shortcutBadge: nil,
                bodyText: body,
                primaryHelp: String(localized: "Configure Agent Hooks"),
                accessibilityLabel: String(localized: "Agent Hooks setup guidance"),
                autoDismissMs: autoDismissMs,
                hoverResumeGraceMs: hoverResumeGraceMs
            )

        case FloatingBubbleID.remoteSSHInject:
            let host = remoteSSHHostNeedingHooksByWindow[targetWindowID]
            let body: String = if let host, !host.isEmpty {
                String(
                    format: String(localized: "Enable Remote SSH Hooks on %@ for live status"),
                    host
                )
            } else {
                String(localized: "Enable Remote SSH Hooks for live status & approvals")
            }
            return FloatingBubblePresentation(
                bubbleID: bubbleID,
                priority: priority,
                surfaceScope: surfaceScope,
                targetWindowID: targetWindowID,
                icon: "server.rack",
                iconTint: nil,
                prefixText: nil,
                shortcutBadge: nil,
                bodyText: body,
                primaryHelp: String(localized: "Open Remote SSH Settings"),
                accessibilityLabel: String(localized: "Remote SSH Hooks guidance"),
                autoDismissMs: autoDismissMs,
                hoverResumeGraceMs: hoverResumeGraceMs
            )

        case FloatingBubbleID.inlineReviewAnnotation:
            return FloatingBubblePresentation(
                bubbleID: bubbleID,
                priority: priority,
                surfaceScope: surfaceScope,
                targetWindowID: targetWindowID,
                icon: "text.bubble.fill",
                iconTint: nil,
                prefixText: String(localized: "Press"),
                shortcutBadge: "⇧⌘C",
                bodyText: String(localized: "to annotate lines and send notes to Agent"),
                primaryHelp: ShortcutTooltipFormatter.tooltip(
                    String(localized: "Open Review Annotations"),
                    shortcut: "⇧⌘C"
                ),
                accessibilityLabel: String(localized: "Inline review annotations guidance"),
                autoDismissMs: autoDismissMs,
                hoverResumeGraceMs: hoverResumeGraceMs
            )

        case FloatingBubbleID.visualAgent:
            return FloatingBubblePresentation(
                bubbleID: bubbleID,
                priority: priority,
                surfaceScope: surfaceScope,
                targetWindowID: targetWindowID,
                icon: "sparkles",
                iconTint: nil,
                prefixText: String(localized: "Press"),
                shortcutBadge: "⇧⌘E",
                bodyText: String(localized: "to switch to Visual Agent view"),
                primaryHelp: ShortcutTooltipFormatter.tooltip(
                    String(localized: "Switch to Visual Agent View"),
                    shortcut: "⇧⌘E"
                ),
                accessibilityLabel: String(localized: "Visual Agent view guidance"),
                autoDismissMs: autoDismissMs,
                hoverResumeGraceMs: hoverResumeGraceMs
            )

        case FloatingBubbleID.quickPaletteSearch:
            let shortcut = Self.currentQuickPaletteShortcutDisplay(defaults: defaults)
            return FloatingBubblePresentation(
                bubbleID: bubbleID,
                priority: priority,
                surfaceScope: surfaceScope,
                targetWindowID: targetWindowID,
                icon: "sparkle.magnifyingglass",
                iconTint: nil,
                prefixText: shortcut != nil ? String(localized: "Press") : nil,
                shortcutBadge: shortcut,
                bodyText: shortcut != nil
                    ? String(localized: "anywhere to open QuickPalette search")
                    : String(localized: "Open QuickPalette global search"),
                primaryHelp: ShortcutTooltipFormatter.tooltip(
                    String(localized: "Open QuickPalette"),
                    shortcut: shortcut
                ),
                accessibilityLabel: String(localized: "QuickPalette search guidance"),
                autoDismissMs: autoDismissMs,
                hoverResumeGraceMs: hoverResumeGraceMs
            )

        case FloatingBubbleID.terminalTableCopy:
            return FloatingBubblePresentation(
                bubbleID: bubbleID,
                priority: priority,
                surfaceScope: surfaceScope,
                targetWindowID: targetWindowID,
                icon: "tablecells.badge.ellipsis",
                iconTint: nil,
                prefixText: nil,
                shortcutBadge: nil,
                bodyText: String(localized: "Double-click a cell or triple-click to copy table as Markdown"),
                primaryHelp: String(localized: "Copy Table as Markdown"),
                accessibilityLabel: String(localized: "Terminal table copy guidance"),
                autoDismissMs: autoDismissMs,
                hoverResumeGraceMs: hoverResumeGraceMs
            )

        case FloatingBubbleID.commandPaletteSearch:
            let shortcut = ShortcutTooltipFormatter.shortcutDisplay(
                forGhosttyAction: "toggle_command_palette",
                fallback: "⇧⌘P",
                config: config
            )
            return FloatingBubblePresentation(
                bubbleID: bubbleID,
                priority: priority,
                surfaceScope: surfaceScope,
                targetWindowID: targetWindowID,
                icon: "command.square.fill",
                iconTint: nil,
                prefixText: shortcut != nil ? String(localized: "Press") : nil,
                shortcutBadge: shortcut,
                bodyText: shortcut != nil
                    ? String(localized: "for Command Palette & shortcuts")
                    : String(localized: "Open Command Palette & shortcuts"),
                primaryHelp: ShortcutTooltipFormatter.tooltip(
                    String(localized: "Open Command Palette"),
                    shortcut: shortcut
                ),
                accessibilityLabel: String(localized: "Command Palette guidance"),
                autoDismissMs: autoDismissMs,
                hoverResumeGraceMs: hoverResumeGraceMs
            )

        case FloatingBubbleID.accountSignIn:
            return FloatingBubblePresentation(
                bubbleID: bubbleID,
                priority: priority,
                surfaceScope: surfaceScope,
                targetWindowID: targetWindowID,
                icon: "person.crop.circle.badge.checkmark",
                iconTint: nil,
                prefixText: nil,
                shortcutBadge: nil,
                bodyText: String(localized: "Sign in to sync settings & control Agents remotely"),
                primaryHelp: String(localized: "Open Account Settings"),
                accessibilityLabel: String(localized: "Account sign-in guidance"),
                autoDismissMs: autoDismissMs,
                hoverResumeGraceMs: hoverResumeGraceMs
            )

        default:
            return nil
        }
    }

    static func currentQuickPaletteShortcutDisplay(defaults: UserDefaults = .standard) -> String? {
        let keyCode = defaults.object(forKey: ALHotkey.keyCodeDefaultsKey) as? Int ?? ALHotkey.defaultKeyCode
        let modifiers = defaults.object(forKey: ALHotkey.modifiersDefaultsKey) as? Int ?? ALHotkey.defaultModifiers
        guard modifiers != 0 else { return nil }
        let label = ALHotkey.displayString(keyCode: keyCode, modifiers: modifiers)
        return label == "—" ? nil : label
    }

    // MARK: - Helpers & Observers

    private func installNotificationObservers() {
        let center = NotificationCenter.default

        observers.append(center.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let window = notification.object as? NSWindow
            Task { @MainActor [weak self] in
                self?.evaluate(for: window)
            }
        })

        observers.append(center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateCurrentKeyWindow()
            }
        })

        observers.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cancelPendingSchedule()
                self?.hideActiveWithoutConsumingCooldown()
            }
        })

        observers.append(center.addObserver(
            forName: AgentHooksSettings.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if AgentHooksSettings.shared.isEnabled {
                    self.noteFeatureUsed(FloatingBubbleID.agentHooks)
                } else {
                    self.evaluateCurrentKeyWindow()
                }
            }
        })

        observers.append(center.addObserver(
            forName: FloatingBubbleSettings.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let enabled = FloatingBubbleSettings.isEnabled(defaults: self.defaults)
                self.syncEnabledStateWithEngine(enabled: enabled)
                if enabled {
                    self.evaluateCurrentKeyWindow()
                } else {
                    self.cancelPendingSchedule()
                    self.clearActivePresentation()
                }
            }
        })

        observers.append(center.addObserver(
            forName: FloatingBubbleSettings.resetRequestedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.resetAllBubbles(replayImmediately: false)
            }
        })

        observers.append(center.addObserver(
            forName: FloatingBubbleSettings.replayRequestedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.resetAllBubbles(replayImmediately: true)
            }
        })

        observers.append(center.addObserver(
            forName: AdeckHUDManager.remoteBridgeStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if AdeckHUDManager.shared.hasAnyRemoteHooksInstalled {
                    self.noteFeatureUsed(FloatingBubbleID.remoteSSHInject)
                } else {
                    self.evaluateCurrentKeyWindow()
                }
            }
        })
    }

    private func startBackgroundCLIScanIfNeeded() {
        guard !didCompleteCLIScan, cliScanTask == nil else { return }
        cliScanTask = Task.detached(priority: .utility) {
            let count = AdeckHUDManager.detectedInstalledHookCLICount()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.cliScanTask = nil
                self.didCompleteCLIScan = true
                self.detectedInstalledCLICount = UInt32(max(0, count))
                self.evaluateCurrentKeyWindow()
            }
        }
    }

    private func migrateLegacyPreferencesIfNeeded() {
        if TerminalBotMentionHintPreferences.isPermanentlyDismissed(defaults: defaults) {
            _ = applyAndPersist(.neverShowAgain(bubbleID: FloatingBubbleID.botMention))
        }
        if AgentHooksSettings.isEnabled(defaults: defaults)
            || AgentHooksSettings.hasCompletedOnboarding(defaults: defaults) {
            _ = applyAndPersist(.featureGraduated(bubbleID: FloatingBubbleID.agentHooks))
        }
    }

    private func syncEnabledStateWithEngine(enabled: Bool) {
        _ = applyAndPersist(.setEnabled(enabled))
    }

    @discardableResult
    private func applyAndPersist(_ action: FloatingBubbleActionPayload) -> FloatingBubbleActionOutcome? {
        let outcome = engine.applyAction(action, nowMs: currentMonotonicMs())
        if outcome?.stateChanged == true, let json = outcome?.persistentStateJSON {
            savePersistentStateJSON(json)
        }
        return outcome
    }

    private func persistExportedEngineStateIfNeeded() {
        guard defaults.string(forKey: FloatingBubbleSettings.stateJSONKey) == nil,
              let json = engine.exportStateJSON() else { return }
        savePersistentStateJSON(json)
    }

    private func savePersistentStateJSON(_ json: String) {
        defaults.set(json, forKey: FloatingBubbleSettings.stateJSONKey)
    }

    private func clearActivePresentation() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        isPointerHoveringBubble = false
        if activePresentation != nil {
            activePresentation = nil
        }
    }

    private func hideActiveWithoutConsumingCooldown() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        isPointerHoveringBubble = false
        if activePresentation != nil {
            activePresentation = nil
        }
    }

    private func cancelPendingSchedule() {
        scheduledDelayTask?.cancel()
        scheduledDelayTask = nil
        pendingScheduleBubbleID = nil
        pendingScheduleTargetWindowID = nil
    }

    private func restoreFocusIfNeeded(for windowID: ObjectIdentifier) {
        guard let controller = TerminalController.all.first(where: {
            $0.window.map(ObjectIdentifier.init) == windowID
        }),
              let window = controller.window,
              !controller.isTerminalCoveredByToolTab,
              controller.visualAgentPresentation == nil,
              let surface = controller.focusedSurface,
              window.firstResponder !== surface else {
            return
        }
        window.makeFirstResponder(surface)
    }

    private func currentMonotonicMs() -> UInt64 {
        UInt64(max(0, ProcessInfo.processInfo.systemUptime * 1000.0))
    }
}
#endif
