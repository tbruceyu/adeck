import AppKit
import XCTest
@testable import AdeckHUD
@testable import AdeckCore

final class AgentStatusPresentationPolicyTests: XCTestCase {
    func testActiveSessionBecomingIdlePresentsCompletion() {
        let endedAt = Date(timeIntervalSince1970: 200)
        XCTAssertEqual(
            AgentStatusPresentationPolicy.reason(
                previous: .running,
                current: .idle,
                previousTurnEndedAt: nil,
                currentTurnEndedAt: endedAt
            ),
            .completed
        )
        XCTAssertEqual(
            AgentStatusPresentationPolicy.reason(
                previous: .processing,
                current: .idle,
                previousTurnEndedAt: nil,
                currentTurnEndedAt: endedAt
            ),
            .completed
        )
    }

    func testActiveSessionBecomingIdleWithoutTurnEndOrWhenInterruptedDoesNotPresent() {
        XCTAssertNil(
            AgentStatusPresentationPolicy.reason(
                previous: .running,
                current: .idle,
                previousTurnEndedAt: nil,
                currentTurnEndedAt: nil
            )
        )
        XCTAssertNil(
            AgentStatusPresentationPolicy.reason(
                previous: .running,
                current: .idle,
                previousTurnEndedAt: nil,
                currentTurnEndedAt: Date(timeIntervalSince1970: 200),
                interrupted: true
            )
        )
    }

    func testNonCompletionWaitingStatesDoNotPresent() {
        XCTAssertNil(
            AgentStatusPresentationPolicy.reason(previous: .running, current: .waitingApproval)
        )
        XCTAssertNil(
            AgentStatusPresentationPolicy.reason(previous: nil, current: .waitingQuestion)
        )
        XCTAssertNil(
            AgentStatusPresentationPolicy.reason(previous: .waitingApproval, current: .waitingApproval)
        )
    }

    func testNewTurnEndPresentsEvenWhenIdleTransitionIsCoalesced() {
        let previousEnd = Date(timeIntervalSince1970: 100)
        let currentEnd = Date(timeIntervalSince1970: 101)
        XCTAssertEqual(
            AgentStatusPresentationPolicy.reason(
                previous: .idle,
                current: .idle,
                previousTurnEndedAt: previousEnd,
                currentTurnEndedAt: currentEnd
            ),
            .completed
        )
        // Stale or backward timestamps (e.g. transcript tailer backfill) do not re-notify.
        XCTAssertNil(
            AgentStatusPresentationPolicy.reason(
                previous: .idle,
                current: .idle,
                previousTurnEndedAt: currentEnd,
                currentTurnEndedAt: previousEnd
            )
        )
        XCTAssertNil(
            AgentStatusPresentationPolicy.reason(
                previous: .idle,
                current: .idle,
                previousTurnEndedAt: currentEnd,
                currentTurnEndedAt: currentEnd
            )
        )
    }

    func testFocusedInAdeckDetectsFocusedOrVisibleSurfaceAndLauncher() {
        var surfaceSession = SessionSnapshot()
        surfaceSession.adeckSurfaceId = "SURF-A"

        XCTAssertTrue(
            AgentStatusPresentationPolicy.isFocusedInAdeck(
                sessionId: "s1",
                session: surfaceSession,
                isAppActive: true,
                focusedTerminalSurfaceId: "SURF-A",
                visibleTerminalSurfaceIds: ["SURF-A"],
                visibleAgentConversationId: nil
            )
        )
        XCTAssertTrue(
            AgentStatusPresentationPolicy.isFocusedInAdeck(
                sessionId: "s1",
                session: surfaceSession,
                isAppActive: true,
                focusedTerminalSurfaceId: "SURF-B",
                visibleTerminalSurfaceIds: ["SURF-A", "SURF-B"],
                visibleAgentConversationId: nil
            )
        )
        XCTAssertFalse(
            AgentStatusPresentationPolicy.isFocusedInAdeck(
                sessionId: "s1",
                session: surfaceSession,
                isAppActive: true,
                focusedTerminalSurfaceId: "SURF-C",
                visibleTerminalSurfaceIds: ["SURF-C"],
                visibleAgentConversationId: nil
            )
        )
        XCTAssertFalse(
            AgentStatusPresentationPolicy.isFocusedInAdeck(
                sessionId: "s1",
                session: surfaceSession,
                isAppActive: false,
                focusedTerminalSurfaceId: "SURF-A",
                visibleTerminalSurfaceIds: ["SURF-A"],
                visibleAgentConversationId: nil
            )
        )

        var launcherSession = SessionSnapshot()
        launcherSession.source = AdeckHUDManager.agentTaskSource
        XCTAssertTrue(
            AgentStatusPresentationPolicy.isFocusedInAdeck(
                sessionId: "\(AdeckHUDManager.agentTaskSource):conv-1",
                session: launcherSession,
                isAppActive: true,
                focusedTerminalSurfaceId: nil,
                visibleAgentConversationId: "conv-1"
            )
        )
    }

