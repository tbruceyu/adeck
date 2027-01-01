#if os(macOS)
import AppKit
import AdeckHUD
import SwiftUI

// MARK: - Pure Formatting Helpers

enum CommandShortcutFormatting {
    private static let modifierCharacters: Set<Character> = ["⌃", "⌥", "⇧", "⌘"]

    /// Combines a previous/next shortcut pair into a compact representation
    /// when both share the exact same modifier prefix (e.g. `⌘[` + `⌘]` ->
    /// `⌘[ / ]`, `⇧⌘[` + `⇧⌘]` -> `⇧⌘[ / ]`), falling back to `prev / next`
    /// when their modifiers differ.
    nonisolated static func combinePair(_ previous: String?, _ next: String?) -> String? {
        let prev = previous?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nxt = next?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validPrev = (prev?.isEmpty == false) ? prev : nil
        let validNext = (nxt?.isEmpty == false) ? nxt : nil

        switch (validPrev, validNext) {
        case (nil, nil):
            return nil
        case (let only?, nil), (nil, let only?):
            return only
        case (let p?, let n?):
            if p == n { return p }
            let (pMods, pKey) = splitModifiersAndKey(p)
            let (nMods, nKey) = splitModifiersAndKey(n)
            if !pMods.isEmpty, pMods == nMods, !pKey.isEmpty, !nKey.isEmpty {
                return "\(pMods)\(pKey) / \(nKey)"
            }
            return "\(p) / \(n)"
        }
    }

    private nonisolated static func splitModifiersAndKey(_ shortcut: String) -> (modifiers: String, key: String) {
        var idx = shortcut.startIndex
        while idx < shortcut.endIndex && modifierCharacters.contains(shortcut[idx]) {
            idx = shortcut.index(after: idx)
        }
        return (String(shortcut[..<idx]), String(shortcut[idx...]))
    }
}

// MARK: - Main-Window Shortcut Bindings & Contextual Hint Builder

struct MainWindowCommandShortcutBindings: Equatable, Sendable {
    var previousSplit: String? = "⌘["
    var nextSplit: String? = "⌘]"
    var previousTab: String? = "⇧⌘["
    var nextTab: String? = "⇧⌘]"
    var splitRight: String? = "⌘D"
    var splitDown: String? = "⇧⌘D"
    var toggleSplitZoom: String? = "⇧⌘⏎"
    var commandPalette: String? = "⇧⌘P"
    var find: String? = "⌘F"
    var newTab: String? = "⌘T"
    var closeSurface: String? = "⌘W"
    var newAgent: String? = "⌥⌘T"
    var toggleVisualAgent: String? = "⇧⌘E"

    var splitNavigationPair: String? {
        CommandShortcutFormatting.combinePair(previousSplit, nextSplit)
    }

    var tabNavigationPair: String? {
        CommandShortcutFormatting.combinePair(previousTab, nextTab)
    }

    @MainActor
    static func live(config: Ghostty.Config? = nil) -> Self {
        Self(
            previousSplit: ShortcutTooltipFormatter.shortcutDisplay(
                forGhosttyAction: "goto_split:previous",
                fallback: "⌘[",
                config: config
            ),
            nextSplit: ShortcutTooltipFormatter.shortcutDisplay(
                forGhosttyAction: "goto_split:next",
                fallback: "⌘]",
                config: config
            ),
            previousTab: ShortcutTooltipFormatter.shortcutDisplay(
                forGhosttyAction: "previous_tab",
                fallback: "⇧⌘[",
                config: config
            ),
            nextTab: ShortcutTooltipFormatter.shortcutDisplay(
                forGhosttyAction: "next_tab",
                fallback: "⇧⌘]",
                config: config
            ),
            splitRight: ShortcutTooltipFormatter.shortcutDisplay(
                forGhosttyAction: "new_split:right",
                fallback: "⌘D",
                config: config
            ),
            splitDown: ShortcutTooltipFormatter.shortcutDisplay(
                forGhosttyAction: "new_split:down",
                fallback: "⇧⌘D",
                config: config
            ),
            toggleSplitZoom: ShortcutTooltipFormatter.shortcutDisplay(
                forGhosttyAction: "toggle_split_zoom",
                fallback: "⇧⌘⏎",
                config: config
            ),
            commandPalette: ShortcutTooltipFormatter.shortcutDisplay(
                forGhosttyAction: "toggle_command_palette",
                fallback: "⇧⌘P",
                config: config
            ),
            find: ShortcutTooltipFormatter.shortcutDisplay(
                forGhosttyAction: "start_search",
                fallback: "⌘F",
                config: config
            ),
            newTab: ShortcutTooltipFormatter.shortcutDisplay(
                forGhosttyAction: "new_tab",
                fallback: "⌘T",
                config: config
            ),
            closeSurface: ShortcutTooltipFormatter.shortcutDisplay(
                forGhosttyAction: "close_surface",
                fallback: "⌘W",
                config: config
            ),
            newAgent: "⌥⌘T",
            toggleVisualAgent: "⇧⌘E"
        )
    }
}

