import SwiftUI
import UIKit

/// Hold-to-repeat button matching Orca's `use-keyboard-button-presses` &
/// `terminal-accessory-repeat.ts`: fires once on tap, and if held past 380ms repeats
/// every 75ms (ideal for Backspace and D-pad arrow keys).
struct RepeatableTerminalKeyButton<Label: View>: View {
    let disabled: Bool
    let repeats: Bool
    let action: () -> Void
    @ViewBuilder let label: (_ pressed: Bool) -> Label

    @GestureState private var gesturePressed = false
    @State private var repeatTask: Task<Void, Never>?

    init(
        disabled: Bool = false,
        repeats: Bool = true,
        action: @escaping () -> Void,
        @ViewBuilder label: @escaping (_ pressed: Bool) -> Label
    ) {
        self.disabled = disabled
        self.repeats = repeats
        self.action = action
        self.label = label
    }

    var body: some View {
        let activePress = gesturePressed && !disabled
        label(activePress)
            .opacity(disabled ? 0.42 : 1.0)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($gesturePressed) { _, state, _ in
                        if !disabled {
                            state = true
                        }
                    }
            )
            .onChange(of: activePress) { _, pressed in
                if pressed {
                    action()
                    if repeats {
                        startRepeating()
                    }
                } else {
                    stopRepeating()
                }
            }
            .onDisappear {
                stopRepeating()
            }
    }

    private func startRepeating() {
        repeatTask?.cancel()
        repeatTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(380))
            while !Task.isCancelled && gesturePressed && !disabled {
                action()
                try? await Task.sleep(for: .milliseconds(75))
            }
        }
    }

    private func stopRepeating() {
        repeatTask?.cancel()
        repeatTask = nil
    }
}

/// Orca-style pill accessory toolbar:
/// `[Live/Cmd] [Ctrl] [Alt] [Shift] [Esc] [Tab] [⌫] [/] [-] [D-pad] [Shortcuts] [Paste] [History] | [Keyboard]`
struct OrcaTerminalToolbar: View {
    let canSend: Bool
    let inputMode: TerminalInputMode
    @Binding var latches: TerminalModifierLatches
    var isDictating: Bool = false
    let isDPadOpen: Bool
    let isShortcutsOpen: Bool
    let isKeyboardVisible: Bool
    let onToggleInputMode: () -> Void
    var onToggleDictation: (() -> Void)? = nil
    let onSendRawKey: (String) -> Void
    let onSendBackspace: () -> Void
    let onToggleDPad: () -> Void
    let onToggleShortcuts: () -> Void
    let onPasteFromClipboard: () -> Void
    let onOpenHistory: () -> Void
    let onToggleKeyboard: () -> Void

    @State private var lastCtrlTapAt: Date = .distantPast
    @State private var lastAltTapAt: Date = .distantPast
    @State private var lastShiftTapAt: Date = .distantPast

    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    modeToggleButton

