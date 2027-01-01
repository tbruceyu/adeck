#if os(macOS)
import AppKit
import AdeckHUD
import SwiftUI

/// Compact dual-segment capsule placed in the main window's top-right titlebar:
/// `[☕ Keep Awake | <Quota %> · <Memory ⇄ CPU>]`.
struct GlobalStatusTitlebarCapsule: View {
    @ObservedObject var store: GlobalStatusStore
    @ObservedObject var keepAwake: KeepAwakeController
    @ObservedObject var resourceMonitor: GlobalResourceMonitor
    let isMainWindow: Bool
    var focusedProvider: QuotaProviderID? = nil

    @State private var isHoveringKeepAwake = false
    @State private var isHoveringQuota = false
    @State private var isHoveringResources = false
    @State private var anchors = GlobalStatusCapsuleAnchors()

    private static let capsuleHeight: CGFloat = 22
    private static let keepAwakeWidth: CGFloat = 26

    var body: some View {
        HStack(spacing: 0) {
            keepAwakeButton

            Rectangle()
                .fill(Color.primary.opacity(isMainWindow ? 0.14 : 0.08))
                .frame(width: 1, height: 10)

            statusSegments
        }
        .frame(height: Self.capsuleHeight)
        .background(
            Capsule()
                .fill(Color.primary.opacity(capsuleFillOpacity))
        )
        .overlay(
            Capsule()
                .strokeBorder(capsuleBorderColor, lineWidth: 0.75)
        )
        .background(
            CapsuleAnchorProbe { anchors.capsuleView = $0 }
                .allowsHitTesting(false)
        )
    }

    // MARK: - Left Segment: Keep Awake Menu