struct CommandShortcutHintItem: Identifiable, Equatable, Sendable {
    let id: String
    let shortcut: String
    let label: String
    let isHighlighted: Bool

    init(
        id: String,
        shortcut: String,
        label: String,
        isHighlighted: Bool = false
    ) {
        self.id = id
        self.shortcut = shortcut
        self.label = label
        self.isHighlighted = isHighlighted
    }
}

struct MainWindowCommandShortcutContext: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case terminal
        case embeddedToolTab(canSearch: Bool, isDeckSplit: Bool)
        case visualAgentSession(canReturnToTerminal: Bool)
        case visualAgentCreation
        case visualAgentStreaming
        case adeckDaemonChat
    }

    var mode: Mode
    var tabCount: Int
    var splitCount: Int
    var isSurfaceZoomed: Bool
    var hasOpenToolTabs: Bool
    var showsLeftRail: Bool
    var visualAgentToggleMode: VisualAgentTitlebarToggleMode
}

enum MainWindowCommandShortcutBuilder {
    /// Builds the prioritized list of currently wired, actionable main-window
    /// shortcuts for the bottom floating Command-hold bar. Never emits an
    /// inactive or unbound shortcut for the current focus mode.
    nonisolated static func items(
        for context: MainWindowCommandShortcutContext,
        bindings: MainWindowCommandShortcutBindings
    ) -> [CommandShortcutHintItem] {
        var result: [CommandShortcutHintItem] = []

        switch context.mode {
        case .terminal:
            if let toggleAgent = bindings.toggleVisualAgent {
                switch context.visualAgentToggleMode {
                case .canSwitchToVisual:
                    result.append(CommandShortcutHintItem(
                        id: "toggle-visual-agent",
                        shortcut: toggleAgent,
                        label: String(localized: "Visual Agent"),
                        isHighlighted: true
                    ))
                case .canSwitchToTerminal:
                    result.append(CommandShortcutHintItem(
                        id: "toggle-visual-agent",
                        shortcut: toggleAgent,
                        label: String(localized: "Terminal"),
                        isHighlighted: true
                    ))
                case .hidden:
                    break
                }
            }

            if context.hasOpenToolTabs || context.splitCount > 1,
               let splitPair = bindings.splitNavigationPair {
                result.append(CommandShortcutHintItem(
                    id: "switch-split-or-tool-tab",
                    shortcut: splitPair,
                    label: context.hasOpenToolTabs
                        ? String(localized: "Switch Tab")
                        : String(localized: "Switch Split")
                ))
            }

            if context.tabCount > 1,
               let tabPair = bindings.tabNavigationPair {
                result.append(CommandShortcutHintItem(
                    id: "switch-window-tab",
                    shortcut: tabPair,
                    label: String(localized: "Switch Window Tab")
                ))
            }

            if !context.showsLeftRail {
                if let newAgent = bindings.newAgent {
                    result.append(CommandShortcutHintItem(
                        id: "new-agent",
                        shortcut: newAgent,
                        label: String(localized: "New Agent")
                    ))
                }
                if let newTab = bindings.newTab {
                    result.append(CommandShortcutHintItem(
                        id: "new-tab",
                        shortcut: newTab,
                        label: String(localized: "New Tab")
                    ))
                }
            }

            if let splitRight = bindings.splitRight {
                result.append(CommandShortcutHintItem(
                    id: "split-right",
                    shortcut: splitRight,
                    label: String(localized: "Split")
                ))
            }

            if (context.splitCount > 1 || context.isSurfaceZoomed),
               let zoom = bindings.toggleSplitZoom {
                result.append(CommandShortcutHintItem(
                    id: "toggle-split-zoom",
                    shortcut: zoom,
                    label: context.isSurfaceZoomed
                        ? String(localized: "Reset Zoom")
                        : String(localized: "Zoom Split")
                ))
            }

            if let palette = bindings.commandPalette {
                result.append(CommandShortcutHintItem(
                    id: "command-palette",
                    shortcut: palette,
                    label: String(localized: "Commands")
                ))
            }

            if let find = bindings.find {
                result.append(CommandShortcutHintItem(
                    id: "find",
                    shortcut: find,
                    label: String(localized: "Find")
                ))
            }

        case .embeddedToolTab(let canSearch, let isDeckSplit):
            if let splitPair = bindings.splitNavigationPair {
                result.append(CommandShortcutHintItem(
                    id: "switch-tool-tab",
                    shortcut: splitPair,
                    label: String(localized: "Switch Tab")
                ))
            }
            if isDeckSplit {
                result.append(CommandShortcutHintItem(
                    id: "zoom-tool-split",
                    shortcut: "⇧⌘⏎",
                    label: String(localized: "Zoom Split")
                ))
            }
            if canSearch {
                result.append(CommandShortcutHintItem(
                    id: "find",
                    shortcut: "⌘F",
                    label: String(localized: "Find")
                ))
            }
            result.append(CommandShortcutHintItem(
                id: "close-tool-tab",
                shortcut: "⌘W",
                label: String(localized: "Close Tab")
            ))

        case .visualAgentSession(let canReturnToTerminal):
            if canReturnToTerminal, let toggleAgent = bindings.toggleVisualAgent {
                result.append(CommandShortcutHintItem(
                    id: "toggle-visual-agent",
                    shortcut: toggleAgent,
                    label: String(localized: "Terminal"),
                    isHighlighted: true
                ))
            }
            if context.tabCount > 1 {
                result.append(CommandShortcutHintItem(
                    id: "switch-window-tab",
                    shortcut: "⇧⌘[ / ]",
                    label: String(localized: "Switch Window Tab")
                ))
            }
            result.append(CommandShortcutHintItem(
                id: "find",
                shortcut: "⌘F",
                label: String(localized: "Find")
            ))
            if !canReturnToTerminal, let close = bindings.closeSurface {
                result.append(CommandShortcutHintItem(
                    id: "close-tab",
                    shortcut: close,
                    label: String(localized: "Close Tab")
                ))
            }

        case .visualAgentCreation, .visualAgentStreaming:
            if context.tabCount > 1 {
                result.append(CommandShortcutHintItem(
                    id: "switch-window-tab",
                    shortcut: "⇧⌘[ / ]",
                    label: String(localized: "Switch Window Tab")
                ))
            }
            if let close = bindings.closeSurface {
                result.append(CommandShortcutHintItem(
                    id: "close-tab",
                    shortcut: close,
                    label: String(localized: "Close Tab")
                ))
            }

        case .adeckDaemonChat:
            if context.tabCount > 1 {
                result.append(CommandShortcutHintItem(
                    id: "switch-window-tab",
                    shortcut: "⇧⌘[ / ]",
                    label: String(localized: "Switch Window Tab")
                ))
            }
            result.append(CommandShortcutHintItem(
                id: "find",
                shortcut: "⌘F",
                label: String(localized: "Find")
            ))
            result.append(CommandShortcutHintItem(
                id: "send",
                shortcut: "⌘⏎",
                label: String(localized: "Send")
            ))
        }

        return result
    }
}

