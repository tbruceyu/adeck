import AppKit
import Charts
import AdeckHUD
import AdeckCore
import Combine
import SwiftUI

@MainActor
final class TokenUsageWindowController: NSWindowController, NSWindowDelegate {
    static let shared = TokenUsageWindowController()

    private let model = TokenUsageDashboardModel()

    private init() {
        let window = EscapeClosableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        window.title = String(localized: "Token Usage")
        window.identifier = .init(rawValue: "dev.adeck.mac.tokenUsage")
        window.minSize = NSSize(width: 740, height: 540)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        IsolatedPreviewHost.applyChrome(to: window)
        window.contentView = NSHostingView(rootView: TokenUsageDashboardView(model: model))
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present(over anchor: NSWindow? = nil) {
        if EmbeddedToolTabManager.shared.openTokenUsage(over: anchor) {
            return
        }
        presentInFloatingWindow()
    }

    func presentInFloatingWindow() {
        guard let window else { return }
        IsolatedPreviewHost.applyChrome(to: window)
        if !window.isVisible { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        model.reload()
    }
}

@MainActor
final class TokenUsageDashboardModel: ObservableObject {
    @Published var timeRange: TokenUsageTimeRange = .last7Days {
        didSet { recomputeReport() }
    }
    @Published var selectedAgentID: String? = nil {
        didSet { recomputeReport() }
    }
    @Published var chartMetric: TokenUsageChartMetric = .tokens
    @Published private(set) var report: TokenUsageReport = .empty
    @Published private(set) var isLoading = false
    @Published private(set) var didLoad = false

    private var cachedInputs: [TokenUsageSessionInput] = []
    private var loadTask: Task<Void, Never>?
    private var recomputeTask: Task<Void, Never>?
    private var turnEnrichTask: Task<Void, Never>?
    private var ledgerObserver: AnyCancellable?

    init() {
        ledgerObserver = Publishers.Merge(
            NotificationCenter.default.publisher(for: AgentTokenLedger.didUpdateNotification),
            NotificationCenter.default.publisher(for: AdeckDaemonTokenUsageReader.didUpdateNotification)
        )
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.reload()
            }
    }

    func loadIfNeeded() {
        guard !didLoad && !isLoading else { return }
        reload()
    }

    func reload() {
        loadTask?.cancel()
        recomputeTask?.cancel()
        turnEnrichTask?.cancel()
        isLoading = true
        let range = timeRange
        let agentID = selectedAgentID
        loadTask = Task.detached(priority: .userInitiated) {
            let inputs = await TokenUsageAggregator.collectInputsAsync()
            guard !Task.isCancelled else { return }
            let computed = TokenUsageAggregator.aggregate(
                inputs: inputs,
                timeRange: range,
                selectedAgentID: agentID
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.cachedInputs = inputs
                self.report = computed
                self.isLoading = false
                self.didLoad = true
                self.enrichTopSessionsIfNeeded(for: computed)
            }
        }
    }

    private func recomputeReport() {
        guard didLoad else { return }
        recomputeTask?.cancel()
        turnEnrichTask?.cancel()
        let inputs = cachedInputs
        let range = timeRange
        let agentID = selectedAgentID
        recomputeTask = Task.detached(priority: .userInitiated) {
            let computed = TokenUsageAggregator.aggregate(
                inputs: inputs,
                timeRange: range,
                selectedAgentID: agentID
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.timeRange == range,
                      self.selectedAgentID == agentID else { return }
                self.report = computed
                self.enrichTopSessionsIfNeeded(for: computed)
            }
        }
    }

    private func enrichTopSessionsIfNeeded(for baseReport: TokenUsageReport) {
        let needsResolution = baseReport.topSessions.contains { session in
            guard session.conversationTurnCount == nil,
                  let record = session.record else { return false }
            return !record.isRemote && !record.transcriptPath.isEmpty
        }
        guard needsResolution else { return }

        turnEnrichTask?.cancel()
        let expectedRange = baseReport.timeRange
        let expectedAgentID = baseReport.selectedAgentID
        turnEnrichTask = Task.detached(priority: .utility) {
            let enriched = TokenUsageAggregator.enrichTopSessionTurnCounts(for: baseReport)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.timeRange == expectedRange,
                      self.selectedAgentID == expectedAgentID else { return }
                self.report = enriched
            }
        }
    }
}

