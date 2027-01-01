import AppKit
import AdeckHUD
import Combine
import QuartzCore
import SwiftUI

// MARK: - SwiftUI Views

/// Rich floating detail card displayed after hovering a tab for 1 second.
struct TabHoverDetailView: View {
    let snapshot: TabDetailSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            titleSection

            if let brand = snapshot.agentBrandSource,
               let agentName = snapshot.agentDisplayName {
                HStack(spacing: 5) {
                    AgentBrandIcon(source: brand, size: 12)
                    Text(verbatim: agentName)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.9))
                    if let status = snapshot.agentStatusLabel, !status.isEmpty {
                        Text(verbatim: "· \(status)")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    if let tool = snapshot.agentCurrentTool, !tool.isEmpty {
                        Text(verbatim: "(\(tool))")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }

            if let directoryText = formattedDirectory {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: snapshot.remoteHost != nil ? "network" : "folder")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 13, alignment: .center)
                        .padding(.top, 1.5)

                    Text(directoryText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()
                .opacity(0.6)

            if snapshot.isHibernated || snapshot.hasDeferredSurfaces {
                reclaimedStatusBanner
            }

            metricsSection

            if let footnote = statusFootnote {
                Text(footnote)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minWidth: 230, maxWidth: 310, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private var titleSection: some View {
        if snapshot.splitTitles.count > 1 {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(snapshot.splitTitles.enumerated()), id: \.offset) { _, pane in
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Circle()
                            .fill(pane.isFocused ? AdeckHighlight.accent : Color.secondary.opacity(0.4))
                            .frame(width: 5, height: 5)
                        Text(pane.title)
                            .font(.system(size: 12, weight: pane.isFocused ? .semibold : .regular))
                            .foregroundStyle(pane.isFocused ? .primary : .secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        } else {
            Text(snapshot.fullTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var reclaimedStatusBanner: some View {
        let isHibernated = snapshot.isHibernated
        let iconName = isHibernated ? "moon.zzz.fill" : "clock.arrow.circlepath"
        let text = isHibernated
            ? String(localized: "Idle Agent sleeping · resources reclaimed")
            : String(localized: "Restored tab (not loaded yet)")
        let accent: Color = isHibernated ? .indigo : .secondary

        return HStack(spacing: 6) {
            Image(systemName: iconName)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(accent)

            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isHibernated ? Color.indigo : Color.primary.opacity(0.85))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isHibernated ? Color.indigo.opacity(0.11) : Color.primary.opacity(0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    isHibernated ? Color.indigo.opacity(0.32) : Color.primary.opacity(0.16),
                    style: StrokeStyle(lineWidth: 0.75, dash: [3, 2.5]))
        )
    }

    private var metricsSection: some View {
        HStack(spacing: 10) {
            metricPill(
                icon: "cpu",
                label: String(localized: "CPU"),
                value: cpuDisplayText,
                accent: cpuAccentColor)

            metricPill(
                icon: "memorychip",
                label: String(localized: "Memory"),
                value: memoryDisplayText,
                accent: memoryAccentColor)
        }
    }

    private func metricPill(
        icon: String,
        label: String,
        value: String,
        accent: Color
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(accent)

            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(accent)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var formattedDirectory: String? {
        if let host = snapshot.remoteHost {
            if let dir = snapshot.directory, !dir.isEmpty {
                return "\(host):\(dir)"
            }
            return host
        }
        return snapshot.directory
    }

    private var cpuDisplayText: String {
        guard !snapshot.isHibernated, !snapshot.hasDeferredSurfaces, let usage = snapshot.usage else { return "—" }
        guard let cpu = usage.cpuPercent else { return "…" }
        return TabResourceFormatter.formatCPU(cpu)
    }

    private var memoryDisplayText: String {
        guard !snapshot.isHibernated, !snapshot.hasDeferredSurfaces, let usage = snapshot.usage else { return "—" }
        return TabResourceFormatter.formatMemory(usage.memoryBytes)
    }

    private var cpuAccentColor: Color {
        guard let cpu = snapshot.usage?.cpuPercent else { return .primary }
        if cpu >= 150 { return .red }
        if cpu >= 80 { return .orange }
        return .primary
    }

    private var memoryAccentColor: Color {
        guard let bytes = snapshot.usage?.memoryBytes else { return .primary }
        let gigabytes = Double(bytes) / (1024.0 * 1024.0 * 1024.0)
        if gigabytes >= 4.0 { return .red }
        if gigabytes >= 1.0 { return .orange }
        return .primary
    }

    private var statusFootnote: String? {
        if snapshot.isHibernated {
            return String(localized: "Click tab to wake and resume session")
        }
        if snapshot.hasDeferredSurfaces {
            return String(localized: "Click tab to restore terminal")
        }
        guard let usage = snapshot.usage else { return nil }
        if usage.isRemoteSSH {
            return String(localized: "Local SSH client usage only")
        }
        if usage.processCount == 1 {
            return String(localized: "1 active process")
        }
        if usage.processCount > 1 {
            return String(localized: "\(usage.processCount) active processes")
        }
        return nil
    }
}

/// Compact dark-glass footer overlaid at the bottom of each Tab Overview thumbnail card.
private struct TabOverviewCardFooterView: View {
    @ObservedObject var model: TabOverviewCardModel

    var body: some View {
        let snapshot = model.snapshot
        VStack(alignment: .leading, spacing: 3) {
            Text(snapshot.fullTitle)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)

            if let brand = snapshot.agentBrandSource,
               let agentName = snapshot.agentDisplayName {
                HStack(spacing: 4) {
                    AgentBrandIcon(source: brand, size: 10)
                    Text(verbatim: snapshot.agentStatusLabel.map { "\(agentName) · \($0)" } ?? agentName)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1)
                }
            }

            if let directory = formattedDirectory(snapshot) {
                HStack(spacing: 4) {
                    Image(systemName: snapshot.remoteHost != nil ? "network" : "folder.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.white.opacity(0.7))
                    Text(directory)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            HStack(spacing: 10) {
                if snapshot.isHibernated {
                    HStack(spacing: 4) {
                        Image(systemName: "moon.zzz.fill")
                            .font(.system(size: 9.5, weight: .medium))
                        Text(String(localized: "Sleeping · resources reclaimed"))
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color(red: 0.72, green: 0.74, blue: 1.0))
                } else if snapshot.hasDeferredSurfaces {
                    HStack(spacing: 4) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 9.5, weight: .medium))
                        Text(String(localized: "Pending restore"))
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.76))
                } else {
                    HStack(spacing: 3) {
                        Image(systemName: "cpu")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(cpuColor(snapshot))
                        Text(cpuText(snapshot))
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(cpuColor(snapshot))
                    }

                    HStack(spacing: 3) {
                        Image(systemName: "memorychip")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(memoryColor(snapshot))
                        Text(memoryText(snapshot))
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(memoryColor(snapshot))
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.top, 1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.black.opacity(0.74))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6)
        )
    }

    private func formattedDirectory(_ snapshot: TabDetailSnapshot) -> String? {
        if let host = snapshot.remoteHost {
            if let dir = snapshot.directory, !dir.isEmpty {
                return "\(host):\(dir)"
            }
            return host
        }
        return snapshot.directory
    }

    private func cpuText(_ snapshot: TabDetailSnapshot) -> String {
        guard !snapshot.hasDeferredSurfaces, let usage = snapshot.usage else { return "—" }
        guard let cpu = usage.cpuPercent else { return "…" }
        return TabResourceFormatter.formatCPU(cpu)
    }

    private func memoryText(_ snapshot: TabDetailSnapshot) -> String {
        guard !snapshot.hasDeferredSurfaces, let usage = snapshot.usage else { return "—" }
        return TabResourceFormatter.formatMemory(usage.memoryBytes)
    }

    private func cpuColor(_ snapshot: TabDetailSnapshot) -> Color {
        guard let cpu = snapshot.usage?.cpuPercent else { return .white.opacity(0.92) }
        if cpu >= 150 { return Color(red: 1.0, green: 0.45, blue: 0.45) }
        if cpu >= 80 { return Color(red: 1.0, green: 0.72, blue: 0.35) }
        return .white.opacity(0.92)
    }

    private func memoryColor(_ snapshot: TabDetailSnapshot) -> Color {
        guard let bytes = snapshot.usage?.memoryBytes else { return .white.opacity(0.92) }
        let gigabytes = Double(bytes) / (1024.0 * 1024.0 * 1024.0)
        if gigabytes >= 4.0 { return Color(red: 1.0, green: 0.45, blue: 0.45) }
        if gigabytes >= 1.0 { return Color(red: 1.0, green: 0.72, blue: 0.35) }
        return .white.opacity(0.92)
    }
}

@MainActor
private final class TabOverviewCardModel: ObservableObject {
    @Published var snapshot: TabDetailSnapshot

    init(snapshot: TabDetailSnapshot) {
        self.snapshot = snapshot
    }
}

/// Click-through host view embedded at the bottom of an `NSVisualTabPickerThumbnailView`.
private final class TabOverviewCardOverlayView: NSView {
    static let overlayIdentifier = NSUserInterfaceItemIdentifier("dev.adeck.tabOverviewMetricsOverlay")

    private let model: TabOverviewCardModel
    private let hostingView: NSHostingView<TabOverviewCardFooterView>

    init(snapshot: TabDetailSnapshot) {
        let model = TabOverviewCardModel(snapshot: snapshot)
        self.model = model
        self.hostingView = NSHostingView(rootView: TabOverviewCardFooterView(model: model))
        super.init(frame: .zero)
        identifier = Self.overlayIdentifier
        translatesAutoresizingMaskIntoConstraints = false
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(snapshot: TabDetailSnapshot) {
        if model.snapshot != snapshot {
            model.snapshot = snapshot
        }
    }

    /// Pass all mouse clicks and gestures straight through to the native thumbnail tile.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

// MARK: - Floating Hover Panel Controller

/// Coordinates the 1-second hover dwell timer, unified global resource subscription, and floating detail card.
@MainActor
final class TabHoverDetailController {
    static let shared = TabHoverDetailController()

    enum Placement {
        case trailingOfLeftRail
        case nearOverviewTile
    }

    /// Hover dwell duration before presenting the detail card.
    static let dwellInterval: TimeInterval = 1.0
    private static let resourceConsumerID = "tabHoverDetail"

    private var activeTabID: ObjectIdentifier?
    private weak var activeTabWindow: NSWindow?
    private var anchorRectInScreen: NSRect = .zero
    private var placement: Placement = .trailingOfLeftRail
    private var isVisible = false

    private var dwellTimer: Timer?
    private var snapshotCancellable: AnyCancellable?
    private var escapeMonitor: Any?
    private var panel: NSPanel?
    private var hostingView: NSHostingView<TabHoverDetailView>?

    private var resourceMonitor: GlobalResourceMonitor {
        GlobalStatusStore.shared.resourceMonitor
    }

    private init() {}

    func beginHover(
        for tabWindow: NSWindow,
        anchorRectInScreen: NSRect,
        placement: Placement
    ) {
        guard NSApp.isActive, !anchorRectInScreen.isEmpty else { return }

        let tabID = ObjectIdentifier(tabWindow)
        if activeTabID == tabID {
            self.anchorRectInScreen = anchorRectInScreen
            self.placement = placement
            if isVisible {
                positionPanel()
            }
            return
        }

        // Switching to a different tab resets the 1-second dwell timer.
        dismiss()

        activeTabID = tabID
        activeTabWindow = tabWindow
        self.anchorRectInScreen = anchorRectInScreen
        self.placement = placement

        // Prime a fresh global sample if this tab isn't in the latest snapshot yet or
        // the snapshot is older than the dwell window, so CPU% and memory are fresh
        // the moment the card appears.
        let monitor = resourceMonitor
        if monitor.tabUsage(for: tabWindow) == nil {
            monitor.refreshNow()
        } else {
            monitor.refreshIfStale(maxAge: Self.dwellInterval)
        }

        let timer = Timer.scheduledTimer(
            withTimeInterval: Self.dwellInterval,
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dwellDidFire(for: tabID)
            }
        }
        timer.tolerance = 0.05
        dwellTimer = timer
    }

    func endHover(for tabID: ObjectIdentifier) {
        guard activeTabID == tabID else { return }
        dismiss()
    }

    func dismiss() {
        dwellTimer?.invalidate()
        dwellTimer = nil
        snapshotCancellable?.cancel()
        snapshotCancellable = nil
        resourceMonitor.setConsumer(Self.resourceConsumerID, mode: nil)
        removeEscapeMonitor()
        activeTabID = nil
        activeTabWindow = nil
        isVisible = false
        panel?.orderOut(nil)
    }

    private func dwellDidFire(for tabID: ObjectIdentifier) {
        dwellTimer = nil
        guard activeTabID == tabID,
              NSApp.isActive,
              activeTabWindow != nil else {
            dismiss()
            return
        }

        isVisible = true
        let monitor = resourceMonitor
        snapshotCancellable = monitor.$snapshot
            .dropFirst()
            .sink { [weak self] newSnapshot in
                guard let self, self.isVisible, self.activeTabID == tabID else { return }
                self.updatePanelContent(resourceSnapshot: newSnapshot)
            }
        monitor.setConsumer(Self.resourceConsumerID, mode: .liveSummary)
        updatePanelContent(resourceSnapshot: monitor.snapshot)
        showPanel()
        installEscapeMonitor()
    }

    private func updatePanelContent(resourceSnapshot: GlobalResourceSnapshot) {
        guard let tabWindow = activeTabWindow else { return }
        let usage = TabDetailMetadataBuilder.tabUsage(for: tabWindow, from: resourceSnapshot)
        let snapshot = TabDetailMetadataBuilder.snapshot(for: tabWindow, usage: usage)
        let rootView = TabHoverDetailView(snapshot: snapshot)
        if let hostingView {
            hostingView.rootView = rootView
        } else {
            hostingView = NSHostingView(rootView: rootView)
        }
        if let hostingView {
            hostingView.layoutSubtreeIfNeeded()
            let fitting = hostingView.fittingSize
            let panel = ensurePanel(with: hostingView)
            panel.setContentSize(fitting)
            positionPanel()
        }
    }

    private func ensurePanel(with contentView: NSView) -> NSPanel {
        if let panel {
            if panel.contentView !== contentView {
                panel.contentView = contentView
            }
            return panel
        }

        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.collectionBehavior = [.transient, .ignoresCycle, .moveToActiveSpace]
        panel.contentView = contentView
        self.panel = panel
        return panel
    }

    private func showPanel() {
        guard let panel else { return }
        panel.level = placement == .nearOverviewTile ? .popUpMenu : .floating
        positionPanel()
        panel.orderFrontRegardless()
    }

    private func positionPanel() {
        guard let panel else { return }
        let size = panel.frame.size
        guard size.width > 0, size.height > 0 else { return }

        let screen = NSScreen.screens.first {
            $0.frame.contains(NSPoint(x: anchorRectInScreen.midX, y: anchorRectInScreen.midY))
        } ?? NSScreen.main
        let bounds = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900))
            .insetBy(dx: 8, dy: 8)

        var origin: NSPoint
        switch placement {
        case .trailingOfLeftRail:
            let rightX = anchorRectInScreen.maxX + 10
            let leftX = anchorRectInScreen.minX - size.width - 10
            let x = (rightX + size.width <= bounds.maxX) ? rightX : max(bounds.minX, leftX)
            let centeredY = anchorRectInScreen.midY - size.height / 2
            let y = min(max(centeredY, bounds.minY), bounds.maxY - size.height)
            origin = NSPoint(x: x, y: y)

        case .nearOverviewTile:
            let centeredX = anchorRectInScreen.midX - size.width / 2
            let x = min(max(centeredX, bounds.minX), bounds.maxX - size.width)
            let belowY = anchorRectInScreen.minY - size.height - 8
            let aboveY = anchorRectInScreen.maxY + 8
            let y: CGFloat
            if belowY >= bounds.minY {
                y = belowY
            } else if aboveY + size.height <= bounds.maxY {
                y = aboveY
            } else {
                y = min(max(anchorRectInScreen.midY - size.height / 2, bounds.minY), bounds.maxY - size.height)
            }
            origin = NSPoint(x: x, y: y)
        }

        panel.setFrameOrigin(origin)
    }

    private func installEscapeMonitor() {
        guard escapeMonitor == nil else { return }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.isVisible else { return event }
            if EscapeClosableWindow.shouldDismiss(for: event) {
                self.dismiss()
                // Never swallow terminal Escape input; let the key window decide.
                return event
            }
            return event
        }
    }

    private func removeEscapeMonitor() {
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        }
    }
}

// MARK: - SwiftUI Hover Anchor Modifier

/// Reports a SwiftUI row's AppKit screen frame when hovered, driving `TabHoverDetailController`.
struct TabRailHoverDetailModifier: ViewModifier {
    let tabWindow: NSWindow
    let isDisabled: Bool
    @State private var anchorBox = AnchorViewBox()