// MARK: - Split & Embedded Tool Tab Navigation Target Resolver

/// Pure resolver matching `EmbeddedToolTabManager.navigateSplitsAndTabs` and
/// `SplitTree.focusTarget(for: .previous / .next)` so every `⌘[` / `⌘]` badge
/// reflects the exact slot that pressing the key will focus next.
enum SplitAndToolTabShortcutResolver {
    struct ResolvedTargets: Equatable, Sendable {
        let tabBadges: [EmbeddedToolTabSlotID: String]
        let terminalSplitBadges: [UUID: String]

        static let empty = ResolvedTargets(tabBadges: [:], terminalSplitBadges: [:])
    }

    nonisolated static func resolveUnified(
        entries: [TerminalTabSplitOrder<EmbeddedToolTabSlotID, UUID>.Entry],
        currentTab: EmbeddedToolTabSlotID,
        currentSplit: UUID?,
        previousShortcut: String?,
        nextShortcut: String?
    ) -> ResolvedTargets {
        guard previousShortcut != nil || nextShortcut != nil else { return .empty }

        let prevSlot = previousShortcut != nil
            ? TerminalTabSplitOrder.nextSlot(
                entries: entries,
                currentTab: currentTab,
                currentSplit: currentSplit,
                direction: .previous
            )
            : nil
        let nextSlot = nextShortcut != nil
            ? TerminalTabSplitOrder.nextSlot(
                entries: entries,
                currentTab: currentTab,
                currentSplit: currentSplit,
                direction: .next
            )
            : nil

        var tabBadges: [EmbeddedToolTabSlotID: String] = [:]
        var splitBadges: [UUID: String] = [:]

        // Tab-level badges apply to targets in a different tab slot than `currentTab`.
        let prevTabTarget: EmbeddedToolTabSlotID? = (prevSlot?.tabID != currentTab) ? prevSlot?.tabID : nil
        let nextTabTarget: EmbeddedToolTabSlotID? = (nextSlot?.tabID != currentTab) ? nextSlot?.tabID : nil

        if let prevTabTarget, let nextTabTarget, prevTabTarget == nextTabTarget {
            if let combined = CommandShortcutFormatting.combinePair(previousShortcut, nextShortcut) {
                tabBadges[prevTabTarget] = combined
            }
        } else {
            if let prevTabTarget, let previousShortcut {
                tabBadges[prevTabTarget] = previousShortcut
            }
            if let nextTabTarget, let nextShortcut {
                tabBadges[nextTabTarget] = nextShortcut
            }
        }

        // Terminal split-pane badges apply when `prevSlot` or `nextSlot` targets
        // a different terminal split pane inside the pinned Terminal tab.
        let prevSplitTarget: UUID? = {
            guard case .split(.terminal, let splitID)? = prevSlot,
                  splitID != currentSplit else { return nil }
            return splitID
        }()
        let nextSplitTarget: UUID? = {
            guard case .split(.terminal, let splitID)? = nextSlot,
                  splitID != currentSplit else { return nil }
            return splitID
        }()

        if let prevSplitTarget, let nextSplitTarget, prevSplitTarget == nextSplitTarget {
            if let combined = CommandShortcutFormatting.combinePair(previousShortcut, nextShortcut) {
                splitBadges[prevSplitTarget] = combined
            }
        } else {
            if let prevSplitTarget, let previousShortcut {
                splitBadges[prevSplitTarget] = previousShortcut
            }
            if let nextSplitTarget, let nextShortcut {
                splitBadges[nextSplitTarget] = nextShortcut
            }
        }

        return ResolvedTargets(tabBadges: tabBadges, terminalSplitBadges: splitBadges)
    }

