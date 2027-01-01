import AppKit
import SwiftUI

/// Lightweight, precomputed summary of a single conversation turn used by the
/// Doubao-style minimalist quick-review rail. Built once per turns update so
/// 120Hz scrolling and hover gliding never re-scan transcript content.
struct ConversationTurnReviewEntry: Identifiable, Equatable, Sendable {
    let id: String
    let ordinal: Int
    let title: String
    let snippet: String?
    let timestamp: Date?
    let copyablePrompt: String?
    let toolCount: Int
    let diffFileCount: Int

    var formattedTimestamp: String? {
        guard let timestamp else { return nil }
        return Self.formatTimestamp(timestamp)
    }

    static func entries(from turns: [AgentConversationTurn]) -> [ConversationTurnReviewEntry] {
        guard !turns.isEmpty else { return [] }
        var out: [ConversationTurnReviewEntry] = []
        out.reserveCapacity(turns.count)
        for (idx, turn) in turns.enumerated() {
            let rawPrompt = turn.prompt?.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let firstResponseText = turn.responses.first(where: {
                !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            })?.text

            let title: String
            let copyable: String?
            let snippet: String?

            if let rawPrompt, !rawPrompt.isEmpty {
                title = compactSummary(rawPrompt, maxLength: 110)
                copyable = rawPrompt
                if let firstResponseText {
                    snippet = compactSummary(stripInlineMarkdown(firstResponseText), maxLength: 150)
                } else {
                    snippet = activityFallbackSnippet(toolCount: turn.tools.count, diffFileCount: turn.mergedDiffs.count)
                }
            } else if let firstResponseText {
                title = compactSummary(stripInlineMarkdown(firstResponseText), maxLength: 110)
                copyable = nil
                snippet = activityFallbackSnippet(toolCount: turn.tools.count, diffFileCount: turn.mergedDiffs.count)
            } else if !turn.tools.isEmpty {
                title = String(localized: "Tool activity")
                copyable = nil
                snippet = activityFallbackSnippet(toolCount: turn.tools.count, diffFileCount: turn.mergedDiffs.count)
            } else {
                title = String(localized: "Assistant response")
                copyable = nil
                snippet = nil
            }

            out.append(ConversationTurnReviewEntry(
                id: turn.id,
                ordinal: idx + 1,
                title: title,
                snippet: snippet,
                timestamp: turn.endedAt ?? turn.startedAt,
                copyablePrompt: copyable,
                toolCount: turn.tools.count,
                diffFileCount: turn.mergedDiffs.count
            ))
        }
        return out
    }

