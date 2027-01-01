import AppKit
import SwiftUI

private enum AgentPanelStyle {
    static let accent = Color(red: 0.29, green: 0.80, blue: 0.90)
    static let accentBright = Color(red: 0.50, green: 0.93, blue: 1.0)
    static let active = Color(red: 0.35, green: 0.88, blue: 0.58)
    static let panelTop = Color(red: 0.055, green: 0.075, blue: 0.105)
    static let panelBottom = Color(red: 0.018, green: 0.025, blue: 0.040)
    static let hairline = Color.white.opacity(0.09)
}

private final class StatusItemAgentPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// Same first-click fix as the notch panel's `NotchHostingView`: a
/// `.nonactivatingPanel` otherwise consumes the initial mouse-down for
/// key-window activation, so SwiftUI gestures (and even Buttons) only fire
/// on the second click.
private final class StatusItemHostingView<Content: View>: NSHostingView<Content> {
    private var hoverTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        var options: NSTrackingArea.Options = [
            .mouseEnteredAndExited,
            .activeAlways,
            .inVisibleRect,
        ]
        if let window, window.frame.contains(NSEvent.mouseLocation) {
            options.insert(.assumeInside)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        StatusItemAgentPanelController.shared.setPointerHovering(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        StatusItemAgentPanelController.shared.setPointerHovering(false)
    }

    override func mouseDown(with event: NSEvent) {
        StatusItemAgentPanelController.shared.noteInteraction()
        window?.makeKey()
        super.mouseDown(with: event)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class StatusItemAgentPanelController: NSObject, NSWindowDelegate {
    static let shared = StatusItemAgentPanelController()

    private var panel: NSPanel?
    private var hostingView: NSHostingView<StatusItemAgentPanelView>?
    private var outsideClickMonitor: Any?
    private var localOutsideClickMonitor: Any?
    private var lastAnchor: NSRect?
    private var localEscapeMonitor: Any?
    private var menuTrackingObservers: [NSObjectProtocol] = []
    private var isTrackingContextMenu = false
    private var isShown = false
    private var isPassiveDismissArmed = false
    private var isPassiveSpotlightMode = false
    private var passiveSpotlightSessionIds: [String] = []
    private var isPointerHovering = false
    private var passiveDismissTask: Task<Void, Never>?
    static let passiveDisplayDuration: Duration = .seconds(10)
    static let settingsDestinationPage: SettingsPage = .terminalAgent
    /// Suppress reactive height corrections while the entrance animation runs.
    private var isAnimatingIn = false

    private var appState: AppState { AdeckHUDManager.shared.appState }

    private override init() {
        super.init()
    }

    static func shouldAutoDismissPassively(
        isPointerHovering: Bool,
        pointerLocation: NSPoint,
        panelFrame: NSRect?
    ) -> Bool {
        if isPointerHovering { return false }
        if let panelFrame, panelFrame.contains(pointerLocation) { return false }
        return true
    }

    func toggle(anchor: NSRect?) {
        if isShown {
            hide()
        } else {
            show(anchor: anchor)
        }
    }

    func show(anchor: NSRect?) {
        isPassiveDismissArmed = false
        isPassiveSpotlightMode = false
        passiveSpotlightSessionIds = []
        passiveDismissTask?.cancel()
        passiveDismissTask = nil
        _ = show(anchor: anchor, makeKey: true)
    }

    @discardableResult
    func showPassively(anchor: NSRect?, spotlightSessionId: String? = nil) -> Bool {
        let wasManuallyOpen = isShown && !isPassiveDismissArmed
        if !wasManuallyOpen {
            isPassiveSpotlightMode = true
            if let spotlightSessionId {
                passiveSpotlightSessionIds.removeAll { $0 == spotlightSessionId }
                passiveSpotlightSessionIds.insert(spotlightSessionId, at: 0)
            }
            passiveSpotlightSessionIds = passiveSpotlightSessionIds.filter {
                appState.sessions[$0] != nil
            }
        }
        let shown = show(anchor: anchor, makeKey: false)
        guard shown else { return false }
        // Never arm auto-dismiss if the user explicitly opened or clicked the panel.
        guard !wasManuallyOpen else { return true }
        isPassiveDismissArmed = true
        if let frame = panel?.frame, frame.contains(NSEvent.mouseLocation) {
            isPointerHovering = true
            passiveDismissTask?.cancel()
            passiveDismissTask = nil
        } else if !isPointerHovering {
            schedulePassiveDismiss()
        }
        return true
    }

    func expandFromPassiveSpotlight() {
        isPassiveSpotlightMode = false
        passiveSpotlightSessionIds = []
        noteInteraction()
        guard isShown, let panel, panel.isVisible else { return }
        let screen = targetScreen(anchor: lastAnchor)
        let width = panelWidth(for: screen)
        let maxH = maxPanelHeight(for: screen)
        hostingView?.rootView = makeRootView(width: width, maxHeight: maxH)
        if let host = hostingView {
            host.layoutSubtreeIfNeeded()
            updateHeight(host.fittingSize.height)
        }
    }

    func setPointerHovering(_ hovering: Bool) {
        guard isShown else {
            isPointerHovering = false
            return
        }
        isPointerHovering = hovering
        if hovering {
            passiveDismissTask?.cancel()
            passiveDismissTask = nil
        } else if isPassiveDismissArmed {
            schedulePassiveDismiss()
        }
    }

    func noteInteraction() {
        isPassiveDismissArmed = false
        passiveDismissTask?.cancel()
        passiveDismissTask = nil
    }

    private func schedulePassiveDismiss() {
        passiveDismissTask?.cancel()
        passiveDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.passiveDisplayDuration)
            guard !Task.isCancelled,
                  let self,
                  self.isShown,
                  self.isPassiveDismissArmed else { return }
            guard Self.shouldAutoDismissPassively(
                isPointerHovering: self.isPointerHovering,
                pointerLocation: NSEvent.mouseLocation,
                panelFrame: self.panel?.frame
            ) else {
                self.isPointerHovering = true
                return
            }
            self.hide()
        }
    }

    @discardableResult
    private func show(anchor: NSRect?, makeKey: Bool) -> Bool {
        lastAnchor = anchor
        let panel = panel ?? makePanel()
        self.panel = panel

        let screen = targetScreen(anchor: anchor)
        let size = contentSize(for: screen)
        let finalFrame = panelFrame(anchor: anchor, size: size, screen: screen)

        if isShown, panel.isVisible {
            hostingView?.rootView = makeRootView(width: size.width, maxHeight: maxPanelHeight(for: screen))
            panel.setFrame(finalFrame, display: true)
            panel.orderFrontRegardless()
            if makeKey { panel.makeKey() }
            installOutsideClickMonitors()
            return true
        }

        isShown = true
        isAnimatingIn = true

        // Emerge from the icon without activating Adeck. Automatic reveals
        // deliberately remain non-key; a user click inside the hosting view is
        // the only path that promotes the panel to key-window status.
        let startFrame = finalFrame.offsetBy(dx: 0, dy: 10)
        panel.setFrame(startFrame, display: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        if makeKey { panel.makeKey() }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(finalFrame, display: true)
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAnimatingIn = false
                if let host = self.hostingView {
                    host.layoutSubtreeIfNeeded()
                    self.updateHeight(host.fittingSize.height)
                }
            }
        }
        installOutsideClickMonitors()
        return true
    }