    nonisolated static func resolveTerminalSplitsOnly(
        orderedSplitIDs: [UUID],
        focusedSplitID: UUID?,
        previousShortcut: String?,
        nextShortcut: String?
    ) -> [UUID: String] {
        guard orderedSplitIDs.count > 1,
              let focusedSplitID,
              orderedSplitIDs.contains(focusedSplitID) else {
            return [:]
        }
        let entries = [
            TerminalTabSplitOrder<EmbeddedToolTabSlotID, UUID>.Entry(
                tabID: .terminal,
                splits: orderedSplitIDs
            ),
        ]
        return resolveUnified(
            entries: entries,
            currentTab: .terminal,
            currentSplit: focusedSplitID,
            previousShortcut: previousShortcut,
            nextShortcut: nextShortcut
        ).terminalSplitBadges
    }
}

// MARK: - SwiftUI Window Anchor & Shared Keycap Primitives

enum CommandShortcutKeycapStyle {
    /// High-contrast floating keycap pill overlaid on buttons/tabs without layout shift.
    case overlay
    /// Quiet inline keycap pill used in headers, footers, and the floating bar.
    case inline
    /// Accent-tinted keycap pill reserved for live Agent switching (`⇧⌘E`).
    case accent
    /// Frosted surface keycap readable over any Dark or Light terminal color theme.
    case terminalPane
}

