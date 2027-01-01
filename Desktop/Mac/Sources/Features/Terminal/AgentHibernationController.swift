import AppKit
import AdeckHUD
import AdeckCore
import Foundation
import OSLog

// MARK: - Settings

enum AgentHibernationSettings {
    static let enabledKey = "agentHibernationEnabled"
    static let idleMinutesKey = "agentHibernationIdleMinutes"

    static let defaultEnabled = false
    static let defaultIdleMinutes = 30
    static let minimumIdleMinutes = 5
    static let maximumIdleMinutes = 1_440

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: enabledKey) == nil {
            return defaultEnabled
        }
        return defaults.bool(forKey: enabledKey)
    }

    static func idleMinutes(defaults: UserDefaults = .standard) -> Int {
        let raw = defaults.integer(forKey: idleMinutesKey)
        if raw == 0 {
            return defaultIdleMinutes
        }
        return min(max(raw, minimumIdleMinutes), maximumIdleMinutes)
    }
}

// MARK: - Pure 8-Condition Safety Policy

struct AgentHibernationCandidate: Equatable, Sendable {
    let tabIdentifier: String
    let isManualRequest: Bool
    let isAutomaticEnabled: Bool
    let isVisibleTab: Bool
    let isAlreadyHibernated: Bool
    let isRestorable: Bool
    let agentID: String?
    let sessionID: String?
    let agentStatus: AgentStatus?
    let idleSeconds: TimeInterval
    let requiredIdleSeconds: TimeInterval
    let activeSubagentCount: Int
    let isControlledByMobile: Bool
    let hasUnsettledOrchestrationDispatch: Bool
}

enum AgentHibernationSkipReason: String, Equatable, Sendable {
    case disabled
    case alreadyHibernated
    case notRestorable
    case tabVisible
    case noResumableSession
    case agentNotIdle
    case idleWindowNotReached
    case activeSubagentsAttached
    case mobileControllingTerminal
    case unsettledOrchestrationDispatch
}

enum AgentHibernationDecision: Equatable, Sendable {
    case hibernate
    case skip(AgentHibernationSkipReason)
}

enum AgentHibernationPolicy {
    /// Evaluates the 8 safety conditions before hibernating a background agent tab.
    ///
    /// Automatic hibernation requires every condition to pass. Manual sleep
    /// bypasses the global automatic toggle, tab-visibility check, and idle
    /// timer while still refusing to interrupt active turns, subagents, mobile
    /// control, or unsettled AdeckDaemon orchestration dispatches.
    static func evaluate(_ candidate: AgentHibernationCandidate) -> AgentHibernationDecision {
        if candidate.isAlreadyHibernated {
            return .skip(.alreadyHibernated)
        }
        if !candidate.isRestorable {
            return .skip(.notRestorable)
        }
        if !candidate.isManualRequest && !candidate.isAutomaticEnabled {
            return .skip(.disabled)
        }
        if !candidate.isManualRequest && candidate.isVisibleTab {
            return .skip(.tabVisible)
        }
        guard let agentID = candidate.agentID,
              let sessionID = candidate.sessionID,
              !agentID.isEmpty,
              !sessionID.isEmpty,
              AgentResumeCommand.command(agentID: agentID, sessionID: sessionID) != nil else {
            return .skip(.noResumableSession)
        }
        guard candidate.agentStatus == .idle else {
            return .skip(.agentNotIdle)
        }
        if candidate.activeSubagentCount > 0 {
            return .skip(.activeSubagentsAttached)
        }
        if candidate.isControlledByMobile {
            return .skip(.mobileControllingTerminal)
        }
        if candidate.hasUnsettledOrchestrationDispatch {
            return .skip(.unsettledOrchestrationDispatch)
        }
        if !candidate.isManualRequest && candidate.idleSeconds < candidate.requiredIdleSeconds {
            return .skip(.idleWindowNotReached)
        }
        return .hibernate
    }
}

// MARK: - Live Hibernation Coordinator