struct TokenUsageDashboardView: View {
    @ObservedObject var model: TokenUsageDashboardModel
    @State private var hoveredBucketLabel: String?
    @State private var showAllModels = false
    @State private var sessionSearchQuery = ""
    @State private var sessionSearchFocusTrigger = 0
    @FocusState private var isSessionSearchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { model.loadIfNeeded() }
        .background {
            Button("") {
                sessionSearchFocusTrigger &+= 1
            }
            .keyboardShortcut("f", modifiers: .command)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Token Usage")
                    .font(.system(size: 17, weight: .semibold))
                Text("Aggregated token consumption and estimated API cost across all agents.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            Picker("", selection: $model.timeRange) {
                ForEach(TokenUsageTimeRange.allCases) { range in
                    Text(range.localizedTitle).tag(range)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 270)

            agentFilterMenu

            Button {
                AgentSessionHistoryWindowController.shared.present()
            } label: {
                Label(String(localized: "Session History"), systemImage: "clock.arrow.circlepath")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .help(String(localized: "Open Session History"))

            Button {
                model.reload()
            } label: {
                if model.isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 16, height: 16)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .keyboardShortcut("r", modifiers: .command)
            .disabled(model.isLoading)
            .help(String(localized: "Refresh token usage (⌘R)"))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var agentFilterMenu: some View {
        Menu {
            Button {
                model.selectedAgentID = nil
            } label: {
                if model.selectedAgentID == nil {
                    Label(String(localized: "All Agents"), systemImage: "checkmark")
                } else {
                    Text(String(localized: "All Agents"))
                }
            }

            if !model.report.availableAgents.isEmpty {
                Divider()
                ForEach(model.report.availableAgents) { agent in
                    Button {
                        model.selectedAgentID = agent.id
                    } label: {
                        if model.selectedAgentID == agent.id {
                            Label(agent.displayName, systemImage: "checkmark")
                        } else {
                            Text(agent.displayName)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                if let id = model.selectedAgentID,
                   let selected = model.report.availableAgents.first(where: { $0.id == id }) {
                    Circle()
                        .fill(selected.color)
                        .frame(width: 7, height: 7)
                    Text(selected.displayName)
                        .font(.system(size: 12, weight: .medium))
                } else {
                    Text(String(localized: "All Agents"))
                        .font(.system(size: 12, weight: .medium))
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.primary.opacity(0.10), lineWidth: 1)
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if model.isLoading && !model.didLoad {
            VStack(spacing: 10) {
                Spacer()
                ProgressView().controlSize(.regular)
                Text("Calculating token usage…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if shouldShowCursorNote {
                        cursorTrackingNote
                    }

                    kpiGrid

                    if model.report.overview.totalTokens == 0 {
                        emptyStateCard
                    } else {
                        trendChartCard
                        breakdownRow
                        topSessionsCard
                    }

                    footerDisclaimer
                }
                .padding(18)
            }
        }
    }

    private var shouldShowCursorNote: Bool {
        guard model.report.hasCursorSessionsWithoutData else { return false }
        return model.selectedAgentID == nil || model.selectedAgentID == "cursor"
    }

    private var cursorTrackingNote: some View {
        HStack(spacing: 9) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(AdeckHighlight.foreground)
            Text("Cursor does not store token counts for older transcripts. New Cursor turns are tracked automatically in real time via Adeck hooks and CLI streams.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(AdeckHighlight.accent.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(AdeckHighlight.accent.opacity(0.20), lineWidth: 1)
        )
    }

    // MARK: - KPI Cards

    private var kpiGrid: some View {
        let overview = model.report.overview
        let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 4)

        return LazyVGrid(columns: columns, spacing: 12) {
            kpiCard(
                title: String(localized: "Total Tokens"),
                value: overview.totalTokens > 0
                    ? AgentTokenUsage.formatCount(overview.totalTokens)
                    : "0",
                subtitle: String(
                    format: String(localized: "In %@ · Out %@"),
                    AgentTokenUsage.formatCount(overview.inputTokens),
                    AgentTokenUsage.formatCount(overview.outputTokens)
                ),
                icon: "chart.bar.doc.horizontal",
                accent: AdeckHighlight.foreground
            )

            kpiCard(
                title: String(localized: "Estimated Cost"),
                value: overview.hasPricedUsage
                    ? AgentModelPricing.formatUSD(overview.estimatedCostUSD)
                    : "—",
                subtitle: overview.hasUnpricedModels && overview.hasPricedUsage
                    ? String(localized: "Partial · some models unpriced")
                    : String(localized: "API list-price estimate"),
                icon: "dollarsign.circle",
                accent: .green
            )

            kpiCard(
                title: String(localized: "Cache Hit Rate"),
                value: overview.cacheHitPercent.map { "\($0)%" } ?? "—",
                subtitle: overview.reportsCache
                    ? String(
                        format: String(localized: "%@ cached input"),
                        AgentTokenUsage.formatCount(overview.cacheReadTokens)
                    )
                    : String(localized: "Not reported by agent"),
                icon: "bolt.horizontal.circle",
                accent: .orange
            )

            kpiCard(
                title: String(localized: "Sessions"),
                value: "\(overview.sessionCount)",
                subtitle: String(
                    format: String(localized: "%@ model calls"),
                    Self.formatInteger(overview.callCount)
                ),
                icon: "bubble.left.and.bubble.right",
                accent: .purple
            )
        }
    }

    private func kpiCard(
        title: String,
        value: String,
        subtitle: String,
        icon: String,
        accent: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(accent)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Text(value)
                .font(.system(size: 22, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            Text(subtitle)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(13)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    // MARK: - Trend Chart

    private var trendChartCard: some View {
        let nonEmptySegments = model.report.chartSegments.filter { $0.source.id != "__empty__" }
        let orderedAgents = model.report.byAgent.map(\.source)

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("Usage Trend")
                    .font(.system(size: 13.5, weight: .semibold))

                if let hoveredLabel = hoveredBucketLabel,
                   let summary = hoveredBucketSummary(for: hoveredLabel) {
                    Text(summary)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }

                Spacer()

                Picker("", selection: $model.chartMetric) {
                    ForEach(TokenUsageChartMetric.allCases) { metric in
                        Text(metric.localizedTitle).tag(metric)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)
            }

            if nonEmptySegments.isEmpty {
                Text("No usage in the selected time range.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                Chart(model.report.chartSegments) { segment in
                    let yVal: Double = model.chartMetric == .tokens
                        ? Double(segment.totalTokens)
                        : segment.estimatedCostUSD
                    if segment.source.id == "__empty__" {
                        BarMark(
                            x: .value("Time", segment.bucketLabel),
                            y: .value("Value", 0)
                        )
                        .foregroundStyle(.clear)
                    } else {
                        BarMark(
                            x: .value("Time", segment.bucketLabel),
                            y: .value("Value", yVal)
                        )
                        .foregroundStyle(by: .value("Agent", segment.source.displayName))
                        .cornerRadius(3)
                    }
                }
                .chartForegroundStyleScale(
                    domain: orderedAgents.map(\.displayName),
                    range: orderedAgents.map(\.color)
                )
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                            .foregroundStyle(Color.primary.opacity(0.10))
                        AxisValueLabel {
                            if let d = value.as(Double.self) {
                                Text(formatChartAxisValue(d))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: xAxisTickLabels) { value in
                        AxisValueLabel {
                            if let label = value.as(String.self) {
                                Text(label)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .chartLegend(position: .bottom, alignment: .leading, spacing: 10)
                .chartOverlay { proxy in
                    GeometryReader { geo in
                        Rectangle()
                            .fill(.clear)
                            .contentShape(Rectangle())
                            .onContinuousHover { phase in
                                switch phase {
                                case .active(let location):
                                    guard let plotFrame = proxy.plotFrame else {
                                        hoveredBucketLabel = nil
                                        return
                                    }
                                    let origin = geo[plotFrame].origin
                                    let xPos = location.x - origin.x
                                    hoveredBucketLabel = proxy.value(atX: xPos, as: String.self)
                                case .ended:
                                    hoveredBucketLabel = nil
                                }
                            }
                    }
                }
                .frame(height: 205)
            }
        }
        .padding(14)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var xAxisTickLabels: [String] {
        var seen = Set<String>()
        var labels: [String] = []
        for seg in model.report.chartSegments {
            if seen.insert(seg.bucketLabel).inserted {
                labels.append(seg.bucketLabel)
            }
        }
        guard labels.count > 10 else { return labels }
        let step = max(1, labels.count / 8)
        return labels.enumerated().compactMap { idx, label in
            (idx % step == 0 || idx == labels.count - 1) ? label : nil
        }
    }

    private func hoveredBucketSummary(for label: String) -> String? {
        let matching = model.report.chartSegments.filter {
            $0.bucketLabel == label && $0.source.id != "__empty__"
        }
        guard !matching.isEmpty else { return nil }
        let total = matching.reduce(UInt64(0)) { $0 + $1.totalTokens }
        let cost = matching.reduce(0.0) { $0 + $1.estimatedCostUSD }
        if cost > 0 {
            return "\(label) · \(AgentTokenUsage.formatCount(total)) · \(AgentModelPricing.formatUSD(cost))"
        }
        return "\(label) · \(AgentTokenUsage.formatCount(total))"
    }

    private func formatChartAxisValue(_ value: Double) -> String {
        switch model.chartMetric {
        case .tokens:
            return AgentTokenUsage.formatCount(UInt64(max(0, value.rounded())))
        case .cost:
            if value == 0 { return "$0" }
            if value < 1 { return String(format: "$%.2f", value) }
            return String(format: "$%.0f", value)
        }
    }

    // MARK: - Breakdown Row

    private var breakdownRow: some View {
        HStack(alignment: .top, spacing: 14) {
            byAgentCard
            byModelCard
        }
    }

    private var byAgentCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("By Agent")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                if model.selectedAgentID != nil {
                    Button(String(localized: "Show All")) {
                        model.selectedAgentID = nil
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AdeckHighlight.foreground)
                }
            }

            if model.report.byAgent.isEmpty {
                Text("No agent data")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                VStack(spacing: 9) {
                    ForEach(model.report.byAgent) { item in
                        Button {
                            if model.selectedAgentID == item.source.id {
                                model.selectedAgentID = nil
                            } else {
                                model.selectedAgentID = item.source.id
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    AgentBrandIcon(
                                        source: item.source.id,
                                        size: 14,
                                        fallbackColor: item.source.color
                                    )
                                    Text(item.source.displayName)
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                    Text("· \(item.sessionCount)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(AgentTokenUsage.formatCount(item.totalTokens))
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    if let cost = item.estimatedCostUSD {
                                        Text(AgentModelPricing.formatUSD(cost))
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .frame(minWidth: 52, alignment: .trailing)
                                    }
                                }

                                progressBar(share: item.share, color: item.source.color)

                                HStack(spacing: 8) {
                                    Text(String(
                                        format: String(localized: "In %@ · Out %@"),
                                        AgentTokenUsage.formatCount(item.inputTokens),
                                        AgentTokenUsage.formatCount(item.outputTokens)
                                    ))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    if let hit = item.cacheHitPercent {
                                        Text(String(format: String(localized: "Cache %lld%%"), Int64(hit)))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("\(Int((item.share * 100).rounded()))%")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                model.selectedAgentID = model.selectedAgentID == item.source.id ? nil : item.source.id
                            } label: {
                                Label(
                                    model.selectedAgentID == item.source.id
                                        ? String(localized: "Clear Agent Filter")
                                        : String(localized: "Filter by Agent"),
                                    systemImage: "line.3.horizontal.decrease.circle"
                                )
                            }
                            Button {
                                var parts = [
                                    item.source.displayName,
                                    AgentTokenUsage.formatCount(item.totalTokens),
                                ]
                                if let cost = item.estimatedCostUSD {
                                    parts.append(AgentModelPricing.formatUSD(cost))
                                }
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(parts.joined(separator: " · "), forType: .string)
                            } label: {
                                Label(String(localized: "Copy Usage Summary"), systemImage: "doc.on.doc")
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(14)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var byModelCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("By Model")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                if model.report.byModel.count > 10 {
                    Button {
                        showAllModels.toggle()
                    } label: {
                        Text(showAllModels
                             ? String(localized: "Show Top 10")
                             : String(localized: "Show All"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(AdeckHighlight.foreground)
                    }
                    .buttonStyle(.plain)
                }
                Text("\(model.report.byModel.count)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            if model.report.byModel.isEmpty {
                Text("No model data")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                let displayedModels = showAllModels
                    ? model.report.byModel
                    : Array(model.report.byModel.prefix(10))
                VStack(spacing: 9) {
                    ForEach(displayedModels) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(item.model)
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(AgentTokenUsage.formatCount(item.totalTokens))
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                Text(item.estimatedCostUSD.map(AgentModelPricing.formatUSD) ?? "—")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 52, alignment: .trailing)
                            }

                            progressBar(share: item.share, color: AdeckHighlight.accent)

                            HStack(spacing: 8) {
                                Text(String(
                                    format: String(localized: "In %@ · Out %@"),
                                    AgentTokenUsage.formatCount(item.inputTokens),
                                    AgentTokenUsage.formatCount(item.outputTokens)
                                ))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                if let hit = item.cacheHitPercent {
                                    Text(String(format: String(localized: "Cache %lld%%"), Int64(hit)))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("\(Int((item.share * 100).rounded()))%")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                        .contextMenu {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(item.model, forType: .string)
                            } label: {
                                Label(String(localized: "Copy Model Name"), systemImage: "doc.on.doc")
                            }
                            Button {
                                var parts = [item.model, AgentTokenUsage.formatCount(item.totalTokens)]
                                if let cost = item.estimatedCostUSD {
                                    parts.append(AgentModelPricing.formatUSD(cost))
                                }
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(parts.joined(separator: " · "), forType: .string)
                            } label: {
                                Label(String(localized: "Copy Usage Summary"), systemImage: "chart.bar")
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(14)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private func progressBar(share: Double, color: Color) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.07))
                Capsule()
                    .fill(color.opacity(0.85))
                    .frame(width: max(4, geo.size.width * min(1, max(0, share))))
            }
        }
        .frame(height: 5)
    }

    // MARK: - Top Sessions

    private var filteredTopSessions: [TokenUsageSessionSummary] {
        let query = sessionSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.report.topSessions }
        return model.report.topSessions.filter { session in
            session.title.localizedCaseInsensitiveContains(query)
                || session.source.displayName.localizedCaseInsensitiveContains(query)
                || (session.adeckDaemon?.botName?.localizedCaseInsensitiveContains(query) == true)
                || (session.adeckDaemon?.executorID?.localizedCaseInsensitiveContains(query) == true)
                || (session.model?.localizedCaseInsensitiveContains(query) == true)
                || session.directoryPath.localizedCaseInsensitiveContains(query)
                || session.sessionID.localizedCaseInsensitiveContains(query)
                || session.id.localizedCaseInsensitiveContains(query)
        }
    }

    private var topSessionsCard: some View {
        let displayed = filteredTopSessions
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Top Sessions")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    TextField(String(localized: "Filter sessions…"), text: $sessionSearchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                        .frame(width: 160)
                        .focused($isSessionSearchFocused)
                        .autoFocusOnAppear(
                            $isSessionSearchFocused,
                            enabled: false,
                            trigger: sessionSearchFocusTrigger
                        )
                    if !sessionSearchQuery.isEmpty {
                        Button {
                            sessionSearchQuery = ""
                            sessionSearchFocusTrigger &+= 1
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
                Text(String(
                    format: String(localized: "Showing top %lld"),
                    Int64(displayed.count)
                ))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
            }

            VStack(spacing: 4) {
                ForEach(displayed) { session in
                    TokenUsageSessionRow(session: session)
                }
            }
        }
        .padding(14)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    // MARK: - Empty State & Footer

    private var emptyStateCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text("No token usage recorded in this period")
                .font(.system(size: 14, weight: .medium))
            Text("Run Claude Code, Codex, Cursor, Gemini, Antigravity, OpenCode, or Bot sessions to see aggregated statistics here.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var footerDisclaimer: some View {
        Text("Costs are estimated from public API list prices and may differ from subscription plans or enterprise billing.")
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 2)
    }

    // MARK: - Styling Helpers

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
    }

    private static func formatInteger(_ value: UInt64) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }
}

private struct TokenUsageSessionRow: View {
    let session: TokenUsageSessionSummary
    @State private var hovering = false

    private var canOpenSession: Bool {
        session.record != nil || session.isAdeckDaemon
    }

    private func openSession() {
        if let record = session.record {
            AgentSessionDetailWindowController.present(
                record: record,
                workingDirectory: session.directoryPath.isEmpty ? nil : session.directoryPath,
                over: NSApp.currentEvent?.window ?? NSApp.keyWindow
            )
        } else if session.isAdeckDaemon {
            NotificationCenter.default.post(
                name: Notification.Name("dev.adeck.mac.adeckDaemon.openSession"),
                object: nil,
                userInfo: ["conversationID": session.sessionID]
            )
        }
    }

    var body: some View {
        Button {
            openSession()
        } label: {
            HStack(spacing: 10) {
                AgentBrandIcon(
                    source: session.source.id,
                    size: 15,
                    fallbackColor: session.source.color
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(session.title)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    HStack(spacing: 6) {
                        Text(session.source.displayName)
                            .foregroundStyle(session.source.color)
                        if let botName = session.adeckDaemon?.botName, !botName.isEmpty {
                            Text("·")
                                .foregroundStyle(.tertiary)
                            Text("#\(botName)")
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if let executorID = session.adeckDaemon?.executorID,
                           !executorID.isEmpty,
                           executorID.caseInsensitiveCompare(session.model ?? "") != .orderedSame {
                            Text("·")
                                .foregroundStyle(.tertiary)
                            Text(executorID)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if let model = session.model, !model.isEmpty {
                            Text("·")
                                .foregroundStyle(.tertiary)
                            Text(model)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if !session.directoryPath.isEmpty {
                            Text("·")
                                .foregroundStyle(.tertiary)
                            Text((session.directoryPath as NSString).abbreviatingWithTildeInPath)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .font(.system(size: 10.5))
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 3) {
                    HStack(spacing: 8) {
                        if let turnBadge = turnBadgeText {
                            Text(turnBadge)
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(
                                    Capsule()
                                        .fill(Color.primary.opacity(0.06))
                                )
                        }
                        Text(AgentTokenUsage.formatCount(session.totalTokens))
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        if let cost = session.estimatedCostUSD {
                            Text(AgentModelPricing.formatUSD(cost))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.green)
                                .frame(minWidth: 52, alignment: .trailing)
                        }
                    }

                    HStack(spacing: 6) {
                        Text(String(
                            format: String(localized: "In %@ · Out %@"),
                            AgentTokenUsage.formatCount(session.inputTokens),
                            AgentTokenUsage.formatCount(session.outputTokens)
                        ))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                        if let hit = session.cacheHitPercent {
                            Text("· \(hit)%")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .help(metricsHelpText)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hovering && canOpenSession
                          ? Color.primary.opacity(0.06)
                          : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canOpenSession)
        .onHover { hovering = $0 }
        .contextMenu {
            if let record = session.record {
                let targetDir = session.directoryPath.isEmpty ? nil : session.directoryPath
                let isActive = AgentSessionActions.isActiveSession(record)
                let supportsRemoteOrLocal = !record.isRemote || record.remoteEndpoint != nil
                let canResume = !record.isSyntheticSessionID
                    && AgentResumeCommand.command(agentID: record.source.id, sessionID: record.id) != nil
                    && supportsRemoteOrLocal
                let canFork = !record.isSyntheticSessionID
                    && AgentResumeCommand.forkCommand(agentID: record.source.id, sessionID: record.id) != nil
                    && supportsRemoteOrLocal

                Button {
                    AgentSessionDetailWindowController.present(
                        record: record,
                        workingDirectory: targetDir,
                        over: NSApp.currentEvent?.window ?? NSApp.keyWindow
                    )
                } label: {
                    Label(String(localized: "Open Session Detail"), systemImage: "doc.text.magnifyingglass")
                }

                if isActive {
                    Button {
                        _ = AgentSessionActions.focusLiveSessionInTerminal(
                            agentID: record.source.id,
                            sessionID: record.id,
                            liveSurfaceID: record.boundLiveSurfaceID
                        )
                    } label: {
                        Label(String(localized: "View in Terminal"), systemImage: "terminal")
                    }
                } else if canResume {
                    Menu {
                        Button {
                            AgentSessionActions.resumeSession(
                                record,
                                workingDirectory: targetDir,
                                target: .newTerminal
                            )
                        } label: {
                            Label(String(localized: "Resume in New Terminal"), systemImage: "plus.square.on.square")
                        }
                        Button {
                            AgentSessionActions.resumeSession(
                                record,
                                workingDirectory: targetDir,
                                target: .visual
                            )
                        } label: {
                            Label(String(localized: "Visual Resume"), systemImage: "sparkles")
                        }
                    } label: {
                        Label(String(localized: "Resume"), systemImage: "arrow.counterclockwise")
                    }
                }

                if canFork {
                    Menu {
                        Button {
                            AgentSessionActions.forkSession(
                                record,
                                workingDirectory: targetDir,
                                target: .newTerminal
                            )
                        } label: {
                            Label(String(localized: "Fork in New Terminal"), systemImage: "plus.square.on.square")
                        }
                        Button {
                            AgentSessionActions.forkSession(
                                record,
                                workingDirectory: targetDir,
                                target: .visual
                            )
                        } label: {
                            Label(String(localized: "Visual Fork"), systemImage: "sparkles")
                        }
                    } label: {
                        Label(String(localized: "Fork Session"), systemImage: "arrow.triangle.branch")
                    }
                }

                if !record.isSyntheticSessionID {
                    Button {
                        AgentHistoryBatchOperations.exportMarkdown(for: [record]) { _ in }
                    } label: {
                        Label(String(localized: "Export as Markdown…"), systemImage: "square.and.arrow.up")
                    }
                }

                if !record.isRemote,
                   AgentHistoryBatchOperations.candidateFilePath(for: record.transcriptPath) != nil {
                    Button {
                        if let transcriptURL = AgentHistoryBatchOperations.resolvedFileURL(for: record.transcriptPath) {
                            NSWorkspace.shared.activateFileViewerSelecting([transcriptURL])
                        }
                    } label: {
                        Label(String(localized: "Reveal Transcript in Finder"), systemImage: "doc")
                    }
                }
                Divider()
            } else if session.isAdeckDaemon {
                Button {
                    openSession()
                } label: {
                    Label(String(localized: "Open Bot Session"), systemImage: "bubble.left.and.text.bubble.right")
                }
                Divider()
            }

            let sessionID = session.record?.id ?? session.sessionID
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(sessionID, forType: .string)
            } label: {
                Label(String(localized: "Copy Session ID"), systemImage: "number")
            }

            if !session.isAdeckDaemon,
               AgentResumeCommand.command(agentID: session.source.id, sessionID: sessionID) != nil {
                Button {
                    if let record = session.record {
                        AgentSessionActions.copyResumeCommand(for: record)
                    } else {
                        AgentSessionActions.copyResumeCommand(
                            agentID: session.source.id,
                            sessionID: sessionID
                        )
                    }
                } label: {
                    Label(String(localized: "Copy Resume Command"), systemImage: "terminal")
                }
            }

            if !session.directoryPath.isEmpty {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(session.directoryPath, forType: .string)
                } label: {
                    Label(String(localized: "Copy Working Directory"), systemImage: "doc.on.doc")
                }
                if FileManager.default.fileExists(atPath: session.directoryPath) {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: session.directoryPath)])
                    } label: {
                        Label(String(localized: "Reveal Directory in Finder"), systemImage: "folder")
                    }
                }
            }

            Divider()

            Button {
                var parts = [
                    session.title,
                    session.source.displayName,
                ]
                if let botName = session.adeckDaemon?.botName, !botName.isEmpty {
                    parts.append("#\(botName)")
                }
                if let turnBadge = turnBadgeText {
                    parts.append(turnBadge)
                }
                parts.append(AgentTokenUsage.formatCount(session.totalTokens))
                if let cost = session.estimatedCostUSD {
                    parts.append(AgentModelPricing.formatUSD(cost))
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(parts.joined(separator: " · "), forType: .string)
            } label: {
                Label(String(localized: "Copy Usage Summary"), systemImage: "chart.bar")
            }
        }
    }

    private var turnBadgeText: String? {
        if let turns = session.conversationTurnCount, turns > 0 {
            if let total = session.totalConversationTurnCount, total > turns {
                return String(
                    format: String(localized: "%lld/%lld turns"),
                    Int64(turns),
                    Int64(total)
                )
            }
            if turns == 1 {
                return String(localized: "1 turn")
            }
            return String(format: String(localized: "%lld turns"), Int64(turns))
        }
        let hasLocalTranscript = session.record.map { !$0.isRemote && !$0.transcriptPath.isEmpty } ?? false
        if session.callCount > 0 && (!hasLocalTranscript || session.conversationTurnCount == 0) {
            if session.callCount == 1 {
                return String(localized: "1 call")
            }
            return String(format: String(localized: "%lld calls"), Int64(session.callCount))
        }
        return nil
    }

    private var metricsHelpText: String {
        var parts: [String] = []
        if let turns = session.conversationTurnCount, turns > 0 {
            if let total = session.totalConversationTurnCount, total > turns {
                if turns == 1 {
                    parts.append(String(
                        format: String(localized: "1 turn in range (%lld total)"),
                        Int64(total)
                    ))
                } else {
                    parts.append(String(
                        format: String(localized: "%lld turns in range (%lld total)"),
                        Int64(turns),
                        Int64(total)
                    ))
                }
            } else if turns == 1 {
                parts.append(String(localized: "1 turn"))
            } else {
                parts.append(String(format: String(localized: "%lld turns"), Int64(turns)))
            }
        }
        if session.callCount > 0 {
            parts.append(String(
                format: String(localized: "%@ model calls"),
                AgentTokenUsage.exact(session.callCount)
            ))
        }
        if let turns = session.conversationTurnCount, turns > 0 {
            let avgTokens = session.totalTokens / UInt64(turns)
            parts.append(String(
                format: String(localized: "%@/turn"),
                AgentTokenUsage.formatCount(avgTokens)
            ))
            if let cost = session.estimatedCostUSD {
                parts.append(String(
                    format: String(localized: "%@/turn"),
                    AgentModelPricing.formatUSD(cost / Double(turns))
                ))
            }
        }
        return parts.joined(separator: " · ")
    }
}