    func hide() {
        passiveDismissTask?.cancel()
        passiveDismissTask = nil
        isPassiveDismissArmed = false
        isPassiveSpotlightMode = false
        passiveSpotlightSessionIds = []
        isPointerHovering = false
        isShown = false
        isAnimatingIn = false
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        if let localOutsideClickMonitor {
            NSEvent.removeMonitor(localOutsideClickMonitor)
            self.localOutsideClickMonitor = nil
        }
        if let localEscapeMonitor {
            NSEvent.removeMonitor(localEscapeMonitor)
            self.localEscapeMonitor = nil
        }
        for obs in menuTrackingObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        menuTrackingObservers.removeAll()
        isTrackingContextMenu = false
        guard let panel, panel.isVisible else {
            discardPanel()
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                // Skip if the panel was re-shown during the fade-out.
                guard let self, !self.isShown else { return }
                self.discardPanel()
            }
        }
    }

    /// Tear down the hidden SwiftUI tree so its TimelineViews and Canvas
    /// animations cannot keep scheduling work off-screen.
    private func discardPanel() {
        panel?.orderOut(nil)
        panel?.contentView = nil
        hostingView = nil
        panel = nil
    }

    private func makeRootView(width: CGFloat, maxHeight: CGFloat) -> StatusItemAgentPanelView {
        StatusItemAgentPanelView(
            width: width,
            maxHeight: maxHeight,
            isPassiveSpotlight: isPassiveSpotlightMode,
            spotlightSessionIds: passiveSpotlightSessionIds,
            onExpandAll: { [weak self] in self?.expandFromPassiveSpotlight() },
            onDismiss: { [weak self] in self?.hide() },
            onHeight: { [weak self] height in self?.updateHeight(height) }
        )
    }

    private func makePanel() -> NSPanel {
        let panel = StatusItemAgentPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: 580, height: 360)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)))
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let host = StatusItemHostingView(rootView: makeRootView(width: 580, maxHeight: 360))
        self.hostingView = host
        panel.contentView = host
        panel.delegate = self
        return panel
    }

    // MARK: - Sizing (kept consistent with the AdeckHUD expanded panel)

    private func targetScreen(anchor: NSRect?) -> NSScreen {
        if let anchor, let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) }) {
            return screen
        }
        return NSScreen.main ?? NSScreen.screens.first ?? NSScreen()
    }

    /// Width mirrors `NotchPanelView.panelWidth` in its expanded state.
    private func panelWidth(for screen: NSScreen) -> CGFloat {
        let notchW = ScreenDetector.notchWidth(for: screen)
        let maxWidth = min(620, screen.frame.width - 40)
        return min(max(notchW + 200, 580), maxWidth)
    }

    /// Upper bound mirrors `PanelWindowController.panelSize` (the AdeckHUD window).
    private func maxPanelHeight(for screen: NSScreen) -> CGFloat {
        let defaults = UserDefaults.standard
        return AgentPanelMetrics.maximumHeight(
            maxVisibleSessions: defaults.integer(forKey: SettingsKey.maxVisibleSessions),
            fontSize: defaults.integer(forKey: SettingsKey.contentFontSize),
            screenHeight: screen.visibleFrame.height
        )
    }

    private func contentSize(for screen: NSScreen) -> NSSize {
        let width = panelWidth(for: screen)
        let maxH = maxPanelHeight(for: screen)
        let host = hostingView
        host?.rootView = makeRootView(width: width, maxHeight: maxH)
        host?.layoutSubtreeIfNeeded()
        let fit = host?.fittingSize.height ?? 200
        let height = min(max(fit, 96), maxH)
        return NSSize(width: width, height: height)
    }

    /// Live correction as the content (session list) grows/shrinks while open.
    private func updateHeight(_ height: CGFloat) {
        guard let panel, panel.isVisible, isShown, !isAnimatingIn else { return }
        let screen = targetScreen(anchor: lastAnchor)
        let maxH = maxPanelHeight(for: screen)
        let clamped = min(max(height, 96), maxH)
        guard abs(clamped - panel.frame.height) > 1 else { return }
        let size = NSSize(width: panel.frame.width, height: clamped)
        panel.setFrame(panelFrame(anchor: lastAnchor, size: size, screen: screen), display: true)
    }

    /// Anchor the panel's top-center to the menu-bar icon (not the screen/notch
    /// center), clamped to stay fully on-screen.
    private func panelFrame(anchor: NSRect?, size: NSSize, screen: NSScreen) -> NSRect {
        let screenFrame = screen.frame
        let margin: CGFloat = 8

        let iconCenterX = anchor?.midX ?? (screenFrame.maxX - 24)
        var x = iconCenterX - size.width / 2
        x = min(max(x, screenFrame.minX + margin), screenFrame.maxX - size.width - margin)

        let topGap: CGFloat = 6
        let anchorTop = anchor?.minY ?? (screenFrame.maxY - ScreenDetector.topBarHeight(for: screen))
        let top = anchorTop - topGap
        let y = max(screenFrame.minY + margin, top - size.height)
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    static func clickHitsStatusItem(point: NSPoint, anchor: NSRect?) -> Bool {
        anchor?.insetBy(dx: -2, dy: -2).contains(point) == true
    }

    private func installOutsideClickMonitors() {
        if menuTrackingObservers.isEmpty {
            let center = NotificationCenter.default
            menuTrackingObservers.append(center.addObserver(
                forName: NSMenu.didBeginTrackingNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isTrackingContextMenu = true
                }
            })
            menuTrackingObservers.append(center.addObserver(
                forName: NSMenu.didEndTrackingNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isTrackingContextMenu = false
                }
            })
        }
        if outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, !self.isTrackingContextMenu else { return }
                    guard !Self.clickHitsStatusItem(
                        point: NSEvent.mouseLocation,
                        anchor: StatusItemController.shared.currentAnchorFrame()
                    ) else { return }
                    self.hide()
                }
            }
        }
        if localOutsideClickMonitor == nil {
            localOutsideClickMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] event in
                guard let self, let panel = self.panel, !self.isTrackingContextMenu else { return event }
                let point = NSEvent.mouseLocation
                let hitsStatusItem = Self.clickHitsStatusItem(
                    point: point,
                    anchor: StatusItemController.shared.currentAnchorFrame()
                )
                if !hitsStatusItem, event.window !== panel, !panel.frame.contains(point) {
                    Task { @MainActor in self.hide() }
                }
                return event
            }
        }
        if localEscapeMonitor == nil {
            localEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isShown, !self.isTrackingContextMenu else { return event }
                let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
                if mods.isEmpty, event.keyCode == 53, self.isPassiveSpotlightMode {
                    Task { @MainActor in self.hide() }
                    return nil
                }
                return event
            }
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !isTrackingContextMenu else { return }
        hide()
    }
}

