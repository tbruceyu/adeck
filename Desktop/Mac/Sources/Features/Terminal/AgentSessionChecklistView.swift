#if os(macOS)
import AdeckHUD
import AppKit
import SwiftUI

// MARK: - Canonical Session Checklist Models (Decoded from AdeckDaemon)

enum AgentChecklistStepStatus: String, Codable, Equatable, Hashable, Sendable {
    case pending
    case inProgress = "in_progress"
    case completed
    case failed
    case skipped

    var localizedLabel: String {
        switch self {
        case .pending: String(localized: "Pending")
        case .inProgress: String(localized: "In progress")
        case .completed: String(localized: "Completed")
        case .failed: String(localized: "Failed")
        case .skipped: String(localized: "Skipped")
        }
    }
}

struct AgentChecklistStep: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let rawID: String?
    let title: String
    let activeForm: String?
    let status: AgentChecklistStepStatus
    let priority: String?

    init(
        id: String,
        rawID: String? = nil,
        title: String,
        activeForm: String? = nil,
        status: AgentChecklistStepStatus,
        priority: String? = nil
    ) {
        self.id = id
        self.rawID = rawID
        self.title = title
        self.activeForm = activeForm
        self.status = status
        self.priority = priority
    }
}

struct AgentSessionChecklist: Equatable, Hashable, Sendable {
    let steps: [AgentChecklistStep]
    let explanation: String?
    let sourceTool: String?
    let turnID: String?
    let updatedAt: Date?

    var totalCount: Int { steps.count }

    var completedCount: Int {
        steps.filter { $0.status == .completed }.count
    }

    var inProgressSteps: [AgentChecklistStep] {
        steps.filter { $0.status == .inProgress }
    }

    var hasIncompleteSteps: Bool {
        steps.contains { $0.status == .inProgress || $0.status == .pending }
    }

    var hasFailedSteps: Bool {
        steps.contains { $0.status == .failed }
    }

    var allFinished: Bool {
        !steps.isEmpty && !hasIncompleteSteps && !hasFailedSteps
    }

    var progressFraction: Double {
        guard totalCount > 0 else { return 0 }
        return Double(completedCount) / Double(totalCount)
    }

    /// Shows the checklist while work is in progress/pending, or when it belongs
    /// to the latest turn (so finished checklists stay inspectable until a newer
    /// turn starts without creating a replacement checklist).
    func isVisibleForThread(latestTurnID: String?) -> Bool {
        guard !steps.isEmpty else { return false }
        if hasIncompleteSteps || hasFailedSteps {
            return true
        }
        guard let turnID, !turnID.isEmpty,
              let latestTurnID, !latestTurnID.isEmpty else {
            return true
        }
        return turnID == latestTurnID
    }

    var headerStatusSummary: String? {
        let active = inProgressSteps
        if let first = active.first {
            let label = (first.activeForm?.isEmpty == false ? first.activeForm! : first.title)
            if active.count > 1 {
                return "\(label) (+\(active.count - 1))"
            }
            return label
        }
        if let explanation, !explanation.isEmpty {
            return explanation
        }
        if allFinished {
            return String(localized: "All steps completed")
        }
        if let failed = steps.first(where: { $0.status == .failed }) {
            return failed.title
        }
        if let pending = steps.first(where: { $0.status == .pending }) {
            return pending.title
        }
        return nil
    }

    func markdownExport() -> String {
        var lines: [String] = []
        if let explanation, !explanation.isEmpty {
            lines.append("> \(explanation)")
            lines.append("")
        }
        for step in steps {
            let marker: String = switch step.status {
            case .completed: "[x]"
            case .inProgress: "[~]"
            case .failed: "[!]"
            case .skipped: "[-]"
            case .pending: "[ ]"
            }
            lines.append("- \(marker) \(step.title)")
        }
        return lines.joined(separator: "\n")
    }
}