    private var keepAwakeButton: some View {
        Button {
            showKeepAwakeMenu()
        } label: {
            Image(systemName: keepAwake.isAwakeActive ? "cup.and.saucer.fill" : "cup.and.saucer")
                .font(.system(size: 11, weight: keepAwake.isAwakeActive ? .semibold : .medium))
                .foregroundStyle(keepAwakeIconColor)
                .frame(width: Self.keepAwakeWidth, height: Self.capsuleHeight)
                .background(
                    keepAwakeSegmentHighlight
                        .clipShape(Capsule())
                        .padding(1.5)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            CapsuleAnchorProbe { anchors.keepAwakeView = $0 }
                .allowsHitTesting(false)
        )
        .onHover { isHoveringKeepAwake = $0 }
        .help(keepAwake.capsuleTooltip)
        .accessibilityLabel(keepAwake.capsuleTooltip)
    }

    // MARK: - Right Segments: Quota + Alternating Memory / CPU Summary

    private var statusSegments: some View {
        let quota = store.titlebarQuotaSummary(for: focusedProvider)
        return HStack(spacing: 0) {
            if let quota {
                quotaSegmentButton(quota)

                Text(verbatim: "·")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .allowsHitTesting(false)
            }

            resourcesSegmentButton(hasQuota: quota != nil)
        }
        .contextMenu {
            Button {
                openPanel(for: .quota)
            } label: {
                Label(String(localized: "Open Quota"), systemImage: "gauge.with.dots.needle.33percent")
            }
            Button {
                openPanel(for: .resources)
            } label: {
                Label(String(localized: "Open Resources"), systemImage: "waveform.path.ecg")
            }
            Divider()
            Button {
                store.refreshQuota(force: true)
                store.resourceMonitor.refreshNow()
            } label: {
                Label(String(localized: "Refresh All"), systemImage: "arrow.clockwise")
            }
            Button {
                store.quotaMetricMode = store.quotaMetricMode == .used ? .remaining : .used
            } label: {
                Label(
                    store.quotaMetricMode == .used
                        ? String(localized: "Show Remaining")
                        : String(localized: "Show Used"),
                    systemImage: "percent"
                )
            }
            Divider()
            Button {
                TokenUsageWindowController.shared.present()
            } label: {
                Label(String(localized: "Open Usage Details"), systemImage: "chart.bar")
            }
            Button {
                AgentSessionHistoryWindowController.shared.present()
            } label: {
                Label(String(localized: "Open Session History"), systemImage: "clock.arrow.circlepath")
            }
        }
    }

    private func quotaSegmentButton(_ quota: QuotaTitlebarSummary) -> some View {
        let tooltip = quotaTooltip(for: quota)
        return Button {
            togglePanel(for: .quota)
        } label: {
            HStack(spacing: 4) {
                AgentBrandIcon(source: quota.provider.brandSource, size: 11.5)

                Text(verbatim: quota.window.formattedPercent(for: store.quotaMetricMode))
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(quotaPercentColor(usedPercent: quota.window.usedPercent))
            }
            .padding(.leading, 6)
            .padding(.trailing, 5)
            .frame(height: Self.capsuleHeight)
            .background(
                segmentHighlight(
                    isActive: isSegmentActive(.quota),
                    isHovering: isHoveringQuota
                )
                .clipShape(Capsule())
                .padding(.vertical, 1.5)
                .padding(.horizontal, 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            CapsuleAnchorProbe { anchors.quotaView = $0 }
                .allowsHitTesting(false)
        )
        .onHover { isHoveringQuota = $0 }
        .help(tooltip)
        .accessibilityLabel(tooltip)
    }

    private func resourcesSegmentButton(hasQuota: Bool) -> some View {
        let tooltip = resourcesTooltip
        return Button {
            togglePanel(for: .resources)
        } label: {
            alternatingResourceReadout
                .padding(.leading, hasQuota ? 5 : 6)
                .padding(.trailing, 8)
                .frame(height: Self.capsuleHeight)
                .background(
                    segmentHighlight(
                        isActive: isSegmentActive(.resources),
                        isHovering: isHoveringResources
                    )
                    .clipShape(Capsule())
                    .padding(.vertical, 1.5)
                    .padding(.horizontal, 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            CapsuleAnchorProbe { anchors.resourcesView = $0 }
                .allowsHitTesting(false)
        )
        .onHover { isHoveringResources = $0 }
        .help(tooltip)
        .accessibilityLabel(tooltip)
    }

    // MARK: - Helpers

    private func showKeepAwakeMenu() {
        guard let anchorView = anchors.capsuleView else { return }
        if GlobalStatusPanelController.shared.isVisible {
            GlobalStatusPanelController.shared.dismiss(restoreFocus: false)
        }
        KeepAwakeMenuPresenter.present(for: keepAwake, anchorView: anchorView)
    }

    private func togglePanel(for tab: GlobalStatusTab) {
        guard let anchorView = anchors.capsuleView,
              let window = anchorView.window else {
            return
        }
        GlobalStatusPanelController.shared.toggle(tab: tab, anchors: anchors, hostWindow: window)
    }

    private func openPanel(for tab: GlobalStatusTab) {
        guard let anchorView = anchors.capsuleView,
              let window = anchorView.window else {
            return
        }
        GlobalStatusPanelController.shared.present(tab: tab, anchors: anchors, hostWindow: window)
    }

    private func isSegmentActive(_ tab: GlobalStatusTab) -> Bool {
        store.isPanelOpen && isMainWindow && store.selectedTab == tab
    }

    @ViewBuilder
    private func segmentHighlight(isActive: Bool, isHovering: Bool) -> some View {
        if isActive {
            AdeckHighlight.softFill
        } else if isHovering {
            Color.primary.opacity(0.08)
        } else {
            Color.clear
        }
    }

    private var displayedResourceMetric: TitlebarResourceMetric {
        if store.titlebarResourceMetric == .cpu, cpuSummaryText != nil {
            return .cpu
        }
        return .memory
    }

    private var memorySummaryText: String {
        let totalBytes = resourceMonitor.snapshot.totalMemoryBytes
        guard totalBytes > 0 else { return "—" }
        return GlobalResourceTreeBuilder.formatTitlebarMemory(totalBytes)
    }

    private var cpuSummaryText: String? {
        guard let totalCPU = resourceMonitor.snapshot.totalCPUPercent else { return nil }
        return GlobalResourceTreeBuilder.formatTitlebarCPU(totalCPU)
    }

    private var alternatingResourceReadout: some View {
        ZStack(alignment: .leading) {
            // Invisible sizing reference using both Memory and CPU strings so
            // alternating between them never shifts the titlebar capsule width.
            resourceMetricLabel(
                icon: "memorychip",
                text: memorySummaryText,
                iconColor: .clear,
                textColor: .clear
            )
            .hidden()

            if let cpuText = cpuSummaryText {
                resourceMetricLabel(
                    icon: "cpu",
                    text: cpuText,
                    iconColor: .clear,
                    textColor: .clear
                )
                .hidden()
            }

            if displayedResourceMetric == .cpu, let cpuText = cpuSummaryText {
                resourceMetricLabel(
                    icon: "cpu",
                    text: cpuText,
                    iconColor: cpuIconColor,
                    textColor: cpuTextColor
                )
                .id(TitlebarResourceMetric.cpu)
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .move(edge: .bottom)),
                    removal: .opacity.combined(with: .move(edge: .top))
                ))
            } else {
                resourceMetricLabel(
                    icon: "memorychip",
                    text: memorySummaryText,
                    iconColor: isMainWindow ? Color.secondary : Color.secondary.opacity(0.65),
                    textColor: isMainWindow ? Color.primary.opacity(0.86) : Color.secondary
                )
                .id(TitlebarResourceMetric.memory)
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .move(edge: .bottom)),
                    removal: .opacity.combined(with: .move(edge: .top))
                ))
            }
        }
        .frame(height: Self.capsuleHeight)
        .clipped()
        .animation(isMainWindow ? .easeInOut(duration: 0.22) : nil, value: displayedResourceMetric)
    }

    private func resourceMetricLabel(
        icon: String,
        text: String,
        iconColor: Color,
        textColor: Color
    ) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(iconColor)

            Text(verbatim: text)
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(textColor)
        }
    }

    private var cpuIconColor: Color {
        if let totalCPU = resourceMonitor.snapshot.totalCPUPercent {
            let opacity = isMainWindow ? 0.9 : 0.65
            if totalCPU >= 150 { return Color.red.opacity(opacity) }
            if totalCPU >= 80 { return Color.orange.opacity(opacity) }
        }
        return isMainWindow ? Color.secondary : Color.secondary.opacity(0.65)
    }

    private var cpuTextColor: Color {
        if let totalCPU = resourceMonitor.snapshot.totalCPUPercent {
            let opacity = isMainWindow ? 1.0 : 0.7
            if totalCPU >= 150 { return Color.red.opacity(opacity) }
            if totalCPU >= 80 { return Color.orange.opacity(opacity) }
        }
        return isMainWindow ? Color.primary.opacity(0.86) : Color.secondary
    }

    private var isAnyHovering: Bool {
        isHoveringKeepAwake || isHoveringQuota || isHoveringResources
    }

    private var capsuleFillOpacity: Double {
        if store.isPanelOpen {
            return 0.12
        }
        return isAnyHovering ? 0.11 : 0.06
    }

    private var capsuleBorderColor: Color {
        if store.isPanelOpen {
            return AdeckHighlight.accent.opacity(0.45)
        }
        return Color.primary.opacity(isAnyHovering ? 0.18 : 0.10)
    }

    private var keepAwakeIconColor: Color {
        if keepAwake.isAwakeActive {
            return AdeckHighlight.foreground.opacity(isMainWindow ? 1.0 : 0.65)
        }
        return Color.secondary.opacity(isMainWindow ? 0.85 : 0.55)
    }

    @ViewBuilder
    private var keepAwakeSegmentHighlight: some View {
        if isHoveringKeepAwake {
            Color.primary.opacity(0.08)
        } else {
            Color.clear
        }
    }

    private func quotaPercentColor(usedPercent: Double) -> Color {
        let opacity = isMainWindow ? 1.0 : 0.7
        if usedPercent >= 90 {
            return Color.red.opacity(opacity)
        }
        if usedPercent >= 75 {
            return Color.orange.opacity(opacity)
        }
        return isMainWindow ? Color.primary.opacity(0.92) : Color.secondary
    }

    private func quotaTooltip(for quota: QuotaTitlebarSummary) -> String {
        let pct = quota.window.formattedPercent(for: store.quotaMetricMode)
        return String(
            format: String(localized: "%@ — Click to view Quota"),
            "\(quota.provider.displayName) \(pct)"
        )
    }

    private var resourcesTooltip: String {
        var parts: [String] = []
        if let totalCPU = resourceMonitor.snapshot.totalCPUPercent {
            parts.append("CPU \(TabResourceFormatter.formatCPU(totalCPU))")
        }
        let totalBytes = resourceMonitor.snapshot.totalMemoryBytes
        if totalBytes > 0 {
            parts.append(TabResourceFormatter.formatMemory(totalBytes))
        }
        if parts.isEmpty {
            return String(localized: "Resources — Click for details")
        }
        return String(
            format: String(localized: "%@ — Click to view Resources"),
            parts.joined(separator: " · ")
        )
    }
}

