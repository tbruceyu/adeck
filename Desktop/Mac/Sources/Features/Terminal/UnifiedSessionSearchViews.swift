#if os(macOS)
import AdeckHUD
import SwiftUI

// MARK: - 3-Anchor Identity Badge (Brand / Bot + >_ Stamp + Under-Icon Dots + Bottom-Left Dot)

struct UnifiedSessionIdentityBadge: View {
    let item: UnifiedSessionSearchItem
    let isSelected: Bool

    var body: some View {
        let status = item.liveStatus
        let isWorking = status == .working
        let showTerminalStamp = item.agentRecord != nil && !item.isVisualAgent

        VStack(spacing: 2.0) {
            ZStack {
                switch item.payload {
                case .bot(let summary, _, _):
                    let accent = AdeckDaemonBotVisualStyle.accentColor(for: summary.effectiveBotID)
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .fill(accent.opacity(0.18))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .stroke(accent.opacity(0.42), lineWidth: 0.75)
                        )
                        .overlay {
                            Image(systemName: "cpu")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(accent)
                        }
                        .frame(width: isWorking ? 14 : 15, height: isWorking ? 14 : 15)

                case .agent(let record, _, _, _, _):
                    AgentBrandIcon(
                        source: record.source.id,
                        size: isWorking ? 13.5 : 15,
                        fallbackColor: record.source.color,
                        isRunning: false
                    )
                }
            }
            .frame(width: 15, height: 15)
            .overlay(alignment: .bottomTrailing) {
                if showTerminalStamp {
                    TabRailTerminalMicroStampView(isSelected: isSelected)
                        .offset(x: 2.5, y: 1.5)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if status == .attention {
                    Circle()
                        .fill(TabRailAdaptiveColor.attentionRedColor)
                        .frame(width: 6, height: 6)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.2))
                        .offset(x: -2, y: 1.5)
                } else if status == .completed {
                    Circle()
                        .fill(TabRailAdaptiveColor.runningGreenColor)
                        .frame(width: 6, height: 6)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.2))
                        .offset(x: -2, y: 1.5)
                } else if status == .bell {
                    Circle()
                        .fill(TabRailAdaptiveColor.bellColor)
                        .frame(width: 6, height: 6)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.2))
                        .offset(x: -2, y: 1.5)
                }
            }

            if isWorking {
                HStack(spacing: 1.8) {
                    ForEach(0..<3, id: \.self) { idx in
                        Circle()
                            .fill(TabRailAdaptiveColor.runningGreenColor.opacity(idx == 1 ? 0.92 : 0.45))
                            .frame(width: 2.4, height: 2.4)
                    }
                }
            }
        }
        .frame(width: 20, height: 22)
    }
}

// MARK: - Role Micro-Tag

struct UnifiedSearchRoleTag: View {
    let role: UnifiedSessionMatchRole

    var body: some View {
        Text(role.badgeTitle)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(role.badgeForeground)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(role.badgeBackground)
            )
            .fixedSize()
    }
}

// MARK: - Scope Filter Pills (Zero Extraneous Clutter)

struct UnifiedSessionScopeBar: View {
    @Binding var scope: UnifiedSessionSearchScope
    let totalCount: Int
    let runningCount: Int
    let botCount: Int
    let historyCount: Int

    var body: some View {
        HStack(spacing: 5) {
            scopePill(.all, count: totalCount, showsLiveDot: false)
            scopePill(.running, count: runningCount, showsLiveDot: true)
            scopePill(.bot, count: botCount, showsLiveDot: false)
            scopePill(.history, count: historyCount, showsLiveDot: false)
            Spacer(minLength: 0)
        }
    }