/// Structured summary metadata computed by `adeck-agent-core` for checklist/plan
/// tool calls so conversation tool groups render localized progress without
/// parsing provider-specific JSON in Swift.
struct AgentChecklistToolMeta: Codable, Equatable, Hashable, Sendable {
    let kind: String
    let completed: Int
    let total: Int
    let activeTitle: String?
    let taskID: String?
    let status: AgentChecklistStepStatus?

    enum CodingKeys: String, CodingKey {
        case kind, completed, total, status
        case activeTitle = "active_title"
        case taskID = "task_id"
    }

    func localizedSummary() -> (title: String, subtitle: String?) {
        switch kind {
        case "create":
            let title = taskID.map {
                String(format: String(localized: "Create task #%@"), $0)
            } ?? String(localized: "Create task")
            return (title, activeTitle)

        case "update":
            let title = taskID.map {
                String(format: String(localized: "Update task #%@"), $0)
            } ?? String(localized: "Update task")
            let parts = [status?.localizedLabel, activeTitle]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return (title, parts.isEmpty ? nil : parts.joined(separator: " · "))

        default:
            let title = total > 0
                ? String(
                    format: String(localized: "Steps · %lld/%lld"),
                    Int64(completed),
                    Int64(total)
                )
                : String(localized: "Steps")
            return (title, activeTitle)
        }
    }
}

// MARK: - Checklist Live Motion Helpers

/// Pure stateless timing and geometry math for the checklist header sweep
/// shimmer and active-step pulse indicator.
///
/// Driving both effects from leaf `TimelineView` instances with pure
/// time-derived phases avoids `.repeatForever` layout leaks onto sibling views
/// and ensures zero idle timers when inactive, hidden, or under Reduce Motion.
enum AgentChecklistShimmerMotion {
    static let cycleDuration: TimeInterval = 2.0
    static let sweepFraction: Double = 0.80
    static let pulseCycleDuration: TimeInterval = 1.6

    /// Normalized sweep progress in `0...1` across the active sweep window, or
    /// `nil` during the short rest beat between consecutive sweeps.
    static func sweepProgress(
        at time: TimeInterval,
        cycleDuration: TimeInterval = Self.cycleDuration,
        sweepFraction: Double = Self.sweepFraction
    ) -> Double? {
        guard cycleDuration > 0, sweepFraction > 0 else { return nil }
        let raw = time.truncatingRemainder(dividingBy: cycleDuration)
        let phase = (raw >= 0 ? raw : raw + cycleDuration) / cycleDuration
        guard phase <= sweepFraction else { return nil }
        return min(max(phase / sweepFraction, 0), 1)
    }

    /// Highlight band width tuned to illuminate ~3–5 characters on compact
    /// labels while staying a crisp traveling highlight on long step titles.
    static func bandWidth(for textWidth: CGFloat) -> CGFloat {
        let clampedText = max(textWidth, 1)
        return min(max(44, clampedText * 0.34), 96)
    }

    /// Horizontal offset for the highlight band traveling from completely left
    /// of the text (`-bandWidth`) to completely past its trailing edge (`textWidth`).
    static func bandOffsetX(progress: Double, textWidth: CGFloat, bandWidth: CGFloat) -> CGFloat {
        let clampedProgress = CGFloat(min(max(progress, 0), 1))
        let startX = -bandWidth
        let endX = max(textWidth, 1)
        return startX + (endX - startX) * clampedProgress
    }

    /// Expanding halo diameter and opacity for the active `in_progress` dot.
    static func pulseRippleMetrics(
        at time: TimeInterval,
        isDark: Bool,
        cycleDuration: TimeInterval = Self.pulseCycleDuration
    ) -> (diameter: CGFloat, opacity: Double) {
        guard cycleDuration > 0 else { return (6, 0) }
        let raw = time.truncatingRemainder(dividingBy: cycleDuration)
        let phase = min(max((raw >= 0 ? raw : raw + cycleDuration) / cycleDuration, 0), 1)
        let eased = 1.0 - pow(1.0 - phase, 2.2)
        let diameter = 6.0 + 7.0 * CGFloat(eased)
        let peakOpacity = isDark ? 0.55 : 0.45
        return (diameter, (1.0 - eased) * peakOpacity)
    }