    func body(content: Content) -> some View {
        content
            .background(TabHoverAnchorRepresentable(box: anchorBox))
            .onHover { hovering in
                let tabID = ObjectIdentifier(tabWindow)
                guard hovering, !isDisabled,
                      let view = anchorBox.view,
                      let hostWindow = view.window,
                      hostWindow.isKeyWindow else {
                    TabHoverDetailController.shared.endHover(for: tabID)
                    return
                }
                let rectInWindow = view.convert(view.bounds, to: nil)
                let rectInScreen = hostWindow.convertToScreen(rectInWindow)
                TabHoverDetailController.shared.beginHover(
                    for: tabWindow,
                    anchorRectInScreen: rectInScreen,
                    placement: .trailingOfLeftRail)
            }
            .onChange(of: isDisabled) { _, disabled in
                if disabled {
                    TabHoverDetailController.shared.endHover(for: ObjectIdentifier(tabWindow))
                }
            }
            .onDisappear {
                TabHoverDetailController.shared.endHover(for: ObjectIdentifier(tabWindow))
            }
    }
}

private final class AnchorViewBox {
    weak var view: NSView?
}

private struct TabHoverAnchorRepresentable: NSViewRepresentable {
    let box: AnchorViewBox

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        box.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }
}

// MARK: - Native Tab Overview ("Show All Tabs") Metrics Coordinator