    private func scopePill(
        _ target: UnifiedSessionSearchScope,
        count: Int,
        showsLiveDot: Bool
    ) -> some View {
        let isActive = scope == target
        return Button {
            scope = target
        } label: {
            HStack(spacing: 4.5) {
                if showsLiveDot {
                    Circle()
                        .fill(TabRailAdaptiveColor.runningGreenColor)
                        .frame(width: 5.5, height: 5.5)
                }
                Text(target.localizedTitle)
                Text("\(count)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .opacity(0.78)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(isActive ? AdeckHighlight.foreground : .secondary)
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(isActive ? AdeckHighlight.accent.opacity(0.14) : Color.clear)
            )
            .overlay(
                Capsule()
                    .stroke(
                        isActive ? AdeckHighlight.accent.opacity(0.42) : Color.primary.opacity(0.09),
                        lineWidth: 0.75
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Ultra-Compact Left Row (Directory Inline Beside Title!)

struct UnifiedSessionCompactRowView: View {
    let item: UnifiedSessionSearchItem
    let searchPattern: AgentSessionSearchPattern?
    let hasQuery: Bool
    let isSelected: Bool
    var isSelectionMode: Bool = false
    var isBatchSelected: Bool = false
    let onSelect: () -> Void
    let onDoubleTap: () -> Void

    @State private var isHovering = false

    var body: some View {
        let firstSnippet = item.snippets.first

        VStack(alignment: .leading, spacing: 3.5) {
            HStack(spacing: 7) {
                if isSelectionMode {
                    Image(systemName: isBatchSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(isBatchSelected ? AdeckHighlight.foreground : Color.secondary.opacity(0.6))
                }

                UnifiedSessionIdentityBadge(item: item, isSelected: isSelected)

                // Line 1: Highlighted title + inline short directory aside (zero redundant 2nd line!)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(UnifiedSearchHighlighter.highlightedAttributedString(item.title, pattern: searchPattern))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if !item.shortDirectory.isEmpty {
                        Text(item.shortDirectory)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(isSelected ? .secondary : .tertiary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if hasQuery, item.totalHits > 0 {
                    Text("\(item.totalHits)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(AdeckHighlight.foreground)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule()
                                .fill(AdeckHighlight.accent.opacity(0.14))
                        )
                        .overlay(
                            Capsule()
                                .stroke(AdeckHighlight.accent.opacity(0.38), lineWidth: 0.5)
                        )
                } else {
                    Text(AgentRelativeTime.string(from: item.lastModified))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            if let snippet = firstSnippet, (hasQuery || !snippet.excerpt.isEmpty) {
                HStack(spacing: 5.5) {
                    UnifiedSearchRoleTag(role: snippet.role)
                    Text(UnifiedSearchHighlighter.highlightedAttributedString(
                        snippet.excerpt,
                        pattern: hasQuery ? searchPattern : nil,
                        baseColor: .secondary
                    ))
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.tail)
                }
                .padding(.leading, isSelectionMode ? 48 : 27)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(rowBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(
                    isSelected ? AdeckHighlight.accent.opacity(0.42) : Color.clear,
                    lineWidth: 1
                )
        )
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture(count: 2) { onDoubleTap() }
        .onTapGesture(count: 1) { onSelect() }
    }

    private var rowBackground: Color {
        if isSelected || (isSelectionMode && isBatchSelected) {
            return AdeckHighlight.accent.opacity(0.13)
        }
        return isHovering ? Color.primary.opacity(0.05) : .clear
    }
}

// MARK: - Lean Right Match Preview Pane (Pure Matched Content Only — Zero Duplicated Header!)

struct UnifiedSessionMatchPreviewPane: View {
    let item: UnifiedSessionSearchItem?
    let searchPattern: AgentSessionSearchPattern?
    let hasQuery: Bool
    let onOpenMatch: (UnifiedSessionSearchItem, UnifiedSessionMatchSnippet?) -> Void

    var body: some View {
        if let item {
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    // Single whisper-quiet path + count bar (zero duplicate title/buttons).
                    HStack(spacing: 6) {
                        if !item.directoryPath.isEmpty {
                            Text(displayPath(item.directoryPath))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("·")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        Text(headerCountLabel(for: item))
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                        Spacer(minLength: 0)
                    }
                    .padding(.bottom, 7)
                    .overlay(alignment: .bottom) {
                        Divider().opacity(0.6)
                    }

                    if !item.snippets.isEmpty {
                        ForEach(item.snippets) { snippet in
                            UnifiedMatchExcerptCard(
                                snippet: snippet,
                                searchPattern: hasQuery ? searchPattern : nil,
                                onTap: { onOpenMatch(item, snippet) }
                            )
                        }
                    } else {
                        UnifiedTitleOnlyMatchCard(
                            title: item.title,
                            searchPattern: hasQuery ? searchPattern : nil,
                            onTap: { onOpenMatch(item, nil) }
                        )
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 22))
                    .foregroundStyle(.tertiary)
                Text(String(localized: "Select a session to preview matches"))
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func headerCountLabel(for item: UnifiedSessionSearchItem) -> String {
        if hasQuery {
            let count = max(1, item.snippets.count)
            return String(
                format: String(localized: "%lld matched excerpts"),
                Int64(count)
            )
        }
        return item.sourceDisplayName
    }

    private func displayPath(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        return (path as NSString).abbreviatingWithTildeInPath
    }
}

private struct UnifiedMatchExcerptCard: View {
    let snippet: UnifiedSessionMatchSnippet
    let searchPattern: AgentSessionSearchPattern?
    let onTap: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    UnifiedSearchRoleTag(role: snippet.role)
                    Text("Turn #\(snippet.turnIndex)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    if let ts = snippet.timestamp {
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(AgentRelativeTime.string(from: ts))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 8)
                    Text(String(localized: "Jump visually →"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(AdeckHighlight.foreground)
                        .opacity(isHovering ? 1 : 0)
                }

                Text(UnifiedSearchHighlighter.highlightedAttributedString(
                    snippet.fullText,
                    pattern: searchPattern
                ))
                .font(snippet.role.isMonospacedCode
                    ? .system(size: 11, design: .monospaced)
                    : .system(size: 12))
                .foregroundStyle(.primary)
                .lineSpacing(2.5)
                .lineLimit(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(snippet.role.isMonospacedCode ? 8 : 0)
                .background {
                    if snippet.role.isMonospacedCode {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.04))
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isHovering
                        ? AdeckHighlight.accent.opacity(0.06)
                        : Color.primary.opacity(0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(
                        isHovering
                            ? AdeckHighlight.accent.opacity(0.40)
                            : Color.primary.opacity(0.075),
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

private struct UnifiedTitleOnlyMatchCard: View {
    let title: String
    let searchPattern: AgentSessionSearchPattern?
    let onTap: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    UnifiedSearchRoleTag(role: .title)
                    Spacer()
                    Text(String(localized: "Jump visually →"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(AdeckHighlight.foreground)
                        .opacity(isHovering ? 1 : 0)
                }
                Text(UnifiedSearchHighlighter.highlightedAttributedString(title, pattern: searchPattern))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isHovering ? AdeckHighlight.accent.opacity(0.06) : Color.primary.opacity(0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(
                        isHovering ? AdeckHighlight.accent.opacity(0.40) : Color.primary.opacity(0.075),
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}
#endif
