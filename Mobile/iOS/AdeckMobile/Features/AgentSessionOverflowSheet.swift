import SwiftUI
import UIKit

/// Temporary exported Markdown file payload passed to `UIActivityViewController`.
struct MobileMarkdownSharePayload: Identifiable, Equatable {
    let id = UUID()
    let fileURL: URL
    let markdown: String
}

/// Native iOS grouped bottom sheet replacing the cramped default `Menu` popover
/// on the Agent conversation header (`···`).
///
/// Follows Apple HIG grouped-card geometry, Adeck's `Theme.accent` highlight
/// discipline, and macOS `AgentContextRingView` / `AgentTokenUsage` parity.
struct AgentSessionOverflowSheet: View {
    let agent: RemoteAgent
    let detail: RemoteAgentExecutionDetail?
    let usage: RemoteAgentTokenUsage?
    let workingDirectory: String?
    let isRefreshing: Bool
    let isClosing: Bool
    let onOpenFiles: (String) -> Void
    let onRefresh: () -> Void
    let onRename: () -> Void
    let onExportMarkdown: (MobileMarkdownSharePayload) -> Void
    let onRequestClose: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var usageExpanded = false
    @State private var copiedKind: CopiedKind?
    @State private var copyResetTask: Task<Void, Never>?

    private enum CopiedKind: Equatable {
        case usage
        case sessionID
        case workspace
    }

    private var resolvedWorkspacePath: String? {
        let candidate = (workingDirectory ?? agent.cwd)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (candidate?.isEmpty == false) ? candidate : nil
    }

    private var workspaceLeafName: String? {
        guard let path = resolvedWorkspacePath else { return nil }
        let leaf = URL(fileURLWithPath: path).lastPathComponent
        return leaf.isEmpty ? path : leaf
    }

    private var canonicalSessionID: String {
        let raw = agent.resumableSessionID ?? agent.session_id
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var shortSessionID: String {
        guard canonicalSessionID.count > 12 else { return canonicalSessionID }
        return String(canonicalSessionID.prefix(8)) + "…"
    }

    private var resolvedModelName: String? {
        let candidate = (usage?.model ?? agent.model)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let candidate, !candidate.isEmpty else { return nil }
        return candidate.split(separator: "/").last.map(String.init) ?? candidate
    }

    private var contextFraction: Double? {
        usage?.contextUsageFraction(fallbackModel: agent.model)
    }

    private var contextPercent: Int? {
        usage?.contextUsagePercent(fallbackModel: agent.model)
    }

    private var contextWindowLimit: UInt64? {
        usage?.resolvedContextWindowLimit(fallbackModel: agent.model)
    }

    private var contextTintColor: Color {
        guard let fraction = contextFraction else { return Theme.accent }
        if fraction >= 0.90 { return Theme.danger }
        if fraction >= 0.75 { return Theme.attention }
        return Theme.accent
    }

    var body: some View {
        VStack(spacing: 0) {
            sheetHeader
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 12)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    contextUsageCard
                    primaryActionsCard
                    moreActionsSection
                    destructiveActionCard
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
        .background(Theme.groupedBg.ignoresSafeArea())
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    // MARK: - Header

    private var sheetHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(agent.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                     ? agent.display_name
                     : agent.title)
                    .font(.system(size: 16.5, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    Text(agent.display_name)
                    if let model = resolvedModelName {
                        Text(verbatim: "·")
                        Text(verbatim: model)
                            .lineLimit(1)
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                MobileHaptics.light()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 28, height: 28)
                    .background(Theme.surfaceRaised, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Close"))
        }
    }

    // MARK: - Card 1: Context Window & Usage

    private var contextUsageCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                MobileHaptics.selection()
                if reduceMotion {
                    usageExpanded.toggle()
                } else {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) {
                        usageExpanded.toggle()
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .center, spacing: 11) {
                        contextRingGlyph

                        VStack(alignment: .leading, spacing: 2) {
                            Text(contextCardTitle)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Theme.textPrimary)
                            Text(contextHeadlineText)
                                .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(contextHeadlineColor)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 6)

                        if let pct = contextPercent {
                            Text(verbatim: "\(pct)%")
                                .font(.system(size: 13.5, weight: .bold, design: .monospaced).monospacedDigit())
                                .foregroundStyle(contextTintColor)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(contextTintColor.opacity(0.12), in: Capsule())
                        }

                        Image(systemName: usageExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                    }

                    if let fraction = contextFraction {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Theme.surfaceRaised)
                                Capsule()
                                    .fill(contextTintColor)
                                    .frame(width: max(4, geo.size.width * fraction))
                            }
                        }
                        .frame(height: 5)
                    }