    func testTerminalAgentNotificationPolicyPreservesTerminalNotificationsAndSuppressesChildWorkers() {
        // Terminal OSC notifications (confirmations, completions, errors, unclassified)
        // must never be intercepted by AdeckHUD hooks or Agent Status presentation.
        XCTAssertFalse(
            TerminalAgentNotificationPolicy.shouldSuppress(
                isSuppressedChild: false,
                isAgentEvent: true,
                isAgentIdentified: true,
                isCompletionEvent: false,
                isFromTerminalOSC: true,
                hasTrackedSessionOnSurface: false,
                isSurfaceFocused: false,
                agentStatusPresentationEnabled: true
            )
        )
        XCTAssertFalse(
            TerminalAgentNotificationPolicy.shouldSuppress(
                isSuppressedChild: false,
                isAgentEvent: true,
                isAgentIdentified: true,
                isCompletionEvent: true,
                isFromTerminalOSC: true,
                hasTrackedSessionOnSurface: true,
                isSurfaceFocused: false,
                agentStatusPresentationEnabled: true
            )
        )
        XCTAssertFalse(
            TerminalAgentNotificationPolicy.shouldSuppress(
                isSuppressedChild: false,
                isAgentEvent: false,
                isAgentIdentified: false,
                isCompletionEvent: false,
                isFromTerminalOSC: true,
                hasTrackedSessionOnSurface: true,
                isSurfaceFocused: false,
                agentStatusPresentationEnabled: true
            )
        )
        XCTAssertFalse(
            TerminalAgentNotificationPolicy.shouldSuppress(
                isSuppressedChild: false,
                isAgentEvent: true,
                isAgentIdentified: true,
                isCompletionEvent: true,
                isFromTerminalOSC: true,
                hasTrackedSessionOnSurface: false,
                isSurfaceFocused: true,
                agentStatusPresentationEnabled: false
            )
        )
        XCTAssertFalse(
            TerminalAgentNotificationPolicy.shouldSuppress(
                isSuppressedChild: false,
                isAgentEvent: true,
                isAgentIdentified: true,
                isCompletionEvent: true,
                isFromTerminalOSC: true,
                hasTrackedSessionOnSurface: false,
                isSurfaceFocused: false,
                agentStatusPresentationEnabled: false,
                agentHooksEnabled: false
            )
        )
        // Normal non-agent shell command-finished notification is also preserved.
        XCTAssertFalse(
            TerminalAgentNotificationPolicy.shouldSuppress(
                isSuppressedChild: false,
                isAgentEvent: false,
                isAgentIdentified: false,
                isCompletionEvent: false,
                isFromTerminalOSC: false,
                hasTrackedSessionOnSurface: false,
                isSurfaceFocused: false,
                agentStatusPresentationEnabled: true,
                agentHooksEnabled: false
            )
        )
        // Suppressed child subagent workers remain filtered out.
        XCTAssertTrue(
            TerminalAgentNotificationPolicy.shouldSuppress(
                isSuppressedChild: true,
                isAgentEvent: true,
                isAgentIdentified: true,
                isCompletionEvent: true,
                isFromTerminalOSC: true,
                hasTrackedSessionOnSurface: true,
                isSurfaceFocused: false,
                agentStatusPresentationEnabled: true
            )
        )
    }

    @MainActor
    func testAppStateUnseenCompletionTracksSurfaceAndClearsOnView() {
        let appState = AppState()
        let surfaceID = "SURF-CLAUDE-1"
        let endedAt = Date(timeIntervalSince1970: 500)

        var claudeSession = SessionSnapshot()
        claudeSession.source = "claude"
        claudeSession.adeckSurfaceId = surfaceID
        claudeSession.status = .idle
        claudeSession.turnEndedAt = endedAt
        appState.sessions["claude-1"] = claudeSession

        XCTAssertTrue(appState.hasUnseenCompletion(forSurfaceId: surfaceID))

        let cleared = appState.markCompletedSessionsViewed(surfaceId: surfaceID)
        XCTAssertEqual(cleared, Set([surfaceID]))
        XCTAssertFalse(appState.hasUnseenCompletion(forSurfaceId: surfaceID))

        // Calling again after already viewed is a no-op with no redundant surface changes.
        XCTAssertTrue(appState.markCompletedSessionsViewed(surfaceId: surfaceID).isEmpty)

        // A subsequent turn completion lights the surface indicator back up.
        appState.sessions["claude-1"]?.turnEndedAt = endedAt.addingTimeInterval(10)
        XCTAssertTrue(appState.hasUnseenCompletion(forSurfaceId: surfaceID))

        // Interrupted turns never show an unseen completion dot.
        appState.sessions["claude-1"]?.interrupted = true
        XCTAssertFalse(appState.hasUnseenCompletion(forSurfaceId: surfaceID))

        // Suppressed child worker sessions never light the parent surface dot.
        var childSession = SessionSnapshot()
        childSession.source = "google-antigravity"
        childSession.adeckSurfaceId = "SURF-CHILD-1"
        childSession.status = .idle
        childSession.turnEndedAt = endedAt
        childSession.runContext = AgentRunContext(
            runID: "child-run-1",
            parentRunID: "root-run-1",
            rootRunID: "root-run-1",
            definitionID: nil,
            role: .worker,
            notificationPolicy: .rootOnly
        )
        appState.sessions["child-1"] = childSession
        XCTAssertFalse(appState.hasUnseenCompletion(forSurfaceId: "SURF-CHILD-1"))
    }