/// Presents a dropdown menu anchored to the titlebar Keep Awake segment.
@MainActor
private enum KeepAwakeMenuPresenter {
    private final class MenuTarget: NSObject {
        private let keepAwake: KeepAwakeController

        init(keepAwake: KeepAwakeController) {
            self.keepAwake = keepAwake
        }

        @objc func selectLevel(_ sender: NSMenuItem) {
            guard let rawValue = sender.representedObject as? String,
                  let level = KeepAwakeLevel(rawValue: rawValue) else {
                return
            }
            Task { @MainActor in
                keepAwake.selectLevel(level) { message in
                    KeepAwakeSettings.presentNeverSleepError(message)
                }
            }
        }

        @objc func toggleDisplaySleep(_ sender: NSMenuItem) {
            Task { @MainActor in
                keepAwake.preventDisplaySleep.toggle()
            }
        }
    }

    static func present(for keepAwake: KeepAwakeController, anchorView: NSView) {
        keepAwake.refreshClosedLidSleepState()
        let menu = NSMenu()
        menu.autoenablesItems = false
        let target = MenuTarget(keepAwake: keepAwake)

        let headerTitle = String(
            format: String(localized: "Keep Awake · %@"),
            keepAwake.menuHeaderStatus
        )
        let headerItem = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)
        menu.addItem(.separator())

