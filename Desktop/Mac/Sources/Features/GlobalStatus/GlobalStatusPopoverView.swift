#if os(macOS)
import AdeckHUD
import SwiftUI

/// Wrapper adding shadow gutter insets and reporting intrinsic card height to
/// `GlobalStatusPanelController` so the borderless panel tracks content smoothly.
struct GlobalStatusPopoverContainer: View {
    @ObservedObject var store: GlobalStatusStore
    let cardWidth: CGFloat
    let shadowHorizontalInset: CGFloat
    let shadowTopInset: CGFloat
    let shadowBottomInset: CGFloat
    let onDismiss: () -> Void
    let onMeasuredHeightChange: (CGFloat) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GlobalStatusPopoverView(
            store: store,
            resourceMonitor: store.resourceMonitor,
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
                    key: PopoverCardHeightPreferenceKey.self,
                    value: proxy.size.height
                )
            }
        )
        .onPreferenceChange(PopoverCardHeightPreferenceKey.self) { height in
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

private struct PopoverCardHeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

private struct ScrollContentHeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

/// Unified tabbed popover combining Agent Quota and Resource Usage.
struct GlobalStatusPopoverView: View {
    @ObservedObject var store: GlobalStatusStore
    @ObservedObject var resourceMonitor: GlobalResourceMonitor
    let onDismiss: () -> Void

    @State private var expandedResourceGroupIDs: Set<String> = ["adeck"]
    @State private var quotaListHeight: CGFloat = 140
    @State private var resourceListHeight: CGFloat = 170

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topTabBar
            Divider().opacity(0.6)

            switch store.selectedTab {
            case .quota:
                quotaTabContent
            case .resources:
                resourcesTabContent
            }
        }
    }

    // MARK: - Top Tab Bar

    private var topTabBar: some View {
        HStack(spacing: 14) {
            tabButton(
                tab: .quota,
                icon: "gauge.with.dots.needle.33percent",
                title: String(localized: "Quota")
            )
            tabButton(
                tab: .resources,
                icon: "waveform.path.ecg",
                title: String(localized: "Resources")
            )

            Spacer(minLength: 8)

            if let updatedText = lastUpdatedLabel {
                Text(verbatim: updatedText)
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Button {
                store.refreshActiveTab()
            } label: {
                Group {
                    let isSpinning = (store.selectedTab == .quota && store.isRefreshingQuota)
                        || (store.selectedTab == .resources && resourceMonitor.isRefreshing)
                    if isSpinning {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 14, height: 14)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Refresh (⌘R)"))
            .accessibilityLabel(String(localized: "Refresh"))
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
    }

    private var lastUpdatedLabel: String? {
        let date: Date? = store.selectedTab == .quota
            ? store.lastQuotaRefreshAt
            : (resourceMonitor.snapshot.sampledAt == .distantPast ? nil : resourceMonitor.snapshot.sampledAt)
        guard let date else { return nil }
        return Self.timeFormatter.string(from: date)
    }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private func tabButton(
        tab: GlobalStatusTab,
        icon: String,
        title: String
    ) -> some View {
        let isSelected = store.selectedTab == tab
        return Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                store.selectedTab = tab
            }
        } label: {
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                HStack(spacing: 5) {
                    Image(systemName: icon)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    Text(verbatim: title)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                }
                .foregroundStyle(isSelected ? .primary : .secondary)

                Spacer(minLength: 0)

                Rectangle()
                    .fill(isSelected ? Color.primary : Color.clear)
                    .frame(height: 1.75)
            }
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(ShortcutTooltipFormatter.tooltip(title, shortcut: tab == .quota ? "⌘1" : "⌘2"))
    }

    // MARK: - Tab 1: Quota

    private var quotaTabContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header controls: Usage · All Agents + Used/Remaining toggle + Detailed/Compact switch
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("Usage")
                        .font(.system(size: 13, weight: .semibold))
                    Text(verbatim: "·")
                        .foregroundStyle(.tertiary)
                    Text("All Agents")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)

                    Spacer(minLength: 8)

                    Button {
                        store.toggleQuotaMetricMode()
                    } label: {
                        HStack(spacing: 3) {
                            Text(verbatim: store.quotaMetricMode.localizedTitle)
                                .font(.system(size: 11, weight: .medium))
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.system(size: 9.5, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color.primary.opacity(0.045))
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Switch between Used and Remaining percentage"))
                }

                Picker("", selection: $store.quotaDisplayMode) {
                    ForEach(QuotaDisplayMode.allCases) { mode in
                        Text(verbatim: mode.localizedTitle).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(.horizontal, 14)
            .padding(.top, 11)
            .padding(.bottom, 10)

            Divider().opacity(0.55)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    quotaListBody
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: ScrollContentHeightPreferenceKey.self,
                            value: proxy.size.height
                        )
                    }
                )
            }
            .frame(height: min(max(quotaListHeight, 76), 270))
            .onPreferenceChange(ScrollContentHeightPreferenceKey.self) { height in
                if abs(height - quotaListHeight) >= 1 {
                    quotaListHeight = height
                }
            }

            Divider().opacity(0.55)

            // Footer link to existing Token Usage Dashboard
            Button {
                onDismiss()
                TokenUsageWindowController.shared.present()
            } label: {
                HStack(spacing: 6) {
                    Text("Usage Details & History")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var quotaListBody: some View {
        let visibleSnapshots = store.sortedQuotaSnapshots.filter { snapshot in
            switch snapshot.state {
            case .available:
                return true
            case .sessionExpired:
                return store.quotaDisplayMode == .detailed || snapshot.localFallback != nil
            case .unavailable:
                return store.quotaDisplayMode == .detailed
            case .notConfigured:
                return false
            }
        }

        if visibleSnapshots.isEmpty && store.otherLocalSummaries.isEmpty {
            if store.isRefreshingQuota {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading agent quotas…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 24)
            } else {
                VStack(spacing: 4) {
                    Text("No live agent quotas detected")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("Sign in to Claude Code, Codex, or Cursor to track subscription limits.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 20)
                .padding(.vertical, 22)
            }
        } else {
            ForEach(Array(visibleSnapshots.enumerated()), id: \.element.id) { index, snapshot in
                if index > 0 {
                    Divider().opacity(0.45).padding(.leading, 14)
                }
                if store.quotaDisplayMode == .compact {
                    compactQuotaRow(snapshot)
                } else {
                    detailedQuotaCard(snapshot)
                }
            }

            if !store.otherLocalSummaries.isEmpty {
                if !visibleSnapshots.isEmpty {
                    Divider().opacity(0.55)
                }
                localTokenSummarySection
            }
        }
    }

    private func compactQuotaRow(_ snapshot: QuotaProviderSnapshot) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                store.quotaDisplayMode = .detailed
            }
        } label: {
            HStack(spacing: 8) {
                AgentBrandIcon(source: snapshot.id.brandSource, size: 17)

                HStack(spacing: 4) {
                    Text(verbatim: snapshot.id.displayName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let plan = snapshot.planLabel {
                        Text(verbatim: "· \(plan)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)

                if let primary = snapshot.primaryWindow {
                    if let countdown = QuotaFormatting.formatCountdown(until: primary.resetsAt) {
                        Text(verbatim: countdown)
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    quotaProgressBar(
                        percent: primary.displayedPercent(for: store.quotaMetricMode),
                        usedPercent: primary.usedPercent,
                        width: 44
                    )

                    Text(verbatim: primary.formattedPercent(for: store.quotaMetricMode))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(quotaColor(usedPercent: primary.usedPercent))
                        .frame(minWidth: 34, alignment: .trailing)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                } else if snapshot.state == .sessionExpired {
                    Text("Expired")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                } else {
                    Text("Unavailable")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            quotaContextMenuItems(for: snapshot)
        }
    }

    private func detailedQuotaCard(_ snapshot: QuotaProviderSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                AgentBrandIcon(source: snapshot.id.brandSource, size: 17)

                Text(verbatim: snapshot.id.displayName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)

                if let plan = snapshot.planLabel {
                    Text(verbatim: "· \(plan)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 6)

                if case .stale = snapshot.freshness {
                    Text("Cached")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
            }

            switch snapshot.state {
            case .available(let windows, let extra, _):
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(windows) { window in
                        detailedWindowRow(window)
                    }

                    if let extra, extra.isEnabled {
                        HStack(spacing: 6) {
                            Text(verbatim: extra.label)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 6)
                            Text(verbatim: extra.summaryText)
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(.primary.opacity(0.85))
                                .textSelection(.enabled)
                        }
                        .padding(.top, 2)
                    }
                }

            case .sessionExpired:
                VStack(alignment: .leading, spacing: 4) {
                    Text("Session expired — run the CLI to refresh.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    if let local = snapshot.localFallback, local.hasData {
                        localInlineSummary(local)
                    }
                }

            case .unavailable:
                VStack(alignment: .leading, spacing: 4) {
                    Text("Unable to fetch live quota right now.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    if let local = snapshot.localFallback, local.hasData {
                        localInlineSummary(local)
                    }
                }

            case .notConfigured:
                EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contextMenu {
            quotaContextMenuItems(for: snapshot)
        }
    }

    @ViewBuilder
    private func quotaContextMenuItems(for snapshot: QuotaProviderSnapshot) -> some View {
        Button {
            store.refreshQuota(force: true)
        } label: {
            Label(String(localized: "Refresh Quota"), systemImage: "arrow.clockwise")
        }

        Button {
            var parts = [snapshot.id.displayName]
            if let plan = snapshot.planLabel { parts.append(plan) }
            if let primary = snapshot.primaryWindow {
                parts.append(primary.formattedPercent(for: store.quotaMetricMode))
                if let reset = QuotaFormatting.formatCountdown(until: primary.resetsAt) {
                    parts.append(reset)
                }
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(parts.joined(separator: " · "), forType: .string)
        } label: {
            Label(String(localized: "Copy Usage Summary"), systemImage: "doc.on.doc")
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
            onDismiss()
            TokenUsageWindowController.shared.present()
        } label: {
            Label(String(localized: "Open Usage Details"), systemImage: "chart.bar")
        }
    }

    private func detailedWindowRow(_ window: QuotaWindow) -> some View {
        let displayed = window.displayedPercent(for: store.quotaMetricMode)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: window.label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                if let detail = window.detailText {
                    Text(verbatim: detail)
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                }

                Spacer(minLength: 6)

                if let countdown = QuotaFormatting.formatCountdown(until: window.resetsAt) {
                    Text(verbatim: countdown)
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Text(verbatim: window.formattedPercent(for: store.quotaMetricMode))
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(quotaColor(usedPercent: window.usedPercent))
                    .frame(minWidth: 32, alignment: .trailing)
            }

            GeometryReader { proxy in
                let fraction = min(1, max(0, displayed / 100.0))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
                    if fraction > 0 {
                        Capsule()
                            .fill(Self.quotaBarColor(usedPercent: window.usedPercent))
                            .frame(width: max(4, proxy.size.width * fraction))
                    }
                }
            }
            .frame(height: 5)
        }
    }

    private func quotaProgressBar(
        percent: Double,
        usedPercent: Double,
        width: CGFloat
    ) -> some View {
        let fraction = min(1, max(0, percent / 100.0))
        return ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.primary.opacity(0.10))
                .frame(width: width, height: 5)
            if fraction > 0 {
                Capsule()
                    .fill(Self.quotaBarColor(usedPercent: usedPercent))
                    .frame(width: max(4, width * fraction), height: 5)
            }
        }
    }

    private var localTokenSummarySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Local Usage (7 Days)")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.top, 9)

            ForEach(store.otherLocalSummaries) { summary in
                HStack(spacing: 8) {
                    AgentBrandIcon(source: summary.sourceID, size: 15)
                    Text(verbatim: summary.displayName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    localInlineSummary(summary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 3)
            }
        }
        .padding(.bottom, 8)
    }

    private func localInlineSummary(_ summary: QuotaLocalSummary) -> some View {
        let tokensText = AgentTokenUsage.abbreviate(summary.sevenDayTokens)
        let costText = summary.sevenDayCostUSD.map { AgentModelPricing.formatUSD($0) }
        let label = costText.map { "\(tokensText) · \($0)" } ?? tokensText
        return Text(verbatim: label)
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
    }

    private func quotaColor(usedPercent: Double) -> Color {
        if usedPercent >= 90 { return .red }
        if usedPercent >= 75 { return .orange }
        return .primary
    }

    static func quotaBarColor(usedPercent: Double) -> Color {
        if usedPercent >= 90 { return .red }
        if usedPercent >= 75 { return .orange }
        return AdeckHighlight.accent
    }

    // MARK: - Tab 2: Resources

    private var resourcesTabContent: some View {
        let snap = resourceMonitor.snapshot
        return VStack(alignment: .leading, spacing: 0) {
            resourceOverviewBlock(snap)
            Divider().opacity(0.55)
            resourceColumnHeaders
            Divider().opacity(0.45)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    resourceTreeBody(snap)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: ScrollContentHeightPreferenceKey.self,
                            value: proxy.size.height
                        )
                    }
                )
            }
            .frame(height: min(max(resourceListHeight, 96), 270))
            .onPreferenceChange(ScrollContentHeightPreferenceKey.self) { height in
                if abs(height - resourceListHeight) >= 1 {
                    resourceListHeight = height
                }
            }
        }
    }

    private func resourceOverviewBlock(_ snap: GlobalResourceSnapshot) -> some View {
        let usedMemoryText = TabResourceFormatter.formatMemory(snap.totalMemoryBytes)
        let totalMemoryText = TabResourceFormatter.formatMemory(snap.physicalMemoryBytes)
        let usedCPUText = snap.totalCPUPercent.map(TabResourceFormatter.formatCPU) ?? "—"
        let totalCPUText = "\(Int(snap.maxCPUPercent.rounded()))%"
        let cpuCoresHelp = String(
            format: String(localized: "%lld logical cores"),
            Int64(snap.logicalCPUCount)
        )

        return VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Memory")
                        .font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    HStack(spacing: 3) {
                        Text(verbatim: usedMemoryText)
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                        Text(verbatim: "/ \(totalMemoryText)")
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .textSelection(.enabled)
                }

                segmentedMemoryBar(snap)
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("CPU")
                        .font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    HStack(spacing: 3) {
                        Text(verbatim: usedCPUText)
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(cpuAccentColor(snap.totalCPUPercent))
                        Text(verbatim: "/ \(totalCPUText)")
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .textSelection(.enabled)
                }

                segmentedCPUBar(snap)
            }
            .help(cpuCoresHelp)

            HStack(spacing: 0) {
                resourceLegendColumn(
                    color: AdeckHighlight.accent,
                    title: "Adeck",
                    bytes: snap.adeckMemoryBytes,
                    cpuPercent: snap.adeckCPUPercent,
                    alignment: .leading
                )
                Spacer(minLength: 4)
                resourceLegendColumn(
                    color: Color(red: 0.16, green: 0.72, blue: 0.56),
                    title: String(localized: "Agents"),
                    bytes: snap.agentsMemoryBytes,
                    cpuPercent: snap.agentsCPUPercent,
                    alignment: .center
                )
                Spacer(minLength: 4)
                resourceLegendColumn(
                    color: Color.secondary.opacity(0.65),
                    title: String(localized: "Other Terminals"),
                    bytes: snap.otherTerminalsMemoryBytes,
                    cpuPercent: snap.otherTerminalsCPUPercent,
                    alignment: .trailing
                )
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private func resourceLegendColumn(
        color: Color,
        title: String,
        bytes: UInt64,
        cpuPercent: Double?,
        alignment: HorizontalAlignment
    ) -> some View {
        let cpuText = cpuPercent.map(TabResourceFormatter.formatCPU) ?? "—"
        return VStack(alignment: alignment, spacing: 2) {
            HStack(spacing: 5) {
                Circle()
                    .fill(color)
                    .frame(width: 7, height: 7)
                Text(verbatim: title)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(verbatim: TabResourceFormatter.formatMemory(bytes))
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
            Text(verbatim: "CPU \(cpuText)")
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func cpuAccentColor(_ percent: Double?) -> Color {
        guard let percent else { return .secondary }
        if percent >= 150 { return .red }
        if percent >= 80 { return .orange }
        return .primary
    }

    private func segmentedMemoryBar(_ snap: GlobalResourceSnapshot) -> some View {
        let totalRAM = max(1.0, Double(snap.physicalMemoryBytes))
        let adeckRatio = min(1.0, Double(snap.adeckMemoryBytes) / totalRAM)
        let agentsRatio = min(1.0, Double(snap.agentsMemoryBytes) / totalRAM)
        let terminalsRatio = min(1.0, Double(snap.otherTerminalsMemoryBytes) / totalRAM)

        return segmentedResourceBar(
            hasSeg1: snap.adeckMemoryBytes > 0,
            ratio1: adeckRatio,
            hasSeg2: snap.agentsMemoryBytes > 0,
            ratio2: agentsRatio,
            hasSeg3: snap.otherTerminalsMemoryBytes > 0,
            ratio3: terminalsRatio
        )
    }

    private func segmentedCPUBar(_ snap: GlobalResourceSnapshot) -> some View {
        let maxCPU = max(100.0, snap.maxCPUPercent)
        let adeckCPU = max(0.0, snap.adeckCPUPercent ?? 0.0)
        let agentsCPU = max(0.0, snap.agentsCPUPercent ?? 0.0)
        let terminalsCPU = max(0.0, snap.otherTerminalsCPUPercent ?? 0.0)

        return segmentedResourceBar(
            hasSeg1: adeckCPU >= 0.05,
            ratio1: min(1.0, adeckCPU / maxCPU),
            hasSeg2: agentsCPU >= 0.05,
            ratio2: min(1.0, agentsCPU / maxCPU),
            hasSeg3: terminalsCPU >= 0.05,
            ratio3: min(1.0, terminalsCPU / maxCPU)
        )
    }

    private func segmentedResourceBar(
        hasSeg1: Bool,
        ratio1: Double,
        hasSeg2: Bool,
        ratio2: Double,
        hasSeg3: Bool,
        ratio3: Double
    ) -> some View {
        return GeometryReader { proxy in
            let w = proxy.size.width
            let seg1 = hasSeg1 ? max(4, w * ratio1) : 0
            let seg2 = hasSeg2 ? max(4, w * ratio2) : 0
            let seg3 = hasSeg3 ? max(4, w * ratio3) : 0

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.08))

                HStack(spacing: 1.5) {
                    if seg1 > 0 {
                        Rectangle()
                            .fill(AdeckHighlight.accent)
                            .frame(width: min(w, seg1))
                    }
                    if seg2 > 0 {
                        Rectangle()
                            .fill(Color(red: 0.16, green: 0.72, blue: 0.56))
                            .frame(width: min(max(0, w - seg1), seg2))
                    }
                    if seg3 > 0 {
                        Rectangle()
                            .fill(Color.secondary.opacity(0.65))
                            .frame(width: min(max(0, w - seg1 - seg2), seg3))
                    }
                }
                .clipShape(Capsule())
            }
        }
        .frame(height: 5)
    }

    private var resourceColumnHeaders: some View {
        let allGroups = [resourceMonitor.snapshot.adeckGroup]
            + resourceMonitor.snapshot.agentGroups
            + resourceMonitor.snapshot.terminalGroups
        let expandableIDs = Set(allGroups.filter { !$0.children.isEmpty }.map(\.id))
        let allExpanded = !expandableIDs.isEmpty && expandableIDs.isSubset(of: expandedResourceGroupIDs)

        return HStack(spacing: 6) {
            sortHeaderButton(
                title: String(localized: "Name"),
                column: .name,
                width: nil,
                alignment: .leading
            )

            Button {
                if allExpanded {
                    expandedResourceGroupIDs.removeAll()
                } else {
                    expandedResourceGroupIDs.formUnion(expandableIDs)
                }
            } label: {
                Image(systemName: allExpanded ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(allExpanded
                  ? String(localized: "Collapse All")
                  : String(localized: "Expand All"))

            Spacer(minLength: 6)

            sortHeaderButton(title: String(localized: "CPU"), column: .cpu, width: 52)
            sortHeaderButton(title: String(localized: "Memory"), column: .memory, width: 72)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private func sortHeaderButton(
        title: String,
        column: ResourceSortColumn,
        width: CGFloat?,
        alignment: Alignment = .trailing
    ) -> some View {
        let isActive = resourceMonitor.sortColumn == column
        return Button {
            resourceMonitor.toggleSort(column: column)
        } label: {
            HStack(spacing: 2) {
                if isActive {
                    Image(systemName: resourceMonitor.sortAscending ? "arrow.up" : "arrow.down")
                        .font(.system(size: 8.5, weight: .semibold))
                }
                Text(verbatim: title)
                    .font(.system(size: 10.5, weight: isActive ? .semibold : .medium))
            }
            .foregroundStyle(isActive ? .primary : .secondary)
            .frame(width: width, alignment: alignment)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func resourceTreeBody(_ snap: GlobalResourceSnapshot) -> some View {
        resourceGroupSection(snap.adeckGroup)

        let sortedAgents = GlobalResourceTreeBuilder.sortGroups(
            snap.agentGroups,
            by: resourceMonitor.sortColumn,
            ascending: resourceMonitor.sortAscending
        )
        let sortedTerminals = GlobalResourceTreeBuilder.sortGroups(
            snap.terminalGroups,
            by: resourceMonitor.sortColumn,
            ascending: resourceMonitor.sortAscending
        )

        if sortedAgents.isEmpty && sortedTerminals.isEmpty {
            Text(String(localized: "No workspaces or agents running"))
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
        } else {
            ForEach(sortedAgents) { group in
                resourceGroupSection(group)
            }
            ForEach(sortedTerminals) { group in
                resourceGroupSection(group)
            }
        }
    }

    private func resourceGroupSection(_ group: ResourceGroupRow) -> some View {
        let isExpanded = expandedResourceGroupIDs.contains(group.id)
        let hasChildren = !group.children.isEmpty
        let sortedChildren: [ResourceProcessRow] = {
            if group.category == .adeck {
                return group.children
            }
            return GlobalResourceTreeBuilder.sortProcessRows(
                group.children,
                by: resourceMonitor.sortColumn,
                ascending: resourceMonitor.sortAscending
            )
        }()

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    guard hasChildren else { return }
                    if isExpanded {
                        expandedResourceGroupIDs.remove(group.id)
                    } else {
                        expandedResourceGroupIDs.insert(group.id)
                    }
                } label: {
                    Image(systemName: hasChildren ? (isExpanded ? "chevron.down" : "chevron.right") : "circle.fill")
                        .font(.system(size: hasChildren ? 9 : 4, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12, height: 14, alignment: .center)
                }
                .buttonStyle(.plain)

                if group.origin == .adeckDaemon {
                    AdeckDaemonIcon(size: 13, style: .branded)
                        .frame(width: 13, alignment: .center)
                } else if let brand = group.brandSource {
                    AgentBrandIcon(source: brand, size: 13)
                } else if group.category == .otherTerminals {
                    Image(systemName: "terminal")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(group.origin == .agenticLauncher ? AdeckHighlight.foreground : Color.secondary)
                        .frame(width: 13, alignment: .center)
                }

                Button {
                    if resourceMonitor.focusResourceGroup(group) {
                        onDismiss()
                    } else if hasChildren {
                        if isExpanded {
                            expandedResourceGroupIDs.remove(group.id)
                        } else {
                            expandedResourceGroupIDs.insert(group.id)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: group.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if group.origin == .agenticLauncher {
                            resourceOriginBadge(
                                text: "AL",
                                tint: AdeckHighlight.foreground,
                                helpText: String(localized: "Agentic Launcher Terminal")
                            )
                        } else if group.origin == .quickTerminal {
                            resourceOriginBadge(
                                text: String(localized: "resources.badge.quickTerminal", defaultValue: "Quick"),
                                tint: .secondary,
                                helpText: String(localized: "Quick Terminal")
                            )
                        }
                        if let agentLabel = group.agentLabel, !agentLabel.isEmpty {
                            resourceOriginBadge(
                                text: agentLabel,
                                tint: Color(red: 0.16, green: 0.72, blue: 0.56),
                                helpText: nil
                            )
                        }
                        if let statusLabel = group.statusLabel, !statusLabel.isEmpty {
                            resourceOriginBadge(
                                text: statusLabel,
                                tint: .orange,
                                helpText: nil
                            )
                        }
                        if let subtitle = group.subtitle, !subtitle.isEmpty {
                            Text(verbatim: subtitle)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Text(verbatim: GlobalResourceTreeBuilder.formatCompactCPU(group.cpuPercent))
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 52, alignment: .trailing)

                Text(verbatim: TabResourceFormatter.formatMemory(group.memoryBytes))
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.primary)
                    .frame(width: 72, alignment: .trailing)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .help(group.workingDirectory ?? group.title)
            .contextMenu {
                resourceGroupContextMenu(group: group, hasChildren: hasChildren, isExpanded: isExpanded)
            }

            if isExpanded && hasChildren {
                ForEach(sortedChildren) { child in
                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            if child.kind == .gpuBuffer {
                                Image(systemName: "display")
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(.tertiary)
                            } else if child.kind == .terminalBuffer {
                                Image(systemName: "memorychip")
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(.tertiary)
                            }
                            Text(verbatim: child.name)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if child.kind == .process, child.pid > 0 {
                                Text(verbatim: "(\(child.pid))")
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .fixedSize()
                            }
                        }
                        .padding(.leading, 22)

                        Spacer(minLength: 6)

                        Text(verbatim: GlobalResourceTreeBuilder.formatCompactCPU(child.cpuPercent))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .frame(width: 52, alignment: .trailing)

                        Text(verbatim: TabResourceFormatter.formatMemory(child.memoryBytes))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 72, alignment: .trailing)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .help(childProcessTooltip(child))
                    .contextMenu {
                        resourceChildContextMenu(child)
                    }
                }
            }
        }
    }

    private func childProcessTooltip(_ child: ResourceProcessRow) -> String {
        guard child.kind == .process, child.pid > 0 else { return child.name }
        if let path = child.executablePath, !path.isEmpty {
            return "\(child.name) · PID \(child.pid)\n\(path)"
        }
        return "\(child.name) · PID \(child.pid)"
    }

    @ViewBuilder
    private func resourceGroupContextMenu(
        group: ResourceGroupRow,
        hasChildren: Bool,
        isExpanded: Bool
    ) -> some View {
        if group.origin != .app {
            Button {
                if resourceMonitor.focusResourceGroup(group) {
                    onDismiss()
                }
            } label: {
                Label(String(localized: "Focus Terminal"), systemImage: "macwindow")
            }
        }

        if hasChildren {
            Button {
                if isExpanded {
                    expandedResourceGroupIDs.remove(group.id)
                } else {
                    expandedResourceGroupIDs.insert(group.id)
                }
            } label: {
                Label(
                    isExpanded ? String(localized: "Collapse") : String(localized: "Expand"),
                    systemImage: isExpanded ? "chevron.up" : "chevron.down"
                )
            }
        }

        if let cwd = group.workingDirectory, !cwd.isEmpty {
            Divider()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(cwd, forType: .string)
            } label: {
                Label(String(localized: "Copy Working Directory"), systemImage: "doc.on.doc")
            }
            if FileManager.default.fileExists(atPath: cwd) {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: cwd)])
                } label: {
                    Label(String(localized: "Reveal in Finder"), systemImage: "folder")
                }
            }
        }

        if let sessionID = group.sessionID, !sessionID.isEmpty {
            Divider()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(sessionID, forType: .string)
            } label: {
                Label(String(localized: "Copy Session ID"), systemImage: "number")
            }
            if let brand = group.brandSource,
               let resumeCmd = AgentResumeCommand.command(agentID: brand, sessionID: sessionID) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(resumeCmd, forType: .string)
                } label: {
                    Label(String(localized: "Copy Resume Command"), systemImage: "terminal")
                }
            }
            if let brand = group.brandSource {
                Button {
                    _ = AgentSessionActions.interruptLiveSession(agentID: brand, sessionID: sessionID)
                } label: {
                    Label(String(localized: "Interrupt Agent"), systemImage: "stop.circle")
                }
            }
        }

        if let terminalCtrl = resourceMonitor.controller(for: group) as? TerminalController {
            Divider()
            if !terminalCtrl.isHibernated, AgentSessionActions.binding(for: terminalCtrl) != nil {
                Button {
                    _ = AgentHibernationController.shared.hibernateIfEligible(
                        controller: terminalCtrl,
                        manual: true
                    )
                    resourceMonitor.refreshNow()
                } label: {
                    Label(String(localized: "Sleep Agent Tab"), systemImage: "moon.zzz")
                }
            }
            Button(role: .destructive) {
                onDismiss()
                terminalCtrl.closeTab(nil)
            } label: {
                Label(String(localized: "Close Tab"), systemImage: "xmark")
            }
        }
    }

    @ViewBuilder
    private func resourceChildContextMenu(_ child: ResourceProcessRow) -> some View {
        if child.kind == .process, child.pid > 0 {
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(String(child.pid), forType: .string)
            } label: {
                Label(String(localized: "Copy PID"), systemImage: "number")
            }

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(child.name, forType: .string)
            } label: {
                Label(String(localized: "Copy Process Name"), systemImage: "doc.on.doc")
            }

            if let path = child.executablePath, !path.isEmpty {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(path, forType: .string)
                } label: {
                    Label(String(localized: "Copy Executable Path"), systemImage: "folder")
                }
            }

            if child.pid != getpid() {
                Divider()
                Button(role: .destructive) {
                    confirmAndTerminate(child, force: false)
                } label: {
                    Label(String(localized: "Terminate Process"), systemImage: "stop.circle")
                }
                Button(role: .destructive) {
                    confirmAndTerminate(child, force: true)
                } label: {
                    Label(String(localized: "Force Kill Process"), systemImage: "xmark.octagon")
                }
            }
        } else {
            Button {
                let text = "\(child.name) · \(TabResourceFormatter.formatMemory(child.memoryBytes))"
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            } label: {
                Label(String(localized: "Copy"), systemImage: "doc.on.doc")
            }
        }
    }

    private func confirmAndTerminate(_ child: ResourceProcessRow, force: Bool) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = force
            ? String(
                format: String(localized: "Force kill \"%@\" (PID %lld)?"),
                child.name,
                Int64(child.pid)
            )
            : String(
                format: String(localized: "Terminate \"%@\" (PID %lld)?"),
                child.name,
                Int64(child.pid)
            )
        alert.informativeText = force
            ? String(localized: "This immediately sends SIGKILL and may lose unsaved work.")
            : String(localized: "This sends SIGTERM to stop the process.")
        alert.addButton(withTitle: force ? String(localized: "Force Kill") : String(localized: "Terminate"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            _ = resourceMonitor.terminateProcess(
                pid: child.pid,
                expectedStartTime: child.startTime,
                force: force
            )
        }
    }

    @ViewBuilder
    private func resourceOriginBadge(
        text: String,
        tint: Color,
        helpText: String?
    ) -> some View {
        let badge = Text(verbatim: text)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .background(
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .fill(tint.opacity(0.14))
            )
            .fixedSize(horizontal: true, vertical: false)

        if let helpText {
            badge.help(helpText)
        } else {
            badge
        }
    }
}
#endif