    func testSessionCardExpansionDefaultsCollapsedUnlessCompleted() {
        XCTAssertFalse(
            SessionCardExpansionPolicy.defaultExpanded(
                isPassiveSpotlight: false,
                attentionReason: nil,
                hasUnseenCompletion: false
            )
        )
        XCTAssertTrue(
            SessionCardExpansionPolicy.defaultExpanded(
                isPassiveSpotlight: true,
                attentionReason: nil,
                hasUnseenCompletion: false
            )
        )
        XCTAssertTrue(
            SessionCardExpansionPolicy.defaultExpanded(
                isPassiveSpotlight: false,
                attentionReason: .completed,
                hasUnseenCompletion: false
            )
        )
        XCTAssertTrue(
            SessionCardExpansionPolicy.defaultExpanded(
                isPassiveSpotlight: false,
                attentionReason: nil,
                hasUnseenCompletion: true
            )
        )
        XCTAssertFalse(
            SessionCardExpansionPolicy.isExpanded(manualOverride: false, defaultExpanded: true)
        )
        XCTAssertTrue(
            SessionCardExpansionPolicy.isExpanded(manualOverride: true, defaultExpanded: false)
        )
    }

    func testRestoredOrUnchangedIdleSessionDoesNotPresent() {
        XCTAssertNil(AgentStatusPresentationPolicy.reason(previous: nil, current: .idle))
        XCTAssertNil(AgentStatusPresentationPolicy.reason(previous: .idle, current: .idle))
    }

    func testNonAttentionTransitionsDoNotPresent() {
        XCTAssertNil(AgentStatusPresentationPolicy.reason(previous: .running, current: .processing))
        XCTAssertNil(AgentStatusPresentationPolicy.reason(previous: .idle, current: .running))
    }

    @MainActor
    func testAttentionRemainsUntilRelevantAgentIsViewed() {
        let state = AppState()
        state.setAgentStatusAttention(sessionId: "agent", reason: .completed)

        XCTAssertEqual(state.agentStatusAttentionSessionId, "agent")
        XCTAssertEqual(state.agentStatusAttentionReason, .completed)

        state.clearAgentStatusAttention()
        XCTAssertNil(state.agentStatusAttentionSessionId)
        XCTAssertNil(state.agentStatusAttentionReason)
    }

    @MainActor
    func testPassivePanelDisplayDurationIsTenSeconds() {
        XCTAssertEqual(StatusItemAgentPanelController.passiveDisplayDuration, .seconds(10))
    }

    @MainActor
    func testAgentStatusPanelHeaderSettingsTargetAndAgentGroupingLabel() throws {
        XCTAssertEqual(StatusItemAgentPanelController.settingsDestinationPage, .terminalAgent)

        let en = try XCTUnwrap(L10n.strings["en"])
        XCTAssertEqual(en["group_by_cli"], "Agent")
        XCTAssertFalse((en["agent_status_notifications_on_tooltip"] ?? "").isEmpty)
        XCTAssertFalse((en["agent_status_notifications_off_tooltip"] ?? "").isEmpty)
        XCTAssertFalse((en["agent_status_open_settings"] ?? "").isEmpty)

        let zh = try XCTUnwrap(L10n.strings["zh"])
        XCTAssertEqual(zh["group_by_cli"], "按 Agent")
        XCTAssertFalse((zh["agent_status_notifications_on_tooltip"] ?? "").isEmpty)
        XCTAssertFalse((zh["agent_status_notifications_off_tooltip"] ?? "").isEmpty)
        XCTAssertFalse((zh["agent_status_open_settings"] ?? "").isEmpty)
    }

    @MainActor
    func testPassivePanelDoesNotAutoDismissWhilePointerIsHoveringOrInsideFrame() {
        let frame = NSRect(x: 500, y: 400, width: 580, height: 320)
        let inside = NSPoint(x: 620, y: 520)
        let outside = NSPoint(x: 100, y: 100)

        XCTAssertFalse(StatusItemAgentPanelController.shouldAutoDismissPassively(
            isPointerHovering: true,
            pointerLocation: outside,
            panelFrame: frame
        ))
        XCTAssertFalse(StatusItemAgentPanelController.shouldAutoDismissPassively(
            isPointerHovering: false,
            pointerLocation: inside,
            panelFrame: frame
        ))
        XCTAssertTrue(StatusItemAgentPanelController.shouldAutoDismissPassively(
            isPointerHovering: false,
            pointerLocation: outside,
            panelFrame: frame
        ))
    }

    @MainActor
    func testStatusItemClickIsNotTreatedAsOutsideClick() {
        let anchor = NSRect(x: 100, y: 200, width: 30, height: 24)
        XCTAssertTrue(StatusItemAgentPanelController.clickHitsStatusItem(
            point: NSPoint(x: 115, y: 212),
            anchor: anchor
        ))
        XCTAssertFalse(StatusItemAgentPanelController.clickHitsStatusItem(
            point: NSPoint(x: 160, y: 212),
            anchor: anchor
        ))
    }

