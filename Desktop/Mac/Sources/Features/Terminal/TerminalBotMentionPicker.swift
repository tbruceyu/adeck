import AdeckCore
import AdeckHUD
import AppKit
import SwiftUI

extension Notification.Name {
    /// Broadcast whenever the terminal `@` Bot-mention onboarding hint is
    /// permanently dismissed (either by using the shortcut or clicking "Don't show again").
    static let terminalBotMentionHintPermanentlyDismissed = Notification.Name(
        "com.adeck.terminalBotMentionHintPermanentlyDismissed"
    )
}

// MARK: - Shortcut Matching & Onboarding Hint Persistence

enum TerminalBotMentionShortcut {
    /// Keycap symbols rendered in Command Palette and onboarding hints.
    static let displaySymbols: [String] = ["⌘", "@"]
    /// Compact shortcut label shown in tooltips and hint pills.
    static let displayLabel: String = "⌘@"
    /// ANSI `2` / `@` virtual key code (`kVK_ANSI_2`).
    static let ansiTwoKeyCode: UInt16 = 19

    static func matches(_ event: NSEvent) -> Bool {
        matches(
            modifiers: event.modifierFlags,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            keyCode: event.keyCode
        )
    }

    static func matches(
        modifiers: NSEvent.ModifierFlags,
        charactersIgnoringModifiers: String?,
        keyCode: UInt16
    ) -> Bool {
        let cleanMods = modifiers.intersection([.command, .control, .option, .shift])
        let chars = charactersIgnoringModifiers ?? ""
        // Primary chord: Cmd+Shift+@ (on US keyboards Cmd+Shift+2 / keyCode 19,
        // including when an IME such as Chinese Pinyin is active).
        if cleanMods == [.command, .shift] &&
            (chars == "@" || chars == "2" || keyCode == ansiTwoKeyCode) {
            return true
        }
        // Keyboard layouts where '@' does not require Shift (e.g. JIS).
        if cleanMods == .command && chars == "@" {
            return true
        }
        return false
    }
}

enum TerminalBotMentionHintPreferences {
    static let dismissedDefaultsKey = "AdeckTerminalBotMentionHintDismissed"

    static func isPermanentlyDismissed(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: dismissedDefaultsKey)
    }

    static func markUsedShortcut(defaults: UserDefaults = .standard) {
        dismissPermanently(defaults: defaults)
    }

    static func dismissPermanently(defaults: UserDefaults = .standard) {
        let wasDismissed = defaults.bool(forKey: dismissedDefaultsKey)
        defaults.set(true, forKey: dismissedDefaultsKey)
        if !wasDismissed {
            NotificationCenter.default.post(
                name: .terminalBotMentionHintPermanentlyDismissed,
                object: nil
            )
        }
    }

    static func reset(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: dismissedDefaultsKey)
    }
}

// MARK: - Terminal `@` Input Boundary Tracker

/// Tracks word-boundary state for terminal input so Adeck can:
/// 1. Show the subtle bottom-right `⌘@` onboarding hint only on a standalone `@`
///    (never on emails or SSH targets like `user@host`), and
/// 2. Know whether invoking `⌘@` immediately after typing `@` should strip that
///    preceding `@` before pasting `@<handle> ` so it never produces `@@<handle>`.
struct TerminalAtMentionTracker: Equatable, Sendable {
    enum BoundaryState: Equatable, Sendable {
        case atWordBoundary
        case insideWord
        case standaloneAtTyped
    }

    enum ControlKeyKind: Equatable, Sendable {
        case backspace
        case enter
        case escape
        case tab
        case lineReset
        case navigation
    }

    enum HintAction: Equatable, Sendable {
        case none
        case showHint
        case dismissHint
    }

    static let hintCooldownInterval: TimeInterval = 30.0
    static let hintAutoDismissDelay: TimeInterval = 7.0

    private(set) var state: BoundaryState = .atWordBoundary
    private(set) var lastHintShownAt: TimeInterval?

    /// True only when the immediately preceding committed input was a standalone `@`.
    var hasPendingStandaloneAt: Bool {
        state == .standaloneAtTyped
    }