private struct StatusItemAgentPanelView: View {
    let width: CGFloat
    let maxHeight: CGFloat
    var isPassiveSpotlight: Bool = false
    var spotlightSessionIds: [String] = []
    var onExpandAll: () -> Void = {}
    let onDismiss: () -> Void
    var onHeight: (CGFloat) -> Void = { _ in }

    @ObservedObject private var hooksSettings = AgentHooksSettings.shared
    @AppStorage(SettingsKey.statusBarShowTerminal)
    private var showTerminalInStatusBar = SettingsDefaults.statusBarShowTerminal
    @AppStorage(SettingsKey.statusBarShowBot)
    private var showBotInStatusBar = SettingsDefaults.statusBarShowBot

    /// The menu-bar panel and the notch island must render from the exact same
    /// AppState instance so session status never drifts between surfaces.
    private var appState: AppState { AdeckHUDManager.shared.appState }

    private var visibleSessionIds: [String] { appState.orderedSessionIds() }
    private var hasSessions: Bool { !visibleSessionIds.isEmpty }
    private var liveSpotlightIds: [String] {
        guard isPassiveSpotlight else { return [] }
        return spotlightSessionIds.filter { id in
            guard let session = appState.sessions[id] else { return false }
            return AgentStatusPresentationSettings.isVisibleInStatusBar(source: session.source)
        }
    }