    private static func activityFallbackSnippet(toolCount: Int, diffFileCount: Int) -> String? {
        var parts: [String] = []
        if diffFileCount > 0 {
            parts.append(
                diffFileCount == 1
                    ? String(localized: "1 file")
                    : String(format: String(localized: "%lld files"), Int64(diffFileCount))
            )
        }
        if toolCount > 0 {
            parts.append(
                toolCount == 1
                    ? String(localized: "1 tool")
                    : String(format: String(localized: "%lld tools"), Int64(toolCount))
            )
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func stripInlineMarkdown(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(min(raw.count, 320))
        let prefix = raw.prefix(400)
        for line in prefix.split(separator: "\n", omittingEmptySubsequences: true) {
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            // Skip fenced code block markers so code content stays readable.
            if trimmed.hasPrefix("```") { continue }
            while trimmed.hasPrefix("#") {
                trimmed = String(trimmed.dropFirst())
            }
            trimmed = trimmed.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                trimmed = "• " + trimmed.dropFirst(2)
            }
            if trimmed.isEmpty { continue }
            if !out.isEmpty { out.append(" ") }
            out.append(trimmed)
            if out.count >= 220 { break }
        }
        return out
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
    }

    private static func compactSummary(_ raw: String, maxLength: Int) -> String {
        var result = ""
        result.reserveCapacity(min(raw.count, maxLength + 1))
        var lastWasSpace = true
        for ch in raw {
            let isSpace = ch.isWhitespace || ch.isNewline
            if isSpace {
                if !lastWasSpace {
                    result.append(" ")
                    lastWasSpace = true
                }
            } else {
                result.append(ch)
                lastWasSpace = false
            }
            if result.count >= maxLength {
                return result.trimmingCharacters(in: .whitespaces) + "…"
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    private static let sameDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let otherDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    static func formatTimestamp(_ date: Date, relativeTo now: Date = Date()) -> String {
        if Calendar.current.isDate(date, inSameDayAs: now) {
            return sameDayFormatter.string(from: date)
        }
        return otherDayFormatter.string(from: date)
    }
}

/// Pure, testable layout helper mapping an arbitrary number of conversation
/// turns onto a bounded stack of minimalist horizontal dashes and mapping
/// continuous hover coordinates onto the exact hovered dash & floating card Y.
enum ConversationTurnReviewLayout {
    static let maxVisibleDashes = 32

    struct DashSlot: Identifiable, Equatable, Sendable {
        let id: Int
        /// Representative 0-based global turn index jumped to when this dash is clicked.
        let targetTurnIndex: Int
        /// Whether the currently active turn falls within this dash's turn span.
        let isActive: Bool
    }

    /// Maps `activeRenderedIndex` (0-based index into the rendered suffix of
    /// turns) to the global 0-based index across all turns.
    static func globalActiveIndex(
        renderedIndex: Int?,
        totalCount: Int,
        renderedCount: Int
    ) -> Int? {
        guard totalCount > 0 else { return nil }
        guard let renderedIndex else { return totalCount - 1 }
        let hiddenCount = max(0, totalCount - renderedCount)
        let global = hiddenCount + renderedIndex
        return min(max(0, global), totalCount - 1)
    }

    /// Produces at most `maxDashes` visual dashes covering `0..<totalCount`,
    /// guaranteeing O(1) bounded views even on 500-turn sessions.
    static func dashSlots(
        totalCount: Int,
        activeIndex: Int?,
        maxDashes: Int = maxVisibleDashes
    ) -> [DashSlot] {
        guard totalCount > 0, maxDashes > 0 else { return [] }
        let clampedActive = activeIndex.map { min(max(0, $0), totalCount - 1) }

        if totalCount <= maxDashes {
            return (0..<totalCount).map { idx in
                DashSlot(id: idx, targetTurnIndex: idx, isActive: clampedActive == idx)
            }
        }

        let activeSlot: Int? = clampedActive.map { idx in
            let ratio = Double(idx) / Double(max(1, totalCount - 1))
            return min(maxDashes - 1, max(0, Int((ratio * Double(maxDashes - 1)).rounded())))
        }

        return (0..<maxDashes).map { slot in
            let ratio = Double(slot) / Double(max(1, maxDashes - 1))
            let target = min(totalCount - 1, max(0, Int((ratio * Double(totalCount - 1)).rounded())))
            return DashSlot(id: slot, targetTurnIndex: target, isActive: activeSlot == slot)
        }
    }

    /// Maps a continuous local Y coordinate inside the dash strip to the exact
    /// hovered dash slot with zero dead gaps between consecutive dashes.
    static func slotIndex(
        forY y: CGFloat,
        slotCount: Int,
        slotPitch: CGFloat,
        topPadding: CGFloat
    ) -> Int? {
        guard slotCount > 0, slotPitch > 0 else { return nil }
        let raw = Int(floor((y - topPadding) / slotPitch))
        return min(max(0, raw), slotCount - 1)
    }

    /// Computes the vertical offset (relative to the dash strip's center) so
    /// the single-turn preview card glides smoothly right next to the hovered
    /// dash.
    static func previewCardOffsetY(
        forSlotIndex index: Int,
        slotCount: Int,
        slotPitch: CGFloat,
        topPadding: CGFloat,
        bottomPadding: CGFloat
    ) -> CGFloat {
        guard slotCount > 0 else { return 0 }
        let clamped = min(max(0, index), slotCount - 1)
        let stripHeight = topPadding + CGFloat(slotCount) * slotPitch + bottomPadding
        let slotCenterY = topPadding + (CGFloat(clamped) + 0.5) * slotPitch
        return slotCenterY - stripHeight / 2
    }
}

/// Isolated observable state holding only the active rendered turn index so
/// crossing between turns during 120Hz scrolling re-renders only the minimalist
/// rail overlay and never invalidates the parent conversation view or rebuilds
/// `WincConversationDocument`.
@MainActor
final class ConversationTurnReviewBox: ObservableObject {
    @Published var activeRenderedTurnIndex: Int?

    func setActiveRenderedIndex(_ index: Int?) {
        guard activeRenderedTurnIndex != index else { return }
        activeRenderedTurnIndex = index
    }
}

/// Thin observer wrapper bridging `ConversationTurnReviewBox` to
/// `ConversationTurnReviewRail` without letting parent views subscribe to
/// scroll-driven active-turn updates.
struct ConversationTurnReviewRailOverlay: View {
    @ObservedObject var box: ConversationTurnReviewBox
    let entries: [ConversationTurnReviewEntry]
    let renderedCount: Int
    let palette: CodexThreadPalette
    let onSelectTurn: (String) -> Void
    let onJumpToTop: (() -> Void)?
    let onJumpToBottom: (() -> Void)?
    var onToggleSearch: (() -> Void)? = nil

    var body: some View {
        let globalActive = ConversationTurnReviewLayout.globalActiveIndex(
            renderedIndex: box.activeRenderedTurnIndex,
            totalCount: entries.count,
            renderedCount: renderedCount
        )
        ConversationTurnReviewRail(
            entries: entries,
            activeTurnIndex: globalActive,
            palette: palette,
            onSelectTurn: onSelectTurn,
            onJumpToTop: onJumpToTop,
            onJumpToBottom: onJumpToBottom,
            onToggleSearch: onToggleSearch
        )
    }
}

/// Minimalist 1:1 Doubao-style left-edge minimap rail & gliding single-turn
/// hover preview card.
///
/// Performance & interaction contract:
/// - Renders at most 32 tiny capsule dashes with zero dead gaps via a single
///   continuous hover tracker (`onContinuousHover`).
/// - Gliding across dashes updates a single non-interactive floating preview
///   card (`allowsHitTesting(false)`) aligned to the hovered dash at 120Hz with
///   zero modal trapping, zero open/close lag, and immediate click-to-jump.
struct ConversationTurnReviewRail: View {
    let entries: [ConversationTurnReviewEntry]
    let activeTurnIndex: Int?
    let palette: CodexThreadPalette
    let onSelectTurn: (String) -> Void
    let onJumpToTop: (() -> Void)?
    let onJumpToBottom: (() -> Void)?
    let onToggleSearch: (() -> Void)?

    private static let slotPitch: CGFloat = 10
    private static let railTopPadding: CGFloat = 6
    private static let railBottomPadding: CGFloat = 6

    @State private var hoveredSlotIndex: Int?
    @State private var lastDragSelectedTurnID: String?

    init(
        entries: [ConversationTurnReviewEntry],
        activeTurnIndex: Int?,
        palette: CodexThreadPalette,
        onSelectTurn: @escaping (String) -> Void,
        onJumpToTop: (() -> Void)? = nil,
        onJumpToBottom: (() -> Void)? = nil,
        onToggleSearch: (() -> Void)? = nil
    ) {
        self.entries = entries
        self.activeTurnIndex = activeTurnIndex
        self.palette = palette
        self.onSelectTurn = onSelectTurn
        self.onJumpToTop = onJumpToTop
        self.onJumpToBottom = onJumpToBottom
        self.onToggleSearch = onToggleSearch
    }

    private var clampedActiveIndex: Int? {
        guard !entries.isEmpty else { return nil }
        guard let activeTurnIndex else { return entries.count - 1 }
        return min(max(0, activeTurnIndex), entries.count - 1)
    }

    var body: some View {
        if entries.count >= 2 {
            let slots = ConversationTurnReviewLayout.dashSlots(
                totalCount: entries.count,
                activeIndex: clampedActiveIndex
            )
            let hoveredEntry: ConversationTurnReviewEntry? = {
                guard let idx = hoveredSlotIndex,
                      slots.indices.contains(idx) else { return nil }
                let turnIdx = slots[idx].targetTurnIndex
                return entries.indices.contains(turnIdx) ? entries[turnIdx] : nil
            }()

            dashStrip(slots: slots)
                .overlay(alignment: .leading) {
                    if let entry = hoveredEntry, let idx = hoveredSlotIndex {
                        let offsetY = ConversationTurnReviewLayout.previewCardOffsetY(
                            forSlotIndex: idx,
                            slotCount: slots.count,
                            slotPitch: Self.slotPitch,
                            topPadding: Self.railTopPadding,
                            bottomPadding: Self.railBottomPadding
                        )
                        singleTurnPreviewCard(entry)
                            .offset(x: 34, y: offsetY)
                            .animation(
                                .interactiveSpring(response: 0.14, dampingFraction: 0.90),
                                value: hoveredSlotIndex
                            )
                            .transition(.opacity)
                            .allowsHitTesting(false)
                    }
                }
                .padding(.leading, 8)
                .padding(.vertical, 12)
                .onDisappear {
                    hoveredSlotIndex = nil
                    lastDragSelectedTurnID = nil
                }
        }
    }

    private func dashStrip(slots: [ConversationTurnReviewLayout.DashSlot]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(slots) { slot in
                let isHovered = hoveredSlotIndex == slot.id
                let isEmphasized = slot.isActive || isHovered
                Capsule(style: .continuous)
                    .fill(dashColor(isActive: slot.isActive, isHovered: isHovered))
                    .frame(
                        width: isHovered ? 18 : (slot.isActive ? 16 : 11),
                        height: isEmphasized ? 2.5 : 2
                    )
                    .frame(width: 26, height: Self.slotPitch, alignment: .leading)
                    .animation(.easeOut(duration: 0.10), value: isHovered)
            }
        }
        .padding(.top, Self.railTopPadding)
        .padding(.bottom, Self.railBottomPadding)
        .padding(.horizontal, 2)
        .contentShape(Rectangle())
        .backport.pointerStyle(.link)
        .onContinuousHover(coordinateSpace: .local) { phase in
            switch phase {
            case .active(let location):
                let next = ConversationTurnReviewLayout.slotIndex(
                    forY: location.y,
                    slotCount: slots.count,
                    slotPitch: Self.slotPitch,
                    topPadding: Self.railTopPadding
                )
                if hoveredSlotIndex != next {
                    hoveredSlotIndex = next
                }
            case .ended:
                hoveredSlotIndex = nil
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { value in
                    guard let idx = ConversationTurnReviewLayout.slotIndex(
                        forY: value.location.y,
                        slotCount: slots.count,
                        slotPitch: Self.slotPitch,
                        topPadding: Self.railTopPadding
                    ),
                          slots.indices.contains(idx) else { return }
                    if hoveredSlotIndex != idx {
                        hoveredSlotIndex = idx
                    }
                    let turnIdx = slots[idx].targetTurnIndex
                    guard entries.indices.contains(turnIdx) else { return }
                    let targetID = entries[turnIdx].id
                    if lastDragSelectedTurnID != targetID {
                        lastDragSelectedTurnID = targetID
                        onSelectTurn(targetID)
                    }
                }
                .onEnded { _ in
                    lastDragSelectedTurnID = nil
                }
        )
        .contextMenu {
            let targetEntry: ConversationTurnReviewEntry? = {
                if let idx = hoveredSlotIndex, slots.indices.contains(idx) {
                    let turnIdx = slots[idx].targetTurnIndex
                    if entries.indices.contains(turnIdx) { return entries[turnIdx] }
                }
                if let activeIdx = clampedActiveIndex, entries.indices.contains(activeIdx) {
                    return entries[activeIdx]
                }
                return entries.last
            }()

            if let entry = targetEntry {
                Button {
                    onSelectTurn(entry.id)
                } label: {
                    Label(String(localized: "Jump to Turn"), systemImage: "arrow.turn.down.right")
                }

                if let prompt = entry.copyablePrompt, !prompt.isEmpty {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(prompt, forType: .string)
                    } label: {
                        Label(String(localized: "Copy Prompt"), systemImage: "doc.on.doc")
                    }
                }
            }

            if onJumpToTop != nil || onJumpToBottom != nil {
                Divider()
                if let onJumpToTop {
                    Button {
                        onJumpToTop()
                    } label: {
                        Label(String(localized: "Jump to First Turn"), systemImage: "arrow.up.to.line")
                    }
                }
                if let onJumpToBottom {
                    Button {
                        onJumpToBottom()
                    } label: {
                        Label(String(localized: "Jump to Latest Turn"), systemImage: "arrow.down.to.line")
                    }
                }
            }

            if let onToggleSearch {
                Divider()
                Button {
                    onToggleSearch()
                } label: {
                    Label(String(localized: "Toggle Search"), systemImage: "magnifyingglass")
                }
            }
        }
    }

    private func dashColor(isActive: Bool, isHovered: Bool) -> Color {
        if isHovered {
            return palette.isDark
                ? Color.white.opacity(0.95)
                : Color.black.opacity(0.88)
        }
        if isActive {
            return palette.isDark
                ? Color.white.opacity(0.78)
                : Color.black.opacity(0.72)
        }
        return palette.isDark
            ? Color.white.opacity(0.24)
            : Color.black.opacity(0.18)
    }

    private func singleTurnPreviewCard(_ entry: ConversationTurnReviewEntry) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: entry.title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let snippet = entry.snippet, !snippet.isEmpty {
                Text(verbatim: snippet)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(3)
                    .lineSpacing(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 6) {
                if let timeLabel = entry.formattedTimestamp {
                    Text(String(format: String(localized: "Updated %@"), timeLabel))
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textDim)
                }
                Spacer(minLength: 4)
                Text(verbatim: "\(entry.ordinal)/\(entries.count)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(palette.textDim)
            }
            .padding(.top, 1)
        }
        .transaction { $0.animation = nil }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: 244, alignment: .leading)
        .fixedSize(horizontal: true, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.isDark
                      ? Color(nsColor: .windowBackgroundColor).opacity(0.96)
                      : Color.white.opacity(0.98))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(
                    palette.isDark
                        ? palette.border
                        : Color.black.opacity(0.08),
                    lineWidth: 1
                )
        )
        .shadow(
            color: Color.black.opacity(palette.isDark ? 0.40 : 0.12),
            radius: 14,
            x: 0,
            y: 4
        )
    }
}
