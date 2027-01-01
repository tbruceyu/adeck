#if os(macOS)
import AppKit
import AdeckHUD
import SwiftUI

/// Canonical projection of context-window occupancy and session token usage
/// shared identically across standard live Agent composers (`AgentDrawerComposerView`)
/// and AdeckDaemon composers (`AdeckDaemonComposerView`).
struct AgentContextSnapshot: Equatable, Sendable {
    enum PressureLevel: Equatable, Sendable {
        case empty
        case normal
        case warning
        case critical
    }

    let usage: AgentTokenUsage?
    let modelDisplayName: String?
    let contextTokens: UInt64
    let windowLimit: UInt64?
    let fraction: Double?
    let percentUsed: Int?

    /// True when reliable single-step context occupancy is available.
    var hasContextOccupancy: Bool {
        usage?.hasContextOccupancy == true
    }

    /// True when either live context occupancy or billed session totals exist.
    var hasData: Bool {
        usage?.hasContextData == true
    }

    var percentLeft: Int? {
        percentUsed.map { max(0, 100 - $0) }
    }

    var pressureLevel: PressureLevel {
        guard let fraction else { return .empty }
        if fraction >= 0.90 { return .critical }
        if fraction >= 0.70 { return .warning }
        return .normal
    }

    var hoverSummary: String {
        guard hasData else {
            return String(localized: "Context window: No usage yet")
        }
        if hasContextOccupancy {
            if let pct = percentUsed, let limit = windowLimit {
                return String(
                    format: String(localized: "Context window: %lld%% used (%@ / %@ tokens)"),
                    Int64(pct),
                    AgentTokenUsage.abbreviate(contextTokens),
                    AgentTokenUsage.abbreviate(limit)
                )
            }
            return String(
                format: String(localized: "Context usage: %@ tokens"),
                AgentTokenUsage.abbreviate(contextTokens)
            )
        }
        if let usage, usage.hasData {
            return String(
                format: String(localized: "Session total: %@ in / %@ out"),
                AgentTokenUsage.abbreviate(usage.inputTokens),
                AgentTokenUsage.abbreviate(usage.outputTokens)
            )
        }
        return String(localized: "Context window: No usage yet")
    }

    var clipboardSummary: String {
        var lines: [String] = []
        if let model = modelDisplayName, !model.isEmpty {
            lines.append("Model: \(model)")
        }
        if hasContextOccupancy {
            if let pct = percentUsed, let limit = windowLimit {
                lines.append(
                    "Context window: \(pct)% used (\(AgentTokenUsage.exact(contextTokens)) / \(AgentTokenUsage.exact(limit)) tokens)"
                )
            } else {
                lines.append("Context tokens: \(AgentTokenUsage.exact(contextTokens))")
            }
        }
        if let usage, usage.hasData {
            lines.append(
                "Session total: \(AgentTokenUsage.exact(usage.inputTokens)) in / \(AgentTokenUsage.exact(usage.outputTokens)) out"
            )
            if usage.reportsCache, let cachePct = usage.lastTurnCacheHitPercent {
                let cached = usage.effectiveCacheHitTokens
                lines.append("Cache hit: \(AgentTokenUsage.exact(cached)) (\(cachePct)%)")
            }
            if let cost = usage.estimatedCostUSD {
                lines.append("Est. cost: \(AgentModelPricing.formatUSD(cost))")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func build(
        usage: AgentTokenUsage?,
        activeModelID: String? = nil,
        activeModelDisplayName: String? = nil
    ) -> AgentContextSnapshot {
        let effectiveModelID = usage?.model ?? activeModelID
        let explicitUsageLimit: UInt64? = {
            if let cw = usage?.contextWindowLimit, cw > 0 { return cw }
            return nil
        }()
        let limit = explicitUsageLimit
            ?? AgentModelPricing.explicitContextWindowQualifier(in: activeModelDisplayName)
            ?? usage?.resolvedContextWindowLimit(fallbackModel: activeModelID)
            ?? AgentModelPricing.contextWindowLimit(for: activeModelID)
        let tokens = usage?.effectiveContextTokens ?? 0
        let fraction: Double? = {
            guard let usage, usage.hasContextOccupancy, let limit, limit > 0 else { return nil }
            return min(1.0, max(0.0, Double(tokens) / Double(limit)))
        }()
        let percent = fraction.map { min(100, max(0, Int(($0 * 100).rounded()))) }
        let displayModel: String? = {
            if let name = activeModelDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                return name
            }
            if let short = usage?.shortModel, !short.isEmpty {
                return short
            }
            if let raw = effectiveModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                return raw.split(separator: "/").last.map(String.init) ?? raw
            }
            return nil
        }()

        return AgentContextSnapshot(
            usage: usage,
            modelDisplayName: displayModel,
            contextTokens: tokens,
            windowLimit: limit,
            fraction: fraction,
            percentUsed: percent
        )
    }
}

/// Shared pure-ring context window indicator for both standard Agent composers
/// and AdeckDaemon composers. Clicking opens an adaptive native Popover with
/// structured context occupancy, session token breakdown, and only fully
/// supported closed-loop actions.
struct AgentContextRingButton: View {
    let snapshot: AgentContextSnapshot
    let palette: CodexThreadPalette
    let isBusy: Bool
    let compactCommand: String?
    var onCompact: (() -> Void)? = nil