@MainActor
final class AgentHibernationController: ObservableObject {
    static let shared = AgentHibernationController()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "AgentHibernationController"
    )
    private static let sweepIntervalSeconds: TimeInterval = 60

    @Published private(set) var hibernatedTabCount: Int = 0
    @Published private(set) var lastSweepAt: Date?

    private var timer: Timer?
    private var started = false
    /// Records the last observed non-idle or user-focused activity per tab window
    /// so we never hibernate a tab right after the user glanced at or typed in it.
    private var lastInteractionByTabID: [ObjectIdentifier: Date] = [:]

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        scheduleTimer()
    }

    func shutdown() {
        started = false
        timer?.invalidate()
        timer = nil
    }

    func recordInteraction(for controller: TerminalController, now: Date = Date()) {
        lastInteractionByTabID[ObjectIdentifier(controller)] = now
    }

    func refreshHibernatedCount() {
        var count = 0
        var seen = Set<ObjectIdentifier>()
        for window in NSApp.windows {
            guard let controller = window.windowController as? TerminalController,
                  seen.insert(ObjectIdentifier(controller)).inserted else { continue }
            if controller.isHibernated {
                count += 1
            }
        }
        if hibernatedTabCount != count {
            hibernatedTabCount = count
        }
    }

    @discardableResult
    func sweep(now: Date = Date(), maxIdleMinutesOverride: Int? = nil) -> Int {
        lastSweepAt = now
        let enabled = AgentHibernationSettings.isEnabled()
        let configuredMinutes = AgentHibernationSettings.idleMinutes()
        let effectiveMinutes: Int
        if let override = maxIdleMinutesOverride {
            effectiveMinutes = min(configuredMinutes, max(AgentHibernationSettings.minimumIdleMinutes, override))
        } else {
            effectiveMinutes = configuredMinutes
        }
        let requiredIdleSeconds = TimeInterval(effectiveMinutes * 60)
        guard enabled else {
            refreshHibernatedCount()
            return 0
        }

        var hibernatedNow = 0
        var seen = Set<ObjectIdentifier>()
        for window in NSApp.windows {
            guard let controller = window.windowController as? TerminalController,
                  seen.insert(ObjectIdentifier(controller)).inserted else { continue }
            if hibernateIfEligible(
                controller: controller,
                manual: false,
                now: now,
                requiredIdleSeconds: requiredIdleSeconds
            ) {
                hibernatedNow += 1
            }
        }
        refreshHibernatedCount()
        return hibernatedNow
    }

    @discardableResult
    func hibernateIfEligible(
        controller: TerminalController,
        manual: Bool,
        now: Date = Date(),
        requiredIdleSeconds: TimeInterval? = nil
    ) -> Bool {
        let candidate = buildCandidate(
            for: controller,
            manual: manual,
            now: now,
            requiredIdleSeconds: requiredIdleSeconds
                ?? TimeInterval(AgentHibernationSettings.idleMinutes() * 60)
        )
        switch AgentHibernationPolicy.evaluate(candidate) {
        case .hibernate:
            let didHibernate = controller.hibernateForMemorySavings()
            if didHibernate {
                Self.logger.info(
                    "hibernated idle agent tab \(candidate.tabIdentifier, privacy: .public) (manual=\(manual))"
                )
            }
            refreshHibernatedCount()
            return didHibernate
        case .skip:
            return false
        }
    }

    func wakeAllHibernatedTabs() {
        var seen = Set<ObjectIdentifier>()
        for window in NSApp.windows {
            guard let controller = window.windowController as? TerminalController,
                  seen.insert(ObjectIdentifier(controller)).inserted,
                  controller.isHibernated else { continue }
            controller.wakeHibernatedTab()
        }
        refreshHibernatedCount()
    }

    // MARK: - Private Helpers

    private func scheduleTimer() {
        timer?.invalidate()
        let timer = Timer.scheduledTimer(
            withTimeInterval: Self.sweepIntervalSeconds,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                _ = self?.sweep()
            }
        }
        timer.tolerance = 10
        self.timer = timer
    }

    private func buildCandidate(
        for controller: TerminalController,
        manual: Bool,
        now: Date,
        requiredIdleSeconds: TimeInterval
    ) -> AgentHibernationCandidate {
        let window = controller.window
        let isVisible: Bool = {
            guard let window else { return false }
            if let tabGroup = window.tabGroup {
                return tabGroup.selectedWindow === window && window.isVisible
            }
            return window.isVisible && (window.isKeyWindow || window.isMainWindow)
        }()

        if isVisible {
            lastInteractionByTabID[ObjectIdentifier(controller)] = now
        }

        var agentID: String?
        var sessionID: String?
        var agentStatus: AgentStatus?
        var latestActivity: Date?
        var activeSubagents = 0
        var controlledByMobile = false
        var unsettledDispatch = false
        var foundBusyPane = false

        for surface in controller.surfaceTree {
            let surfaceID = surface.id.uuidString
            if RemoteAccessController.shared.isTerminalControlledByMobile(surfaceID) {
                controlledByMobile = true
            }
            if let match = AdeckHUDManager.shared.session(forSurfaceId: surfaceID) {
                let source = AgentSessionRecord.source(forSessionSource: match.session.source)
                let resolvedSessionID = match.session.realProviderSessionId(sessionId: match.sessionId)
                if agentID == nil {
                    agentID = source.id
                    sessionID = resolvedSessionID
                    agentStatus = match.session.status
                }
                if match.session.status != .idle {
                    foundBusyPane = true
                    agentStatus = match.session.status
                }
                let subagents = AdeckHUDManager.shared.subagents(forSessionId: match.sessionId)
                activeSubagents += subagents.count(where: { $0.endedAt == nil && $0.status != .idle })
                let sessionDate = match.session.lastActivity
                if let current = latestActivity {
                    latestActivity = max(current, sessionDate)
                } else {
                    latestActivity = sessionDate
                }
            }
        }

        if foundBusyPane {
            lastInteractionByTabID[ObjectIdentifier(controller)] = now
        }

        let lastTouch = [latestActivity, lastInteractionByTabID[ObjectIdentifier(controller)]]
            .compactMap { $0 }
            .max()
        let idleSeconds = lastTouch.map { max(0, now.timeIntervalSince($0)) } ?? 0

        return AgentHibernationCandidate(
            tabIdentifier: window?.title ?? ObjectIdentifier(controller).debugDescription,
            isManualRequest: manual,
            isAutomaticEnabled: AgentHibernationSettings.isEnabled(),
            isVisibleTab: isVisible,
            isAlreadyHibernated: controller.isHibernated || controller.hasDeferredSurfaces,
            isRestorable: controller.restorable && !controller.surfaceTree.isEmpty,
            agentID: agentID,
            sessionID: sessionID,
            agentStatus: agentStatus,
            idleSeconds: idleSeconds,
            requiredIdleSeconds: requiredIdleSeconds,
            activeSubagentCount: activeSubagents,
            isControlledByMobile: controlledByMobile,
            hasUnsettledOrchestrationDispatch: unsettledDispatch
        )
    }
}