                    if let onToggleDictation {
                        Button(action: onToggleDictation) {
                            Image(systemName: isDictating ? "mic.fill" : "mic")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(isDictating ? .white : Theme.textSecondary)
                                .frame(width: 36, height: 36)
                                .background(isDictating ? Theme.danger : Theme.surfaceRaised)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Voice dictation"))
                    }

                    stickyModifierButton(
                        label: "Ctrl",
                        state: latches.controlState,
                        accessibilityLabel: String(localized: "Control")
                    ) {
                        let now = Date()
                        let isDoubleTap = now.timeIntervalSince(lastCtrlTapAt) <= TerminalModifierLatches.doubleTapInterval
                        lastCtrlTapAt = isDoubleTap ? .distantPast : now
                        latches.tapControl(doubleTap: isDoubleTap)
                        UISelectionFeedbackGenerator().selectionChanged()
                    }

                    stickyModifierButton(
                        label: "Alt",
                        state: latches.altState,
                        accessibilityLabel: String(localized: "Alt")
                    ) {
                        let now = Date()
                        let isDoubleTap = now.timeIntervalSince(lastAltTapAt) <= TerminalModifierLatches.doubleTapInterval
                        lastAltTapAt = isDoubleTap ? .distantPast : now
                        latches.tapAlt(doubleTap: isDoubleTap)
                        UISelectionFeedbackGenerator().selectionChanged()
                    }

                    stickyModifierButton(
                        label: "Shift",
                        state: latches.shiftState,
                        accessibilityLabel: String(localized: "Shift")
                    ) {
                        let now = Date()
                        let isDoubleTap = now.timeIntervalSince(lastShiftTapAt) <= TerminalModifierLatches.doubleTapInterval
                        lastShiftTapAt = isDoubleTap ? .distantPast : now
                        latches.tapShift(doubleTap: isDoubleTap)
                        UISelectionFeedbackGenerator().selectionChanged()
                    }

                    actionIconButton(
                        systemName: "dpad",
                        active: isDPadOpen,
                        disabled: !canSend,
                        accessibilityLabel: String(localized: "Direction pad"),
                        action: onToggleDPad
                    )

                    actionIconButton(
                        systemName: "slider.horizontal.3",
                        active: isShortcutsOpen,
                        disabled: !canSend,
                        accessibilityLabel: String(localized: "Shortcuts"),
                        action: onToggleShortcuts
                    )

                    textKeyButton("Esc") { onSendRawKey("\u{1b}") }
                    textKeyButton("Tab") { onSendRawKey("\t") }

                    RepeatableTerminalKeyButton(disabled: !canSend, repeats: true, action: onSendBackspace) { pressed in
                        Image(systemName: "delete.left")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(width: 40, height: 36)
                            .background(pressed ? Theme.accent.opacity(0.35) : Theme.surfaceRaised)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .accessibilityLabel(Text("Backspace"))

                    textKeyButton("/") { onSendRawKey("/") }
                    textKeyButton("-") { onSendRawKey("-") }

                    actionIconButton(
                        systemName: "doc.on.clipboard",
                        active: false,
                        disabled: !canSend,
                        accessibilityLabel: String(localized: "Paste from clipboard"),
                        action: onPasteFromClipboard
                    )

                    actionIconButton(
                        systemName: "clock.arrow.circlepath",
                        active: false,
                        disabled: !canSend,
                        accessibilityLabel: String(localized: "Command history"),
                        action: onOpenHistory
                    )
                }
                .padding(.leading, 8)
                .padding(.trailing, 4)
            }

            Rectangle()
                .fill(Theme.border)
                .frame(width: 1, height: 24)

            Button(action: onToggleKeyboard) {
                Image(systemName: isKeyboardVisible ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(width: 40, height: 36)
                    .background(Theme.surfaceRaised)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.trailing, 8)
            .accessibilityLabel(isKeyboardVisible ? Text("Hide keyboard") : Text("Show keyboard"))
        }
        .frame(height: 50)
        .background(Color(hex: 0x181B22))
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.border).frame(height: 1)
        }
    }

    private var modeToggleButton: some View {
        let isLive = inputMode == .live
        return Button(action: onToggleInputMode) {
            HStack(spacing: 4) {
                Image(systemName: isLive ? "bolt.fill" : "text.cursor")
                    .font(.system(size: 11, weight: .semibold))
                Text(isLive ? String(localized: "Live") : String(localized: "Cmd"))
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(isLive ? Theme.textPrimary : .white)
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(isLive ? Theme.surfaceRaised : Theme.accent)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isLive ? Text("Live keyboard mode") : Text("Command bar mode"))
    }

    private func stickyModifierButton(
        label: String,
        state: TerminalStickyLatchState,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        let armed = state.isActive
        return Button(action: action) {
            ZStack(alignment: .bottom) {
                Text(label)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(armed ? .white : Theme.textSecondary)
                    .padding(.horizontal, 10)
                    .frame(height: 36)
                    .background(armed ? Theme.accent : Theme.surfaceRaised)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                if state == .locked {
                    Capsule()
                        .fill(Color.white.opacity(0.9))
                        .frame(width: 18, height: 2.5)
                        .padding(.bottom, 3)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .opacity(canSend ? 1.0 : 0.42)
        .accessibilityLabel(Text(accessibilityLabel))
    }

    private func textKeyButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, 10)
                .frame(minWidth: 38, minHeight: 36, maxHeight: 36)
                .background(Theme.surfaceRaised)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .opacity(canSend ? 1.0 : 0.42)
    }

    private func actionIconButton(
        systemName: String,
        active: Bool,
        disabled: Bool,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(active ? .white : Theme.textPrimary)
                .frame(width: 38, height: 36)
                .background(active ? Theme.accent : Theme.surfaceRaised)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.42 : 1.0)
        .accessibilityLabel(Text(accessibilityLabel))
    }
}