    /// Whether the checklist bar should run its live sweep shimmer and active
    /// step pulse right now.
    static func shouldAnimate(
        checklist: AgentSessionChecklist,
        isSessionRunning: Bool,
        isVisible: Bool,
        reduceMotion: Bool
    ) -> Bool {
        guard isSessionRunning, isVisible, !reduceMotion else { return false }
        return !checklist.inProgressSteps.isEmpty
            || (checklist.hasIncompleteSteps && !checklist.hasFailedSteps)
    }
}

/// Single-line label that sweeps a left-to-right sky-cyan highlight wave across
/// its muted text glyphs while `isAnimating` is true, falling back to plain
/// static `Text` with zero timers or offscreen masks otherwise.
private struct ChecklistShimmerText: View {
    let text: String
    let font: Font
    let baseColor: Color
    let accentColor: Color
    let peakColor: Color
    let isAnimating: Bool

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(baseColor)
            .lineLimit(1)
            .truncationMode(.tail)
            .overlay {
                if isAnimating {
                    GeometryReader { proxy in
                        ChecklistShimmerSweepLayer(
                            width: proxy.size.width,
                            height: proxy.size.height,
                            accentColor: accentColor,
                            peakColor: peakColor
                        )
                    }
                    .clipped()
                    .mask(alignment: .leading) {
                        Text(text)
                            .font(font)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
    }
}

/// Leaf timeline view driving only the gradient band's horizontal offset so
/// parent checklist/transcript views are never invalidated on animation frames.
private struct ChecklistShimmerSweepLayer: View {
    let width: CGFloat
    let height: CGFloat
    let accentColor: Color
    let peakColor: Color

    var body: some View {
        let resolvedWidth = max(width, 1)
        let resolvedHeight = max(height, 1)
        let bandWidth = AgentChecklistShimmerMotion.bandWidth(for: resolvedWidth)

        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
            ZStack(alignment: .leading) {
                Color.clear
                if let progress = AgentChecklistShimmerMotion.sweepProgress(
                    at: context.date.timeIntervalSinceReferenceDate
                ) {
                    let offsetX = AgentChecklistShimmerMotion.bandOffsetX(
                        progress: progress,
                        textWidth: resolvedWidth,
                        bandWidth: bandWidth
                    )
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: accentColor.opacity(0.68), location: 0.24),
                            .init(color: peakColor, location: 0.50),
                            .init(color: accentColor.opacity(0.68), location: 0.76),
                            .init(color: .clear, location: 1.0),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: bandWidth, height: resolvedHeight)
                    .offset(x: offsetX)
                }
            }
            .frame(width: resolvedWidth, height: resolvedHeight, alignment: .leading)
        }
    }
}

/// Compact cyan status dot for `in_progress` steps with an optional calm ripple
/// pulse driven by a leaf `TimelineView` only while actively running.
private struct ChecklistActivePulseDot: View {
    let colorScheme: ColorScheme
    let isAnimating: Bool

    var body: some View {
        ZStack {
            if isAnimating {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    let ripple = AgentChecklistShimmerMotion.pulseRippleMetrics(
                        at: context.date.timeIntervalSinceReferenceDate,
                        isDark: colorScheme == .dark
                    )
                    Circle()
                        .fill(AdeckHighlight.accent(for: colorScheme).opacity(ripple.opacity))
                        .frame(width: ripple.diameter, height: ripple.diameter)
                }
            }
            Circle()
                .fill(AdeckHighlight.softFill(for: colorScheme))
                .frame(width: 10, height: 10)
            Circle()
                .fill(AdeckHighlight.foreground(for: colorScheme))
                .frame(width: 6, height: 6)
        }
        .frame(width: 13, height: 13)
    }
}