    private func openAgentStatusSettings() {
        onDismiss()
        SettingsWindowController.shared.show(
            initialPage: StatusItemAgentPanelController.settingsDestinationPage
        )
    }

    @ViewBuilder private var content: some View {
        VStack(spacing: 0) {
            if !showTerminalInStatusBar && !showBotInStatusBar {
                StatusBarAllHiddenPanelView(onOpenSettings: openAgentStatusSettings)
            } else if !hooksSettings.isEnabled && !hasSessions && !showBotInStatusBar {
                AgentHooksDisabledPanelView(onDismiss: onDismiss)
                    .padding(.top, 10)
            } else if hasSessions {
                if !liveSpotlightIds.isEmpty {
                    let primarySpotlightStatus = liveSpotlightIds.first.flatMap { appState.sessions[$0]?.status }
                    let passiveAttentionReason: AgentStatusAttentionReason = (
                        appState.agentStatusAttentionReason == .inputRequired
                            || primarySpotlightStatus == .waitingApproval
                            || primarySpotlightStatus == .waitingQuestion
                    ) ? .inputRequired : .completed
                    PassiveCompletionPanelHeader(
                        attentionReason: passiveAttentionReason,
                        onOpenSettings: openAgentStatusSettings,
                        onDismiss: onDismiss
                    )
                    LinearGradient(
                        colors: [.clear, AgentPanelStyle.accent.opacity(0.28), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(height: 1)
                    .padding(.horizontal, 16)
                    SessionListView(
                        appState: appState,
                        onlySessionId: nil,
                        spotlightSessionIds: liveSpotlightIds,
                        maximumHeight: max(1, maxHeight - 60),
                        onExpandAllFromSpotlight: onExpandAll
                    )
                    .padding(.top, 5)
                    .padding(.bottom, 5)
                } else {
                    StatusItemAgentPanelHeader(onOpenSettings: openAgentStatusSettings)
                    LinearGradient(
                        colors: [.clear, AgentPanelStyle.accent.opacity(0.35), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(height: 1)
                    .padding(.horizontal, 18)
                    SessionListView(appState: appState, onlySessionId: nil, maximumHeight: max(1, maxHeight - 90))
                        .padding(.top, 7)
                        .padding(.bottom, 5)
                }
            } else if !hooksSettings.isEnabled && showTerminalInStatusBar && !showBotInStatusBar {
                AgentHooksDisabledPanelView(onDismiss: onDismiss)
                    .padding(.top, 10)
            } else {
                AgentIslandEmptyStateView()
                    .padding(.top, 10)
                    .overlay(alignment: .topTrailing) {
                        AgentStatusHeaderActions(onOpenSettings: openAgentStatusSettings)
                            .padding(.top, 14)
                            .padding(.trailing, 18)
                    }
            }
        }
    }

    var body: some View {
        content
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [AgentPanelStyle.panelTop, AgentPanelStyle.panelBottom],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(alignment: .top) {
                    LinearGradient(
                        colors: [.clear, AgentPanelStyle.accent.opacity(0.42), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: width * 0.58, height: 1)
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(AgentPanelStyle.hairline, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.46), radius: 28, y: 14)
        )
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { onHeight(geo.size.height) }
                    .onChange(of: geo.size.height) { _, newHeight in onHeight(newHeight) }
            }
        )
        .environment(\.colorScheme, .dark)
        .onHover { hovering in
            StatusItemAgentPanelController.shared.setPointerHovering(hovering)
        }
        .onExitCommand(perform: onDismiss)
    }
}

private struct AgentStatusHeaderActions: View {
    let onOpenSettings: () -> Void
    @ObservedObject private var l10n = L10n.shared
    @AppStorage(SettingsKey.autoExpandOnCompletion)
    private var autoExpandOnCompletion = SettingsDefaults.autoExpandOnCompletion
    @AppStorage(SettingsKey.statusBarShowTerminal)
    private var showTerminal = SettingsDefaults.statusBarShowTerminal
    @AppStorage(SettingsKey.statusBarShowBot)
    private var showBot = SettingsDefaults.statusBarShowBot
    @AppStorage(SettingsKey.statusBarNotifyTerminal)
    private var notifyTerminal = SettingsDefaults.statusBarNotifyTerminal
    @AppStorage(SettingsKey.statusBarNotifyBot)
    private var notifyBot = SettingsDefaults.statusBarNotifyBot
    @State private var hoveringNotify = false
    @State private var hoveringSettings = false

    private var anyNotificationActive: Bool {
        autoExpandOnCompletion && ((showTerminal && notifyTerminal) || (showBot && notifyBot))
    }

    var body: some View {
        HStack(spacing: 4) {
            Menu {
                Section(l10n["status_bar_section_display"]) {
                    Button {
                        showTerminal.toggle()
                        AgentStatusPresentationSettings.postDidChange()
                    } label: {
                        Label(
                            l10n["status_bar_toggle_terminal_status"],
                            systemImage: showTerminal ? "checkmark" : ""
                        )
                    }
                    Button {
                        showBot.toggle()
                        AgentStatusPresentationSettings.postDidChange()
                    } label: {
                        Label(
                            l10n["status_bar_toggle_bot_status"],
                            systemImage: showBot ? "checkmark" : ""
                        )
                    }
                }
                Section(l10n["status_bar_section_notifications"]) {
                    Button {
                        if !autoExpandOnCompletion {
                            autoExpandOnCompletion = true
                            notifyTerminal = true
                        } else {
                            notifyTerminal.toggle()
                        }
                        AgentStatusPresentationSettings.postDidChange()
                    } label: {
                        Label(
                            l10n["status_bar_toggle_terminal_notify"],
                            systemImage: (autoExpandOnCompletion && notifyTerminal) ? "checkmark" : ""
                        )
                    }
                    Button {
                        if !autoExpandOnCompletion {
                            autoExpandOnCompletion = true
                            notifyBot = true
                        } else {
                            notifyBot.toggle()
                        }
                        AgentStatusPresentationSettings.postDidChange()
                    } label: {
                        Label(
                            l10n["status_bar_toggle_bot_notify"],
                            systemImage: (autoExpandOnCompletion && notifyBot) ? "checkmark" : ""
                        )
                    }
                }
            } label: {
                Image(systemName: anyNotificationActive ? "bell.fill" : "bell.slash")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(
                        anyNotificationActive
                            ? AgentPanelStyle.accentBright
                            : .white.opacity(hoveringNotify ? 0.82 : 0.42)
                    )
                    .frame(width: 24, height: 20)
                    .background(
                        Capsule(style: .continuous)
                            .fill(
                                anyNotificationActive
                                    ? AgentPanelStyle.accent.opacity(hoveringNotify ? 0.30 : 0.20)
                                    : Color.white.opacity(hoveringNotify ? 0.12 : 0.06)
                            )
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(
                                anyNotificationActive
                                    ? AgentPanelStyle.accent.opacity(0.32)
                                    : Color.clear,
                                lineWidth: 0.75
                            )
                    )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .onHover { hoveringNotify = $0 }
            .help(l10n["status_bar_filter_menu_tooltip"])
            .accessibilityLabel(l10n["auto_expand_on_completion"])
            .accessibilityValue(
                anyNotificationActive
                    ? l10n["agent_status_notifications_state_on"]
                    : l10n["agent_status_notifications_state_off"]
            )

            Button(action: onOpenSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(hoveringSettings ? 0.92 : 0.56))
                    .frame(width: 24, height: 20)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.white.opacity(hoveringSettings ? 0.12 : 0.06))
                    )
            }
            .buttonStyle(.plain)
            .onHover { hoveringSettings = $0 }
            .help(l10n["agent_status_open_settings"])
            .accessibilityLabel(l10n["agent_status_open_settings"])
        }
    }
}