/// Observes `NSWindowTabGroup.isOverviewVisible` and decorates each native Tab Overview
/// thumbnail card with full tab title, directory, CPU usage, and memory usage (plus 1s hover detail).
@MainActor
final class TabOverviewMetricsCoordinator {
    static let shared = TabOverviewMetricsCoordinator()

    private static let dismissalRecoveryDelay: TimeInterval = 0.75

    private final class GroupEntry {
        let consumerID = "tabOverview:\(UUID().uuidString)"
        weak var tabGroup: NSWindowTabGroup?
        var observation: NSKeyValueObservation?
        var isActive = false
        var isDismissing = false
        var snapshotCancellable: AnyCancellable?
        var followupTimers: [Timer] = []
        var dismissalRecoveryTimer: Timer?
        var eventMonitor: Any?
        var overlaidTiles: [WeakViewBox] = []
        var hoveredOverviewTabID: ObjectIdentifier?
    }

    private final class WeakViewBox {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }

    private var entries: [ObjectIdentifier: GroupEntry] = [:]

    private init() {}

    func observe(tabGroup: NSWindowTabGroup?) {
        pruneDeallocatedGroups()
        guard let tabGroup else { return }
        let key = ObjectIdentifier(tabGroup)
        guard entries[key] == nil else { return }

        let entry = GroupEntry()
        entry.tabGroup = tabGroup
        entry.observation = tabGroup.observe(
            \.isOverviewVisible,
            options: [.initial, .new]
        ) { [weak self, weak tabGroup] _, _ in
            Task { @MainActor [weak self, weak tabGroup] in
                guard let self, let tabGroup else { return }
                self.handleOverviewVisibilityChange(for: tabGroup)
            }
        }
        entries[key] = entry
    }