// MARK: - Canonical Conversation Column Alignment

/// Canonical conversation reading column dimensions shared between
/// `WincConversationDocument` (Rust `compute_column` in `winc-embed`) and
/// SwiftUI chrome docked below the transcript (session checklist bar and
/// ended-session bar).
enum AgentConversationLayout {
    static let maxColumnWidth: CGFloat = 820
    static let horizontalPadding: CGFloat = 28
    static let compactHorizontalPadding: CGFloat = 14
    static let compactWidthThreshold: CGFloat = 420
    static let minimumColumnWidth: CGFloat = 160

    /// Mirrors `winc-embed/src/conversation.rs` (`compute_column`) so docked
    /// SwiftUI cards match the conversation column and diff cards pixel-for-pixel
    /// across narrow drawers, regular windows, and ultra-wide full-tab canvases.
    static func columnMetrics(for availableWidth: CGFloat) -> (leadingInset: CGFloat, columnWidth: CGFloat) {
        guard availableWidth.isFinite, availableWidth > 0 else {
            return (0, 0)
        }
        let pad = availableWidth < compactWidthThreshold
            ? min(horizontalPadding, compactHorizontalPadding)
            : horizontalPadding
        let rawWidth = availableWidth - pad * 2
        let colW: CGFloat
        if rawWidth <= 0 {
            colW = availableWidth
        } else {
            let minCol = min(minimumColumnWidth, rawWidth)
            colW = min(max(rawWidth, minCol), maxColumnWidth)
        }
        let leadingInset = max((availableWidth - colW) * 0.5, min(pad, max(0, (availableWidth - colW) * 0.5)))
        return (leadingInset, colW)
    }
}

/// Single-pass SwiftUI `Layout` that centers its child within the exact
/// `AgentConversationLayout` reading column without `GeometryReader` feedback loops.
struct ConversationColumnAlignedLayout: Layout {
    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let subview = subviews.first else {
            return .zero
        }
        let containerWidth: CGFloat
        let childWidth: CGFloat
        if let proposedWidth = proposal.width, proposedWidth.isFinite {
            containerWidth = proposedWidth
            childWidth = AgentConversationLayout.columnMetrics(for: proposedWidth).columnWidth
        } else {
            let ideal = subview.sizeThatFits(.unspecified)
            childWidth = min(ideal.width, AgentConversationLayout.maxColumnWidth)
            containerWidth = childWidth + AgentConversationLayout.horizontalPadding * 2
        }
        let childSize = subview.sizeThatFits(
            ProposedViewSize(width: childWidth, height: proposal.height)
        )
        return CGSize(width: containerWidth, height: childSize.height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let subview = subviews.first else { return }
        let metrics = AgentConversationLayout.columnMetrics(for: bounds.width)
        subview.place(
            at: CGPoint(x: bounds.minX + metrics.leadingInset, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: metrics.columnWidth, height: bounds.height)
        )
    }
}

// MARK: - Live Inline Conversation Checklist Card

/// Native macOS collapsible task checklist card rendered inline inside the
/// scrollable conversation timeline (`WincConversationView`) across all
/// supported Agents (Antigravity `update_steps`, Claude `TodoWrite`/`TaskCreate`/`TaskUpdate`,
/// Codex/TraeCLI `update_plan`, Cursor `todo_write`, Gemini `write_todos`,
/// OpenCode `todowrite`). Scrolls naturally with the conversation instead of
/// pinning above the composer.
struct AgentSessionChecklistBar: View {
    let sessionIdentity: String
    let checklist: AgentSessionChecklist
    var isSessionRunning: Bool = true
    var isVisible: Bool = true
    var isInlineInConversation: Bool = true
    var onLayoutHeightChanged: (() -> Void)? = nil
    let palette: CodexThreadPalette

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var userExpandedOverride: Bool?
    @State private var isHeaderHovered = false