private struct StatusBarAllHiddenPanelView: View {
    let onOpenSettings: () -> Void
    @ObservedObject private var l10n = L10n.shared

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Spacer()
                AgentStatusHeaderActions(onOpenSettings: onOpenSettings)
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)

            Image(systemName: "eye.slash")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(.white.opacity(0.45))

            Text(l10n["status_bar_all_hidden_title"])
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))

            Text(l10n["status_bar_all_hidden_desc"])
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.54))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .padding(.bottom, 22)
        }
    }
}

private struct PassiveCompletionPanelHeader: View {
    let attentionReason: AgentStatusAttentionReason
    let onOpenSettings: () -> Void
    let onDismiss: () -> Void
    @ObservedObject private var l10n = L10n.shared
    @State private var hoveringDismiss = false

    private var indicatorColor: Color {
        switch attentionReason {
        case .inputRequired:
            return Color(red: 1.0, green: 0.64, blue: 0.22)
        case .completed:
            return AgentPanelStyle.active
        }
    }

    private var headerTitle: String {
        switch attentionReason {
        case .inputRequired:
            return l10n["agent_status_attention_header"]
        case .completed:
            return l10n["agent_status_completed_header"]
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(indicatorColor)
                .frame(width: 6, height: 6)
                .shadow(color: indicatorColor.opacity(0.65), radius: 4)
            Text(headerTitle)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
            Spacer()
            AgentStatusHeaderActions(onOpenSettings: onOpenSettings)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(hoveringDismiss ? 0.85 : 0.45))
                    .frame(width: 20, height: 20)
                    .background(
                        Circle()
                            .fill(Color.white.opacity(hoveringDismiss ? 0.12 : 0.0))
                    )
            }
            .buttonStyle(.plain)
            .onHover { hoveringDismiss = $0 }
            .help(l10n["agent_status_dismiss"])
            .accessibilityLabel(l10n["agent_status_dismiss"])
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }
}