struct CommandShortcutKeycapBadge: View {
    let shortcut: String
    var style: CommandShortcutKeycapStyle = .overlay
    var compact: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = (colorScheme == .dark)
        Text(verbatim: shortcut)
            .font(.system(size: compact ? 9.5 : 10, weight: .medium, design: .monospaced))
            .foregroundStyle(foregroundColor(isDark: isDark))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, compact ? 4.5 : 5.5)
            .padding(.vertical, compact ? 1.5 : 2)
            .background(backgroundView(isDark: isDark))
            .overlay(
                RoundedRectangle(cornerRadius: compact ? 4 : 4.5, style: .continuous)
                    .strokeBorder(borderColor(isDark: isDark), lineWidth: 0.65)
            )
            .shadow(
                color: shadowColor(isDark: isDark),
                radius: style == .inline ? 0 : 2.5,
                x: 0,
                y: style == .inline ? 0 : 1
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func foregroundColor(isDark: Bool) -> Color {
        switch style {
        case .accent:
            return AdeckHighlight.foreground
        case .inline:
            return isDark ? Color.white.opacity(0.84) : Color.black.opacity(0.76)
        case .overlay, .terminalPane:
            return isDark ? Color.white.opacity(0.92) : Color.black.opacity(0.86)
        }
    }

    @ViewBuilder
    private func backgroundView(isDark: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 4 : 4.5, style: .continuous)
        switch style {
        case .inline:
            shape.fill(Color.primary.opacity(isDark ? 0.11 : 0.075))
        case .overlay:
            shape.fill(
                Color(nsColor: .controlBackgroundColor).opacity(isDark ? 0.94 : 0.96)
            )
        case .accent:
            ZStack {
                shape.fill(
                    Color(nsColor: .controlBackgroundColor).opacity(isDark ? 0.92 : 0.96)
                )
                shape.fill(AdeckHighlight.accent.opacity(isDark ? 0.22 : 0.14))
            }
        case .terminalPane:
            shape.fill(.regularMaterial)
        }
    }

    private func borderColor(isDark: Bool) -> Color {
        switch style {
        case .accent:
            return AdeckHighlight.accent.opacity(isDark ? 0.55 : 0.42)
        case .inline:
            return Color.primary.opacity(isDark ? 0.16 : 0.12)
        case .overlay, .terminalPane:
            return Color.primary.opacity(isDark ? 0.22 : 0.16)
        }
    }

    private func shadowColor(isDark: Bool) -> Color {
        switch style {
        case .inline:
            return .clear
        case .overlay, .accent, .terminalPane:
            return Color.black.opacity(isDark ? 0.36 : 0.12)
        }
    }
}

/// Passive zero-size probe that resolves the enclosing `NSWindow` once attached
/// so SwiftUI controls anywhere in the main window can gate Command-hold badges
/// on `CommandKeyMonitor.shared.isActive(for: window)`.
private struct CommandShortcutWindowProbe: NSViewRepresentable {
    let onWindowChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ProbeNSView {
        let view = ProbeNSView()
        view.onWindowChange = onWindowChange
        return view
    }

    func updateNSView(_ nsView: ProbeNSView, context: Context) {
        nsView.onWindowChange = onWindowChange
        nsView.reportIfNeeded()
    }

    final class ProbeNSView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?
        private weak var lastReportedWindow: NSWindow?
        private var hasReported = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reportIfNeeded()
        }

        func reportIfNeeded() {
            let current = window
            if !hasReported || lastReportedWindow !== current {
                hasReported = true
                lastReportedWindow = current
                DispatchQueue.main.async { [weak self, weak current] in
                    guard let self else { return }
                    self.onWindowChange?(current)
                }
            }
        }
    }
}

private struct CommandShortcutOverlayBadgeLeaf: View {
    let shortcut: String?
    let style: CommandShortcutKeycapStyle
    let compact: Bool
    let offset: CGSize
    let isEnabled: Bool
    weak var hostWindow: NSWindow?