/// Orca-style floating draggable D-Pad (`MobileTerminalDirectionPad.tsx`):
/// - Drag handle + lock/unlock position button (persisted)
/// - Top row: Backspace (repeat), Up (repeat), Interrupt (Ctrl+C)
/// - Middle row: Left (repeat), Enter, Right (repeat)
/// - Bottom row: Down (repeat)
struct OrcaTerminalDirectionPad: View {
    static let padWidth: CGFloat = 176
    static let padHeight: CGFloat = 188
    private static let edgeMargin: CGFloat = 10

    let containerSize: CGSize
    let canSend: Bool
    @Binding var placement: TerminalDirectionPadPlacement
    let onArrow: (TerminalArrowKey) -> Void
    let onEnter: () -> Void
    let onBackspace: () -> Void
    let onInterrupt: () -> Void
    let onDismiss: () -> Void

    @State private var dragStart: CGPoint?

    private var clampedOrigin: (left: CGFloat, bottom: CGFloat) {
        let defaultLeft = max(Self.edgeMargin, (containerSize.width - Self.padWidth) / 2)
        let rawLeft = placement.left.map { CGFloat($0) } ?? defaultLeft
        let maxLeft = max(Self.edgeMargin, containerSize.width - Self.padWidth - Self.edgeMargin)
        let clampedLeft = min(max(rawLeft, Self.edgeMargin), maxLeft)
        let maxBottom = max(Self.edgeMargin, containerSize.height - Self.padHeight - Self.edgeMargin)
        let clampedBottom = min(max(CGFloat(placement.bottom), Self.edgeMargin), maxBottom)
        return (clampedLeft, clampedBottom)
    }