    mutating func noteCommittedText(
        _ text: String,
        now: TimeInterval,
        canShowOnboardingHint: Bool
    ) -> HintAction {
        guard !text.isEmpty else { return .none }

        if text == "@" {
            if state == .atWordBoundary {
                state = .standaloneAtTyped
                guard canShowOnboardingHint else { return .none }
                if let last = lastHintShownAt, now - last < Self.hintCooldownInterval {
                    return .none
                }
                lastHintShownAt = now
                return .showHint
            } else {
                let wasStandalone = (state == .standaloneAtTyped)
                state = .insideWord
                return wasStandalone ? .dismissHint : .none
            }
        }

        if let last = text.last {
            if last.isWhitespace || last.isNewline {
                state = .atWordBoundary
            } else {
                state = .insideWord
            }
        }

        if text.contains(where: \.isNewline) {
            return .dismissHint
        }
        return .none
    }

    mutating func noteControlKey(_ kind: ControlKeyKind) -> HintAction {
        switch kind {
        case .backspace:
            if state == .standaloneAtTyped {
                state = .atWordBoundary
                return .dismissHint
            }
            return .none

        case .enter, .escape, .lineReset:
            state = .atWordBoundary
            return .dismissHint

        case .tab:
            state = .atWordBoundary
            return .none

        case .navigation:
            if state == .standaloneAtTyped {
                state = .insideWord
            }
            return .none
        }
    }

    mutating func notePastedText(_ text: String) -> HintAction {
        guard !text.isEmpty else { return .none }
        if let last = text.last, last.isWhitespace || last.isNewline {
            state = .atWordBoundary
        } else {
            state = .insideWord
        }
        return text.contains(where: \.isNewline) ? .dismissHint : .none
    }

    mutating func noteInsertedBotMention() {
        state = .atWordBoundary
    }

    mutating func resetForFocusChange() -> HintAction {
        state = .atWordBoundary
        return .dismissHint
    }

    /// Formats a Bot mention token for terminal insertion (matches visual composer format).
    static func mentionInsertionText(for bot: AgentComposerBotMention) -> String {
        let handle = bot.handle
        let formatted = handle.contains(" ") ? "@\"\(handle)\"" : "@\(handle)"
        return "\(formatted) "
    }
}

// MARK: - Bottom-Right Onboarding Hint Pill

