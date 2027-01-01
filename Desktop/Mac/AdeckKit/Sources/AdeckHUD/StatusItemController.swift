import AppKit
import AdeckCore
import CoreText
import Observation
import SwiftUI

extension UserDefaults {
    @objc dynamic var hideWhenNoSession: Bool {
        bool(forKey: SettingsKey.hideWhenNoSession)
    }
}

@MainActor
final class StatusItemController: NSObject {
    static let shared = StatusItemController()

    nonisolated static let iconSize: CGFloat = 22
    static let openTerminalNotificationName = Notification.Name("dev.adeck.mac.presentPreferredTerminal")
    private static let mascotFrameInterval: TimeInterval = 0.25
    private static let mascotFrameCount: Int = 8
    private static let mascotRotationInterval: TimeInterval = 10.0

    private struct MascotFrameCacheKey: Hashable {
        let source: String
        let status: AgentStatus
        let isDark: Bool
        let scaleTenths: Int
        let isDebug: Bool
        let frameIndex: Int
    }

    private var mascotFrameCache: [MascotFrameCacheKey: NSImage] = [:]
    private var mascotFrameStep: Int = 0

    /// Whether the current app bundle is a Debug build (`*.debug`), matching
    /// the canonical bundle-identifier check used by `SocketPath`.
    nonisolated static var isDebugBuild: Bool {
        SocketPath.isDebugBundleIdentifier(Bundle.main.bundleIdentifier)
    }

    /// Cached monochrome template glyph used when no agent is actively running
    /// in Release builds. Setting a template `NSImage` directly on
    /// `NSStatusBarButton.image` lets AppKit apply native vibrancy and
    /// inactive-display dimming automatically.
    static let idleTemplateIcon: NSImage = makeIdleTemplateIcon(size: iconSize)

    /// Cached adaptive idle icon with a top-right Debug corner badge so Debug
    /// instances are immediately distinguishable from Release in the menu bar.
    static let idleDebugIcon: NSImage = makeIdleIcon(size: iconSize, isDebug: true)

    let isDebug: Bool

    init(isDebug: Bool = StatusItemController.isDebugBuild) {
        self.isDebug = isDebug
        super.init()
    }

    private var idleIcon: NSImage {
        isDebug ? Self.idleDebugIcon : Self.idleTemplateIcon
    }

    private var statusItem: NSStatusItem?
    private var observation: NSKeyValueObservation?
    private var hooksStateObserver: NSObjectProtocol?
    private var presentationSettingsObserver: NSObjectProtocol?
    private lazy var menu: NSMenu = makeMenu()

    private var observationToken: Int = 0
    private var runningAgents: [RunningAgentInfo] = []
    private var rotationIndex: Int = 0
    private var isShowingIdleIcon: Bool = false
    private var mascotFrameTimer: Timer?
    private var mascotRotationTimer: Timer?
    private var lastToolTip: String?
    private var enableHooksMenuItem: NSMenuItem?
    private var enableHooksSeparatorItem: NSMenuItem?
    private var loginStatusItem: NSMenuItem?