        let activeLevel = keepAwake.effectiveLevel
        for level in KeepAwakeLevel.allCases {
            let item = NSMenuItem(
                title: level.menuTitle,
                action: #selector(MenuTarget.selectLevel(_:)),
                keyEquivalent: ""
            )
            item.target = target
            item.representedObject = level.rawValue
            item.state = activeLevel == level ? .on : .off
            item.isEnabled = !keepAwake.isUpdatingClosedLidSleep
            if #available(macOS 14.4, *) {
                item.subtitle = level.menuDescription
            }
            menu.addItem(item)
        }

        if keepAwake.isKeepAwakeEnabled {
            menu.addItem(.separator())
            let displayItem = NSMenuItem(
                title: String(localized: "Keep display on"),
                action: #selector(MenuTarget.toggleDisplaySleep(_:)),
                keyEquivalent: ""
            )
            displayItem.target = target
            displayItem.state = keepAwake.preventDisplaySleep ? .on : .off
            if #available(macOS 14.4, *) {
                displayItem.subtitle = String(localized: "Prevent the screen from turning off automatically")
            }
            menu.addItem(displayItem)
        }

        let originY = anchorView.isFlipped ? anchorView.bounds.maxY + 4 : -4
        let point = NSPoint(x: anchorView.bounds.minX, y: originY)
        withExtendedLifetime(target) {
            menu.popUp(positioning: nil, at: point, in: anchorView)
        }
    }
}

private final class NonInteractiveAnchorView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Zero-visual AppKit view embedded behind capsule segments to obtain exact
/// screen coordinates for `GlobalStatusPanelController`.
private struct CapsuleAnchorProbe: NSViewRepresentable {
    let bind: (NSView?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NonInteractiveAnchorView(frame: .zero)
        view.wantsLayer = false
        bind(view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        bind(nsView)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        // Weak references in `GlobalStatusCapsuleAnchors` plus `window === hostWindow`
        // checks clear stale segment anchors automatically upon unmount.
    }
}
#endif