/// Non-intrusive bottom-right capsule hint displayed when the user types a
/// standalone `@` in a terminal before they have used `⌘@` or dismissed the tip.
struct TerminalBotMentionHintOverlay: View {
    let onOpenPicker: () -> Void
    let onDismissPermanently: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isOpenHovered = false
    @State private var isDismissHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onOpenPicker) {
                HStack(spacing: 5) {
                    Image(systemName: "at.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AdeckHighlight.accent(for: colorScheme))

                    Text(String(localized: "Press"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)

                    Text(TerminalBotMentionShortcut.displayLabel)
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(AdeckHighlight.softFill(for: colorScheme))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(AdeckHighlight.softBorder(for: colorScheme), lineWidth: 0.6)
                        )

                    Text(String(localized: "to @mention a Bot"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .padding(.vertical, 2)
                .padding(.horizontal, 2)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isOpenHovered ? Color.primary.opacity(0.06) : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isOpenHovered = $0 }
            .help(
                ShortcutTooltipFormatter.tooltip(
                    String(localized: "Mention Bot"),
                    shortcut: TerminalBotMentionShortcut.displayLabel
                )
            )

            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12))
                .frame(width: 1, height: 12)

            Button(action: onDismissPermanently) {
                Text(String(localized: "Don't show again"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(isDismissHovered ? .primary : .secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(isDismissHovered ? Color.primary.opacity(0.07) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isDismissHovered = $0 }
            .help(String(localized: "Permanently hide this @mention hint"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule()
                .fill(.regularMaterial)
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    AdeckHighlight.softBorder(for: colorScheme),
                    lineWidth: 0.8
                )
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.14), radius: 7, y: 2)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Bot mention shortcut hint"))
    }
}

// MARK: - Cursor-Anchored Terminal Bot Mention Popover

/// Live state for the compact Bot mention popover attached to a `Ghostty.SurfaceView`.
struct TerminalBotMentionPickerState: Equatable, Sendable {
    /// Cursor rect in top-left surface coordinates.
    let cursorRect: CGRect
    /// True when invoking `⌘@` immediately followed a standalone `@` that should be
    /// removed before pasting `@<handle> `.
    let replacePrecedingAt: Bool
}

/// Pure geometry calculator placing the compact Bot popover right beside the
/// terminal cursor while staying cleanly clamped inside the surface bounds.
enum TerminalBotMentionPopoverPlacement {
    static let preferredWidth: CGFloat = 276
    static let minWidth: CGFloat = 200
    static let maxHeight: CGFloat = 232
    static let edgeMargin: CGFloat = 8
    static let cursorGap: CGFloat = 6

    static func size(forBotCount count: Int, containerSize: CGSize) -> CGSize {
        let width = min(preferredWidth, max(minWidth, containerSize.width - edgeMargin * 2))
        let rowsHeight: CGFloat = count == 0
            ? 84
            : CGFloat(min(count, 5)) * 38 + 10
        let height = min(maxHeight, max(92, 34 + 1 + rowsHeight))
        return CGSize(width: width, height: height)
    }

    static func origin(
        cursorRect: CGRect,
        popoverSize: CGSize,
        containerSize: CGSize
    ) -> CGPoint {
        let maxX = max(edgeMargin, containerSize.width - edgeMargin - popoverSize.width)
        let x = min(max(edgeMargin, cursorRect.minX), maxX)

        let spaceAbove = cursorRect.minY - edgeMargin
        let spaceBelow = containerSize.height - cursorRect.maxY - edgeMargin
        let preferAbove = spaceAbove >= popoverSize.height + cursorGap
            || (cursorRect.midY >= containerSize.height * 0.45 && spaceAbove >= spaceBelow)

        let rawY: CGFloat
        if preferAbove {
            rawY = cursorRect.minY - cursorGap - popoverSize.height
        } else {
            rawY = cursorRect.maxY + cursorGap
        }
        let maxY = max(edgeMargin, containerSize.height - edgeMargin - popoverSize.height)
        let y = min(max(edgeMargin, rawY), maxY)
        return CGPoint(x: x, y: y)
    }
}

/// Lightweight inline popover anchored beside the active terminal cursor (`⌘@`)
/// to quickly search enabled Adeck Bots and paste `@<handle> `.
struct TerminalBotMentionPickerView: View {
    let surfaceView: Ghostty.SurfaceView
    let state: TerminalBotMentionPickerState
    let ghosttyConfig: Ghostty.Config
    let onDismiss: () -> Void

    @ObservedObject private var adeckDaemonStore = AdeckDaemonStore.shared
    @State private var rawQuery: String = ""
    @State private var selectedIndex: Int = 0
    @State private var hoveredBotID: String?
    @FocusState private var isSearchFocused: Bool
    @State private var isTrackingContextMenu: Bool = false

    private var query: String {
        rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var enabledBots: [AgentComposerBotMention] {
        adeckDaemonStore.bots
            .filter { $0.enabled && $0.deletedAt == nil }
            .map(AgentComposerBotMention.init(profile:))
    }

    private var filteredBots: [AgentComposerBotMention] {
        AgentComposerBotMention.search(query: query, in: enabledBots, limit: 20)
    }

    private var selectedBot: AgentComposerBotMention? {
        guard !filteredBots.isEmpty else { return nil }
        let idx = min(max(0, selectedIndex), filteredBots.count - 1)
        return filteredBots[idx]
    }

    var body: some View {
        let scheme: ColorScheme = NSColor(ghosttyConfig.backgroundColor).isLightColor
            ? .light
            : .dark

        GeometryReader { geometry in
            let popSize = TerminalBotMentionPopoverPlacement.size(
                forBotCount: filteredBots.count,
                containerSize: geometry.size
            )
            let popOrigin = TerminalBotMentionPopoverPlacement.origin(
                cursorRect: state.cursorRect,
                popoverSize: popSize,
                containerSize: geometry.size
            )

            ZStack(alignment: .topLeading) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onDismiss()
                    }

                popoverCard(scheme: scheme, width: popSize.width)
                    .offset(x: popOrigin.x, y: popOrigin.y)
                    .zIndex(1)
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .environment(\.colorScheme, scheme)
        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomLeading)))
        .onAppear {
            rawQuery = ""
            selectedIndex = 0
            adeckDaemonStore.refreshBots()
            DispatchQueue.main.async {
                isSearchFocused = true
            }
        }
    }

    private func popoverCard(scheme: ColorScheme, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            searchHeader(scheme: scheme)

            Divider()

            botListBody(scheme: scheme)
        }
        .frame(width: width)
        .background(
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                Rectangle()
                    .fill(ghosttyConfig.backgroundColor.opacity(0.65))
            }
            .compositingGroup()
        )
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(
                    AdeckHighlight.softBorder(for: scheme),
                    lineWidth: 0.9
                )
        )
        .shadow(color: .black.opacity(scheme == .dark ? 0.38 : 0.18), radius: 16, x: 0, y: 6)
    }

    private func searchHeader(scheme: ColorScheme) -> some View {
        ZStack {
            // Hidden keyboard shortcuts for list navigation, copy, refresh, and toggle-close.
            Group {
                Button { moveSelection(-1) } label: { Color.clear }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.upArrow, modifiers: [])
                Button { moveSelection(1) } label: { Color.clear }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.downArrow, modifiers: [])
                Button { moveSelection(-1) } label: { Color.clear }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.init("p"), modifiers: [.control])
                Button { moveSelection(1) } label: { Color.clear }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.init("n"), modifiers: [.control])
                Button { copySelectedBotMention() } label: { Color.clear }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.init("c"), modifiers: [.command])
                Button { adeckDaemonStore.refreshBots() } label: { Color.clear }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.init("r"), modifiers: [.command])
                Button { onDismiss() } label: { Color.clear }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.init("@"), modifiers: [.command, .shift])
                Button { onDismiss() } label: { Color.clear }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.init("2"), modifiers: [.command, .shift])
            }
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)

            HStack(spacing: 6) {
                Text(verbatim: "@")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(AdeckHighlight.foreground(for: scheme))

                TextField(String(localized: "Mention a Bot…"), text: $rawQuery)
                    .font(.system(size: 12.5, weight: .regular))
                    .frame(height: 32)
                    .textFieldStyle(.plain)
                    .focused($isSearchFocused)
                    .onChange(of: rawQuery) { _, _ in
                        selectedIndex = 0
                    }
                    .onChange(of: isSearchFocused) { _, focused in
                        if !focused && !isTrackingContextMenu {
                            onDismiss()
                        }
                    }
                    .onExitCommand {
                        onDismiss()
                    }
                    .onMoveCommand { direction in
                        switch direction {
                        case .up: moveSelection(-1)
                        case .down: moveSelection(1)
                        default: break
                        }
                    }
                    .onSubmit {
                        if let bot = selectedBot {
                            selectBot(bot)
                        }
                    }

                if !rawQuery.isEmpty {
                    Button {
                        rawQuery = ""
                        isSearchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Clear search"))
                }

                Button {
                    adeckDaemonStore.refreshBots()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(
                    ShortcutTooltipFormatter.tooltip(
                        String(localized: "Refresh Bots"),
                        shortcut: "⌘R"
                    )
                )
            }
            .padding(.horizontal, 9)
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
                isTrackingContextMenu = true
            }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
                isTrackingContextMenu = false
                DispatchQueue.main.async {
                    isSearchFocused = true
                }
            }
        }
    }

    @ViewBuilder
    private func botListBody(scheme: ColorScheme) -> some View {
        if enabledBots.isEmpty {
            VStack(spacing: 5) {
                Text(String(localized: "No enabled Bots available"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Button {
                    adeckDaemonStore.refreshBots()
                } label: {
                    Label(String(localized: "Refresh Bots"), systemImage: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .padding(.horizontal, 10)
        } else if filteredBots.isEmpty {
            Text(String(localized: "No matching Bots"))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(filteredBots.enumerated()), id: \.element.id) { idx, bot in
                            botRow(
                                bot: bot,
                                isSelected: idx == min(selectedIndex, filteredBots.count - 1),
                                scheme: scheme
                            )
                            .id(bot.id)
                        }
                    }
                    .padding(5)
                }
                .frame(maxHeight: 192)
                .onChange(of: selectedIndex) { _, nextIdx in
                    guard !filteredBots.isEmpty else { return }
                    let clamped = min(max(0, nextIdx), filteredBots.count - 1)
                    proxy.scrollTo(filteredBots[clamped].id, anchor: .center)
                }
            }
        }
    }

    private func botRow(
        bot: AgentComposerBotMention,
        isSelected: Bool,
        scheme: ColorScheme
    ) -> some View {
        let mentionToken = "@\(bot.handle)"
        let showTitleBadge = bot.title.caseInsensitiveCompare(bot.handle) != .orderedSame

        return Button {
            selectBot(bot)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(
                        isSelected
                            ? AdeckHighlight.foreground(for: scheme)
                            : AdeckHighlight.accent(for: scheme).opacity(0.85)
                    )
                    .frame(width: 18, height: 18)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(
                                isSelected
                                    ? AdeckHighlight.softFill(for: scheme)
                                    : Color.primary.opacity(scheme == .dark ? 0.06 : 0.04)
                            )
                    )

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        highlightedText(mentionToken, query: query, scheme: scheme)
                            .lineLimit(1)

                        if showTitleBadge {
                            Text(bot.title)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    if let subtitle = bot.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if isSelected {
                    Text(verbatim: "↩")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(AdeckHighlight.foreground(for: scheme))
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        isSelected
                            ? AdeckHighlight.accent(for: scheme).opacity(0.18)
                            : (hoveredBotID == bot.id
                                ? Color.secondary.opacity(0.14)
                                : Color.clear)
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredBotID = hovering ? bot.id : nil
        }
        .help(
            ShortcutTooltipFormatter.tooltip(
                String(format: String(localized: "Insert %@"), mentionToken),
                shortcut: "↩"
            )
        )
        .contextMenu {
            Button {
                selectBot(bot)
            } label: {
                Label(
                    String(format: String(localized: "Insert %@"), mentionToken),
                    systemImage: "text.insert"
                )
            }

            Divider()

            Button {
                copyToPasteboard(mentionToken)
            } label: {
                Label(
                    String(format: String(localized: "Copy %@"), mentionToken),
                    systemImage: "doc.on.doc"
                )
            }

            Button {
                copyToPasteboard(bot.id)
            } label: {
                Label(String(localized: "Copy Bot ID"), systemImage: "number")
            }

            Divider()

            Button {
                adeckDaemonStore.refreshBots()
            } label: {
                Label(String(localized: "Refresh Bots"), systemImage: "arrow.clockwise")
            }
        }
    }

    private func highlightedText(
        _ text: String,
        query: String,
        scheme: ColorScheme
    ) -> Text {
        guard !query.isEmpty,
              let range = text.range(of: query, options: .caseInsensitive) else {
            return Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
        }

        var attributed = AttributedString(text)
        attributed.font = .system(size: 12, weight: .medium)
        if let attrRange = Range(range, in: attributed) {
            attributed[attrRange].font = .system(size: 12, weight: .bold)
            attributed[attrRange].foregroundColor = AdeckHighlight.foreground(for: scheme)
        }
        return Text(attributed)
    }

    private func moveSelection(_ delta: Int) {
        let count = filteredBots.count
        guard count > 0 else { return }
        selectedIndex = (selectedIndex + delta + count) % count
    }

    private func selectBot(_ bot: AgentComposerBotMention) {
        let shouldReplaceAt = state.replacePrecedingAt
        onDismiss()
        surfaceView.insertBotMention(bot, replacePrecedingAt: shouldReplaceAt)
    }

    private func copySelectedBotMention() {
        if let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
           textView.selectedRange().length > 0 {
            textView.copy(nil)
            return
        }
        guard let bot = selectedBot else { return }
        copyToPasteboard("@\(bot.handle)")
    }

    private func copyToPasteboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}