                    if let usage, usage.hasData {
                        HStack(spacing: 0) {
                            metricColumn(
                                title: String(localized: "Total Tokens"),
                                value: TokenCountFormatter.abbreviate(usage.total_tokens)
                            )
                            metricDivider
                            metricColumn(
                                title: String(localized: "In / Out"),
                                value: "\(TokenCountFormatter.abbreviate(usage.input_tokens)) / \(TokenCountFormatter.abbreviate(usage.output_tokens))"
                            )
                            metricDivider
                            if let cachePct = usage.cacheHitPercent {
                                metricColumn(
                                    title: String(localized: "Cache Hit"),
                                    value: "\(cachePct)%"
                                )
                            } else if usage.call_count > 0 {
                                metricColumn(
                                    title: String(localized: "Model Calls"),
                                    value: "\(usage.call_count)"
                                )
                            } else {
                                metricColumn(
                                    title: String(localized: "Turns"),
                                    value: "\(detail?.total_turns ?? detail?.turns.count ?? 0)"
                                )
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if usageExpanded {
                Rectangle()
                    .fill(Theme.groupedSeparator)
                    .frame(height: 0.5)
                    .padding(.horizontal, 14)

                usageDetailBreakdown
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
            }
        }
        .background(Theme.groupedCard)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.groupedCardBorder, lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var contextRingGlyph: some View {
        ZStack {
            Circle()
                .stroke(Theme.surfaceRaised, lineWidth: 3)
            if let fraction = contextFraction {
                Circle()
                    .trim(from: 0, to: max(0.03, fraction))
                    .stroke(
                        contextTintColor,
                        style: StrokeStyle(lineWidth: 3, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
            } else {
                Image(systemName: "chart.bar.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.accentForeground)
            }
        }
        .frame(width: 28, height: 28)
    }

    private var contextCardTitle: String {
        if let usage, usage.hasData, !usage.hasContextOccupancy {
            return String(localized: "Token Usage")
        }
        return String(localized: "Context Window")
    }

    private var contextHeadlineText: String {
        guard let usage, usage.hasData else {
            return String(localized: "No usage data yet")
        }
        if usage.hasContextOccupancy {
            let usedText = TokenCountFormatter.abbreviate(usage.effectiveContextTokens)
            if let limit = contextWindowLimit {
                return "\(usedText) / \(TokenCountFormatter.abbreviate(limit))"
            }
            return String(format: String(localized: "%@ context tokens"), usedText)
        }
        return String(
            format: String(localized: "%@ tokens"),
            TokenCountFormatter.abbreviate(usage.total_tokens)
        )
    }

    private var contextHeadlineColor: Color {
        guard let fraction = contextFraction else { return Theme.textSecondary }
        if fraction >= 0.75 { return contextTintColor }
        return Theme.textSecondary
    }

    private func metricColumn(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
            Text(verbatim: value)
                .font(.system(size: 13, weight: .semibold, design: .monospaced).monospacedDigit())
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var metricDivider: some View {
        Rectangle()
            .fill(Theme.groupedSeparator)
            .frame(width: 0.5, height: 26)
            .padding(.horizontal, 10)
    }

    private var usageDetailBreakdown: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let model = resolvedModelName {
                detailRow(label: String(localized: "Model"), value: model)
            }
            if let usage, usage.hasContextOccupancy {
                let contextDetail: String = {
                    let used = TokenCountFormatter.exact(usage.effectiveContextTokens)
                    if let limit = contextWindowLimit {
                        return "\(used) / \(TokenCountFormatter.exact(limit))"
                    }
                    return used
                }()
                detailRow(
                    label: String(localized: "Current Context"),
                    value: contextDetail
                )
            } else if let limit = contextWindowLimit {
                detailRow(
                    label: String(localized: "Context Limit"),
                    value: TokenCountFormatter.exact(limit)
                )
            }
            if let usage, usage.hasData {
                detailRow(
                    label: String(localized: "Input Tokens"),
                    value: TokenCountFormatter.exact(usage.input_tokens)
                )
                detailRow(
                    label: String(localized: "Output Tokens"),
                    value: TokenCountFormatter.exact(usage.output_tokens)
                )
                if let cachePct = usage.cacheHitPercent {
                    detailRow(
                        label: String(localized: "Cache Hits"),
                        value: "\(TokenCountFormatter.exact(usage.effectiveCacheHitTokens)) (\(cachePct)%)"
                    )
                }
                if usage.cache_write_tokens > 0 {
                    detailRow(
                        label: String(localized: "Cache Write"),
                        value: TokenCountFormatter.exact(usage.cache_write_tokens)
                    )
                }
                if usage.reasoning_tokens > 0 {
                    detailRow(
                        label: String(localized: "Reasoning"),
                        value: TokenCountFormatter.exact(usage.reasoning_tokens)
                    )
                }
                if usage.call_count > 0 {
                    detailRow(
                        label: String(localized: "Model Calls"),
                        value: TokenCountFormatter.exact(usage.call_count)
                    )
                }
            }

            HStack {
                Spacer()
                Button {
                    copyText(buildUsageSummary(), kind: .usage)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: copiedKind == .usage ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                        Text(copiedKind == .usage ? "Copied" : "Copy Usage Summary")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(copiedKind == .usage ? Theme.success : Theme.accentForeground)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        (copiedKind == .usage ? Theme.success : Theme.accent).opacity(0.11),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
        }
    }

    private func detailRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 8)
            Text(verbatim: value)
                .font(.system(size: 12, weight: .medium, design: .monospaced).monospacedDigit())
                .foregroundStyle(Theme.textPrimary)
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    // MARK: - Card 2: Primary Session Actions

    private var primaryActionsCard: some View {
        VStack(spacing: 0) {
            if let cwd = resolvedWorkspacePath {
                actionRow(
                    icon: "folder.fill",
                    iconForeground: Theme.accentForeground,
                    iconBackground: Theme.accent.opacity(0.12),
                    title: String(localized: "Open Project Files"),
                    trailingText: workspaceLeafName,
                    showsChevron: true
                ) {
                    MobileHaptics.light()
                    dismiss()
                    onOpenFiles(cwd)
                }
                rowHairline
            }

            actionRow(
                icon: "arrow.clockwise",
                iconForeground: Theme.textPrimary,
                iconBackground: Theme.surfaceDeep,
                title: String(localized: "Refresh Session"),
                trailingText: isRefreshing ? String(localized: "Syncing…") : nil,
                showsChevron: false
            ) {
                MobileHaptics.light()
                dismiss()
                onRefresh()
            }

            rowHairline

            actionRow(
                icon: "pencil",
                iconForeground: Theme.textPrimary,
                iconBackground: Theme.surfaceDeep,
                title: String(localized: "Rename"),
                trailingText: nil,
                showsChevron: false
            ) {
                MobileHaptics.light()
                dismiss()
                onRename()
            }
        }
        .background(Theme.groupedCard)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.groupedCardBorder, lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Card 3: More (Copy & Export)

    private var moreActionsSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("More")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
                .textCase(.uppercase)
                .tracking(0.35)
                .padding(.horizontal, 12)

            VStack(spacing: 0) {
                if !canonicalSessionID.isEmpty {
                    copyActionRow(
                        icon: "doc.on.doc",
                        title: String(localized: "Copy Session ID"),
                        preview: shortSessionID,
                        isCopied: copiedKind == .sessionID
                    ) {
                        copyText(canonicalSessionID, kind: .sessionID)
                    }
                    rowHairline
                }

                if let cwd = resolvedWorkspacePath {
                    copyActionRow(
                        icon: "folder.badge.gearshape",
                        title: String(localized: "Copy Working Directory"),
                        preview: workspaceLeafName ?? cwd,
                        isCopied: copiedKind == .workspace
                    ) {
                        copyText(cwd, kind: .workspace)
                    }
                    rowHairline
                }

                actionRow(
                    icon: "square.and.arrow.up",
                    iconForeground: Theme.textPrimary,
                    iconBackground: Theme.surfaceDeep,
                    title: String(localized: "Export as Markdown"),
                    trailingText: nil,
                    showsChevron: true
                ) {
                    MobileHaptics.light()
                    let payload = prepareMarkdownSharePayload()
                    dismiss()
                    onExportMarkdown(payload)
                }
            }
            .background(Theme.groupedCard)
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Theme.groupedCardBorder, lineWidth: 0.75)
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    // MARK: - Card 4: Destructive Action

    private var destructiveActionCard: some View {
        Button(role: .destructive) {
            MobileHaptics.medium()
            dismiss()
            onRequestClose()
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Theme.danger.opacity(0.12))
                        .frame(width: 28, height: 28)
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Theme.danger)
                }
                Text("Close Agent")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Theme.danger)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isClosing)
        .opacity(isClosing ? 0.55 : 1)
        .background(Theme.groupedCard)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.groupedCardBorder, lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Shared Row Components

    private func actionRow(
        icon: String,
        iconForeground: Color,
        iconBackground: Color,
        title: String,
        trailingText: String?,
        showsChevron: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(iconBackground)
                        .frame(width: 28, height: 28)
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(iconForeground)
                }
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.textPrimary)
                Spacer(minLength: 8)
                if let trailingText, !trailingText.isEmpty {
                    Text(trailingText)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if showsChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary.opacity(0.75))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func copyActionRow(
        icon: String,
        title: String,
        preview: String,
        isCopied: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isCopied ? Theme.success.opacity(0.14) : Theme.surfaceDeep)
                        .frame(width: 28, height: 28)
                    Image(systemName: isCopied ? "checkmark" : icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isCopied ? Theme.success : Theme.textPrimary)
                }
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.textPrimary)
                Spacer(minLength: 8)
                if isCopied {
                    Text("Copied")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.success)
                } else {
                    Text(verbatim: preview)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var rowHairline: some View {
        Rectangle()
            .fill(Theme.groupedSeparator)
            .frame(height: 0.5)
            .padding(.leading, 54)
    }

    // MARK: - Helpers

    private func copyText(_ value: String, kind: CopiedKind) {
        UIPasteboard.general.string = value
        MobileHaptics.light()
        copiedKind = kind
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            if copiedKind == kind {
                copiedKind = nil
            }
        }
    }

    private func buildUsageSummary() -> String {
        var lines: [String] = []
        if let model = resolvedModelName {
            lines.append("Model: \(model)")
        }
        if let usage, usage.hasContextOccupancy {
            if let pct = contextPercent, let limit = contextWindowLimit {
                lines.append(
                    "Context: \(pct)% (\(TokenCountFormatter.exact(usage.effectiveContextTokens)) / \(TokenCountFormatter.exact(limit)))"
                )
            } else {
                lines.append("Context: \(TokenCountFormatter.exact(usage.effectiveContextTokens))")
            }
        }
        if let usage, usage.hasData {
            lines.append(
                "Total: \(TokenCountFormatter.abbreviate(usage.total_tokens)) (\(TokenCountFormatter.exact(usage.input_tokens)) in / \(TokenCountFormatter.exact(usage.output_tokens)) out)"
            )
            if let cachePct = usage.cacheHitPercent {
                lines.append("Cache hit: \(TokenCountFormatter.exact(usage.effectiveCacheHitTokens)) (\(cachePct)%)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func prepareMarkdownSharePayload() -> MobileMarkdownSharePayload {
        let markdown = AgentConversationMarkdownExporter.export(
            agent: agent,
            detail: detail,
            usage: usage,
            workingDirectory: resolvedWorkspacePath
        )
        let rawName = agent.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = (rawName.isEmpty ? agent.display_name : rawName)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .prefix(48)
        let safeStem = String(baseName).trimmingCharacters(in: .whitespacesAndNewlines)
        let filename = "\(safeStem.isEmpty ? "session" : safeStem).md"
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-export-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent(filename)
        try? markdown.write(to: fileURL, atomically: true, encoding: .utf8)
        return MobileMarkdownSharePayload(fileURL: fileURL, markdown: markdown)
    }
}

/// Native iOS share sheet for exported Markdown transcripts.
struct MobileMarkdownActivityView: UIViewControllerRepresentable {
    let payload: MobileMarkdownSharePayload
    let onComplete: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let items: [Any] = FileManager.default.fileExists(atPath: payload.fileURL.path)
            ? [payload.fileURL]
            : [payload.markdown]
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: payload.fileURL.deletingLastPathComponent())
            Task { @MainActor in
                onComplete()
            }
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