    @State private var isPopoverPresented = false
    @State private var isHovering = false

    private var ringTint: Color {
        switch snapshot.pressureLevel {
        case .empty:
            return palette.textDim.opacity(0.45)
        case .normal:
            return palette.textSecondary
        case .warning:
            return Color.orange
        case .critical:
            return Color.red
        }
    }

    private var accessibilityValueText: String {
        if let pct = snapshot.percentUsed {
            return "\(pct)%"
        }
        return String(localized: "No data")
    }

    var body: some View {
        Button {
            isPopoverPresented.toggle()
        } label: {
            ZStack {
                Circle()
                    .stroke(palette.textDim.opacity(palette.isDark ? 0.28 : 0.24), lineWidth: 2.1)
                if let fraction = snapshot.fraction, fraction > 0 {
                    Circle()
                        .trim(from: 0, to: max(0.03, fraction))
                        .stroke(
                            ringTint,
                            style: StrokeStyle(lineWidth: 2.1, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.22), value: fraction)
                }
            }
            .frame(width: 14, height: 14)
            .frame(width: 24, height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        isPopoverPresented || isHovering
                            ? palette.hoverBg.opacity(0.85)
                            : Color.clear
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovering = hovering
        }
        .help(snapshot.hoverSummary)
        .accessibilityLabel(String(localized: "Context window"))
        .accessibilityValue(accessibilityValueText)
        .popover(isPresented: $isPopoverPresented, arrowEdge: .top) {
            AgentContextPopoverView(
                snapshot: snapshot,
                palette: palette,
                isBusy: isBusy,
                compactCommand: compactCommand,
                onCompact: onCompact.map { handler in
                    {
                        isPopoverPresented = false
                        handler()
                    }
                }
            )
        }
    }
}

struct AgentContextPopoverView: View {
    let snapshot: AgentContextSnapshot
    let palette: CodexThreadPalette
    let isBusy: Bool
    let compactCommand: String?
    let onCompact: (() -> Void)?

    @State private var didCopySummary = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var hoveringCompact = false
    @State private var hoveringCopy = false

    private var accentColor: Color {
        switch snapshot.pressureLevel {
        case .empty:
            return palette.textDim
        case .normal:
            return AdeckHighlight.accent
        case .warning:
            return Color.orange
        case .critical:
            return Color.red
        }
    }

    private var showsCompactAction: Bool {
        compactCommand != nil && onCompact != nil
    }

    private var showsAnyAction: Bool {
        showsCompactAction || snapshot.hasData
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerSection

            if let usage = snapshot.usage, usage.hasData {
                Rectangle()
                    .fill(palette.border)
                    .frame(height: 1)
                breakdownSection(usage: usage)
            }

            if snapshot.pressureLevel == .warning || snapshot.pressureLevel == .critical {
                pressureAdvisoryBanner
            }

            if showsAnyAction {
                Rectangle()
                    .fill(palette.border)
                    .frame(height: 1)
                actionsSection
            }
        }
        .padding(12)
        .frame(width: 296)
        .background(palette.cardBg)
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(String(localized: "Context window"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)

                Spacer(minLength: 4)

                if let pct = snapshot.percentUsed {
                    Text(String(format: String(localized: "%lld%% used"), Int64(pct)))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(
                            snapshot.pressureLevel == .normal ? palette.textSecondary : accentColor
                        )
                } else if !snapshot.hasData {
                    Text(String(localized: "No data"))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textDim)
                }
            }