private struct StatusItemAgentPanelHeader: View {
    let onOpenSettings: () -> Void
    private var appState: AppState { AdeckHUDManager.shared.appState }
    @ObservedObject private var l10n = L10n.shared
    @AppStorage(SettingsKey.sessionGroupingMode) private var groupingMode = SettingsDefaults.sessionGroupingMode

    private var hasRemoteSessions: Bool {
        appState.visibleStatusBarSessions.values.contains { $0.isRemote }
    }

    var body: some View {
        HStack(spacing: 11) {
            AdeckStatusIcon(size: 40)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(appState.activeSessionCount > 0 ? AgentPanelStyle.active : .white.opacity(0.28))
                        .frame(width: 6, height: 6)
                        .shadow(
                            color: appState.activeSessionCount > 0 ? AgentPanelStyle.active.opacity(0.65) : .clear,
                            radius: 4
                        )
                    Text(l10n["agent_status"])
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.94))
                }
                Text(summary)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.48))
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                if appState.visibleStatusBarSessions.count > 1 {
                    HStack(spacing: 3) {
                        groupModePill(mode: "all", title: l10n["group_by_all"])
                        groupModePill(mode: "status", title: l10n["group_by_status"])
                        groupModePill(mode: "cli", title: l10n["group_by_cli"])
                        if hasRemoteSessions {
                            groupModePill(mode: "host", title: l10n["group_by_host"])
                        }
                    }

                    Rectangle()
                        .fill(Color.white.opacity(0.14))
                        .frame(width: 1, height: 12)
                }

                AgentStatusHeaderActions(onOpenSettings: onOpenSettings)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 15)
        .padding(.bottom, 12)
    }

    private func groupModePill(mode: String, title: String) -> some View {
        let selected = groupingMode == mode
        return Button {
            groupingMode = mode
        } label: {
            Text(title)
                .font(.system(size: 10, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? .white : .white.opacity(0.55))
                .padding(.horizontal, 7)
                .frame(minHeight: 20)
                .background(
                    Capsule(style: .continuous)
                        .fill(selected ? AgentPanelStyle.accent.opacity(0.26) : Color.white.opacity(0.06))
                )
        }
        .buttonStyle(.plain)
    }

    private var summary: String {
        let active = appState.activeSessionCount
        let total = appState.totalSessionCount
        let visibleValues = appState.visibleStatusBarSessions.values
        let botCount = visibleValues.filter { AgentStatusPresentationSettings.isBotSource($0.source) }.count
        let terminalCount = max(0, total - botCount)
        let remoteCount = visibleValues.filter { $0.isRemote }.count
        if botCount > 0 && terminalCount > 0 {
            if active > 0 {
                return String(
                    format: l10n["agent_status_bot_terminal_active_summary"],
                    active,
                    botCount,
                    terminalCount
                )
            }
            return String(
                format: l10n["agent_status_bot_terminal_summary"],
                botCount,
                terminalCount
            )
        }
        if remoteCount > 0 {
            let localCount = max(0, total - remoteCount)
            return String(format: l10n["agent_status_local_remote_summary"], active, localCount, remoteCount)
        }
        if active > 0 {
            return String(format: l10n["agent_status_active_total"], active, total)
        }
        return String(format: l10n["agent_status_idle"], total)
    }
}