    var body: some View {
        let origin = clampedOrigin
        VStack(spacing: 6) {
            // Drag handle + Lock + Close header
            HStack(spacing: 6) {
                Button {
                    placement.locked.toggle()
                    TerminalDirectionPadStore.save(placement)
                    UISelectionFeedbackGenerator().selectionChanged()
                } label: {
                    Image(systemName: placement.locked ? "lock.fill" : "lock.open")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(placement.locked ? Theme.accent : Theme.textTertiary)
                        .frame(width: 28, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(placement.locked ? Text("Unlock D-pad position") : Text("Lock D-pad position"))

                Spacer()

                Capsule()
                    .fill(placement.locked ? Theme.border : Theme.textTertiary.opacity(0.6))
                    .frame(width: 36, height: 4)
                    .frame(height: 24)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(coordinateSpace: .named("terminalCanvas"))
                            .onChanged { value in
                                guard !placement.locked else { return }
                                if dragStart == nil {
                                    dragStart = CGPoint(x: origin.left, y: origin.bottom)
                                }
                                guard let start = dragStart else { return }
                                let nextLeft = start.x + value.translation.width
                                let nextBottom = start.y - value.translation.height
                                let maxLeft = max(Self.edgeMargin, containerSize.width - Self.padWidth - Self.edgeMargin)
                                let maxBottom = max(Self.edgeMargin, containerSize.height - Self.padHeight - Self.edgeMargin)
                                placement.left = Double(min(max(nextLeft, Self.edgeMargin), maxLeft))
                                placement.bottom = Double(min(max(nextBottom, Self.edgeMargin), maxBottom))
                            }
                            .onEnded { _ in
                                dragStart = nil
                                TerminalDirectionPadStore.save(placement)
                            }
                    )

                Spacer()

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 28, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Close direction pad"))
            }
            .padding(.horizontal, 4)

            // Row 1: Backspace | Up | Ctrl+C
            HStack(spacing: 6) {
                padButton(systemName: "delete.left", accent: false, repeats: true, action: onBackspace)
                    .accessibilityLabel(Text("Backspace"))
                padButton(systemName: "chevron.up", accent: true, repeats: true) { onArrow(.up) }
                    .accessibilityLabel(Text("Up arrow"))
                padButton(systemName: "stop.circle", accent: false, repeats: false, action: onInterrupt)
                    .accessibilityLabel(Text("Interrupt (Ctrl+C)"))
            }

            // Row 2: Left | Enter | Right
            HStack(spacing: 6) {
                padButton(systemName: "chevron.left", accent: true, repeats: true) { onArrow(.left) }
                    .accessibilityLabel(Text("Left arrow"))
                padButton(systemName: "return", accent: false, repeats: false, action: onEnter)
                    .accessibilityLabel(Text("Enter"))
                padButton(systemName: "chevron.right", accent: true, repeats: true) { onArrow(.right) }
                    .accessibilityLabel(Text("Right arrow"))
            }

            // Row 3: spacer | Down | spacer
            HStack(spacing: 6) {
                Color.clear.frame(width: 48, height: 42)
                padButton(systemName: "chevron.down", accent: true, repeats: true) { onArrow(.down) }
                    .accessibilityLabel(Text("Down arrow"))
                Color.clear.frame(width: 48, height: 42)
            }
        }
        .padding(10)
        .frame(width: Self.padWidth, height: Self.padHeight)
        .background(Color(hex: 0x1B2029).opacity(0.95))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
        .position(
            x: origin.left + Self.padWidth / 2,
            y: containerSize.height - origin.bottom - Self.padHeight / 2
        )
    }

    private func padButton(
        systemName: String,
        accent: Bool,
        repeats: Bool,
        action: @escaping () -> Void
    ) -> some View {
        RepeatableTerminalKeyButton(disabled: !canSend, repeats: repeats, action: action) { pressed in
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
                .frame(width: 48, height: 42)
                .background(
                    pressed
                        ? Theme.accent.opacity(0.45)
                        : (accent ? Color(hex: 0x2A313E) : Theme.surfaceRaised)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

/// Orca-style collapsible Shortcuts panel (`MobileTerminalPhoneDockKeys.tsx`):
/// Named Ctrl shortcuts, extra navigation keys, and user-defined custom quick keys.
struct OrcaTerminalShortcutsPanel: View {
    let canSend: Bool
    @ObservedObject var customKeysStore: TerminalCustomKeysStore
    let onSendSequence: (String) -> Void
    let onClose: () -> Void

    @State private var showingAddKey = false
    @State private var newKeyLabel = ""
    @State private var newKeySequence = ""
    @State private var keyToDelete: TerminalCustomKey?

    private struct NamedShortcut: Identifiable {
        let id: String
        let title: String
        let badge: String
        let sequence: String
    }

    private struct ExtraKey: Identifiable {
        let id: String
        let label: String
        let sequence: String
    }

    private var namedShortcuts: [NamedShortcut] {
        [
            .init(id: "ctrlC", title: String(localized: "Interrupt"), badge: "⌃C", sequence: "\u{03}"),
            .init(id: "ctrlL", title: String(localized: "Clear screen"), badge: "⌃L", sequence: "\u{0C}"),
            .init(id: "ctrlR", title: String(localized: "Search history"), badge: "⌃R", sequence: "\u{12}"),
            .init(id: "ctrlD", title: String(localized: "End input"), badge: "⌃D", sequence: "\u{04}"),
            .init(id: "ctrlZ", title: String(localized: "Suspend"), badge: "⌃Z", sequence: "\u{1A}"),
            .init(id: "ctrlW", title: String(localized: "Delete word"), badge: "⌃W", sequence: "\u{17}"),
        ]
    }

    private let extraKeys: [ExtraKey] = [
        .init(id: "shiftTab", label: "⇧Tab", sequence: "\u{1b}[Z"),
        .init(id: "shiftEnter", label: "⇧Enter", sequence: "\u{1b}[13;2u"),
        .init(id: "home", label: "Home", sequence: "\u{1b}[H"),
        .init(id: "end", label: "End", sequence: "\u{1b}[F"),
        .init(id: "pgUp", label: "PgUp", sequence: "\u{1b}[5~"),
        .init(id: "pgDn", label: "PgDn", sequence: "\u{1b}[6~"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Shortcuts")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 30, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Hide shortcuts"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(hex: 0x161920))

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Named Ctrl combos (2-column grid)
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                        ForEach(namedShortcuts) { shortcut in
                            Button {
                                onSendSequence(shortcut.sequence)
                            } label: {
                                HStack {
                                    Text(shortcut.title)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(Theme.textPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(shortcut.badge)
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(Theme.textTertiary)
                                }
                                .padding(.horizontal, 12)
                                .frame(height: 38)
                                .background(Theme.surfaceRaised)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(!canSend)
                            .opacity(canSend ? 1.0 : 0.42)
                        }
                    }

                    // Extra navigation & modified keys
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Keys")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                            .textCase(.uppercase)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 8)], spacing: 8) {
                            ForEach(extraKeys) { key in
                                Button {
                                    onSendSequence(key.sequence)
                                } label: {
                                    Text(key.label)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(Theme.textPrimary)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 36)
                                        .background(Theme.surfaceRaised)
                                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .disabled(!canSend)
                                .opacity(canSend ? 1.0 : 0.42)
                            }
                        }
                    }

                    // User's custom quick keys
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Custom keys")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                            .textCase(.uppercase)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 8)], spacing: 8) {
                            ForEach(customKeysStore.keys) { custom in
                                Button {
                                    onSendSequence(custom.sequence)
                                } label: {
                                    Text(custom.label)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(Theme.textPrimary)
                                        .lineLimit(1)
                                        .padding(.horizontal, 10)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 36)
                                        .background(Theme.surfaceRaised)
                                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .disabled(!canSend)
                                .opacity(canSend ? 1.0 : 0.42)
                                .contextMenu {
                                    Button(role: .destructive) {
                                        keyToDelete = custom
                                    } label: {
                                        Label(String(localized: "Delete"), systemImage: "trash")
                                    }
                                }
                            }

                            Button {
                                newKeyLabel = ""
                                newKeySequence = ""
                                showingAddKey = true
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 12, weight: .bold))
                                    Text("Add")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                                .foregroundStyle(Theme.accent)
                                .frame(maxWidth: .infinity)
                                .frame(height: 36)
                                .background(Theme.surfaceRaised.opacity(0.6))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .stroke(Theme.border, style: StrokeStyle(lineWidth: 1, dash: [4]))
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .frame(maxHeight: 240)
            .background(Color(hex: 0x13161C))
        }
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.border).frame(height: 1)
        }
        .alert(String(localized: "Add custom key"), isPresented: $showingAddKey) {
            TextField(String(localized: "Label (e.g. git status)"), text: $newKeyLabel)
            TextField(String(localized: "Command or text"), text: $newKeySequence)
            Button(String(localized: "Cancel"), role: .cancel) {}
            Button(String(localized: "Add")) {
                customKeysStore.add(label: newKeyLabel, sequence: newKeySequence)
            }
        } message: {
            Text("Custom keys send their text straight to the terminal.")
        }
        .alert(
            String(localized: "Delete custom key?"),
            isPresented: Binding(
                get: { keyToDelete != nil },
                set: { if !$0 { keyToDelete = nil } }
            )
        ) {
            Button(String(localized: "Cancel"), role: .cancel) { keyToDelete = nil }
            Button(String(localized: "Delete"), role: .destructive) {
                if let target = keyToDelete {
                    customKeysStore.delete(target)
                }
                keyToDelete = nil
            }
        }
    }
}

