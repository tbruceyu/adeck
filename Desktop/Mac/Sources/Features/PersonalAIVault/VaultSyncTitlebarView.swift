#if os(macOS)
import AdeckHUD
import AppKit
import SwiftUI

// MARK: - Titlebar Sync Status Capsule (Top-Right of Main Terminal Window)

/// Compact Cloud Vault sync status pill placed in the main terminal window's
/// top-right titlebar alongside `GlobalStatusTitlebarCapsule`.
///
/// Reflects the single canonical sync state published by `adeck-daemon`
/// (`PersonalAIVaultService.shared`) and opens a floating panel for quick
/// project-whitelist management and manual sync.
struct VaultSyncTitlebarButton: View {
    @ObservedObject var vault: PersonalAIVaultService
    let isMainWindow: Bool

    @State private var isHovering = false
    @State private var anchorBox = VaultSyncWeakAnchorBox()

    private static let capsuleHeight: CGFloat = 22

    var body: some View {
        Button {
            togglePanel()
        } label: {
            HStack(spacing: 4) {
                statusGlyph

                if let compactLabel {
                    Text(verbatim: compactLabel)
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(labelColor)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, compactLabel == nil ? 6 : 7)
            .frame(height: Self.capsuleHeight)
            .background(
                Capsule()
                    .fill(Color.primary.opacity(capsuleFillOpacity))
            )
            .overlay(
                Capsule()
                    .strokeBorder(capsuleBorderColor, lineWidth: 0.75)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(tooltipText)
        .accessibilityLabel(tooltipText)
        .accessibilityIdentifier("titlebar-vault-sync-status")
        .background(
            VaultSyncAnchorProbe(box: anchorBox)
                .allowsHitTesting(false)
        )
        .contextMenu {
            Button {
                Task { await vault.syncWithCloud() }
            } label: {
                Label(String(localized: "Sync Now"), systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(vault.effectiveIsSyncing || !vault.isCloudSignedIn)

            Button {
                Task { await vault.syncWithCloud(forceDaemonUpload: true) }
            } label: {
                Label(String(localized: "Re-upload Whitelisted Projects"), systemImage: "icloud.and.arrow.up")
            }
            .disabled(vault.effectiveIsSyncing || !vault.isCloudSignedIn || vault.whitelistedProjectsCount == 0)

            Button {
                Task {
                    await vault.refreshLocalDaemon()
                    await vault.refreshCloudProjects(force: true)
                }
            } label: {
                Label(String(localized: "Refresh Projects"), systemImage: "arrow.clockwise")
            }

            Divider()

            Button {
                vault.autoSyncEnabled.toggle()
            } label: {
                Label(
                    vault.autoSyncEnabled
                        ? String(localized: "Pause Auto-Sync")
                        : String(localized: "Enable Auto-Sync"),
                    systemImage: vault.autoSyncEnabled ? "pause.circle" : "play.circle"
                )
            }
            .disabled(!vault.isCloudSignedIn)

            if let err = vault.effectiveSyncError, !err.isEmpty {
                Divider()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(err, forType: .string)
                } label: {
                    Label(String(localized: "Copy Sync Error"), systemImage: "doc.on.doc")
                }
            }

            Divider()

            Button {
                VaultSyncNavigation.openVaultWindow()
            } label: {
                Label(String(localized: "Open Adeck Cloud"), systemImage: "sparkles.rectangle.stack")
            }
        }
        .onAppear {
            guard ExperimentalFeaturesSettings.isPersonalAIVaultEnabled() else { return }
            if vault.daemonCloudStatus == nil && !vault.daemonReachable {
                Task { await vault.refreshLocalDaemon() }
            }
        }
    }

    @ViewBuilder
    private var statusGlyph: some View {
        switch vault.effectiveSyncPhase {
        case .syncing:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.75)
                .frame(width: 12, height: 12)
        case .error:
            Image(systemName: "exclamationmark.icloud.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.orange.opacity(isMainWindow ? 1.0 : 0.72))
        case .synced:
            Image(systemName: vault.whitelistedProjectsCount > 0 ? "checkmark.icloud.fill" : "icloud")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(
                    vault.whitelistedProjectsCount > 0
                        ? Color.green.opacity(isMainWindow ? 0.92 : 0.65)
                        : Color.secondary.opacity(isMainWindow ? 0.85 : 0.55)
                )
        case .idle:
            Image(systemName: vault.autoSyncEnabled ? "icloud.and.arrow.up" : "icloud")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(
                    vault.pendingSessionsCount > 0
                        ? AdeckHighlight.foreground.opacity(isMainWindow ? 0.95 : 0.65)
                        : Color.secondary.opacity(isMainWindow ? 0.85 : 0.55)
                )
        case .unconfigured:
            Image(systemName: vault.daemonReachable ? "icloud" : "icloud.slash")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.secondary.opacity(isMainWindow ? 0.75 : 0.50))
        }
    }

    private var compactLabel: String? {
        switch vault.effectiveSyncPhase {
        case .syncing:
            if let p = vault.effectiveSyncProgress, p.totalSessions > 0 {
                return "\(p.completedSessions)/\(p.totalSessions)"
            }
            return String(localized: "Syncing")
        case .error:
            return String(localized: "Error")
        case .synced, .idle:
            if vault.pendingSessionsCount > 0 {
                return "\(vault.pendingSessionsCount)↑"
            }
            if vault.whitelistedProjectsCount > 0 {
                return "\(vault.whitelistedProjectsCount)"
            }
            return nil
        case .unconfigured:
            return nil
        }
    }

    private var labelColor: Color {
        switch vault.effectiveSyncPhase {
        case .error:
            return Color.orange.opacity(isMainWindow ? 0.96 : 0.7)
        case .syncing:
            return AdeckHighlight.foreground.opacity(isMainWindow ? 0.95 : 0.7)
        default:
            return isMainWindow ? Color.primary.opacity(0.84) : Color.secondary
        }
    }

    private var isPanelOpen: Bool {
        VaultSyncPanelController.shared.isVisible
    }

    private var capsuleFillOpacity: Double {
        if isPanelOpen { return 0.12 }
        return isHovering ? 0.11 : 0.06
    }

    private var capsuleBorderColor: Color {
        if vault.effectiveSyncPhase == .error {
            return Color.orange.opacity(0.45)
        }
        if isPanelOpen {
            return AdeckHighlight.accent.opacity(0.48)
        }
        return Color.primary.opacity(isHovering ? 0.18 : 0.10)
    }

    private var tooltipText: String {
        switch vault.effectiveSyncPhase {
        case .unconfigured:
            return String(localized: "Adeck Cloud Sync · Not signed in — Click to configure")
        case .syncing:
            if let p = vault.effectiveSyncProgress, p.totalSessions > 0 {
                return String(
                    format: String(localized: "Adeck Cloud Sync · Uploading %d of %d sessions…"),
                    p.completedSessions,
                    p.totalSessions
                )
            }
            return String(localized: "Adeck Cloud Sync · Syncing via adeck-daemon…")
        case .error:
            let msg = vault.effectiveSyncError ?? String(localized: "Sync failed")
            return String(format: String(localized: "Adeck Cloud Sync · Error: %@"), msg)
        case .synced:
            let projects = vault.whitelistedProjectsCount
            let uploaded = vault.uploadedSessionsCount
            if let syncedAt = vault.effectiveLastSyncedAt {
                let rel = VaultDateCodec.relativeLabel(for: syncedAt)
                if !rel.isEmpty {
                    return String(
                        format: String(localized: "Adeck Cloud Sync · Synced %@ (%d projects · %d sessions)"),
                        rel,
                        projects,
                        uploaded
                    )
                }
            }
            return String(
                format: String(localized: "Adeck Cloud Sync · Synced (%d projects · %d sessions)"),
                projects,
                uploaded
            )
        case .idle:
            if vault.whitelistedProjectsCount == 0 {
                return String(localized: "Adeck Cloud Sync · No projects whitelisted — Click to choose projects")
            }
            return String(
                format: String(localized: "Adeck Cloud Sync · %d whitelisted projects (%d pending)"),
                vault.whitelistedProjectsCount,
                vault.pendingSessionsCount
            )
        }
    }

    private func togglePanel() {
        guard let anchorView = anchorBox.view,
              let window = anchorView.window else {
            return
        }
        if GlobalStatusPanelController.shared.isVisible {
            GlobalStatusPanelController.shared.dismiss(restoreFocus: false)
        }
        VaultSyncPanelController.shared.toggle(anchorView: anchorView, hostWindow: window)
    }
}

// MARK: - Navigation Helper

@MainActor
enum VaultSyncNavigation {
    static func openVaultWindow() {
        if !ExperimentalFeaturesSettings.shared.adeckDaemonEnabled {
            ExperimentalFeaturesSettings.shared.adeckDaemonEnabled = true
        }
        if CloudAccountExtensionRegistry.shared.isCloudAccountAvailable,
           !ExperimentalFeaturesSettings.shared.personalAIVaultEnabled {
            ExperimentalFeaturesSettings.shared.personalAIVaultEnabled = true
        }
        NSApp.sendAction(#selector(AppDelegate.showAdeckDaemon(_:)), to: nil, from: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            NotificationCenter.default.post(
                name: PersonalAIVaultNotificationKeys.openVaultNotification,
                object: nil
            )
        }
    }
}

// MARK: - Floating Non-Activating Panel Controller (Modeled on GlobalStatusPanelController)

final class VaultSyncPanel: NSPanel {
    var onEscape: (() -> Void)?
    var onRefreshShortcut: (() -> Void)?
    var onFindShortcut: (() -> Void)?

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
                    onRefreshShortcut?()
                    return
                }
                if chars == "f" {
                    onFindShortcut?()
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

@MainActor
final class VaultSyncPanelController {
    static let shared = VaultSyncPanelController()

    static let cardWidth: CGFloat = 392
    static let shadowHorizontalInset: CGFloat = 14
    static let shadowTopInset: CGFloat = 6
    static let shadowBottomInset: CGFloat = 18
    static let minimumCardHeight: CGFloat = 240
    static let maximumCardHeight: CGFloat = 560

    private var panel: VaultSyncPanel?
    private weak var parentWindow: NSWindow?
    private weak var anchorView: NSView?
    private var currentCardHeight: CGFloat = 420
    private var localMouseMonitor: Any?
    private var windowObservers: [NSObjectProtocol] = []
    private var appearanceObservation: NSKeyValueObservation?
    private var isTrackingContextMenu = false

    private let panelEvents = VaultSyncPanelEvents()

    var isVisible: Bool {
        panel?.isVisible == true
    }

    func toggle(anchorView: NSView, hostWindow: NSWindow) {
        if isVisible, parentWindow === hostWindow {
            dismiss()
            return
        }
        present(anchorView: anchorView, hostWindow: hostWindow)
    }

    func present(anchorView: NSView, hostWindow: NSWindow) {
        guard ExperimentalFeaturesSettings.isPersonalAIVaultEnabled() else { return }
        dismiss(restoreFocus: false)

        self.parentWindow = hostWindow
        self.anchorView = anchorView
        self.currentCardHeight = 420

        let rootView = VaultSyncPopoverContainer(
            vault: .shared,
            remote: .shared,
            panelEvents: panelEvents,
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

        let panel = VaultSyncPanel(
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
            guard let self else { return }
            if self.panelEvents.clearSearchIfActive() {
                return
            }
            self.dismiss()
        }
        panel.onRefreshShortcut = {
            Task { @MainActor in
                await PersonalAIVaultService.shared.refreshLocalDaemon()
                await PersonalAIVaultService.shared.refreshCloudProjects(force: true)
            }
        }
        panel.onFindShortcut = { [weak self] in
            self?.panelEvents.focusSearchTrigger += 1
        }

        self.panel = panel
        hostWindow.addChildWindow(panel, ordered: .above)
        panel.setFrame(initialFrame, display: true)
        panel.makeKeyAndOrderFront(nil)

        installObservers(for: hostWindow, appearanceSource: appearanceSource)
        Task { @MainActor in
            await PersonalAIVaultService.shared.refreshLocalDaemon()
            await PersonalAIVaultService.shared.refreshCloudProjects(force: false)
        }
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

        if wasVisible, restoreFocus, let host, host.isVisible {
            host.makeKey()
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
                x: fallbackWindow.frame.maxX - 240,
                y: fallbackWindow.frame.maxY - 30,
                width: 60,
                height: 22
            )
        }
        let rectInWindow = view.convert(view.bounds, to: nil)
        return owningWindow.convertToScreen(rectInWindow)
    }

    private func installObservers(for hostWindow: NSWindow, appearanceSource: NSWindow) {
        removeObservers()

        let nc = NotificationCenter.default
        let dismissEvents: [Notification.Name] = [
            NSWindow.willCloseNotification,
            NSWindow.willMiniaturizeNotification,
            NSWindow.willEnterFullScreenNotification,
            NSWindow.willExitFullScreenNotification,
        ]
        for name in dismissEvents {
            windowObservers.append(
                nc.addObserver(forName: name, object: hostWindow, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.dismiss(restoreFocus: false) }
                }
            )
        }
        windowObservers.append(
            nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.dismiss(restoreFocus: false) }
            }
        )
        windowObservers.append(
            nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.isTrackingContextMenu = true }
            }
        )
        windowObservers.append(
            nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.isTrackingContextMenu = false }
            }
        )

        appearanceObservation = appearanceSource.observe(\.effectiveAppearance, options: [.new]) { [weak self] win, _ in
            Task { @MainActor in
                self?.panel?.appearance = win.effectiveAppearance
            }
        }

        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible else { return event }
            if self.isTrackingContextMenu { return event }
            if event.window === panel { return event }
            // Ignore clicks inside an open NSOpenPanel sheet or child dialog.
            if event.window is NSOpenPanel || event.window is NSSavePanel { return event }
            if let anchor = self.anchorView, event.window === anchor.window {
                let pt = anchor.convert(event.locationInWindow, from: nil)
                if anchor.bounds.contains(pt) {
                    return event
                }
            }
            self.dismiss(restoreFocus: false)
            return event
        }
    }

    private func removeObservers() {
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
        for obs in windowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        windowObservers.removeAll()
        appearanceObservation = nil
        isTrackingContextMenu = false
    }
}