    func testPresentationSettingDefaultsOnAndRespectsOptOut() throws {
        let suiteName = "AgentStatusPresentationPolicyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(AgentStatusPresentationSettings.isEnabled(defaults: defaults))
        defaults.set(false, forKey: SettingsKey.autoExpandOnCompletion)
        XCTAssertFalse(AgentStatusPresentationSettings.isEnabled(defaults: defaults))
    }

    func testSeparateTerminalAndBotStatusBarVisibilityAndNotificationSettings() throws {
        let suiteName = "AgentStatusPresentationPolicyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Both Terminal and Bot status display and notifications default to enabled.
        XCTAssertTrue(AgentStatusPresentationSettings.isVisibleInStatusBar(source: "claude", defaults: defaults))
        XCTAssertTrue(AgentStatusPresentationSettings.isVisibleInStatusBar(source: AdeckHUDManager.botTaskSource, defaults: defaults))
        XCTAssertTrue(AgentStatusPresentationSettings.isNotificationEnabled(source: "claude", defaults: defaults))
        XCTAssertTrue(AgentStatusPresentationSettings.isNotificationEnabled(source: AdeckHUDManager.botTaskSource, defaults: defaults))

        // Disabling Bot notifications leaves Terminal notifications untouched.
        defaults.set(false, forKey: SettingsKey.statusBarNotifyBot)
        XCTAssertTrue(AgentStatusPresentationSettings.isNotificationEnabled(source: "claude", defaults: defaults))
        XCTAssertFalse(AgentStatusPresentationSettings.isNotificationEnabled(source: AdeckHUDManager.botTaskSource, defaults: defaults))

        // Disabling Terminal status hides Terminal and suppresses Terminal notifications while Bot remains visible.
        defaults.set(false, forKey: SettingsKey.statusBarShowTerminal)
        XCTAssertFalse(AgentStatusPresentationSettings.isVisibleInStatusBar(source: "claude", defaults: defaults))
        XCTAssertFalse(AgentStatusPresentationSettings.isNotificationEnabled(source: "claude", defaults: defaults))
        XCTAssertTrue(AgentStatusPresentationSettings.isVisibleInStatusBar(source: AdeckHUDManager.botTaskSource, defaults: defaults))

        // Re-enabling Bot notifications works even while Terminal status is hidden.
        defaults.set(true, forKey: SettingsKey.statusBarNotifyBot)
        XCTAssertTrue(AgentStatusPresentationSettings.isNotificationEnabled(source: AdeckHUDManager.botTaskSource, defaults: defaults))

        // Disabling Bot status hides Bot and suppresses Bot notifications.
        defaults.set(false, forKey: SettingsKey.statusBarShowBot)
        XCTAssertFalse(AgentStatusPresentationSettings.isVisibleInStatusBar(source: AdeckHUDManager.botTaskSource, defaults: defaults))
        XCTAssertFalse(AgentStatusPresentationSettings.isNotificationEnabled(source: AdeckHUDManager.botTaskSource, defaults: defaults))
    }

    func testBotSessionFocusSuppressionMatchesVisibleBotConversationOnly() {
        var botSession = SessionSnapshot(startTime: Date())
        botSession.source = AdeckHUDManager.botTaskSource

        XCTAssertTrue(AgentStatusPresentationPolicy.isFocusedInAdeck(
            sessionId: "\(AdeckHUDManager.botTaskSource):conv-1",
            session: botSession,
            isAppActive: true,
            focusedTerminalSurfaceId: nil,
            visibleTerminalSurfaceIds: [],
            visibleAgentConversationId: nil,
            visibleBotConversationId: "conv-1"
        ))

        XCTAssertFalse(AgentStatusPresentationPolicy.isFocusedInAdeck(
            sessionId: "\(AdeckHUDManager.botTaskSource):conv-1",
            session: botSession,
            isAppActive: true,
            focusedTerminalSurfaceId: nil,
            visibleTerminalSurfaceIds: [],
            visibleAgentConversationId: nil,
            visibleBotConversationId: "conv-2"
        ))

        XCTAssertFalse(AgentStatusPresentationPolicy.isFocusedInAdeck(
            sessionId: "\(AdeckHUDManager.botTaskSource):conv-1",
            session: botSession,
            isAppActive: false,
            focusedTerminalSurfaceId: nil,
            visibleTerminalSurfaceIds: [],
            visibleAgentConversationId: nil,
            visibleBotConversationId: "conv-1"
        ))
    }

    func testAdeckDaemonSourceUsesDedicatedMascotAndBrandLabel() {
        var botSession = SessionSnapshot(startTime: Date())
        botSession.source = AdeckHUDManager.botTaskSource

        XCTAssertEqual(botSession.sourceLabel, "AdeckDaemon")
        XCTAssertEqual(
            MascotView.canonicalSupportedSource(for: AdeckHUDManager.botTaskSource),
            AdeckHUDManager.agentTaskSource
        )
        XCTAssertNotEqual(
            MascotView.canonicalSupportedSource(for: AdeckHUDManager.botTaskSource),
            "claude"
        )
    }

    @MainActor
    func testStatusItemIdleIconIsTemplateImage() {
        let icon = StatusItemController.makeIdleTemplateIcon()
        XCTAssertTrue(icon.isTemplate)
        XCTAssertEqual(icon.size, NSSize(width: StatusItemController.iconSize, height: StatusItemController.iconSize))
        XCTAssertNotNil(icon.tiffRepresentation)
    }