    @ObservedObject private var monitor = CommandKeyMonitor.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shouldShow: Bool {
        guard isEnabled,
              let shortcut,
              !shortcut.isEmpty else {
            return false
        }
        return monitor.isActive(for: hostWindow)
    }

    var body: some View {
        Group {
            if shouldShow, let shortcut {
                CommandShortcutKeycapBadge(
                    shortcut: shortcut,
                    style: style,
                    compact: compact
                )
                .offset(offset)
                .transition(reduceMotion ? .identity : .opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: shouldShow)
    }
}

private struct CommandShortcutOverlayBadgeModifier: ViewModifier {
    let shortcut: String?
    let style: CommandShortcutKeycapStyle
    let alignment: Alignment
    let compact: Bool
    let offset: CGSize
    let isEnabled: Bool

    @State private var hostWindow: NSWindow?

    func body(content: Content) -> some View {
        content
            .background(
                CommandShortcutWindowProbe { win in
                    if hostWindow !== win {
                        hostWindow = win
                    }
                }
                .allowsHitTesting(false)
            )
            .overlay(alignment: alignment) {
                CommandShortcutOverlayBadgeLeaf(
                    shortcut: shortcut,
                    style: style,
                    compact: compact,
                    offset: offset,
                    isEnabled: isEnabled,
                    hostWindow: hostWindow
                )
            }
    }
}

extension View {
    /// Overlays a non-interactive keycap pill while Command is held in this
    /// view's active key window, causing zero layout shift to sibling controls.
    func commandShortcutOverlayBadge(
        _ shortcut: String?,
        style: CommandShortcutKeycapStyle = .overlay,
        alignment: Alignment = .topTrailing,
        compact: Bool = true,
        offset: CGSize = .zero,
        isEnabled: Bool = true
    ) -> some View {
        modifier(CommandShortcutOverlayBadgeModifier(
            shortcut: shortcut,
            style: style,
            alignment: alignment,
            compact: compact,
            offset: offset,
            isEnabled: isEnabled
        ))
    }
}

/// Evaluates `content(isCommandActive)` using the enclosing window's live
/// `CommandKeyMonitor` scope, for inline slots that need reactive Command state.
struct WindowCommandKeyActiveContainer<Content: View>: View {
    @ObservedObject private var monitor = CommandKeyMonitor.shared
    @State private var hostWindow: NSWindow?
    let content: (Bool) -> Content

    init(@ViewBuilder content: @escaping (Bool) -> Content) {
        self.content = content
    }

    var body: some View {
        content(monitor.isActive(for: hostWindow))
            .background(
                CommandShortcutWindowProbe { win in
                    if hostWindow !== win {
                        hostWindow = win
                    }
                }
                .allowsHitTesting(false)
            )
    }
}

// MARK: - Main-Window Bottom Floating Command Shortcut Bar

@MainActor
final class MainWindowCommandShortcutBarState: ObservableObject {
    @Published var items: [CommandShortcutHintItem] = []
    @Published var isVisible: Bool = false
    @Published var availableWidth: CGFloat = 0
}

struct MainWindowCommandShortcutBarView: View {
    @ObservedObject var state: MainWindowCommandShortcutBarState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Keeps only the highest-priority items that fit comfortably inside the
    /// available center workspace width without wrapping or truncating.
    private var visibleItems: [CommandShortcutHintItem] {
        guard !state.items.isEmpty else { return [] }
        let maxBudget = max(0, state.availableWidth - 48)
        guard maxBudget > 140 else { return [] }

        var chosen: [CommandShortcutHintItem] = []
        var usedWidth: CGFloat = 24 // outer horizontal padding
        for item in state.items {
            let estimatedKeyW = Self.estimatedTextWidth(item.shortcut, monospaced: true) + 12
            let estimatedLabelW = Self.estimatedTextWidth(item.label, monospaced: false)
            let itemW = estimatedKeyW + 5 + estimatedLabelW + (chosen.isEmpty ? 0 : 21)
            if !chosen.isEmpty && usedWidth + itemW > maxBudget {
                break
            }
            chosen.append(item)
            usedWidth += itemW
        }
        return chosen
    }

    private static func estimatedTextWidth(_ text: String, monospaced: Bool) -> CGFloat {
        var width: CGFloat = 0
        for scalar in text.unicodeScalars {
            if scalar.value >= 0x2E80 {
                width += 11.5
            } else if monospaced {
                width += 7.0
            } else {
                width += 6.5
            }
        }
        return width
    }

    var body: some View {
        let items = visibleItems
        let shown = state.isVisible && !items.isEmpty
        let isDark = (colorScheme == .dark)

        VStack(spacing: 0) {
            Spacer(minLength: 0)
            if shown {
                HStack(spacing: 10) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            Rectangle()
                                .fill(Color.primary.opacity(isDark ? 0.14 : 0.10))
                                .frame(width: 1, height: 12)
                        }
                        HStack(spacing: 5) {
                            CommandShortcutKeycapBadge(
                                shortcut: item.shortcut,
                                style: item.isHighlighted ? .accent : .inline,
                                compact: false
                            )
                            Text(item.label)
                                .font(.system(size: 11, weight: item.isHighlighted ? .medium : .regular))
                                .foregroundStyle(
                                    item.isHighlighted
                                        ? AdeckHighlight.foreground
                                        : Color.primary.opacity(isDark ? 0.80 : 0.72)
                                )
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6.5)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.regularMaterial)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            Color.primary.opacity(isDark ? 0.16 : 0.12),
                            lineWidth: 0.75
                        )
                )
                .shadow(
                    color: Color.black.opacity(isDark ? 0.36 : 0.12),
                    radius: 12,
                    x: 0,
                    y: 4
                )
                .padding(.bottom, 14)
                .transition(reduceMotion ? .identity : .opacity)
                .accessibilityIdentifier("main-window-command-shortcut-bar")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.11), value: shown)
        .allowsHitTesting(false)
    }
}