@MainActor
private final class VaultSyncPanelEvents: ObservableObject {
    @Published var focusSearchTrigger: Int = 0
    @Published var searchQuery: String = ""

    func clearSearchIfActive() -> Bool {
        guard !searchQuery.isEmpty else { return false }
        searchQuery = ""
        return true
    }
}

// MARK: - Popover Container & Body

private struct VaultSyncPopoverHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

private struct VaultSyncPopoverContainer: View {
    @ObservedObject var vault: PersonalAIVaultService
    @ObservedObject var remote: RemoteAccessController
    @ObservedObject var panelEvents: VaultSyncPanelEvents
    let cardWidth: CGFloat
    let shadowHorizontalInset: CGFloat
    let shadowTopInset: CGFloat
    let shadowBottomInset: CGFloat
    let onDismiss: () -> Void
    let onMeasuredHeightChange: (CGFloat) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VaultSyncPopoverView(
            vault: vault,
            remote: remote,
            panelEvents: panelEvents,
            onDismiss: onDismiss
        )
        .frame(width: cardWidth)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.10),
                    lineWidth: 0.75
                )
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.16),
            radius: 14,
            x: 0,
            y: 6
        )
        .background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: VaultSyncPopoverHeightKey.self,
                    value: proxy.size.height
                )
            }
        )
        .onPreferenceChange(VaultSyncPopoverHeightKey.self) { height in
            guard height > 0 else { return }
            onMeasuredHeightChange(height)
        }
        .padding(.horizontal, shadowHorizontalInset)
        .padding(.top, shadowTopInset)
        .padding(.bottom, shadowBottomInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private var cardBackground: some View {
        if colorScheme == .dark {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(nsColor: .windowBackgroundColor).opacity(0.68))
                )
        } else {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))
        }
    }
}