    @MainActor
    func testStatusItemDebugIdleIconRendersNonTemplateBadge() throws {
        let releaseIcon = StatusItemController.makeIdleIcon(isDebug: false)
        XCTAssertTrue(releaseIcon.isTemplate)

        let debugIcon = StatusItemController.makeIdleIcon(isDebug: true, colorScheme: .dark)
        XCTAssertFalse(debugIcon.isTemplate)
        XCTAssertEqual(debugIcon.size, NSSize(width: StatusItemController.iconSize, height: StatusItemController.iconSize))

        let cg = try XCTUnwrap(debugIcon.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertTrue(Self.containsWarmBadgePixel(inTopRightOf: cg))
    }

    @MainActor
    func testStatusItemRunningMascotRendersNonTemplateImage() throws {
        let agent = RunningAgentInfo(id: "s1", source: "claude", status: .running)
        let image = try XCTUnwrap(StatusItemController.renderMascotImage(for: agent, scale: 2.0, isDebug: false))
        XCTAssertFalse(image.isTemplate)
        XCTAssertEqual(image.size, NSSize(width: StatusItemController.iconSize, height: StatusItemController.iconSize))
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(cg.width, Int(StatusItemController.iconSize * 2))
        XCTAssertEqual(cg.height, Int(StatusItemController.iconSize * 2))
    }

    @MainActor
    func testStatusItemDebugRunningMascotCompositesCornerBadge() throws {
        let agent = RunningAgentInfo(id: "s1", source: "antigravity", status: .running)
        let releaseImage = try XCTUnwrap(StatusItemController.renderMascotImage(for: agent, scale: 2.0, isDebug: false))
        let debugImage = try XCTUnwrap(StatusItemController.renderMascotImage(for: agent, scale: 2.0, isDebug: true))
        XCTAssertFalse(debugImage.isTemplate)
        XCTAssertEqual(debugImage.size, releaseImage.size)
        let releaseCG = try XCTUnwrap(releaseImage.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let debugCG = try XCTUnwrap(debugImage.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(debugCG.width, Int(StatusItemController.iconSize * 2))
        XCTAssertEqual(debugCG.height, Int(StatusItemController.iconSize * 2))
        XCTAssertFalse(Self.containsWarmBadgePixel(inTopRightOf: releaseCG))
        XCTAssertTrue(Self.containsWarmBadgePixel(inTopRightOf: debugCG))
    }

    @MainActor
    func testStatusItemDebugToolTipAndMenuHeader() {
        XCTAssertEqual(StatusItemController.formatToolTip("Manage Agents", isDebug: false), "Manage Agents")
        XCTAssertEqual(StatusItemController.formatToolTip("Manage Agents", isDebug: true), "[DEBUG] Manage Agents")

        let releaseMenu = StatusItemController(isDebug: false).makeMenu()
        XCTAssertNotEqual(releaseMenu.items.first?.title, L10n.shared["status_item_debug_header"])

        let debugMenu = StatusItemController(isDebug: true).makeMenu()
        XCTAssertEqual(debugMenu.items.first?.title, L10n.shared["status_item_debug_header"])
        XCTAssertEqual(debugMenu.items.first?.isEnabled, false)
    }

    @MainActor
    func testDockMenuAlignsWithStatusItemMenuExcludingLaunchAtLoginAndQuit() {
        let releaseController = StatusItemController(isDebug: false)

        // When hooks are enabled, Enable Hooks is omitted and order matches Status Bar
        // (minus Launch at Login and macOS Dock's native Quit).
        let dockMenuHooksOn = releaseController.makeDockMenu(isHooksEnabled: true)
        let visibleTitlesHooksOn = dockMenuHooksOn.items
            .filter { !$0.isSeparatorItem && !$0.isHidden }
            .map(\.title)
        XCTAssertEqual(visibleTitlesHooksOn, [
            L10n.shared["open_quickpalette"],
            L10n.shared["show_agent_panel"],
            L10n.shared["show_token_usage"],
            L10n.shared["open_terminal"],
            L10n.shared["settings"],
        ])
        XCTAssertFalse(visibleTitlesHooksOn.contains(L10n.shared["launch_at_login"]))
        XCTAssertFalse(visibleTitlesHooksOn.contains(L10n.shared["quit"]))

        // When hooks are disabled, Enable Hooks appears at the top just like the Status Bar menu.
        let dockMenuHooksOff = releaseController.makeDockMenu(isHooksEnabled: false)
        let visibleTitlesHooksOff = dockMenuHooksOff.items
            .filter { !$0.isSeparatorItem && !$0.isHidden }
            .map(\.title)
        XCTAssertEqual(visibleTitlesHooksOff, [
            L10n.shared["agent_hooks_menu_enable"],
            L10n.shared["open_quickpalette"],
            L10n.shared["show_agent_panel"],
            L10n.shared["show_token_usage"],
            L10n.shared["open_terminal"],
            L10n.shared["settings"],
        ])

        // Debug Dock menu keeps the disabled debug header, matching Status Bar Debug indicator.
        let debugDockMenu = StatusItemController(isDebug: true).makeDockMenu(isHooksEnabled: true)
        XCTAssertEqual(debugDockMenu.items.first?.title, L10n.shared["status_item_debug_header"])
        XCTAssertEqual(debugDockMenu.items.first?.isEnabled, false)
    }

    private static func containsWarmBadgePixel(inTopRightOf cgImage: CGImage) -> Bool {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            return false
        }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Top-right quadrant in image buffer coordinates (row 0 is top).
        let startX = width / 2
        let endY = height / 2
        for y in 0..<endY {
            for x in startX..<width {
                let offset = (y * width + x) * 4
                let r = pixels[offset]
                let g = pixels[offset + 1]
                let b = pixels[offset + 2]
                let a = pixels[offset + 3]
                if a > 200 && r > 220 && g > 110 && g < 185 && b < 45 {
                    return true
                }
            }
        }
        return false
    }

    @MainActor
    func testStatusItemButtonTitleFormatting() {
        XCTAssertEqual(StatusItemController.buttonTitle(active: 0, total: 0), "")
        XCTAssertEqual(StatusItemController.buttonTitle(active: 0, total: 1), "0/1")
        XCTAssertEqual(StatusItemController.buttonTitle(active: 2, total: 3), "2/3")
    }

    @MainActor
    func testStatusItemOpenTerminalPostsPresentPreferredTerminalNotification() {
        let controller = StatusItemController()
        var receivedPreferredTerminal = false
        var receivedNewWindow = false

        let preferredObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("dev.adeck.mac.presentPreferredTerminal"),
            object: nil,
            queue: nil
        ) { _ in
            receivedPreferredTerminal = true
        }
        let newWindowObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("dev.adeck.mac.newWindow"),
            object: nil,
            queue: nil
        ) { _ in
            receivedNewWindow = true
        }
        defer {
            NotificationCenter.default.removeObserver(preferredObserver)
            NotificationCenter.default.removeObserver(newWindowObserver)
        }

        controller.openTerminal()

        XCTAssertTrue(receivedPreferredTerminal)
        XCTAssertFalse(receivedNewWindow)
    }