/// Passive `NSHostingView` that never intercepts pointer events, ensuring the
/// floating Command shortcut bar cannot block clicks, text selection, or drops.
@MainActor
final class CommandShortcutPassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - AppKit Keycap Pill (Left Vertical Tab Rail)

@MainActor
final class AppKitShortcutKeycapView: NSView {
    enum Style {
        case inline
        case compactOverlay
        case accent
    }

    private let style: Style
    private let label = NSTextField(labelWithString: "")

    var shortcut: String = "" {
        didSet {
            guard shortcut != oldValue else { return }
            label.stringValue = shortcut
            isHidden = shortcut.isEmpty
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    init(style: Style = .inline) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.65
        isHidden = true

        let fontSize: CGFloat = (style == .compactOverlay) ? 9 : 10
        label.font = .monospacedSystemFont(ofSize: fontSize, weight: .medium)
        label.alignment = .center
        label.lineBreakMode = .byClipping
        label.maximumNumberOfLines = 1
        addSubview(label)

        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var intrinsicContentSize: NSSize {
        guard !shortcut.isEmpty else { return .zero }
        let horizontalPad: CGFloat = (style == .compactOverlay) ? 3.5 : 5
        let height: CGFloat = (style == .compactOverlay) ? 14 : 16
        let textW = ceil(label.intrinsicContentSize.width)
        return NSSize(width: textW + horizontalPad * 2, height: height)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            layer?.cornerRadius = (style == .compactOverlay) ? 3.5 : 4.5
            switch style {
            case .inline:
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.10 : 0.07).cgColor
                layer?.borderColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.16 : 0.12).cgColor
                label.textColor = .labelColor.withAlphaComponent(isDark ? 0.84 : 0.78)
            case .compactOverlay:
                layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(isDark ? 0.94 : 0.96).cgColor
                layer?.borderColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.24 : 0.18).cgColor
                label.textColor = .labelColor.withAlphaComponent(isDark ? 0.92 : 0.86)
            case .accent:
                layer?.backgroundColor = AdeckHighlight.nsAccent.withAlphaComponent(isDark ? 0.22 : 0.14).cgColor
                layer?.borderColor = AdeckHighlight.nsAccent.withAlphaComponent(isDark ? 0.48 : 0.36).cgColor
                label.textColor = AdeckHighlight.nsForeground
            }
            CATransaction.commit()
        }
    }

    override func layout() {
        super.layout()
        let textH = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(
            x: 0,
            y: floor((bounds.height - textH) * 0.5),
            width: bounds.width,
            height: textH
        )
    }
}
#endif