    /// Immediately removes all overview footer overlays before AppKit starts the
    /// zoom-in exit animation so the footer text is never magnified with the tile.
    func prepareForOverviewDismissal(for tabGroup: NSWindowTabGroup) {
        let key = ObjectIdentifier(tabGroup)
        guard let entry = entries[key], entry.isActive else { return }
        prepareForOverviewDismissal(entry: entry, tabGroup: tabGroup)
    }

    private func pruneDeallocatedGroups() {
        for (key, entry) in entries where entry.tabGroup == nil {
            tearDownSession(entry)
            entry.observation?.invalidate()
            entries.removeValue(forKey: key)
        }
    }

    private func handleOverviewVisibilityChange(for tabGroup: NSWindowTabGroup) {
        let key = ObjectIdentifier(tabGroup)
        guard let entry = entries[key] else { return }

        if tabGroup.isOverviewVisible {
            guard !entry.isActive else { return }
            startSession(entry, tabGroup: tabGroup)
        } else {
            tearDownSession(entry, clearingTooltipsFor: tabGroup.windows)
        }
    }

    private func startSession(_ entry: GroupEntry, tabGroup: NSWindowTabGroup) {
        entry.isActive = true
        entry.isDismissing = false
        entry.dismissalRecoveryTimer?.invalidate()
        entry.dismissalRecoveryTimer = nil
        TabHoverDetailController.shared.dismiss()

        let resourceMonitor = GlobalStatusStore.shared.resourceMonitor
        entry.snapshotCancellable = resourceMonitor.$snapshot
            .dropFirst()
            .sink { [weak self, weak tabGroup] newSnapshot in
                guard let self, let tabGroup, entry.isActive else { return }
                guard tabGroup.isOverviewVisible else {
                    self.tearDownSession(entry, clearingTooltipsFor: tabGroup.windows)
                    return
                }
                guard !entry.isDismissing else { return }
                self.syncOverlays(entry: entry, tabGroup: tabGroup, resourceSnapshot: newSnapshot)
            }
        resourceMonitor.setConsumer(entry.consumerID, mode: .liveSummary)
        syncOverlays(entry: entry, tabGroup: tabGroup, resourceSnapshot: resourceMonitor.snapshot)

        // Attach overlays once AppKit lays out the Tab Overview tiles.
        for delay in [0.05, 0.20, 0.50] {
            let attachTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self, weak tabGroup] _ in
                Task { @MainActor [weak self, weak tabGroup] in
                    guard let self, let tabGroup, entry.isActive, !entry.isDismissing else { return }
                    self.syncOverlays(
                        entry: entry,
                        tabGroup: tabGroup,
                        resourceSnapshot: GlobalStatusStore.shared.resourceMonitor.snapshot
                    )
                }
            }
            entry.followupTimers.append(attachTimer)
        }

        // If the global monitor has not computed a CPU delta yet (e.g., immediately
        // after launch), trigger one follow-up sample at 0.65s so CPU% populates promptly.
        if resourceMonitor.snapshot.totalCPUPercent == nil {
            let cpuFollowup = Timer.scheduledTimer(withTimeInterval: 0.65, repeats: false) { [weak self, weak tabGroup] _ in
                Task { @MainActor [weak self, weak tabGroup] in
                    guard let self, let tabGroup, entry.isActive, !entry.isDismissing else { return }
                    guard tabGroup.isOverviewVisible else {
                        self.tearDownSession(entry, clearingTooltipsFor: tabGroup.windows)
                        return
                    }
                    GlobalStatusStore.shared.resourceMonitor.refreshNow()
                }
            }
            entry.followupTimers.append(cpuFollowup)
        }

        entry.eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .keyDown]
        ) { [weak self, weak tabGroup] event in
            guard let self, let tabGroup, entry.isActive else { return event }
            switch event.type {
            case .leftMouseDown:
                TabHoverDetailController.shared.dismiss()
                entry.hoveredOverviewTabID = nil
                if !entry.isDismissing,
                   self.shouldDismissOverlays(forMouseDown: event, tabGroup: tabGroup) {
                    self.prepareForOverviewDismissal(entry: entry, tabGroup: tabGroup)
                }
                return event

            case .keyDown:
                if !entry.isDismissing,
                   self.shouldDismissOverlays(forKeyDown: event, tabGroup: tabGroup) {
                    self.prepareForOverviewDismissal(entry: entry, tabGroup: tabGroup)
                }
                return event

            case .mouseMoved:
                if !entry.isDismissing {
                    self.handleOverviewMouseMoved(entry: entry, tabGroup: tabGroup)
                }
                return event

            default:
                return event
            }
        }
    }

    private func prepareForOverviewDismissal(entry: GroupEntry, tabGroup: NSWindowTabGroup) {
        entry.isDismissing = true
        TabHoverDetailController.shared.dismiss()
        entry.hoveredOverviewTabID = nil
        removeOverlaysImmediately(entry: entry, tabGroup: tabGroup)

        // Safety recovery: if the click or keypress did not actually exit Tab Overview
        // (for example, Return with empty search results), restore overlays once the
        // animation window has passed.
        entry.dismissalRecoveryTimer?.invalidate()
        let recovery = Timer.scheduledTimer(
            withTimeInterval: Self.dismissalRecoveryDelay,
            repeats: false
        ) { [weak self, weak tabGroup] _ in
            Task { @MainActor [weak self, weak tabGroup] in
                guard let self, let tabGroup, entry.isActive, entry.isDismissing else { return }
                entry.dismissalRecoveryTimer = nil
                guard tabGroup.isOverviewVisible else {
                    self.tearDownSession(entry, clearingTooltipsFor: tabGroup.windows)
                    return
                }
                entry.isDismissing = false
                self.syncOverlays(
                    entry: entry,
                    tabGroup: tabGroup,
                    resourceSnapshot: GlobalStatusStore.shared.resourceMonitor.snapshot
                )
            }
        }
        entry.dismissalRecoveryTimer = recovery
    }

    private func removeOverlaysImmediately(entry: GroupEntry, tabGroup: NSWindowTabGroup) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        for box in entry.overlaidTiles {
            guard let overlay = box.view else { continue }
            overlay.isHidden = true
            overlay.layer?.isHidden = true
            overlay.removeFromSuperview()
        }
        entry.overlaidTiles.removeAll()

        for tileView in findThumbnailViews(for: tabGroup) {
            for subview in tileView.subviews
            where subview.identifier == TabOverviewCardOverlayView.overlayIdentifier {
                subview.isHidden = true
                subview.layer?.isHidden = true
                subview.removeFromSuperview()
            }
        }
    }

    private func tearDownSession(
        _ entry: GroupEntry,
        clearingTooltipsFor windows: [NSWindow] = []
    ) {
        entry.isActive = false
        entry.isDismissing = false
        entry.snapshotCancellable?.cancel()
        entry.snapshotCancellable = nil
        GlobalStatusStore.shared.resourceMonitor.setConsumer(entry.consumerID, mode: nil)
        entry.dismissalRecoveryTimer?.invalidate()
        entry.dismissalRecoveryTimer = nil
        for timer in entry.followupTimers {
            timer.invalidate()
        }
        entry.followupTimers.removeAll()
        if let monitor = entry.eventMonitor {
            NSEvent.removeMonitor(monitor)
            entry.eventMonitor = nil
        }
        for box in entry.overlaidTiles {
            box.view?.removeFromSuperview()
        }
        entry.overlaidTiles.removeAll()
        if let hovered = entry.hoveredOverviewTabID {
            TabHoverDetailController.shared.endHover(for: hovered)
            entry.hoveredOverviewTabID = nil
        }
        for window in windows {
            window.tab.toolTip = nil
        }
    }

    private func syncOverlays(
        entry: GroupEntry,
        tabGroup: NSWindowTabGroup,
        resourceSnapshot: GlobalResourceSnapshot
    ) {
        guard entry.isActive, !entry.isDismissing else { return }
        let windows = tabGroup.windows
        var snapshotsByID: [ObjectIdentifier: TabDetailSnapshot] = [:]
        snapshotsByID.reserveCapacity(windows.count)

        for window in windows {
            let id = ObjectIdentifier(window)
            let usage = TabDetailMetadataBuilder.tabUsage(for: window, from: resourceSnapshot)
            let snapshot = TabDetailMetadataBuilder.snapshot(for: window, usage: usage)
            snapshotsByID[id] = snapshot
            // Native tooltip fallback in case AppKit's thumbnail hierarchy changes.
            window.tab.toolTip = TabDetailMetadataBuilder.plainToolTip(for: snapshot)
        }

        let pairs = matchedThumbnailPairs(for: tabGroup)
        var activeOverlayIDs = Set<ObjectIdentifier>()

        for (tileView, window) in pairs {
            guard let snapshot = snapshotsByID[ObjectIdentifier(window)] else { continue }
            let overlay: TabOverviewCardOverlayView
            if let existing = tileView.subviews.first(where: {
                $0.identifier == TabOverviewCardOverlayView.overlayIdentifier
            }) as? TabOverviewCardOverlayView {
                overlay = existing
                overlay.update(snapshot: snapshot)
            } else {
                overlay = TabOverviewCardOverlayView(snapshot: snapshot)
                tileView.addSubview(overlay)
                NSLayoutConstraint.activate([
                    overlay.leadingAnchor.constraint(equalTo: tileView.leadingAnchor, constant: 6),
                    overlay.trailingAnchor.constraint(equalTo: tileView.trailingAnchor, constant: -6),
                    overlay.bottomAnchor.constraint(equalTo: tileView.bottomAnchor, constant: -6),
                ])
                entry.overlaidTiles.append(WeakViewBox(overlay))
            }
            activeOverlayIDs.insert(ObjectIdentifier(overlay))
        }

        entry.overlaidTiles.removeAll { box in
            guard let view = box.view else { return true }
            if !activeOverlayIDs.contains(ObjectIdentifier(view)), view.superview == nil {
                return true
            }
            return false
        }
    }

    private func shouldDismissOverlays(
        forMouseDown event: NSEvent,
        tabGroup: NSWindowTabGroup
    ) -> Bool {
        // Control-click opens a context menu instead of selecting a tile.
        guard !event.modifierFlags.contains(.control) else { return false }
        guard let eventWindow = event.window,
              let rootView = eventWindow.contentView?.superview ?? eventWindow.contentView else {
            return false
        }
        let pointInRootSuperview: NSPoint
        if let rootSuperview = rootView.superview {
            pointInRootSuperview = rootSuperview.convert(event.locationInWindow, from: nil)
        } else {
            pointInRootSuperview = event.locationInWindow
        }
        let hitView = rootView.hitTest(pointInRootSuperview)
        guard let clickedTile = Self.overviewTileTarget(
            forHitView: hitView,
            windowPoint: event.locationInWindow
        ) else {
            return false
        }
        let roots = overviewRoots(for: tabGroup)
        return roots.contains { clickedTile.isDescendant(of: $0) }
    }

    private func shouldDismissOverlays(
        forKeyDown event: NSEvent,
        tabGroup: NSWindowTabGroup
    ) -> Bool {
        guard let eventWindow = event.window,
              overviewWindows(for: tabGroup).contains(where: { $0 === eventWindow }) else {
            return false
        }
        if EscapeClosableWindow.shouldDismiss(for: event) {
            return true
        }
        // Return / Numpad Enter selects the highlighted tile in Tab Overview unless
        // an active IME composition in the search field is being committed.
        let isReturnKey = event.keyCode == 36 || event.keyCode == 76
        guard isReturnKey,
              event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else {
            return false
        }
        if let textView = eventWindow.firstResponder as? NSTextView,
           textView.hasMarkedText() {
            return false
        }
        return true
    }

    nonisolated static func isOverviewSelectionTileClassName(_ className: String) -> Bool {
        className == "NSVisualTabPickerThumbnailView" || className == "NSVisualTabPickerNewTabView"
    }

    /// Returns the overview tile view that will zoom-select on a mouse-down hit, or
    /// `nil` if the click targets a button (such as a tile's close button) or empty space.
    static func overviewTileTarget(
        forHitView hitView: NSView?,
        windowPoint: NSPoint,
        isSelectionTile: (NSView) -> Bool = { TabOverviewMetricsCoordinator.isOverviewSelectionTileClassName($0.className) }
    ) -> NSView? {
        var cursor = hitView
        var matchedTile: NSView?
        while let view = cursor {
            if view is NSButton {
                return nil
            }
            if isSelectionTile(view) {
                matchedTile = view
                break
            }
            cursor = view.superview
        }
        guard let tile = matchedTile else { return nil }
        if containsVisibleButton(in: tile, atWindowPoint: windowPoint) {
            return nil
        }
        return tile
    }

    private static func containsVisibleButton(in view: NSView, atWindowPoint windowPoint: NSPoint) -> Bool {
        guard !view.isHidden, view.alphaValue > 0.01 else { return false }
        if let button = view as? NSButton {
            let pointInButton = button.convert(windowPoint, from: nil)
            if button.bounds.contains(pointInButton) {
                return true
            }
        }
        for subview in view.subviews where containsVisibleButton(in: subview, atWindowPoint: windowPoint) {
            return true
        }
        return false
    }

    private func handleOverviewMouseMoved(entry: GroupEntry, tabGroup: NSWindowTabGroup) {
        let mouseLocation = NSEvent.mouseLocation
        let pairs = matchedThumbnailPairs(for: tabGroup)

        for (tileView, window) in pairs {
            guard let tileWindow = tileView.window else { continue }
            let rectInWindow = tileView.convert(tileView.bounds, to: nil)
            let rectInScreen = tileWindow.convertToScreen(rectInWindow)
            if rectInScreen.contains(mouseLocation) {
                let tabID = ObjectIdentifier(window)
                entry.hoveredOverviewTabID = tabID
                TabHoverDetailController.shared.beginHover(
                    for: window,
                    anchorRectInScreen: rectInScreen,
                    placement: .nearOverviewTile)
                return
            }
        }

        if let hovered = entry.hoveredOverviewTabID {
            TabHoverDetailController.shared.endHover(for: hovered)
            entry.hoveredOverviewTabID = nil
        }
    }

    /// Finds visible `NSVisualTabPickerThumbnailView` tiles for the tab group and pairs
    /// them with their corresponding `NSWindow` instances.
    private func matchedThumbnailPairs(for tabGroup: NSWindowTabGroup) -> [(NSView, NSWindow)] {
        let windows = tabGroup.windows
        guard !windows.isEmpty else { return [] }

        let tiles = findThumbnailViews(for: tabGroup)
        guard !tiles.isEmpty else { return [] }

        // Sort tiles in visual grid reading order: top row to bottom row, left to right.
        let sortedTiles = tiles.sorted { lhs, rhs in
            let lhsScreen = screenRect(of: lhs)
            let rhsScreen = screenRect(of: rhs)
            if abs(lhsScreen.maxY - rhsScreen.maxY) > 24 {
                return lhsScreen.maxY > rhsScreen.maxY
            }
            return lhsScreen.minX < rhsScreen.minX
        }

        if sortedTiles.count == windows.count {
            return Array(zip(sortedTiles, windows))
        }

        // When Tab Overview's search filter narrows the visible tiles, match each tile
        // by its header title text field against remaining unmatched windows.
        var remaining = windows
        var matched: [(NSView, NSWindow)] = []
        for tile in sortedTiles {
            guard let tileTitle = extractTitle(from: tile) else { continue }
            if let idx = remaining.firstIndex(where: {
                $0.tab.title == tileTitle || $0.title == tileTitle
            }) {
                matched.append((tile, remaining.remove(at: idx)))
            }
        }
        return matched
    }

    private func overviewWindows(for tabGroup: NSWindowTabGroup) -> [NSWindow] {
        var windows: [NSWindow] = []
        var seen = Set<ObjectIdentifier>()

        func appendWindow(_ window: NSWindow?) {
            guard let window, seen.insert(ObjectIdentifier(window)).inserted else { return }
            windows.append(window)
        }

        if let selected = tabGroup.selectedWindow {
            appendWindow(selected)
            for child in selected.childWindows ?? [] {
                appendWindow(child)
            }
        }
        for appWindow in NSApp.windows where appWindow.isVisible {
            if appWindow.className.contains("TabPicker") {
                appendWindow(appWindow)
            }
        }
        return windows
    }

    private func overviewRoots(for tabGroup: NSWindowTabGroup) -> [NSView] {
        var roots: [NSView] = []
        var seenRoots = Set<ObjectIdentifier>()

        for window in overviewWindows(for: tabGroup) {
            if let root = window.contentView?.superview ?? window.contentView,
               seenRoots.insert(ObjectIdentifier(root)).inserted {
                roots.append(root)
            }
        }
        return roots
    }

    private func findThumbnailViews(for tabGroup: NSWindowTabGroup) -> [NSView] {
        var result: [NSView] = []
        var seenTiles = Set<ObjectIdentifier>()
        for root in overviewRoots(for: tabGroup) {
            collectThumbnailViews(in: root, into: &result, seen: &seenTiles)
        }
        return result
    }

    private func collectThumbnailViews(
        in view: NSView,
        into result: inout [NSView],
        seen: inout Set<ObjectIdentifier>
    ) {
        guard !view.isHidden else { return }
        if view.className == "NSVisualTabPickerThumbnailView",
           view.bounds.width > 40,
           view.bounds.height > 40 {
            if seen.insert(ObjectIdentifier(view)).inserted {
                result.append(view)
            }
            return
        }
        for subview in view.subviews {
            collectThumbnailViews(in: subview, into: &result, seen: &seen)
        }
    }

    private func screenRect(of view: NSView) -> NSRect {
        guard let window = view.window else { return view.frame }
        let rectInWindow = view.convert(view.bounds, to: nil)
        return window.convertToScreen(rectInWindow)
    }

    private func extractTitle(from thumbnailView: NSView) -> String? {
        for subview in thumbnailView.subviews {
            if let textField = subview as? NSTextField, !textField.stringValue.isEmpty {
                return textField.stringValue
            }
            if let nested = extractTitle(from: subview) {
                return nested
            }
        }
        return nil
    }
}