private struct VaultSyncPopoverView: View {
    @ObservedObject var vault: PersonalAIVaultService
    @ObservedObject var remote: RemoteAccessController
    @ObservedObject var panelEvents: VaultSyncPanelEvents
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Divider().opacity(0.6)
            statusSummaryStrip
            if let error = vault.effectiveSyncError, !error.isEmpty {
                errorBanner(error)
            }
            if vault.effectiveIsSyncing, let progress = vault.effectiveSyncProgress, progress.totalSessions > 0 {
                progressStrip(progress)
            }
            Divider().opacity(0.6)

            VaultProjectWhitelistSection(
                vault: vault,
                searchQuery: $panelEvents.searchQuery,
                searchFocusTrigger: panelEvents.focusSearchTrigger,
                compact: true,
                maxListHeight: 270
            )
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider().opacity(0.6)
            footerBar
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "icloud.and.arrow.up.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AdeckHighlight.foreground)

            VStack(alignment: .leading, spacing: 1) {
                Text(String(localized: "Adeck Cloud Sync"))
                    .font(.system(size: 12.5, weight: .semibold))
                Text(headerSubtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button {
                Task {
                    await vault.refreshLocalDaemon()
                    await vault.refreshCloudProjects(force: true)
                }
            } label: {
                Group {
                    if vault.isLoadingProjects {
                        ProgressView().controlSize(.mini).frame(width: 14, height: 14)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(ShortcutTooltipFormatter.tooltip(String(localized: "Refresh Projects"), shortcut: "⌘R"))
            .accessibilityLabel(String(localized: "Refresh Projects"))

            Button {
                Task { await vault.syncWithCloud() }
            } label: {
                HStack(spacing: 4) {
                    if vault.effectiveIsSyncing {
                        ProgressView().controlSize(.mini).scaleEffect(0.75)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    Text(String(localized: "Sync"))
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(AdeckHighlight.solidFill)
            .controlSize(.mini)
            .disabled(vault.effectiveIsSyncing || !vault.isCloudSignedIn)
            .help(String(localized: "Sync whitelisted projects via adeck-daemon now"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var headerSubtitle: String {
        if !vault.daemonReachable {
            return String(localized: "adeck-daemon offline")
        }
        guard vault.isCloudSignedIn else {
            return String(localized: "Not signed in to Adeck Cloud")
        }
        let user = vault.daemonCloudStatus?.username ?? remote.username
        let rev = vault.effectiveSyncRevision
        if let syncedAt = vault.effectiveLastSyncedAt {
            let rel = VaultDateCodec.relativeLabel(for: syncedAt)
            if !rel.isEmpty {
                return "@\(user) · rev \(rev) · \(rel)"
            }
        }
        return "@\(user) · rev \(rev)"
    }

    private var statusSummaryStrip: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 6.5, height: 6.5)
                Text(statusLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary)
            }

            Spacer()

            if vault.isCloudSignedIn {
                Text(
                    String(
                        format: String(localized: "%d projects · %d uploaded"),
                        vault.whitelistedProjectsCount,
                        vault.uploadedSessionsCount
                    )
                )
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
            } else {
                Button(String(localized: "Sign In…")) {
                    onDismiss()
                    VaultSyncNavigation.openVaultWindow()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.03))
    }

    private var statusDotColor: Color {
        switch vault.effectiveSyncPhase {
        case .syncing: AdeckHighlight.foreground
        case .synced: .green
        case .error: .orange
        case .idle: vault.daemonReachable ? AdeckHighlight.accent : .secondary
        case .unconfigured: .secondary
        }
    }

    private var statusLabel: String {
        switch vault.effectiveSyncPhase {
        case .syncing: String(localized: "Syncing via adeck-daemon…")
        case .synced: String(localized: "Synced")
        case .error: String(localized: "Sync Error")
        case .idle:
            vault.whitelistedProjectsCount == 0
                ? String(localized: "Select projects to upload")
                : String(localized: "Ready to sync")
        case .unconfigured: String(localized: "Not signed in")
        }
    }

    private func errorBanner(_ error: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .padding(.top, 1)
            Text(error)
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(error, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(.plain)
            .help(String(localized: "Copy Sync Error"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.10))
    }

    private func progressStrip(_ progress: VaultCloudSyncProgress) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(
                    progress.currentProject.map {
                        String(
                            format: String(localized: "Uploading %@ (%d/%d)"),
                            $0,
                            progress.completedSessions,
                            progress.totalSessions
                        )
                    } ?? String(
                        format: String(localized: "Uploading %d/%d sessions"),
                        progress.completedSessions,
                        progress.totalSessions
                    )
                )
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                Spacer()
            }
            ProgressView(
                value: Double(progress.completedSessions),
                total: Double(max(1, progress.totalSessions))
            )
            .progressViewStyle(.linear)
            .tint(AdeckHighlight.accent)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            Toggle(String(localized: "Auto-sync"), isOn: $vault.autoSyncEnabled)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .disabled(!vault.isCloudSignedIn)

            Spacer()

            Button {
                onDismiss()
                VaultSyncNavigation.openVaultWindow()
            } label: {
                HStack(spacing: 4) {
                    Text(String(localized: "Open Adeck Cloud"))
                        .font(.system(size: 11, weight: .medium))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 9.5, weight: .semibold))
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(AdeckHighlight.foreground)
            .help(String(localized: "Open full Adeck Cloud settings & archive"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

// MARK: - Shared Canonical Project Whitelist Picker (Reused in Titlebar Popover, Vault View & Settings)

/// Reusable project whitelist manager backed exclusively by `adeck-daemon`.
/// Projects are presented strictly in Adeck's canonical unified ranking order
/// (Agent session count descending, recent activity descending, path ascending).
struct VaultProjectWhitelistSection: View {
    @ObservedObject var vault: PersonalAIVaultService
    @Binding var searchQuery: String
    var searchFocusTrigger: Int = 0
    var compact: Bool = false
    var maxListHeight: CGFloat = 280

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isSearchFocused: Bool

    private var filteredProjects: [VaultSyncProjectItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return vault.daemonProjects }
        return vault.daemonProjects.filter { item in
            item.displayName.lowercased().contains(q)
                || item.path.lowercased().contains(q)
                || item.providers.contains(where: { $0.lowercased().contains(q) })
        }
    }

    private var whitelistedCount: Int {
        vault.daemonProjects.filter(\.whitelisted).count
    }

    private var rowStroke: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(String(localized: "Project Upload Whitelist"))
                        .font(.system(size: compact ? 11.5 : 12, weight: .semibold))
                    Text(String(localized: "Only checked projects upload sessions via adeck-daemon, ranked by Agent session count."))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                Text(String(format: String(localized: "%d selected"), whitelistedCount))
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(whitelistedCount > 0 ? AdeckHighlight.foreground : .secondary)

                Button {
                    pickFolderToWhitelist()
                } label: {
                    Label(String(localized: "Add Folder…"), systemImage: "folder.badge.plus")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(!vault.daemonReachable || vault.isUpdatingWhitelist)
                .help(String(localized: "Choose a local project directory to add to the upload whitelist"))
            }

            // Search bar (when project list has multiple items or search active)
            if vault.daemonProjects.count > 4 || !searchQuery.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    TextField(String(localized: "Filter projects by name, path, or Agent…"), text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                        .focused($isSearchFocused)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Clear filter"))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.035))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(rowStroke, lineWidth: 1)
                )
                .onChange(of: searchFocusTrigger) { _, _ in
                    isSearchFocused = true
                }
            }

            if !vault.daemonReachable {
                HStack(spacing: 8) {
                    Image(systemName: "bolt.slash")
                        .foregroundStyle(.secondary)
                    Text(String(localized: "Start adeck-daemon to scan projects and manage Adeck Cloud uploads."))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(String(localized: "Start Daemon")) {
                        Task {
                            _ = await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 4.0)
                            await vault.refreshLocalDaemon()
                            await vault.refreshCloudProjects(force: true)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.03)))
            } else if vault.isLoadingProjects && vault.daemonProjects.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "Scanning local Agent projects…"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 12)
            } else if filteredProjects.isEmpty {
                Text(
                    searchQuery.isEmpty
                        ? String(localized: "No local CLI Agent projects discovered yet. Click “Add Folder…” to whitelist a project.")
                        : String(localized: "No projects match “\(searchQuery)”.")
                )
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .padding(.vertical, 10)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(filteredProjects) { project in
                            projectRow(project)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: maxListHeight)
            }
        }
        .onAppear {
            if vault.daemonProjects.isEmpty && vault.daemonReachable {
                Task { await vault.refreshCloudProjects(force: false) }
            }
        }
    }

    private func projectRow(_ project: VaultSyncProjectItem) -> some View {
        HStack(spacing: 8) {
            Toggle(
                isOn: Binding(
                    get: { project.whitelisted },
                    set: { enabled in
                        Task { await vault.setProjectWhitelisted(project.path, whitelisted: enabled) }
                    }
                )
            ) {
                EmptyView()
            }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(vault.isUpdatingWhitelist)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(project.displayName)
                        .font(.system(size: 11.5, weight: project.whitelisted ? .semibold : .medium))
                        .lineLimit(1)
                    if !project.exists {
                        Text(String(localized: "Missing"))
                            .font(.system(size: 9.5, weight: .semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.16)))
                            .foregroundStyle(.orange)
                    }
                }
                Text(project.abbreviatedPath())
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 4) {
                    if project.whitelisted {
                        if project.pendingSessionCount > 0 {
                            Text(String(format: String(localized: "%d pending"), project.pendingSessionCount))
                                .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(AdeckHighlight.accent.opacity(0.16)))
                                .foregroundStyle(AdeckHighlight.foreground)
                        } else if project.uploadedSessionCount > 0 {
                            Text(String(format: String(localized: "%d synced"), project.uploadedSessionCount))
                                .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.green.opacity(0.15)))
                                .foregroundStyle(.green)
                        }
                    }