    private var isChecklistAnimating: Bool {
        AgentChecklistShimmerMotion.shouldAnimate(
            checklist: checklist,
            isSessionRunning: isSessionRunning,
            isVisible: isVisible,
            reduceMotion: reduceMotion
        )
    }

    private var isExpanded: Bool {
        if let userExpandedOverride {
            return userExpandedOverride
        }
        return checklist.hasIncompleteSteps || checklist.hasFailedSteps
    }

    private var statusAccentColor: Color {
        if checklist.hasFailedSteps {
            return .orange
        }
        if checklist.allFinished {
            return .green
        }
        if !checklist.inProgressSteps.isEmpty {
            return AdeckHighlight.foreground(for: colorScheme)
        }
        return palette.textSecondary
    }

    private var progressFillColor: Color {
        if checklist.hasFailedSteps {
            return .orange
        }
        if checklist.allFinished {
            return .green
        }
        return AdeckHighlight.solidFill
    }

    var body: some View {
        ConversationColumnAlignedLayout {
            VStack(alignment: .leading, spacing: 0) {
                headerBar
                if isExpanded {
                    stepListContent
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.cardBg)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(palette.border, lineWidth: 1)
            )
        }
        .padding(.top, isInlineInConversation ? 0 : 8)
        .padding(.bottom, isInlineInConversation ? 0 : 14)
        .frame(maxWidth: .infinity)
        .background(isInlineInConversation ? Color.clear : palette.canvasBg)
        .onChange(of: sessionIdentity) { _, _ in
            userExpandedOverride = nil
        }
        .onChange(of: isExpanded) { _, _ in
            DispatchQueue.main.async {
                onLayoutHeightChanged?()
            }
        }
        .animation(.easeOut(duration: 0.16), value: isExpanded)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-session-checklist-bar")
    }

    private var headerBar: some View {
        Button {
            withAnimation(.easeOut(duration: 0.16)) {
                userExpandedOverride = !isExpanded
            }
        } label: {
            HStack(spacing: 7) {
                headerLeadingIcon
                    .frame(width: 13, height: 13)

                Text(
                    String(
                        format: String(localized: "%lld/%lld steps"),
                        Int64(checklist.completedCount),
                        Int64(checklist.totalCount)
                    )
                )
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(statusAccentColor)
                .contentTransition(.numericText())
                .animation(.easeOut(duration: 0.2), value: checklist.completedCount)
                .fixedSize()

                if let summary = checklist.headerStatusSummary, !summary.isEmpty {
                    Text("·")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.textDim)

                    ChecklistShimmerText(
                        text: summary,
                        font: .system(size: 11.5, weight: .regular),
                        baseColor: palette.textSecondary,
                        accentColor: AdeckHighlight.accent(for: colorScheme),
                        peakColor: AdeckHighlight.foreground(for: colorScheme),
                        isAnimating: isChecklistAnimating
                    )
                }

                Spacer(minLength: 8)

                miniProgressTrack

                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(palette.textDim)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 12, height: 12)
                    .animation(.easeOut(duration: 0.16), value: isExpanded)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(isHeaderHovered ? palette.hoverBg.opacity(0.55) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHeaderHovered = hovering
        }
        .help(
            isExpanded
                ? String(localized: "Collapse checklist")
                : String(localized: "Expand checklist")
        )
        .contextMenu {
            checklistContextMenuItems(stepTitle: nil)
        }
    }

