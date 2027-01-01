#if os(macOS)
import AdeckHUD
import AppKit
import SwiftUI

/// Borderless floating panel hosting the unified Global Status card.
///
/// Mirrors `EscapeClosableWindow` and `WincBranchPickerPanel` behavior:
/// - Routes `Cmd+C/X/V/A/Z` to selectable text inside the panel without touching terminal views.
/// - Dismisses on unmodified `Escape` while never installing an app-wide terminal Escape trap.
final class GlobalStatusPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if StandardTextEditingShortcuts.route(event, in: self) {
            return
        }

        if event.type == .keyDown {
            let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let chars = event.charactersIgnoringModifiers?.lowercased()
            if mods == .command {
                if chars == "r" {
                    GlobalStatusStore.shared.refreshActiveTab()
                    return
                }
                if chars == "1" {
                    GlobalStatusStore.shared.selectedTab = .quota
                    return
                }
                if chars == "2" {
                    GlobalStatusStore.shared.selectedTab = .resources
                    return
                }
            }
        }

        if EscapeClosableWindow.shouldDismiss(for: event), attachedSheet == nil {
            if let textInput = firstResponder as? NSTextInputClient, textInput.hasMarkedText() {
                super.sendEvent(event)
                return
            }
            onEscape?()
            return
        }

        super.sendEvent(event)
    }
}

/// Live weak references to the titlebar Global Status capsule and its individual
/// clickable segments so `GlobalStatusPanelController` can route clicks while the
/// floating panel is open (switch tabs vs. toggle closed vs. open Keep Awake menu).
@MainActor
final class GlobalStatusCapsuleAnchors {
    weak var capsuleView: NSView?
    weak var keepAwakeView: NSView?
    weak var quotaView: NSView?
    weak var resourcesView: NSView?
}

/// Manages presentation, dynamic sizing, theme mirroring, and dismissal of the
/// top-right Global Status floating panel.
@MainActor
final class GlobalStatusPanelController {
    static let shared = GlobalStatusPanelController()

    enum CapsuleClickAction: Equatable {
        case keepAwake
        case selectTab(GlobalStatusTab)
        case dismiss
    }

    static let cardWidth: CGFloat = 368
    static let shadowHorizontalInset: CGFloat = 14
    static let shadowTopInset: CGFloat = 6
    static let shadowBottomInset: CGFloat = 18
    static let minimumCardHeight: CGFloat = 220
    static let maximumCardHeight: CGFloat = 540
    /// Fallback width of the left-hand Keep Awake button when its dedicated
    /// segment anchor is unavailable.
    private static let keepAwakeSegmentWidth: CGFloat = 28

    private var panel: GlobalStatusPanel?
    private weak var parentWindow: NSWindow?
    private weak var anchorView: NSView?
    private weak var capsuleAnchors: GlobalStatusCapsuleAnchors?
    private var currentCardHeight: CGFloat = 340
    private var localMouseMonitor: Any?
    private var windowObservers: [NSObjectProtocol] = []
    private var appearanceObservation: NSKeyValueObservation?
    private var isTrackingContextMenu = false

    var isVisible: Bool {
        panel?.isVisible == true
    }

    func isVisible(for hostWindow: NSWindow?) -> Bool {
        guard let hostWindow, isVisible else { return false }
        return parentWindow === hostWindow
    }