            if let fraction = snapshot.fraction {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule(style: .continuous)
                            .fill(palette.hoverBg)
                        Capsule(style: .continuous)
                            .fill(accentColor)
                            .frame(width: max(4, geo.size.width * CGFloat(fraction)))
                    }
                }
                .frame(height: 5)
            }

            if snapshot.hasContextOccupancy {
                HStack(spacing: 4) {
                    if let limit = snapshot.windowLimit {
                        Text(
                            "\(AgentTokenUsage.abbreviate(snapshot.contextTokens)) / \(AgentTokenUsage.abbreviate(limit)) \(String(localized: "tokens"))"
                        )
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.textPrimary)

                        if let left = snapshot.percentLeft {
                            Text("·")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.textDim)
                            Text(String(format: String(localized: "%lld%% left"), Int64(left)))
                                .font(.system(size: 11))
                                .foregroundStyle(palette.textSecondary)
                        }
                    } else {
                        Text(
                            String(
                                format: String(localized: "%@ tokens used"),
                                AgentTokenUsage.abbreviate(snapshot.contextTokens)
                            )
                        )
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.textPrimary)
                    }
                }
            } else if snapshot.hasData {
                Text(String(localized: "Live context occupancy unavailable"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textSecondary)
            } else {
                Text(String(localized: "Usage appears after the first model turn."))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textSecondary)
            }

            if let model = snapshot.modelDisplayName, !model.isEmpty {
                HStack(spacing: 4) {
                    Text(model)
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textDim)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let limit = snapshot.windowLimit {
                        Text("·")
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.textDim)
                        Text(
                            String(
                                format: String(localized: "%@ window"),
                                AgentTokenUsage.abbreviate(limit)
                            )
                        )
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.textDim)
                        .fixedSize()
                    }
                }
            }
        }
    }

    private func breakdownSection(usage: AgentTokenUsage) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if usage.reportsCache {
                let cached = usage.effectiveCacheHitTokens
                let valueText: String = {
                    if let pct = usage.lastTurnCacheHitPercent, cached > 0 {
                        return "\(AgentTokenUsage.abbreviate(cached)) (\(pct)%)"
                    }
                    return String(localized: "No cache hits")
                }()
                metricRow(label: String(localized: "Cache hit"), value: valueText)
            }

            let totalValue: String = {
                var parts = [
                    String(format: String(localized: "%@ in"), AgentTokenUsage.abbreviate(usage.inputTokens)),
                    String(format: String(localized: "%@ out"), AgentTokenUsage.abbreviate(usage.outputTokens)),
                ]
                if usage.callCount > 1 {
                    parts.append(String(format: String(localized: "%lld calls"), Int64(usage.callCount)))
                }
                return parts.joined(separator: " · ")
            }()
            metricRow(label: String(localized: "Session total"), value: totalValue)

            if let cost = usage.estimatedCostUSD {
                metricRow(
                    label: String(localized: "Est. cost"),
                    value: AgentModelPricing.formatUSD(cost)
                )
            }
        }
    }

    private func metricRow(label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 4)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.9)
                .layoutPriority(1)
        }
    }

    private var pressureAdvisoryBanner: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(accentColor)
                .padding(.top, 1)
            Text(
                showsCompactAction
                    ? String(localized: "Context is getting full. Compact context to keep responses focused.")
                    : String(localized: "Context is getting full. Consider starting a new session if responses lose focus.")
            )
            .font(.system(size: 10.5))
            .foregroundStyle(palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(accentColor.opacity(0.11))
        )
    }

    private var actionsSection: some View {
        VStack(spacing: 3) {
            if let compactCommand, let onCompact {
                Button {
                    onCompact()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isBusy ? palette.textDim : palette.textPrimary)
                            .frame(width: 14)
                        Text(String(localized: "Compact Context"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(isBusy ? palette.textDim : palette.textPrimary)
                        Spacer(minLength: 4)
                        Text(compactCommand)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(palette.textDim)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(palette.hoverBg)
                            )
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(hoveringCompact && !isBusy ? palette.hoverBg : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .onHover { hoveringCompact = $0 }
                .help(
                    isBusy
                        ? String(localized: "Wait for the current turn to finish before compacting")
                        : String(format: String(localized: "Send %@ to summarize older conversation history"), compactCommand)
                )
            }

            if snapshot.hasData {
                Button {
                    let summary = snapshot.clipboardSummary
                    guard !summary.isEmpty else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(summary, forType: .string)
                    didCopySummary = true
                    copyResetTask?.cancel()
                    copyResetTask = Task {
                        try? await Task.sleep(for: .milliseconds(1200))
                        guard !Task.isCancelled else { return }
                        didCopySummary = false
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: didCopySummary ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(didCopySummary ? Color.green : palette.textSecondary)
                            .frame(width: 14)
                        Text(
                            didCopySummary
                                ? String(localized: "Copied Usage Summary")
                                : String(localized: "Copy Usage Summary")
                        )
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.textPrimary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(hoveringCopy ? palette.hoverBg : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hoveringCopy = $0 }
            }
        }
    }
}

// MARK: - Shared Session Header Chrome (Normal + Bot Sessions)

/// Canonical single-line session header metadata strip shared across ordinary
/// Agent sessions (`AgentSessionDetailView`), inline Bot sessions
/// (`AdeckDaemonInlineSessionView`), and the standalone AdeckDaemon window
/// (`AdeckDaemonChatView`). Keeps token usage as a plain muted summary in the
/// header while the interactive `AgentContextRingButton` lives in the composer.
struct AgentSessionHeaderSubtitleView: View {
    let sourceLabel: String
    let workspaceName: String?
    var workspaceTooltip: String? = nil
    let shortSessionID: String?
    let lastUpdatedDate: Date?
    let tokenUsage: AgentTokenUsage?
    let palette: CodexThreadPalette

    var body: some View {
        HStack(spacing: 5) {
            Text(sourceLabel)
                .lineLimit(1)
            if let workspaceName, !workspaceName.isEmpty {
                Text("·")
                Text(workspaceName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(workspaceTooltip ?? workspaceName)
            }
            if let shortSessionID, !shortSessionID.isEmpty {
                Text("·")
                Text(shortSessionID)
                    .fontDesign(.monospaced)
            }
            if let lastUpdatedDate {
                Text("·")
                Text(AgentRelativeTime.string(from: lastUpdatedDate))
            }
            if let tokenUsage, tokenUsage.hasData {
                Text("·")
                Text(tokenUsage.compactLine)
                    .fontDesign(.monospaced)
                    .foregroundStyle(palette.textDim)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(tokenUsage.accessibilityLabel)
                    .accessibilityLabel(tokenUsage.accessibilityLabel)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(palette.textSecondary)
        .lineLimit(1)
    }
}

/// Canonical session header Copy / Reveal menu (`doc.on.doc`) shared across
/// ordinary Agent sessions and Bot sessions. Terminal-only actions (such as
/// `Copy Resume Command`) are omitted automatically when `resumeCommand` is `nil`,
/// and `Reveal Transcript in Finder` appears only when a local transcript file exists.
struct AgentSessionCopyMenuButton: View {
    let latestResponseText: String?
    let fullConversationText: (() -> String?)?
    let sessionID: String
    var resumeCommand: String? = nil
    var onCopyResumeCommand: (() -> Void)? = nil
    var onExportMarkdown: (() -> Void)? = nil
    let workingDirectory: String?
    var isRemote: Bool = false
    let transcriptFileURL: URL?
    let palette: CodexThreadPalette

    var body: some View {
        Menu {
            if let latest = latestResponseText?.trimmingCharacters(in: .whitespacesAndNewlines),
               !latest.isEmpty {
                Button(String(localized: "Copy Latest Response")) {
                    AgentSessionClipboard.copy(latest)
                }
            }
            if let fullConversationText {
                Button(String(localized: "Copy Full Conversation")) {
                    if let full = fullConversationText(), !full.isEmpty {
                        AgentSessionClipboard.copy(full)
                    }
                }
            }
            if let onExportMarkdown {
                Button {
                    onExportMarkdown()
                } label: {
                    Label(String(localized: "Export as Markdown…"), systemImage: "square.and.arrow.up")
                }
            }
            if fullConversationText != nil || onExportMarkdown != nil {
                Divider()
            }
            if !sessionID.isEmpty {
                Button(String(localized: "Copy Session ID")) {
                    AgentSessionActions.copySessionID(sessionID)
                }
            }
            if let onCopyResumeCommand {
                Button(String(localized: "Copy Resume Command")) {
                    onCopyResumeCommand()
                }
            } else if let resumeCommand, !resumeCommand.isEmpty {
                Button(String(localized: "Copy Resume Command")) {
                    AgentSessionClipboard.copy(resumeCommand)
                }
            }
            if let cwd = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
               !cwd.isEmpty {
                Button(String(localized: "Copy Working Directory")) {
                    AgentSessionClipboard.copy(cwd)
                }
                if !isRemote && FileManager.default.fileExists(atPath: cwd) {
                    Button(String(localized: "Reveal Directory in Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: cwd)])
                    }
                }
            }
            if !isRemote, let transcriptFileURL {
                Divider()
                Button(String(localized: "Reveal Transcript in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([transcriptFileURL])
                }
            }
        } label: {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.textSecondary)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Copy parsed session content"))
    }
}
#endif