/// Orca-style Command History sheet (`MobileTerminalHistorySheet.tsx`).
struct OrcaTerminalHistorySheet: View {
    @ObservedObject var historyStore: TerminalCommandHistoryStore
    let canSend: Bool
    let onSendCommand: (_ text: String, _ pressReturn: Bool) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if historyStore.entries.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 36))
                            .foregroundStyle(Theme.textTertiary)
                        Text("No command history yet")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Theme.textSecondary)
                        Text("Commands sent from the Command Bar appear here for one-tap reuse.")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.textTertiary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.bg)
                } else {
                    List {
                        ForEach(historyStore.entries, id: \.self) { entry in
                            HStack(spacing: 10) {
                                Text(entry)
                                    .font(.system(size: 14, design: .monospaced))
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(2)
                                Spacer()
                                Button {
                                    onSendCommand(entry, false)
                                    dismiss()
                                } label: {
                                    Image(systemName: "text.insert")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(Theme.textSecondary)
                                        .frame(width: 34, height: 34)
                                        .background(Theme.surfaceRaised)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .disabled(!canSend)
                                .opacity(canSend ? 1.0 : 0.42)
                                .accessibilityLabel(Text("Insert without Return"))

                                Button {
                                    onSendCommand(entry, true)
                                    dismiss()
                                } label: {
                                    Image(systemName: "arrow.up")
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 34, height: 34)
                                        .background(canSend ? Theme.accent : Theme.surfaceRaised)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .disabled(!canSend)
                                .opacity(canSend ? 1.0 : 0.42)
                                .accessibilityLabel(Text("Send command"))
                            }
                            .listRowBackground(Theme.surface)
                        }
                        .onDelete { offsets in
                            for index in offsets {
                                historyStore.remove(historyStore.entries[index])
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                    .background(Theme.bg)
                }
            }
            .navigationTitle(Text("Command history"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
                if !historyStore.entries.isEmpty {
                    ToolbarItem(placement: .destructiveAction) {
                        Button(String(localized: "Clear"), role: .destructive) {
                            historyStore.clear()
                        }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