    /// Resolves what clicking inside the titlebar capsule should do while the
    /// Global Status panel is already open on the same host window:
    /// - Left Keep Awake segment -> dismiss and let the Keep Awake menu open.
    /// - Quota / Resources segment matching the active tab -> toggle closed.
    /// - Quota / Resources segment for the other tab -> switch tabs in place.
    static func resolveOpenPanelCapsuleClick(
        pointX: CGFloat,
        capsuleMinX: CGFloat,
        keepAwakeMaxX: CGFloat?,
        quotaMaxX: CGFloat?,
        resourcesMinX: CGFloat?,
        activeTab: GlobalStatusTab
    ) -> CapsuleClickAction {
        let keepAwakeBoundary = keepAwakeMaxX ?? (capsuleMinX + keepAwakeSegmentWidth)
        if pointX < keepAwakeBoundary {
            return .keepAwake
        }

        let clickedTab: GlobalStatusTab
        if let quotaMaxX {
            let splitX: CGFloat
            if let resourcesMinX, resourcesMinX >= quotaMaxX {
                splitX = (quotaMaxX + resourcesMinX) * 0.5
            } else {
                splitX = quotaMaxX
            }
            clickedTab = pointX <= splitX ? .quota : .resources
        } else {
            clickedTab = .resources
        }

        return clickedTab == activeTab ? .dismiss : .selectTab(clickedTab)
    }

    func toggle(
        tab: GlobalStatusTab,
        anchors: GlobalStatusCapsuleAnchors,
        hostWindow: NSWindow
    ) {
        if isVisible, parentWindow === hostWindow {
            if GlobalStatusStore.shared.selectedTab == tab {
                dismiss()
            } else {
                withAnimation(.easeInOut(duration: 0.14)) {
                    GlobalStatusStore.shared.selectedTab = tab
                }
            }
            return
        }
        GlobalStatusStore.shared.selectedTab = tab
        present(anchors: anchors, hostWindow: hostWindow)
    }

    func present(
        tab: GlobalStatusTab,
        anchors: GlobalStatusCapsuleAnchors,
        hostWindow: NSWindow
    ) {
        if isVisible, parentWindow === hostWindow {
            withAnimation(.easeInOut(duration: 0.14)) {
                GlobalStatusStore.shared.selectedTab = tab
            }
            return
        }
        GlobalStatusStore.shared.selectedTab = tab
        present(anchors: anchors, hostWindow: hostWindow)
    }

    func toggle(anchorView: NSView, hostWindow: NSWindow) {
        if isVisible, parentWindow === hostWindow {
            dismiss()
            return
        }
        present(anchorView: anchorView, hostWindow: hostWindow)
    }

    func present(anchors: GlobalStatusCapsuleAnchors, hostWindow: NSWindow) {
        guard let anchorView = anchors.capsuleView else { return }
        present(anchorView: anchorView, hostWindow: hostWindow, capsuleAnchors: anchors)
    }

    func present(
        anchorView: NSView,
        hostWindow: NSWindow,
        capsuleAnchors: GlobalStatusCapsuleAnchors? = nil
    ) {
        CloudSyncExtensionRegistry.shared.service.dismissTitlebarPanel(restoreFocus: false)
        dismiss(restoreFocus: false)

        self.parentWindow = hostWindow
        self.anchorView = anchorView
        self.capsuleAnchors = capsuleAnchors
        self.currentCardHeight = 340

        let rootView = GlobalStatusPopoverContainer(
            store: .shared,
            cardWidth: Self.cardWidth,
            shadowHorizontalInset: Self.shadowHorizontalInset,
            shadowTopInset: Self.shadowTopInset,
            shadowBottomInset: Self.shadowBottomInset,
            onDismiss: { [weak self] in
                self?.dismiss()
            },
            onMeasuredHeightChange: { [weak self] height in
                self?.updateCardHeight(height)
            }
        )

        let hostingView = NSHostingView(rootView: rootView)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor

        let initialFrame = computePanelFrame(
            cardHeight: currentCardHeight,
            anchorView: anchorView,
            hostWindow: hostWindow
        )

        let panel = GlobalStatusPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let appearanceSource = hostWindow.parent ?? hostWindow
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.appearance = appearanceSource.effectiveAppearance
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .ignoresCycle, .moveToActiveSpace, .fullScreenAuxiliary]
        panel.animationBehavior = .none
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.contentView = hostingView
        panel.onEscape = { [weak self] in
            self?.dismiss()
        }