    @ViewBuilder
    private var headerLeadingIcon: some View {
        if checklist.allFinished {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.green)
        } else if checklist.hasFailedSteps {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.orange)
        } else {
            Image(systemName: "checklist")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(statusAccentColor)
        }
    }

    private var miniProgressTrack: some View {
        GeometryReader { proxy in
            let width = max(0, proxy.size.width)
            let filledWidth = width * CGFloat(max(0, min(1, checklist.progressFraction)))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(palette.border.opacity(palette.isDark ? 0.9 : 0.75))
                if filledWidth > 0 {
                    Capsule()
                        .fill(progressFillColor)
                        .frame(width: max(3, filledWidth))
                        .animation(.easeOut(duration: 0.24), value: checklist.progressFraction)
                }
            }
        }
        .frame(width: 36, height: 4)
    }

    private var stepListContent: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let explanation = checklist.explanation, !explanation.isEmpty {
                Text(explanation)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textDim)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 2)
            }

            let needsScroll = !isInlineInConversation && checklist.steps.count > 6
            Group {
                if needsScroll {
                    ScrollView(.vertical, showsIndicators: true) {
                        stepRowsStack
                    }
                    .frame(maxHeight: 164)
                } else {
                    stepRowsStack
                }
            }
        }
        .padding(.bottom, 8)
    }

    private var stepRowsStack: some View {
        VStack(alignment: .leading, spacing: 3.5) {
            ForEach(checklist.steps) { step in
                stepRow(step)
            }
        }
        .padding(.horizontal, 12)
    }

    private func stepRow(_ step: AgentChecklistStep) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            stepStatusGlyph(step.status)
                .frame(width: 13, alignment: .center)

            Text(step.title)
                .font(.system(size: 11.5, weight: step.status == .inProgress ? .medium : .regular))
                .foregroundStyle(stepTitleColor(step.status))
                .strikethrough(step.status == .skipped, color: palette.textDim)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            if step.status == .inProgress,
               let activeForm = step.activeForm,
               !activeForm.isEmpty,
               activeForm != step.title {
                Text(activeForm)
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.textDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 4)

            if let priority = step.priority, priority == "high" {
                Text(String(localized: "High"))
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            }
        }
        .padding(.leading, 8)
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        .help(step.title)
        .contextMenu {
            checklistContextMenuItems(stepTitle: step.title)
        }
    }

    @ViewBuilder
    private func stepStatusGlyph(_ status: AgentChecklistStepStatus) -> some View {
        switch status {
        case .completed:
            Image(systemName: "checkmark")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(Color.green.opacity(palette.isDark ? 0.85 : 0.9))
        case .inProgress:
            ChecklistActivePulseDot(
                colorScheme: colorScheme,
                isAnimating: isChecklistAnimating
            )
            .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + 3.5 }
        case .pending:
            Image(systemName: "circle")
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(palette.textDim)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.orange)
        case .skipped:
            Image(systemName: "minus.circle")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(palette.textDim)
        }
    }

    private func stepTitleColor(_ status: AgentChecklistStepStatus) -> Color {
        switch status {
        case .inProgress:
            return AdeckHighlight.foreground(for: colorScheme)
        case .pending:
            return palette.textPrimary.opacity(0.92)
        case .completed:
            return palette.textDim
        case .failed:
            return .orange
        case .skipped:
            return palette.textDim.opacity(0.8)
        }
    }

    @ViewBuilder
    private func checklistContextMenuItems(stepTitle: String?) -> some View {
        if let stepTitle, !stepTitle.isEmpty {
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(stepTitle, forType: .string)
            } label: {
                Label(String(localized: "Copy Step"), systemImage: "doc.on.doc")
            }
        }

        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(checklist.markdownExport(), forType: .string)
        } label: {
            Label(String(localized: "Copy Checklist as Markdown"), systemImage: "checklist")
        }

        Divider()

        Button {
            withAnimation(.easeOut(duration: 0.16)) {
                userExpandedOverride = !isExpanded
            }
        } label: {
            Label(
                isExpanded
                    ? String(localized: "Collapse Checklist")
                    : String(localized: "Expand Checklist"),
                systemImage: isExpanded ? "chevron.up" : "chevron.down"
            )
        }
    }
}
#endif