private struct AgentHooksDisabledPanelView: View {
    let onDismiss: () -> Void
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var hooksSettings = AgentHooksSettings.shared
    @State private var hoveringPrimary = false

    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                AgentPanelStyle.accent.opacity(0.28),
                                .clear,
                            ],
                            center: .center,
                            startRadius: 4,
                            endRadius: 50
                        )
                    )
                    .frame(width: 92, height: 92)

                Image(systemName: "bolt.horizontal.circle.fill")
                    .font(.system(size: 38, weight: .semibold))
                    .foregroundStyle(AgentPanelStyle.accentBright)
                    .shadow(color: AgentPanelStyle.accent.opacity(0.45), radius: 10)
            }

            VStack(spacing: 6) {
                Text(l10n["agent_hooks_disabled_title"])
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))

                Text(l10n["agent_hooks_disabled_desc"])
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.56))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error = hooksSettings.lastError, !error.isEmpty {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                onDismiss()
                AdeckHUDManager.shared.showAgentHooksOnboarding()
            } label: {
                HStack(spacing: 6) {
                    if hooksSettings.isApplying {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                        Text(l10n["agent_hooks_enabling"])
                    } else {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text(l10n["agent_hooks_enable_button"])
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.black.opacity(0.92))
                .frame(height: 32)
                .padding(.horizontal, 18)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hoveringPrimary ? AgentPanelStyle.accentBright : AgentPanelStyle.accent)
                )
            }
            .buttonStyle(.plain)
            .disabled(hooksSettings.isApplying)
            .onHover { hoveringPrimary = $0 }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
        .padding(.horizontal, 28)
        .padding(.bottom, 30)
    }
}