    func startObserving() {
        syncVisibility()
        if hooksStateObserver == nil {
            hooksStateObserver = NotificationCenter.default.addObserver(
                forName: AgentHooksSettings.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshFromCurrentState()
                }
            }
        }
        if presentationSettingsObserver == nil {
            presentationSettingsObserver = NotificationCenter.default.addObserver(
                forName: AgentStatusPresentationSettings.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshFromCurrentState()
                }
            }
        }
        guard observation == nil else { return }
        observation = UserDefaults.standard.observe(
            \.hideWhenNoSession, options: [.new]
        ) { [weak self] _, _ in
            Task { @MainActor in self?.syncVisibility() }
        }
    }

    private func refreshFromCurrentState() {
        let appState = AdeckHUDManager.shared.appState
        applySessionState(
            active: appState.activeSessionCount,
            total: appState.totalSessionCount,
            runningAgents: appState.runningAgents
        )
    }

    func setForcedVisible(_ visible: Bool) {
        if visible {
            syncVisibility()
        } else {
            hideStatusItem()
        }
    }

    private func syncVisibility() {
        showStatusItem()
    }

    private func showStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.toolTip = Self.formatToolTip(L10n.shared["manage_agents"], isDebug: isDebug)
            button.target = self
            button.action = #selector(handleClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageOnly
            button.imageHugsTitle = true
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            button.image = idleIcon
            isShowingIdleIcon = true
        }
        statusItem = item
        startAppStateObservation()
    }

    private func hideStatusItem() {
        stopAppStateObservation()
        stopMascotTimers()
        guard let statusItem else { return }
        NSStatusBar.system.removeStatusItem(statusItem)
        self.statusItem = nil
        runningAgents = []
        rotationIndex = 0
        isShowingIdleIcon = false
        lastToolTip = nil
    }

    // MARK: - AppState observation & native button rendering

    private func startAppStateObservation() {
        observationToken &+= 1
        observeAppState(token: observationToken)
    }

    private func stopAppStateObservation() {
        observationToken &+= 1
    }

    private func observeAppState(token: Int) {
        guard token == observationToken, statusItem != nil else { return }
        let appState = AdeckHUDManager.shared.appState
        let (active, total, agents) = withObservationTracking {
            (appState.activeSessionCount, appState.totalSessionCount, appState.runningAgents)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeAppState(token: token)
            }
        }
        applySessionState(active: active, total: total, runningAgents: agents)
    }

    private func applySessionState(active: Int, total: Int, runningAgents: [RunningAgentInfo]) {
        guard let button = statusItem?.button else { return }

        let canShowAnySource = AgentHooksSettings.shared.isEnabled
            || (AgentStatusPresentationSettings.showsBotInStatusBar() && (total > 0 || active > 0))
        guard canShowAnySource else {
            stopMascotTimers()
            self.runningAgents = []
            rotationIndex = 0
            if !button.title.isEmpty {
                button.title = ""
            }
            if button.imagePosition != .imageOnly {
                button.imagePosition = .imageOnly
            }
            if !isShowingIdleIcon {
                button.image = idleIcon
                isShowingIdleIcon = true
            }
            let disabledTip = Self.formatToolTip(
                L10n.shared["agent_hooks_status_tooltip_disabled"],
                isDebug: isDebug
            )
            if lastToolTip != disabledTip {
                lastToolTip = disabledTip
                button.toolTip = disabledTip
            }
            return
        }

        let title = Self.buttonTitle(active: active, total: total)
        if button.title != title {
            button.title = title
        }
        let imagePosition: NSControl.ImagePosition = title.isEmpty ? .imageOnly : .imageLeading
        if button.imagePosition != imagePosition {
            button.imagePosition = imagePosition
        }

        let toolTip = Self.formatToolTip(badgeToolTip(active: active, total: total), isDebug: isDebug)
        if lastToolTip != toolTip {
            lastToolTip = toolTip
            button.toolTip = toolTip
        }

        let previousAgentId = self.runningAgents.indices.contains(rotationIndex)
            ? self.runningAgents[rotationIndex].id
            : nil
        self.runningAgents = runningAgents

        if runningAgents.isEmpty {
            stopMascotTimers()
            rotationIndex = 0
            if !isShowingIdleIcon {
                button.image = idleIcon
                isShowingIdleIcon = true
            }
            return
        }

        isShowingIdleIcon = false
        if let previousAgentId, let keptIndex = runningAgents.firstIndex(where: { $0.id == previousAgentId }) {
            rotationIndex = keptIndex
        } else if rotationIndex >= runningAgents.count {
            rotationIndex = 0
        }

        renderCurrentMascotFrame()
        startMascotFrameTimerIfNeeded()
        if runningAgents.count > 1 {
            startMascotRotationTimerIfNeeded()
        } else {
            mascotRotationTimer?.invalidate()
            mascotRotationTimer = nil
        }
    }

    private func startMascotFrameTimerIfNeeded() {
        guard mascotFrameTimer == nil else { return }
        let timer = Timer(timeInterval: Self.mascotFrameInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, MascotAnimationGate.shared.isAwake else { return }
                self.mascotFrameStep = (self.mascotFrameStep + 1) % Self.mascotFrameCount
                self.renderCurrentMascotFrame()
            }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        mascotFrameTimer = timer
    }

    private func startMascotRotationTimerIfNeeded() {
        guard mascotRotationTimer == nil else { return }
        let timer = Timer(timeInterval: Self.mascotRotationInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.runningAgents.count > 1 else { return }
                self.rotationIndex = (self.rotationIndex + 1) % self.runningAgents.count
                self.renderCurrentMascotFrame()
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        mascotRotationTimer = timer
    }

    private func stopMascotTimers() {
        mascotFrameTimer?.invalidate()
        mascotFrameTimer = nil
        mascotRotationTimer?.invalidate()
        mascotRotationTimer = nil
    }

    private func renderCurrentMascotFrame() {
        guard let button = statusItem?.button, !runningAgents.isEmpty else { return }
        let agent = runningAgents[min(rotationIndex, runningAgents.count - 1)]
        let scale = button.window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2.0
        let isDarkMenuBar = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let frameIndex = mascotFrameStep % Self.mascotFrameCount
        let cacheKey = MascotFrameCacheKey(
            source: agent.source,
            status: agent.status,
            isDark: isDarkMenuBar,
            scaleTenths: Int((scale * 10).rounded()),
            isDebug: isDebug,
            frameIndex: frameIndex
        )
        if let cached = mascotFrameCache[cacheKey] {
            button.image = cached
            return
        }
        let quantizedTime = Double(frameIndex) * Self.mascotFrameInterval
        guard let image = Self.renderMascotImage(
            for: agent,
            size: Self.iconSize,
            scale: scale,
            colorScheme: isDarkMenuBar ? .dark : .light,
            at: quantizedTime,
            isDebug: isDebug
        ) else {
            return
        }
        if mascotFrameCache.count >= 64 {
            mascotFrameCache.removeAll(keepingCapacity: true)
        }
        mascotFrameCache[cacheKey] = image
        button.image = image
    }

    static func buttonTitle(active: Int, total: Int) -> String {
        total > 0 ? "\(active)/\(total)" : ""
    }

    static func formatToolTip(_ base: String, isDebug: Bool = isDebugBuild) -> String {
        guard isDebug else { return base }
        return String(format: L10n.shared["status_item_debug_tooltip"], base)
    }

    static func renderMascotImage(
        for agent: RunningAgentInfo,
        size: CGFloat = iconSize,
        scale: CGFloat = 2.0,
        colorScheme: ColorScheme = .dark,
        at timestamp: Double = Date().timeIntervalSinceReferenceDate,
        isDebug: Bool = isDebugBuild
    ) -> NSImage? {
        let view = MascotView(
            source: agent.source,
            status: agent.status,
            size: size,
            animationsEnabled: true,
            fixedTime: timestamp
        )
        .environment(\.colorScheme, colorScheme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        guard let cgImage = renderer.cgImage else { return nil }
        let finalCGImage: CGImage
        if isDebug, let badged = compositeDebugBadge(onto: cgImage, pointSize: size, scale: scale) {
            finalCGImage = badged
        } else {
            finalCGImage = cgImage
        }
        let image = NSImage(cgImage: finalCGImage, size: NSSize(width: size, height: size))
        image.isTemplate = false
        return image
    }

    /// Returns the menu-bar idle icon for either Release (monochrome template
    /// `NSImage`) or Debug (adaptive monochrome glyph overlaid with a top-right
    /// orange `D` corner badge).
    static func makeIdleIcon(
        size: CGFloat = iconSize,
        isDebug: Bool = isDebugBuild,
        colorScheme: ColorScheme? = nil
    ) -> NSImage {
        guard isDebug else {
            return makeIdleTemplateIcon(size: size)
        }
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            let isDarkMenuBar: Bool
            if let colorScheme {
                isDarkMenuBar = (colorScheme == .dark)
            } else {
                isDarkMenuBar = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            }
            // Opaque foreground colors prevent overlapping bezier strokes at
            // the `A` vertex from double-compositing into a darker/brighter spot.
            let glyphColor: NSColor = isDarkMenuBar
                ? .white
                : NSColor(white: 0.12, alpha: 1.0)
            Self.drawIdleGlyph(in: rect, color: glyphColor)
            if let context = NSGraphicsContext.current?.cgContext {
                Self.drawDebugBadge(in: context, canvasSize: min(rect.width, rect.height))
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    /// Monochrome menu-bar adaptation of the Adeck app icon rendered as a
    /// vector template `NSImage` (the S2 folded A / `>_` monogram) so AppKit
    /// tints and dims it natively across active and inactive displays.
    static func makeIdleTemplateIcon(size: CGFloat = iconSize) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            Self.drawIdleGlyph(in: rect, color: .black)
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func drawIdleGlyph(in rect: NSRect, color: NSColor) {
        let scale = min(rect.width, rect.height) / 18
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: x * scale, y: y * scale)
        }

        let strokeWidth = max(1.4, 2.1 * scale)
        color.setStroke()

        // Primary curved upper-left to lower-right ribbon stroke
        let primary = NSBezierPath()
        primary.move(to: point(6.4, 2.3))
        primary.curve(
            to: point(9.3, 7.4),
            controlPoint1: point(6.6, 4.4),
            controlPoint2: point(7.8, 6.0)
        )
        primary.line(to: point(14.7, 15.5))
        primary.lineWidth = strokeWidth
        primary.lineCapStyle = .round
        primary.lineJoinStyle = .round
        primary.stroke()

        // Lower-left leg descending from the vertex (forming both A and >)
        let leftLeg = NSBezierPath()
        leftLeg.move(to: point(9.3, 7.4))
        leftLeg.line(to: point(3.3, 15.5))
        leftLeg.lineWidth = strokeWidth
        leftLeg.lineCapStyle = .round
        leftLeg.lineJoinStyle = .round
        leftLeg.stroke()

        // Centered horizontal terminal underscore bar `_`
        let bar = NSBezierPath()
        bar.move(to: point(6.9, 13.7))
        bar.line(to: point(11.1, 13.7))
        bar.lineWidth = max(1.3, 1.9 * scale)
        bar.lineCapStyle = .round
        bar.stroke()
    }

    /// Composites the Debug corner badge onto a rasterized mascot image while
    /// preserving exact pixel dimensions for the target backing scale factor.
    private static func compositeDebugBadge(
        onto baseImage: CGImage,
        pointSize: CGFloat,
        scale: CGFloat
    ) -> CGImage? {
        let width = baseImage.width
        let height = baseImage.height
        guard width > 0, height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        context.interpolationQuality = .high
        context.draw(baseImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.saveGState()
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        drawDebugBadge(in: context, canvasSize: pointSize)
        context.restoreGState()
        return context.makeImage()
    }

    /// Draws a high-contrast top-right orange `D` corner badge in flipped
    /// (top-left origin) point coordinates, using a transparent knockout ring
    /// so it separates cleanly from both the monochrome glyph and colorful
    /// agent mascots on light or dark menu bars.
    private static func drawDebugBadge(in context: CGContext, canvasSize size: CGFloat) {
        let badgeSize = (size * 0.44 * 2).rounded() / 2
        let inset = max(0.5, size * 0.02)
        let badgeRect = CGRect(
            x: size - badgeSize - inset,
            y: inset,
            width: badgeSize,
            height: badgeSize
        )

        // SF Symbols-style transparent cutout separating the badge from
        // underlying icon strokes or mascot pixels.
        let cutoutExpand = max(0.8, size * 0.045)
        let cutoutRect = badgeRect.insetBy(dx: -cutoutExpand, dy: -cutoutExpand)
        context.saveGState()
        context.setBlendMode(.clear)
        context.fillEllipse(in: cutoutRect)
        context.restoreGState()

        // Vibrant amber-orange badge disc.
        context.saveGState()
        context.setFillColor(CGColor(srgbRed: 1.0, green: 0.56, blue: 0.0, alpha: 1.0))
        context.fillEllipse(in: badgeRect)

        // Optically centered bold rounded "D" drawn upright in CoreText space.
        context.translateBy(x: badgeRect.midX, y: badgeRect.midY)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity

        let fontSize = badgeSize * 0.68
        let baseFont = NSFont.systemFont(ofSize: fontSize, weight: .heavy)
        let font: NSFont
        if let roundedDescriptor = baseFont.fontDescriptor.withDesign(.rounded),
           let roundedFont = NSFont(descriptor: roundedDescriptor, size: fontSize) {
            font = roundedFont
        } else {
            font = baseFont
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "D", attributes: attributes))
        let glyphBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        // Slight optical rightward nudge compensates for the vertical stem of "D".
        let opticalOffsetX = badgeSize * 0.02
        context.textPosition = CGPoint(
            x: -glyphBounds.midX + opticalOffsetX,
            y: -glyphBounds.midY
        )
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private func badgeToolTip(active: Int, total: Int) -> String {
        if total == 0 { return L10n.shared["manage_agents"] }
        let noun = total == 1 ? L10n.shared["agent_singular"] : L10n.shared["agent_plural"]
        return String(
            format: L10n.shared["manage_agents_running"],
            active,
            total,
            noun
        )
    }

    func makeMenu() -> NSMenu {
        buildContextMenu(
            includeLaunchAtLogin: true,
            includeQuit: true,
            bindStatusBarRefs: true,
            isHooksEnabled: nil
        )
    }

    /// Builds the Dock icon right-click menu aligned with the status bar
    /// context menu, excluding Launch at Login (handled by macOS Dock Options)
    /// and Quit (provided natively by macOS Dock).
    func makeDockMenu(isHooksEnabled: Bool? = nil) -> NSMenu {
        buildContextMenu(
            includeLaunchAtLogin: false,
            includeQuit: false,
            bindStatusBarRefs: false,
            isHooksEnabled: isHooksEnabled
        )
    }

    private func buildContextMenu(
        includeLaunchAtLogin: Bool,
        includeQuit: Bool,
        bindStatusBarRefs: Bool,
        isHooksEnabled: Bool?
    ) -> NSMenu {
        let menu = NSMenu()
        let hooksEnabled = isHooksEnabled ?? AgentHooksSettings.shared.isEnabled

        if isDebug {
            let debugHeader = NSMenuItem(
                title: L10n.shared["status_item_debug_header"],
                action: nil,
                keyEquivalent: ""
            )
            debugHeader.isEnabled = false
            menu.addItem(debugHeader)
            menu.addItem(.separator())
        }

        if bindStatusBarRefs || !hooksEnabled {
            let enableHooksItem = NSMenuItem(
                title: L10n.shared["agent_hooks_menu_enable"],
                action: #selector(openAgentHooksOnboarding),
                keyEquivalent: ""
            )
            enableHooksItem.target = self
            enableHooksItem.isHidden = hooksEnabled
            menu.addItem(enableHooksItem)

            let enableHooksSeparator = NSMenuItem.separator()
            enableHooksSeparator.isHidden = hooksEnabled
            menu.addItem(enableHooksSeparator)

            if bindStatusBarRefs {
                enableHooksMenuItem = enableHooksItem
                enableHooksSeparatorItem = enableHooksSeparator
            }
        }

        let quickPaletteItem = NSMenuItem(
            title: L10n.shared["open_quickpalette"],
            action: #selector(openQuickPalette),
            keyEquivalent: ""
        )
        quickPaletteItem.target = self
        menu.addItem(quickPaletteItem)

        let agentPanelItem = NSMenuItem(
            title: L10n.shared["show_agent_panel"],
            action: #selector(openAgentIsland),
            keyEquivalent: ""
        )
        agentPanelItem.target = self
        menu.addItem(agentPanelItem)

        let tokenUsageItem = NSMenuItem(
            title: L10n.shared["show_token_usage"],
            action: #selector(openTokenUsage),
            keyEquivalent: ""
        )
        tokenUsageItem.target = self
        menu.addItem(tokenUsageItem)

        menu.addItem(.separator())

        let terminalItem = NSMenuItem(
            title: L10n.shared["open_terminal"],
            action: #selector(openTerminal),
            keyEquivalent: ""
        )
        terminalItem.target = self
        menu.addItem(terminalItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: L10n.shared["settings"],
            action: #selector(openSettings),
            keyEquivalent: ""
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        if includeLaunchAtLogin {
            menu.addItem(.separator())

            let loginItem = NSMenuItem(
                title: L10n.shared["launch_at_login"],
                action: #selector(toggleLaunchAtLogin(_:)),
                keyEquivalent: ""
            )
            loginItem.target = self
            if bindStatusBarRefs {
                loginStatusItem = loginItem
            }
            menu.addItem(loginItem)
        }

        if includeQuit {
            menu.addItem(.separator())

            let quitItem = NSMenuItem(
                title: L10n.shared["quit"],
                action: #selector(quitApplication),
                keyEquivalent: ""
            )
            quitItem.target = self
            menu.addItem(quitItem)
        }

        return menu
    }

    private func updateEnableHooksMenuItem() {
        let hidden = AgentHooksSettings.shared.isEnabled
        enableHooksMenuItem?.title = L10n.shared["agent_hooks_menu_enable"]
        enableHooksMenuItem?.isHidden = hidden
        enableHooksSeparatorItem?.isHidden = hidden
    }

    private func updateLoginStatusItem() {
        guard let loginStatusItem else { return }
        let status = SettingsManager.shared.launchAtLoginStatus
        loginStatusItem.state = status.isOn ? .on : .off
        loginStatusItem.title = status == .requiresApproval
            ? L10n.shared["launch_at_login_pending"]
            : L10n.shared["launch_at_login"]
    }

    @objc private func openAgentHooksOnboarding() {
        AdeckHUDManager.shared.showAgentHooksOnboarding()
    }

    @objc private func openQuickPalette() {
        NotificationCenter.default.post(
            name: Notification.Name("dev.adeck.mac.agenticLauncherShow"),
            object: nil
        )
    }

    @objc private func openAgentIsland() {
        // The notch island is retired; this now opens the status-bar agent
        // panel (the unified agent management surface).
        AdeckHUDManager.shared.revealIslandFromStatusItem()
    }

    @objc private func openTokenUsage() {
        NotificationCenter.default.post(
            name: Notification.Name("dev.adeck.mac.showTokenUsage"),
            object: nil
        )
    }

    @objc func openTerminal() {
        NotificationCenter.default.post(
            name: Self.openTerminalNotificationName,
            object: nil
        )
    }

    @objc private func openSettings() {
        Task { @MainActor in
            SettingsWindowController.shared.show()
        }
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        let manager = SettingsManager.shared
        switch manager.setLaunchAtLogin(!manager.launchAtLoginStatus.isOn) {
        case .requiresApproval:
            manager.openLoginItemSettings()
        case .updated, .failed:
            break
        }
        updateLoginStatusItem()
    }

    @objc private func quitApplication() {
        NSApp.terminate(nil)
    }

    @objc private func handleClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp ||
            (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true)

        if isRightClick, let item = statusItem {
            let statusMenu = menu
            updateEnableHooksMenuItem()
            updateLoginStatusItem()
            item.menu = statusMenu
            item.button?.performClick(nil)
            DispatchQueue.main.async { [weak self] in
                self?.statusItem?.menu = nil
            }
            return
        }

        AdeckHUDManager.shared.toggleStatusItemAgentPanel(anchor: screenFrame(for: sender))
    }

    func currentAnchorFrame() -> NSRect? {
        guard let button = statusItem?.button else { return nil }
        return screenFrame(for: button)
    }

    private func screenFrame(for button: NSStatusBarButton) -> NSRect? {
        guard let window = button.window else { return nil }
        let frameInWindow = button.convert(button.bounds, to: nil)
        return window.convertToScreen(frameInWindow)
    }
}