    @MainActor
    func testIdlePromptClearsOrphanedTerminalPromptAndSettlesIdle() throws {
        let state = AppState()
        let permissionData = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PermissionRequest",
            "session_id": "sess-1",
            "_source": "claude",
            "tool_name": "Bash",
            "tool_input": ["command": "ls"],
        ])
        let permissionEvent = try XCTUnwrap(HookEvent(from: permissionData))
        state.observeTerminalPrompt(permissionEvent, kind: .permission)
        XCTAssertEqual(state.sessions["sess-1"]?.status, .waitingApproval)

        let idleData = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "Notification",
            "session_id": "sess-1",
            "_source": "claude",
            "notification_type": "idle_prompt",
            "message": "Claude is waiting for your input",
        ])
        let idleEvent = try XCTUnwrap(HookEvent(from: idleData))
        state.handleEvent(idleEvent)

        XCTAssertEqual(state.sessions["sess-1"]?.status, .idle)
        XCTAssertNil(state.sessions["sess-1"]?.currentTool)
        XCTAssertNil(state.sessions["sess-1"]?.toolDescription)
    }

    func testMascotBreathingFrameStaysRestingWhenIdleOrStopped() {
        XCTAssertEqual(
            MascotBreathingFrame.evaluate(status: .idle, time: 1.25, speed: 1.0),
            .resting
        )
        XCTAssertEqual(
            MascotBreathingFrame.evaluate(status: .running, time: 1.25, speed: 0.0),
            .resting
        )
    }

    func testMascotBreathingFrameOscillatesCalmlyWhenActive() {
        let peak = MascotBreathingFrame.evaluate(status: .running, time: 0.65, speed: 1.0)
        let trough = MascotBreathingFrame.evaluate(status: .running, time: 1.95, speed: 1.0)
        XCTAssertGreaterThan(peak.iconOpacity, trough.iconOpacity)
        XCTAssertGreaterThan(peak.iconScale, trough.iconScale)
        XCTAssertGreaterThan(peak.glowOpacity, trough.glowOpacity)
        XCTAssertGreaterThanOrEqual(trough.iconOpacity, 0.55)
        XCTAssertLessThanOrEqual(peak.iconScale, 1.01)

        let approval = MascotBreathingFrame.evaluate(status: .waitingApproval, time: 0.45, speed: 1.0)
        XCTAssertGreaterThan(approval.glowOpacity, 0.3)
    }

    func testSupportedAgentIconConfigurationExcludesUnsupportedAgents() {
        XCTAssertEqual(
            MascotView.supportedBrandSources,
            [
                "claude", "codex", "cursor", "trae", "antigravity", "gemini", "opencode",
                "windsurf", "amp", "auggie", "goose", "crush", "aider",
                "copilot", "droid", "kiro", "qwen", "kimi", "pi", "hermes",
            ]
        )
        XCTAssertEqual(MascotView.canonicalSupportedSource(for: "cursor-cli"), "cursor")
        XCTAssertEqual(MascotView.canonicalSupportedSource(for: "traecli"), "trae")
        XCTAssertEqual(MascotView.canonicalSupportedSource(for: "agy"), "antigravity")
        XCTAssertEqual(MascotView.canonicalSupportedSource(for: "windsurf-cascade"), "windsurf")
        XCTAssertEqual(MascotView.canonicalSupportedSource(for: "ampcode"), "amp")
        XCTAssertEqual(MascotView.canonicalSupportedSource(for: "augment-cli"), "auggie")
        XCTAssertEqual(MascotView.canonicalSupportedSource(for: "goose"), "goose")
        XCTAssertEqual(MascotView.canonicalSupportedSource(for: "crush"), "crush")
        XCTAssertEqual(MascotView.canonicalSupportedSource(for: "aider"), "aider")
        XCTAssertEqual(MascotView.canonicalSupportedSource(for: "omp"), "pi")
        XCTAssertEqual(MascotView.canonicalSupportedSource(for: "factory"), "droid")
        XCTAssertEqual(
            MascotView.canonicalSupportedSource(for: AdeckHUDManager.agentTaskSource),
            AdeckHUDManager.agentTaskSource
        )

        for unsupported in ["cline", "qoder", "codebuddy", "stepfun", "workbuddy"] {
            XCTAssertEqual(MascotView.canonicalSupportedSource(for: unsupported), "claude")
            XCTAssertNil(cliIcon(source: unsupported, size: 16), "Unexpected icon config for unsupported agent \(unsupported)")
        }
        for supported in ["claude", "codex", "cursor", "trae", "antigravity", "gemini", "opencode"] {
            XCTAssertNotNil(cliIcon(source: supported, size: 16), "Missing icon for supported agent \(supported)")
        }
    }

    func testAdeckDaemonTemplateIconRendersNonEmptyTemplateImage() {
        let icon = AdeckDaemonIcon.makeTemplateNSImage(size: 14)
        XCTAssertTrue(icon.isTemplate)
        XCTAssertEqual(icon.size, NSSize(width: 14, height: 14))
        XCTAssertNotNil(icon.tiffRepresentation)
    }

    @MainActor
    func testSyncBotSessionsClearsStaleReplyAndNeverFabricatesInterruptedTurnEnd() {
        let manager = AdeckHUDManager.shared
        let convID = "test-bot-sync-\(UUID().uuidString)"
        let key = "\(AdeckHUDManager.botTaskSource):\(convID)"
        defer {
            manager.syncBotSessions([])
        }

        let t1 = Date(timeIntervalSince1970: 1_000)
        manager.syncBotSessions([
            AdeckHUDManager.BotSessionStatusInput(
                conversationID: convID,
                botID: "assistant",
                botName: "Assistant",
                sessionTitle: "Pipeline",
                status: .idle,
                lastUserPrompt: "Initial prompt",
                lastAssistantMessage: "Turn 1 reply",
                turnEndedAt: t1,
                lastActivity: t1,
                interrupted: false
            ),
        ])
        XCTAssertEqual(manager.appState.sessions[key]?.lastUserPrompt, "Initial prompt")
        XCTAssertEqual(manager.appState.sessions[key]?.lastAssistantMessage, "Turn 1 reply")
        XCTAssertEqual(manager.appState.sessions[key]?.turnEndedAt, t1)

        // Starting a new turn clears stale reply and previous turnEndedAt.
        let t2 = Date(timeIntervalSince1970: 1_100)
        manager.syncBotSessions([
            AdeckHUDManager.BotSessionStatusInput(
                conversationID: convID,
                botID: "assistant",
                botName: "Assistant",
                sessionTitle: "Pipeline",
                status: .running,
                statusText: "Thinking…",
                lastUserPrompt: "How is it going?",
                lastAssistantMessage: nil,
                turnEndedAt: nil,
                lastActivity: t2,
                interrupted: false
            ),
        ])
        XCTAssertEqual(manager.appState.sessions[key]?.lastUserPrompt, "How is it going?")
        XCTAssertNil(manager.appState.sessions[key]?.lastAssistantMessage)
        XCTAssertNil(manager.appState.sessions[key]?.turnEndedAt)

        // Stopping/interrupting the turn leaves turnEndedAt nil and interrupted true,
        // so AgentStatusPresentationPolicy never fires Agent Finished.
        let t3 = Date(timeIntervalSince1970: 1_120)
        manager.syncBotSessions([
            AdeckHUDManager.BotSessionStatusInput(
                conversationID: convID,
                botID: "assistant",
                botName: "Assistant",
                sessionTitle: "Pipeline",
                status: .idle,
                lastUserPrompt: "How is it going?",
                lastAssistantMessage: nil,
                turnEndedAt: nil,
                lastActivity: t3,
                interrupted: true
            ),
        ])
        XCTAssertEqual(manager.appState.sessions[key]?.status, .idle)
        XCTAssertEqual(manager.appState.sessions[key]?.interrupted, true)
        XCTAssertNil(manager.appState.sessions[key]?.turnEndedAt)
        XCTAssertNil(manager.appState.sessions[key]?.lastAssistantMessage)

        // A genuine subsequent completion stamps turnEndedAt and fresh reply.
        let t4 = Date(timeIntervalSince1970: 1_200)
        manager.syncBotSessions([
            AdeckHUDManager.BotSessionStatusInput(
                conversationID: convID,
                botID: "assistant",
                botName: "Assistant",
                sessionTitle: "Pipeline",
                status: .idle,
                lastUserPrompt: "How is it going?",
                lastAssistantMessage: "All tests pass.",
                turnEndedAt: t4,
                lastActivity: t4,
                interrupted: false
            ),
        ])
        XCTAssertEqual(manager.appState.sessions[key]?.interrupted, false)
        XCTAssertEqual(manager.appState.sessions[key]?.turnEndedAt, t4)
        XCTAssertEqual(manager.appState.sessions[key]?.lastAssistantMessage, "All tests pass.")
    }

    @MainActor
    func testSyncBotSessionsPreservesStablePromptOrderTimestampAcrossStreamingTicks() {
        let manager = AdeckHUDManager.shared
        let convA = "test-bot-order-a-\(UUID().uuidString)"
        let convB = "test-bot-order-b-\(UUID().uuidString)"
        let keyA = "\(AdeckHUDManager.botTaskSource):\(convA)"
        let keyB = "\(AdeckHUDManager.botTaskSource):\(convB)"
        defer {
            manager.syncBotSessions([])
        }

        let promptA = Date(timeIntervalSince1970: 2_000)
        let promptB = Date(timeIntervalSince1970: 2_050)
        let tickLater = Date(timeIntervalSince1970: 2_500)

        manager.syncBotSessions([
            AdeckHUDManager.BotSessionStatusInput(
                conversationID: convA,
                botID: "assistant",
                botName: "Assistant",
                sessionTitle: "Task A",
                status: .running,
                statusText: "Step 1",
                lastUserPrompt: "Earlier prompt",
                lastUserPromptAt: promptA,
                lastActivity: promptA
            ),
            AdeckHUDManager.BotSessionStatusInput(
                conversationID: convB,
                botID: "assistant",
                botName: "Assistant",
                sessionTitle: "Task B",
                status: .running,
                statusText: "Step 9",
                lastUserPrompt: "Later prompt",
                lastUserPromptAt: promptB,
                lastActivity: tickLater
            ),
        ])

        // Even though Task B has much newer lastActivity, Task A stays first (ascending prompt time).
        let ordered = manager.appState.orderedSessionIds().filter { $0 == keyA || $0 == keyB }
        XCTAssertEqual(ordered, [keyA, keyB])
        XCTAssertEqual(manager.appState.sessions[keyA]?.lastUserPromptAt, promptA)
        XCTAssertEqual(manager.appState.sessions[keyB]?.lastUserPromptAt, promptB)

        // Streaming tick on Task A updates lastActivity but keeps lastUserPromptAt unchanged.
        manager.syncBotSessions([
            AdeckHUDManager.BotSessionStatusInput(
                conversationID: convA,
                botID: "assistant",
                botName: "Assistant",
                sessionTitle: "Task A",
                status: .running,
                statusText: "Step 2",
                lastUserPrompt: "Earlier prompt",
                lastUserPromptAt: promptA,
                lastActivity: Date(timeIntervalSince1970: 2_600)
            ),
            AdeckHUDManager.BotSessionStatusInput(
                conversationID: convB,
                botID: "assistant",
                botName: "Assistant",
                sessionTitle: "Task B",
                status: .running,
                statusText: "Step 9",
                lastUserPrompt: "Later prompt",
                lastUserPromptAt: promptB,
                lastActivity: tickLater
            ),
        ])
        let orderedAfterTick = manager.appState.orderedSessionIds().filter { $0 == keyA || $0 == keyB }
        XCTAssertEqual(orderedAfterTick, [keyA, keyB])
        XCTAssertEqual(manager.appState.sessions[keyA]?.lastUserPromptAt, promptA)
    }

    @MainActor
    func testUpdateTerminalFocusClearsUnseenCompletionWithVisibleSurfacesAndForceActiveApp() {
        let manager = AdeckHUDManager.shared
        let surfaceID = "SURF-FORCE-CLEAR-\(UUID().uuidString)"
        let sessionID = "antigravity-force-clear-\(UUID().uuidString)"
        defer {
            manager.appState.sessions.removeValue(forKey: sessionID)
            manager.updateTerminalFocus(
                focusedSurfaceId: nil,
                surfaceIds: [surfaceID],
                visibleSurfaceIds: []
            )
        }

        var session = SessionSnapshot()
        session.source = "antigravity"
        session.adeckSurfaceId = surfaceID
        session.status = .idle
        session.turnEndedAt = Date(timeIntervalSince1970: 3_000)
        manager.appState.sessions[sessionID] = session

        XCTAssertTrue(manager.appState.hasUnseenCompletion(forSurfaceId: surfaceID))

        // Even when focusedSurfaceId is nil (e.g. a Visual Agent overlay hiding
        // the underlying terminal) and NSApp.isActive has not flipped yet during
        // an explicit click, `forceActiveApp: true` + `visibleSurfaceIds` must
        // synchronously mark the completion viewed.
        manager.updateTerminalFocus(
            focusedSurfaceId: nil,
            surfaceIds: [surfaceID],
            visibleSurfaceIds: [surfaceID],
            forceActiveApp: true
        )

        XCTAssertFalse(manager.appState.hasUnseenCompletion(forSurfaceId: surfaceID))
    }
}