        self.panel = panel
        hostWindow.addChildWindow(panel, ordered: .above)
        panel.setFrame(initialFrame, display: true)
        panel.makeKeyAndOrderFront(nil)

        installObservers(for: hostWindow, appearanceSource: appearanceSource)
        GlobalStatusStore.shared.panelDidOpen()
    }

    func dismiss(for hostWindow: NSWindow) {
        guard parentWindow === hostWindow || parentWindow?.parent === hostWindow else { return }
        dismiss()
    }

    func dismiss(restoreFocus: Bool = true) {
        let wasVisible = panel != nil
        removeObservers()

        if let panel {
            parentWindow?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.contentView = nil
        }
        let host = parentWindow
        panel = nil
        parentWindow = nil
        anchorView = nil
        capsuleAnchors = nil

        if wasVisible {
            GlobalStatusStore.shared.panelDidClose()
            if restoreFocus, let host, host.isVisible {
                host.makeKey()
            }
        }
    }

    private func updateCardHeight(_ measuredHeight: CGFloat) {
        guard let panel, let anchorView, let hostWindow = parentWindow else { return }
        let clamped = clampCardHeight(measuredHeight, hostWindow: hostWindow)
        guard abs(clamped - currentCardHeight) >= 1.0 else { return }
        currentCardHeight = clamped

        let nextFrame = computePanelFrame(
            cardHeight: clamped,
            anchorView: anchorView,
            hostWindow: hostWindow
        )
        panel.setFrame(nextFrame, display: true)
    }

    private func clampCardHeight(_ rawHeight: CGFloat, hostWindow: NSWindow) -> CGFloat {
        let screenMax = (hostWindow.screen ?? NSScreen.main).map {
            max(Self.minimumCardHeight, $0.visibleFrame.height - 90)
        } ?? Self.maximumCardHeight
        let upper = min(Self.maximumCardHeight, screenMax)
        return min(max(rawHeight, Self.minimumCardHeight), upper)
    }

    private func computePanelFrame(
        cardHeight: CGFloat,
        anchorView: NSView,
        hostWindow: NSWindow
    ) -> NSRect {
        let anchorScreenRect = screenRect(for: anchorView, fallbackWindow: hostWindow)
        let totalWidth = Self.cardWidth + Self.shadowHorizontalInset * 2
        let totalHeight = cardHeight + Self.shadowTopInset + Self.shadowBottomInset

        // Align card's trailing edge with the capsule's trailing edge, 4pt below.
        var cardX = anchorScreenRect.maxX - Self.cardWidth
        var cardY = anchorScreenRect.minY - 4 - cardHeight

        if let visibleFrame = (hostWindow.screen ?? NSScreen.main)?.visibleFrame {
            let safeFrame = visibleFrame.insetBy(dx: 8, dy: 8)
            cardX = min(max(cardX, safeFrame.minX), safeFrame.maxX - Self.cardWidth)
            cardY = max(cardY, safeFrame.minY)
            if cardY + cardHeight > safeFrame.maxY {
                cardY = safeFrame.maxY - cardHeight
            }
        }

        return NSRect(
            x: floor(cardX - Self.shadowHorizontalInset),
            y: floor(cardY - Self.shadowBottomInset),
            width: ceil(totalWidth),
            height: ceil(totalHeight)
        )
    }

    private func screenRect(for view: NSView, fallbackWindow: NSWindow) -> NSRect {
        guard let owningWindow = view.window else {
            return NSRect(
                x: fallbackWindow.frame.maxX - 180,
                y: fallbackWindow.frame.maxY - 30,
                width: 120,
                height: 22
            )
        }
        let rectInWindow = view.convert(view.bounds, to: nil)
        return owningWindow.convertToScreen(rectInWindow)
    }

    private func screenRectIfAttached(_ view: NSView?, in hostWindow: NSWindow) -> NSRect? {
        guard let view, view.window === hostWindow, !view.isHiddenOrHasHiddenAncestor else {
            return nil
        }
        let rectInWindow = view.convert(view.bounds, to: nil)
        guard rectInWindow.width > 0, rectInWindow.height > 0 else { return nil }
        return hostWindow.convertToScreen(rectInWindow)
    }

    private func installObservers(for hostWindow: NSWindow, appearanceSource: NSWindow) {
        removeObservers()

        appearanceObservation = appearanceSource.observe(
            \.effectiveAppearance,
            options: [.new]
        ) { [weak self] window, _ in
            Task { @MainActor [weak self] in
                self?.panel?.appearance = window.effectiveAppearance
            }
        }

        let center = NotificationCenter.default
        let dismissEvents: [(Notification.Name, Any?)] = [
            (NSWindow.willCloseNotification, hostWindow),
            (NSWindow.didMoveNotification, hostWindow),
            (NSWindow.didResizeNotification, hostWindow),
            (NSWindow.willEnterFullScreenNotification, hostWindow),
            (NSWindow.willExitFullScreenNotification, hostWindow),
            (NSApplication.didResignActiveNotification, NSApp),
        ]
        for (name, object) in dismissEvents {
            let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if name == NSApplication.didResignActiveNotification && self.isTrackingContextMenu {
                        return
                    }
                    self.dismiss(restoreFocus: name != NSApplication.didResignActiveNotification)
                }
            }
            windowObservers.append(token)
        }

        // Guard against outside-click dismissal while a SwiftUI/AppKit context
        // menu (an independent NSCarbonMenuWindow) is tracking inside the panel.
        windowObservers.append(center.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isTrackingContextMenu = true
            }
        })
        windowObservers.append(center.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isTrackingContextMenu = false
            }
        })

        localMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible else {
                return event
            }
            if self.isTrackingContextMenu || event.window === panel {
                return event
            }

            let screenPoint: NSPoint
            if let eventWindow = event.window {
                screenPoint = eventWindow.convertPoint(toScreen: event.locationInWindow)
            } else {
                screenPoint = NSEvent.mouseLocation
            }

            if let anchorView = self.anchorView, let hostWindow = self.parentWindow {
                let anchorRect = self.screenRect(for: anchorView, fallbackWindow: hostWindow)
                if anchorRect.contains(screenPoint) {
                    if event.type == .rightMouseDown {
                        self.dismiss(restoreFocus: false)
                        return event
                    }
                    let action = Self.resolveOpenPanelCapsuleClick(
                        pointX: screenPoint.x,
                        capsuleMinX: anchorRect.minX,
                        keepAwakeMaxX: self.screenRectIfAttached(self.capsuleAnchors?.keepAwakeView, in: hostWindow)?.maxX,
                        quotaMaxX: self.screenRectIfAttached(self.capsuleAnchors?.quotaView, in: hostWindow)?.maxX,
                        resourcesMinX: self.screenRectIfAttached(self.capsuleAnchors?.resourcesView, in: hostWindow)?.minX,
                        activeTab: GlobalStatusStore.shared.selectedTab
                    )
                    switch action {
                    case .keepAwake:
                        // Left segment opens the Keep Awake menu; dismiss the panel first so they never overlap.
                        self.dismiss(restoreFocus: false)
                        return event
                    case .selectTab(let tab):
                        // Clicking the other entry segment switches tabs in place without dismissing.
                        withAnimation(.easeInOut(duration: 0.14)) {
                            GlobalStatusStore.shared.selectedTab = tab
                        }
                        return nil
                    case .dismiss:
                        // Clicking the active entry segment toggles the panel closed without reopening.
                        self.dismiss()
                        return nil
                    }
                }
            }

            self.dismiss(restoreFocus: false)
            return event
        }
    }

    private func removeObservers() {
        appearanceObservation?.invalidate()
        appearanceObservation = nil

        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }

        let center = NotificationCenter.default
        for observer in windowObservers {
            center.removeObserver(observer)
        }
        windowObservers.removeAll()
        isTrackingContextMenu = false
    }
}
#endif