                    Text(String(format: String(localized: "%d"), project.sessionCount))
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help(String(format: String(localized: "%d recorded Agent sessions"), project.sessionCount))
                }

                if !project.providers.isEmpty {
                    Text(project.providers.prefix(3).joined(separator: " · "))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(
                    project.whitelisted
                        ? AdeckHighlight.accent.opacity(colorScheme == .dark ? 0.14 : 0.08)
                        : Color.primary.opacity(colorScheme == .dark ? 0.03 : 0.02)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(
                    project.whitelisted ? AdeckHighlight.accent.opacity(0.34) : rowStroke,
                    lineWidth: 0.75
                )
        )
        .help(project.path)
        .contextMenu {
            Button {
                Task { await vault.setProjectWhitelisted(project.path, whitelisted: !project.whitelisted) }
            } label: {
                Label(
                    project.whitelisted
                        ? String(localized: "Remove from Upload Whitelist")
                        : String(localized: "Add to Upload Whitelist"),
                    systemImage: project.whitelisted ? "minus.circle" : "plus.circle"
                )
            }

            if project.whitelisted && vault.isCloudSignedIn {
                Button {
                    Task { await vault.syncWithCloud() }
                } label: {
                    Label(String(localized: "Sync Now"), systemImage: "arrow.triangle.2.circlepath")
                }
            }

            Divider()

            if project.exists {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: project.path)])
                } label: {
                    Label(String(localized: "Reveal in Finder"), systemImage: "folder")
                }
            }

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(project.path, forType: .string)
            } label: {
                Label(String(localized: "Copy Absolute Path"), systemImage: "doc.on.doc")
            }

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(project.abbreviatedPath(), forType: .string)
            } label: {
                Label(String(localized: "Copy Relative Path"), systemImage: "doc.on.clipboard")
            }
        }
    }

    private func pickFolderToWhitelist() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = String(localized: "Add to Whitelist")
        panel.message = String(localized: "Select a project folder whose Agent sessions should upload to Adeck Cloud.")
        if panel.runModal() == .OK, let url = panel.url {
            Task { await vault.setProjectWhitelisted(url.path, whitelisted: true) }
        }
    }
}

// MARK: - Anchor Probe

private final class VaultSyncWeakAnchorBox {
    weak var view: NSView?
}

private struct VaultSyncAnchorProbe: NSViewRepresentable {
    let box: VaultSyncWeakAnchorBox

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        view.wantsLayer = false
        box.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }
}

#endif
