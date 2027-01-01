import SwiftUI
import UIKit

struct TerminalScreen: View {
    @ObservedObject var store: MobileStore
    @ObservedObject private var connection: MobileTerminalConnection
    let device: RemoteDevice
    @StateObject private var observer = MobileTerminalListObserver()
    @StateObject private var canvasController = TerminalCanvasController()
    @StateObject private var historyStore = TerminalCommandHistoryStore()
    @StateObject private var customKeysStore = TerminalCustomKeysStore()

    @State private var demoTerminals: [RemoteTerminal]?
    @State private var selected: RemoteTerminal?
    @State private var awaitingInitialTerminalID: String?
    @State private var drawer = false
    @State private var showingQuickCommands = false
    @State private var showingFontPicker = false
    @State private var showingHistory = false
    @State private var isDPadOpen = false
    @State private var isShortcutsOpen = false
    @State private var dpadPlacement = TerminalDirectionPadStore.load()
    @State private var pasteText: String?
    @State private var pasteTarget: String?
    @State private var closing = false
    @State private var busy = false
    @State private var loadError: String?
    @State private var latches = TerminalModifierLatches()
    @State private var commandDraft = ""
    @State private var dictationToken: UUID?
    @ObservedObject private var dictation = MobileDictationManager.shared
    @FocusState private var commandBarFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
#if DEBUG
    private let demoMode: DemoMode?
#endif
    private var terminals: [RemoteTerminal] { demoTerminals ?? observer.terminals }

    init(store: MobileStore, device: RemoteDevice, initialTerminalID: String? = nil) {
        self.store = store
        self.device = device
        connection = store.terminal
        _awaitingInitialTerminalID = State(initialValue: initialTerminalID)
#if DEBUG
        demoMode = nil
#endif
    }
#if DEBUG
    init(store: MobileStore, device: RemoteDevice, demo: DemoMode) {
        self.store = store
        self.device = device
        connection = store.terminal
        demoMode = demo
        _demoTerminals = State(initialValue: DemoData.terminals)
        _selected = State(initialValue: DemoData.terminal)
        if demo == .drawer {
            _drawer = State(initialValue: true)
        }
    }
    enum DemoMode { case terminal, drawer }
#endif

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                navBar
                    .overlay(alignment: .bottom) {
                        if connection.isCatchingUp {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .tint(Theme.accent)
                                .frame(height: 2)
                        }
                    }
                statusLine
                if canvasController.isSelectionMode {
                    selectionBanner
                }
                GeometryReader { proxy in
                    ZStack(alignment: .bottomTrailing) {
                        TerminalCanvas(
                            connection: connection,
                            controller: canvasController,
                            activeTerminalID: selected?.id,
                            fontScale: store.terminalFontScale,
                            fontChoice: store.terminalFontChoice,
                            inputMode: store.terminalInputMode,
                            resizePolicy: store.terminalResizePolicy,
                            latches: $latches,
                            onFontScaleChange: { newScale in
                                store.terminalFontScale = newScale
                            },
                            paste: { text in
                                handlePasteRequest(text)
                            }
                        )

                        if canvasController.isScrolledUp && !canvasController.isSelectionMode {
                            jumpToBottomButton
                                .padding(.trailing, 14)
                                .padding(.bottom, 14)
                                .transition(.opacity.combined(with: .scale(scale: 0.92)))
                        }

                        if isDPadOpen {
                            OrcaTerminalDirectionPad(
                                containerSize: proxy.size,
                                canSend: connection.state == .connected,
                                placement: $dpadPlacement,
                                onArrow: { arrow in sendArrow(arrow) },
                                onEnter: { sendSpecialKey("\r") },
                                onBackspace: { sendBytes(Data([0x7F])) },
                                onInterrupt: { sendBytes(Data([0x03])) },
                                onDismiss: {
                                    withAnimation(.easeOut(duration: 0.16)) {
                                        isDPadOpen = false
                                    }
                                }
                            )
                            .transition(.opacity.combined(with: .scale(scale: 0.94)))
                        }

                        if let toast = canvasController.toastMessage {
                            toastPill(toast, style: canvasController.toastStyle)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                                .padding(.top, 12)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }

                        if let engineError = canvasController.engineError {
                            engineErrorOverlay(engineError)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .coordinateSpace(name: "terminalCanvas")
                    .animation(.easeOut(duration: 0.16), value: canvasController.isScrolledUp)
                    .animation(.easeOut(duration: 0.16), value: isDPadOpen)
                    .animation(.easeOut(duration: 0.16), value: canvasController.toastMessage)
                }

                if store.terminalInputMode == .commandBar {
                    commandBar
                }

                OrcaTerminalToolbar(
                    canSend: connection.state == .connected,
                    inputMode: store.terminalInputMode,
                    latches: $latches,
                    isDictating: dictation.isListening,
                    isDPadOpen: isDPadOpen,
                    isShortcutsOpen: isShortcutsOpen,
                    isKeyboardVisible: isAnyKeyboardVisible,
                    onToggleInputMode: toggleInputMode,
                    onToggleDictation: {
                        registerDictationHandler()
                        dictation.toggle()
                    },
                    onSendRawKey: { raw in sendQuickKey(raw) },
                    onSendBackspace: { sendBytes(Data([0x7F])) },
                    onToggleDPad: {
                        withAnimation(.easeOut(duration: 0.16)) {
                            isDPadOpen.toggle()
                            if isDPadOpen { isShortcutsOpen = false }
                        }
                    },
                    onToggleShortcuts: {
                        withAnimation(.easeOut(duration: 0.18)) {
                            isShortcutsOpen.toggle()
                            if isShortcutsOpen {
                                isDPadOpen = false
                                dismissKeyboard()
                            }
                        }
                    },
                    onPasteFromClipboard: {
                        if let text = UIPasteboard.general.string, !text.isEmpty {
                            handlePasteRequest(text)
                        } else {
                            MobileHaptics.warning()
                            canvasController.showToast(String(localized: "Clipboard is empty"), style: .warning)
                        }
                    },
                    onOpenHistory: { showingHistory = true },
                    onToggleKeyboard: toggleKeyboard
                )

                if isShortcutsOpen {
                    OrcaTerminalShortcutsPanel(
                        canSend: connection.state == .connected,
                        customKeysStore: customKeysStore,
                        onSendSequence: { sequence in sendSpecialKey(sequence) },
                        onClose: {
                            withAnimation(.easeOut(duration: 0.16)) {
                                isShortcutsOpen = false
                            }
                        }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }

            if drawer {
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .transition(.opacity)
                    .onTapGesture {
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.92)) { drawer = false }
                    }
                    .zIndex(1)

                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    SessionDrawer(
                        device: device,
                        terminals: terminals,
                        agents: store.agents.agents,
                        selectedID: selected?.id,
                        busy: busy,
                        onClose: {
                            withAnimation(.spring(response: 0.26, dampingFraction: 0.92)) { drawer = false }
                        },
                        onSelect: { select($0) },
                        onCreate: { Task { await create() } }
                    )
                }
                .transition(.move(edge: .trailing))
                .zIndex(2)
            }
        }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .background(DarkStatusBarHost().allowsHitTesting(false))
        .navigationBarBackButtonHidden()
        .task { await bootstrap() }
        .onDisappear {
            dictation.unregisterInsertHandler(dictationToken)
            dictationToken = nil
            connection.detachFromScreen()
            observer.stop()
        }
        .onChange(of: phase) { _, value in
            if value == .active {
                observer.probeNow()
                connection.handleForegroundResume()
                canvasController.prepareForForegroundRecovery()
            } else {
                pasteText = nil
                pasteTarget = nil
            }
        }
        .onChange(of: observer.terminals) { _, values in
            syncSelection(with: values, autoOpenDrawerIfEmpty: false)
        }
        .onChange(of: store.terminalResizePolicy) { _, newPolicy in
            connection.applyResizePolicyChange(newPolicy)
        }
        .onChange(of: selected?.id) { _, newID in
            let key = terminalDraftKey(terminalID: newID)
            commandDraft = store.draftStore.value(for: key)
        }
        .onChange(of: commandDraft) { _, newDraft in
            store.draftStore.set(newDraft, for: terminalDraftKey(terminalID: selected?.id))
        }
        .onAppear {
            commandDraft = store.draftStore.value(for: terminalDraftKey(terminalID: selected?.id))
            registerDictationHandler()
        }
        .onChange(of: store.terminalInputMode) { _, _ in
            registerDictationHandler()
        }
        .onChange(of: dictation.error) { _, newError in
            if let newError, !newError.isEmpty {
                canvasController.showToast(newError, style: .error)
            }
        }
        .sheet(isPresented: $showingQuickCommands) {
            QuickCommandsSheet(
                store: store,
                deviceID: device.id,
                preferredKind: .terminal,
                cwd: nil,
                canSend: connection.state == .connected
            ) { command in
                guard !command.body.isEmpty else { return }
                let payload = (command.kind == .terminal && command.auto_enter)
                    ? command.body + "\r"
                    : command.body
                sendBytes(Data(payload.utf8))
            }
            .environment(\.colorScheme, .dark)
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: Binding(get: { pasteText != nil }, set: { if !$0 { pasteText = nil; pasteTarget = nil } })) {
            pasteSheet
                .environment(\.colorScheme, .dark)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showingHistory) {
            OrcaTerminalHistorySheet(
                historyStore: historyStore,
                canSend: connection.state == .connected,
                onSendCommand: { text, pressReturn in
                    sendHistoryCommand(text, pressReturn: pressReturn)
                }
            )
            .environment(\.colorScheme, .dark)
            .preferredColorScheme(.dark)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingFontPicker) {
            fontPickerSheet
                .environment(\.colorScheme, .dark)
                .preferredColorScheme(.dark)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .alert(String(localized: "Close remote terminal?"), isPresented: $closing) {
            Button(String(localized: "Cancel"), role: .cancel) {}
            Button(String(localized: "Close remote terminal"), role: .destructive) {
                Task { await close() }
            }
        } message: {
            Text("This will end tasks in the selected terminal.")
        }
    }

    // MARK: - Subviews

    private var navBar: some View {
        ZStack {
            Theme.surface
            Rectangle()
                .fill(Theme.border)
                .frame(height: 1)
                .frame(maxHeight: .infinity, alignment: .bottom)
            HStack(spacing: 10) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Back"))
                Circle()
                    .fill(statusColor)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    if navSubtitle != nil || (connection.state == .connected && !connection.transport.isEmpty) {
                        HStack(spacing: 5) {
                            if connection.state == .connected && !connection.transport.isEmpty {
                                MobileE2EEBadge(
                                    mode: MobileE2EEConnectionMode(rawTransport: connection.transport),
                                    fingerprint: (store.deviceChannel.activeDeviceID == device.id ? store.deviceChannel.hostKeyFingerprint : nil)
                                        ?? device.e2ee_key_fingerprint,
                                    style: .compact,
                                    showP2PTag: false
                                )
                            }
                            if let subtitle = navSubtitle {
                                Text(subtitle)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Theme.textTertiary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                Spacer()
                if busy {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Theme.textSecondary)
                }
                Button {
                    showingQuickCommands = true
                } label: {
                    Image(systemName: "bolt.horizontal")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 38, height: 40)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Quick Commands"))
                Menu {
                    Button {
                        Task { await create() }
                    } label: {
                        Label(String(localized: "New terminal"), systemImage: "plus")
                    }
                    Button {
                        toggleInputMode()
                    } label: {
                        Label(
                            store.terminalInputMode == .live
                                ? String(localized: "Switch to Command Bar mode")
                                : String(localized: "Switch to Live Keyboard"),
                            systemImage: store.terminalInputMode == .live ? "text.cursor" : "keyboard"
                        )
                    }
                    Button {
                        store.terminalResizePolicy = store.terminalResizePolicy == .preserveDesktop
                            ? .fitMobile
                            : .preserveDesktop
                    } label: {
                        Label(
                            store.terminalResizePolicy == .preserveDesktop
                                ? String(localized: "Fit Remote Terminal to Phone")
                                : String(localized: "Keep desktop layout"),
                            systemImage: store.terminalResizePolicy == .preserveDesktop
                                ? "arrow.up.left.and.arrow.down.right"
                                : "macwindow"
                        )
                    }
                    Button {
                        showingFontPicker = true
                    } label: {
                        Label(
                            String(localized: "Terminal font: \(store.terminalFontChoice.displayName)"),
                            systemImage: "textformat"
                        )
                    }
                    if abs(store.terminalFontScale - TerminalFontScale.defaultScale) > 0.001 {
                        Button {
                            store.terminalFontScale = TerminalFontScale.defaultScale
                            canvasController.resetZoom()
                            canvasController.showToast(String(localized: "Reset text size (100%)"), style: .info)
                        } label: {
                            Label(
                                String(localized: "Reset text size (\(Int(round(store.terminalFontScale * 100)))%)"),
                                systemImage: "textformat.size"
                            )
                        }
                    }
                    if selected != nil {
                        Divider()
                        Button {
                            connection.forceReconnect()
                        } label: {
                            Label(String(localized: "Reconnect"), systemImage: "arrow.clockwise")
                        }
                        Button {
                            canvasController.reloadEngine()
                        } label: {
                            Label(String(localized: "Reload renderer"), systemImage: "sparkles")
                        }
                        if connection.state == .connected || connection.state == .connecting {
                            Button(role: .destructive) {
                                connection.disconnect(userInitiated: true)
                            } label: {
                                Label(String(localized: "Disconnect"), systemImage: "bolt.slash")
                            }
                        }
                        Button(role: .destructive) {
                            closing = true
                        } label: {
                            Label(String(localized: "Close remote terminal"), systemImage: "xmark.circle")
                        }
                    }
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 20))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Terminal actions"))
                Button {
                    dismissKeyboard()
                    withAnimation(.easeInOut(duration: 0.22)) { drawer = true }
                } label: {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Terminal sessions"))
            }
            .padding(.horizontal, 14)
        }
        .frame(height: 60)
    }

    private var navSubtitle: String? {
        var parts: [String] = []
        switch connection.state {
        case .connecting:
            parts.append(connection.isReconnecting ? String(localized: "Reconnecting…") : String(localized: "Connecting…"))
        case .connected:
            if connection.transport == "p2p" {
                parts.append(String(localized: "Direct P2P"))
            } else if connection.transport == "ws_relay" {
                parts.append(String(localized: "Server Relay"))
            }
        case .disconnected:
            if connection.isReconnecting {
                parts.append(String(localized: "Reconnecting…"))
            } else if connection.retryExhausted {
                parts.append(String(localized: "Paused"))
            } else if connection.userDisconnected {
                parts.append(String(localized: "Disconnected"))
            }
        case .ended:
            parts.append(String(localized: "Ended"))
        }
        if abs(store.terminalFontScale - 1.0) > 0.001 {
            parts.append("\(Int(round(store.terminalFontScale * 100)))%")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var statusLine: some View {
        if connection.state == .ended {
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.warning)
                Text("This terminal session has ended.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(2)
                Spacer()
                Button(String(localized: "Terminal sessions")) {
                    dismissKeyboard()
                    withAnimation(.easeInOut(duration: 0.22)) { drawer = true }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Theme.surfaceDeep)
        } else if connection.userDisconnected {
            HStack(spacing: 8) {
                Image(systemName: "bolt.slash.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                Text("Disconnected from terminal.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                Button(String(localized: "Reconnect")) {
                    connection.forceReconnect()
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Theme.accent)
                .clipShape(Capsule())
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Theme.surfaceDeep)
        } else if let mismatch = connection.hostKeyMismatch {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.trianglebadge.exclamationmark.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.danger)
                    Text(String(localized: "Host encryption key changed"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.danger)
                    Spacer()
                    Button(String(localized: "Trust New Key")) {
                        connection.trustUpdatedHostKeyAndReconnect()
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Theme.danger)
                    .clipShape(Capsule())
                    .buttonStyle(.plain)
                }
                Text("\(mismatch.pinnedFingerprint) → \(mismatch.receivedFingerprint)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Theme.surfaceDeep)
        } else if connection.retryExhausted {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.warning)
                Text("Connection paused after repeated retries.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
                Spacer()
                Button(String(localized: "Tap to retry")) {
                    if selected == nil {
                        Task { await loadTerminals(autoOpenDrawerIfEmpty: true) }
                    } else {
                        connection.manualRetry()
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Theme.accent)
                .clipShape(Capsule())
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Theme.surfaceDeep)
        } else if let error = connection.error ?? store.error ?? loadError {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.danger)
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.danger)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer()
                if connection.state == .disconnected && !connection.isReconnecting {
                    Button(String(localized: "Tap to retry")) {
                        if selected == nil {
                            Task { await loadTerminals(autoOpenDrawerIfEmpty: true) }
                        } else {
                            connection.forceReconnect()
                        }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Theme.surfaceRaised)
                    .clipShape(Capsule())
                    .buttonStyle(.plain)
                } else {
                    Button {
                        connection.dismissError()
                        loadError = nil
                        if store.error != nil { store.error = nil }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Dismiss"))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Theme.surfaceDeep)
        }
    }

    private var selectionBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "selection.pin.in.out")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.accent)
            Text("Selecting text")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
            Button(String(localized: "Select all")) {
                canvasController.selectAll()
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.accent)
            .buttonStyle(.plain)

            Button(String(localized: "Done")) {
                canvasController.cancelSelection()
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Theme.accent)
            .clipShape(Capsule())
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color(hex: 0x1A2332))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.border).frame(height: 1)
        }
    }

    private var jumpToBottomButton: some View {
        Button {
            canvasController.jumpToBottom()
        } label: {
            HStack(spacing: 6) {
                if canvasController.hasUnreadOutput {
                    Circle()
                        .fill(Theme.accent)
                        .frame(width: 7, height: 7)
                }
                Image(systemName: "arrow.down")
                    .font(.system(size: 12, weight: .bold))
                Text("Bottom")
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.surfaceRaised.opacity(0.95))
            .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
            .clipShape(Capsule())
            .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Jump to bottom"))
    }

    private func toastPill(_ message: String, style: MobileToastStyle) -> some View {
        HStack(spacing: 6) {
            Image(systemName: style.iconName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(style.tint)
            Text(message)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Theme.surfaceRaised.opacity(0.96))
        .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
        .clipShape(Capsule())
        .shadow(color: .black.opacity(0.38), radius: 10, y: 4)
    }

    private func engineErrorOverlay(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.octagon.fill")
                .font(.system(size: 32))
                .foregroundStyle(Theme.danger)
            Text("Terminal renderer interrupted")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(Theme.textPrimary)
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Button {
                canvasController.reloadEngine()
            } label: {
                Text("Reload terminal")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Theme.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(24)
        .background(Color(hex: 0x141A21).opacity(0.96))
    }

    private var commandBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField(
                String(localized: "Type a command or prompt…"),
                text: $commandDraft,
                axis: .vertical
            )
            .font(.system(size: 14, design: .monospaced))
            .foregroundStyle(Theme.textPrimary)
            .lineLimit(1...4)
            .autocorrectionDisabled(!store.terminalCommandBarAutocorrect)
            .textInputAutocapitalization(.never)
            .focused($commandBarFocused)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Theme.surfaceDeep)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Theme.border, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onSubmit {
                submitCommandBar(pressReturn: true)
            }

            Button {
                submitCommandBar(pressReturn: false)
            } label: {
                Image(systemName: "text.insert")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 36, height: 36)
                    .background(Theme.surfaceRaised)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(connection.state != .connected || commandDraft.isEmpty)
            .opacity(connection.state == .connected && !commandDraft.isEmpty ? 1.0 : 0.42)
            .accessibilityLabel(Text("Insert without Return"))

            Button {
                submitCommandBar(pressReturn: true)
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(connection.state == .connected && !commandDraft.isEmpty ? Theme.accent : Theme.surfaceRaised)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(connection.state != .connected || commandDraft.isEmpty)
            .opacity(connection.state == .connected && !commandDraft.isEmpty ? 1.0 : 0.42)
            .accessibilityLabel(Text("Send command"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(hex: 0x14171D))
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.border).frame(height: 1)
        }
    }

    private var fontPickerSheet: some View {
        NavigationStack {
            List {
                ForEach(TerminalFontChoice.allCases) { choice in
                    Button {
                        store.terminalFontChoice = choice
                        showingFontPicker = false
                    } label: {
                        HStack {
                            Text(choice.displayName)
                                .font(.system(size: 15, weight: .medium, design: .monospaced))
                                .foregroundStyle(Theme.textPrimary)
                            Spacer()
                            if store.terminalFontChoice == choice {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                    }
                    .listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .navigationTitle(Text("Terminal font"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Done")) { showingFontPicker = false }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var pasteSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text(device.name + " · " + (selected?.name ?? ""))
                    .font(.headline)
                Text("Line breaks may submit commands. Review before pasting.")
                    .font(.subheadline)
                ScrollView {
                    Text(pasteText ?? "")
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.bg)
            .navigationTitle(Text("Paste into terminal"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) {
                        pasteText = nil
                        pasteTarget = nil
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Paste")) {
                        guard pasteTarget == selected?.id,
                              connection.state == .connected,
                              let text = pasteText else { return }
                        sendPastedText(text)
                        pasteText = nil
                        pasteTarget = nil
                    }
                    .disabled(pasteTarget != selected?.id || connection.state != .connected)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Input helpers

    private var isAnyKeyboardVisible: Bool {
        store.terminalInputMode == .live ? canvasController.isKeyboardVisible : commandBarFocused
    }

    private func dismissKeyboard() {
        canvasController.resignTerminalFocus()
        commandBarFocused = false
    }

    private func toggleKeyboard() {
        if isShortcutsOpen {
            withAnimation(.easeOut(duration: 0.16)) {
                isShortcutsOpen = false
            }
        }
        if store.terminalInputMode == .live {
            canvasController.toggleKeyboard()
        } else {
            commandBarFocused.toggle()
        }
    }

    private func toggleInputMode() {
        if isShortcutsOpen {
            withAnimation(.easeOut(duration: 0.16)) {
                isShortcutsOpen = false
            }
        }
        if store.terminalInputMode == .live {
            store.terminalInputMode = .commandBar
            Task { @MainActor in
                // Yield one tick so SwiftUI mounts commandBar before focusing it,
                // preventing the keyboard from collapsing between responders.
                await Task.yield()
                commandBarFocused = true
                canvasController.resignTerminalFocus()
            }
        } else {
            store.terminalInputMode = .live
            commandBarFocused = false
            Task { @MainActor in
                await Task.yield()
                canvasController.focusTerminal()
            }
        }
    }

    private func sendBytes(_ data: Data) {
        guard !data.isEmpty else { return }
        guard connection.state == .connected else {
            MobileHaptics.warning()
            canvasController.showToast(String(localized: "Terminal is disconnected"), style: .warning)
            return
        }
        canvasController.markInteractive()
        let result = connection.sendInput(data)
        if result == .payloadTooLarge {
            MobileHaptics.warning()
            canvasController.showToast(String(localized: "Paste is too large (max 64 KB)."), style: .warning)
        }
    }

    private func sendArrow(_ key: TerminalArrowKey) {
        let encoded = latches.consumeAndEncodeArrow(key, modes: canvasController.mirroredModes)
        sendBytes(encoded)
    }

    private func sendQuickKey(_ raw: String) {
        if let encoded = latches.consumeAndEncode(text: raw) {
            sendBytes(encoded)
        } else {
            sendSpecialKey(raw)
        }
    }

    private func sendSpecialKey(_ raw: String) {
        let encoded = canvasController.mirroredModes.encodeKey(raw)
        sendBytes(Data(encoded.utf8))
    }

    private func handlePasteRequest(_ text: String) {
        guard !text.isEmpty else { return }
        if text.contains("\n") || text.contains("\r") {
            pasteText = text
            pasteTarget = selected?.id
        } else {
            sendPastedText(text)
        }
    }

    private func sendPastedText(_ text: String) {
        let wrapped = canvasController.mirroredModes.wrapPaste(text)
        sendBytes(wrapped)
    }

    private func submitCommandBar(pressReturn: Bool) {
        guard connection.state == .connected, !commandDraft.isEmpty else { return }
        let draft = commandDraft
        historyStore.record(draft)
        var payload = draft
        if pressReturn {
            payload += "\r"
        }
        sendBytes(Data(payload.utf8))
        commandDraft = ""
    }

    private func sendHistoryCommand(_ text: String, pressReturn: Bool) {
        guard connection.state == .connected, !text.isEmpty else { return }
        historyStore.record(text)
        var payload = text
        if pressReturn {
            payload += "\r"
        }
        sendBytes(Data(payload.utf8))
    }

    private var title: String {
        guard let selected else { return device.name }
        let matchingAgent = store.agents.agents.first {
            $0.device_id == device.id && $0.terminal_id == selected.id
        }
        return selected.resolvedPresentation(
            matchingAgent: matchingAgent,
            deviceName: device.name
        ).title
    }

    private var statusColor: Color {
        switch connection.state {
        case .connected: return Theme.success
        case .connecting: return Theme.warning
        case .disconnected: return connection.isReconnecting ? Theme.warning : Theme.textTertiary
        case .ended: return Theme.textTertiary
        }
    }

    // MARK: - Lifecycle & session operations

    private func bootstrap() async {
        #if DEBUG
        if let demoMode {
            connection.presentDemo(snapshot: DemoData.snapshot, terminal: DemoData.terminal)
            if demoMode == .terminal { drawer = false }
            return
        }
        #endif
        if let api = store.api {
            observer.onUnauthorized = { code in store.handle(RemoteAPIError(code: code, status: 401)) }
            observer.start(api: api, deviceID: device.id)
        }
        await loadTerminals(autoOpenDrawerIfEmpty: true)
    }

    private func loadTerminals(autoOpenDrawerIfEmpty: Bool) async {
        guard let api = store.api else { return }
        do {
            let values: [RemoteTerminal] = try await api.request("devices/" + device.id + "/terminals")
            observer.replace(with: values)
            loadError = nil
            syncSelection(with: values, autoOpenDrawerIfEmpty: autoOpenDrawerIfEmpty)
        } catch {
            loadError = error.localizedDescription
            store.handleUnauthorizedIfNeeded(error)
        }
    }

    private func syncSelection(with values: [RemoteTerminal], autoOpenDrawerIfEmpty: Bool) {
        if let terminalID = awaitingInitialTerminalID {
            if let requested = preferredTerminal(in: values, id: terminalID) {
                awaitingInitialTerminalID = nil
                select(requested)
                return
            }
            guard autoOpenDrawerIfEmpty else { return }
            awaitingInitialTerminalID = nil
            loadError = String(localized: "The Agent may have ended or moved to another terminal.")
            withAnimation(.easeInOut(duration: 0.22)) { drawer = true }
            return
        }
        if let current = selected, let latest = values.first(where: { $0.id == current.id }) {
            selected = latest
            if latest.ended { connection.markEnded(terminalID: latest.id) }
            return
        }
        if let active = preferredTerminal(in: values, id: nil) {
            select(active)
        } else if autoOpenDrawerIfEmpty {
            withAnimation(.easeInOut(duration: 0.22)) { drawer = true }
        }
    }

    private func select(_ terminal: RemoteTerminal) {
        guard !terminal.ended else { return }
        selected = terminal
        withAnimation(.easeInOut(duration: 0.22)) { drawer = false }
        pasteText = nil
        pasteTarget = nil
        latches.clear()
        connect()
    }

    private func terminalDraftKey(terminalID: String?) -> String {
        "terminal::\(device.id)::\(terminalID ?? "default")"
    }

    private func registerDictationHandler() {
        if store.terminalInputMode == .commandBar {
            dictationToken = dictation.registerLiveFieldHandler(
                read: { commandDraft },
                write: { commandDraft = $0 }
            )
            return
        }
        dictationToken = dictation.registerInsertHandler { dictated in
            // Live terminal mode intentionally inserts dictated text WITHOUT Return
            // on stop so speech recognition typos never execute an unintended command.
            if connection.state == .connected {
                sendBytes(Data(dictated.utf8))
            } else {
                commandDraft = MobileDictationManager.mergedDictationText(
                    base: commandDraft,
                    dictated: dictated
                )
                canvasController.showToast(
                    String(localized: "Saved dictation to Command Bar draft"),
                    style: .info
                )
            }
        }
    }

    private func connect() {
        guard let api = store.api, store.login != nil, let terminal = selected else { return }
        loadError = nil
        connection.connect(api: api, device: device, terminal: terminal, mode: store.mode)
    }

    private func create() async {
        guard !busy, let api = store.api else { return }
        busy = true
        defer { busy = false }
        do {
            let terminal: RemoteTerminal = try await api.request(
                "devices/" + device.id + "/terminals",
                method: "POST",
                body: ["operation_id": UUID().uuidString]
            )
            await loadTerminals(autoOpenDrawerIfEmpty: false)
            select(terminals.first(where: { $0.id == terminal.id }) ?? terminal)
        } catch {
            loadError = error.localizedDescription
            store.handleUnauthorizedIfNeeded(error)
            await loadTerminals(autoOpenDrawerIfEmpty: false)
        }
    }

    private func close() async {
        guard !busy, let api = store.api, let selected else { return }
        busy = true
        defer { busy = false }
        do {
            let _: [String: Bool] = try await api.request(
                "devices/" + device.id + "/terminals/" + selected.id,
                method: "DELETE",
                body: ["operation_id": UUID().uuidString]
            )
            connection.invalidateResumeCursor(terminalID: selected.id)
            connection.disconnect()
            self.selected = nil
            await loadTerminals(autoOpenDrawerIfEmpty: true)
        } catch {
            loadError = error.localizedDescription
            store.handleUnauthorizedIfNeeded(error)
        }
    }
}

func preferredTerminal(in terminals: [RemoteTerminal], id: String?) -> RemoteTerminal? {
    if let id {
        return terminals.first { $0.id == id && !$0.ended }
    }
    return terminals.first { !$0.ended }
}

/// Ensures UIKit's hosting view controller and status bar adopt `.dark` style
/// while `TerminalScreen` is on top of a Light Mode `NavigationStack`, and
/// restores `.unspecified` when popped.
private struct DarkStatusBarHost: UIViewControllerRepresentable {
    final class Controller: UIViewController {
        override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            parent?.overrideUserInterfaceStyle = .dark
            parent?.navigationController?.navigationBar.barStyle = .black
            parent?.setNeedsStatusBarAppearanceUpdate()
            parent?.navigationController?.setNeedsStatusBarAppearanceUpdate()
        }

        override func willMove(toParent parent: UIViewController?) {
            if parent == nil {
                self.parent?.overrideUserInterfaceStyle = .unspecified
                self.parent?.navigationController?.navigationBar.barStyle = .default
                self.parent?.setNeedsStatusBarAppearanceUpdate()
                self.parent?.navigationController?.setNeedsStatusBarAppearanceUpdate()
            }
            super.willMove(toParent: parent)
        }
    }

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        return controller
    }

    func updateUIViewController(_ uiViewController: Controller, context: Context) {
        uiViewController.parent?.overrideUserInterfaceStyle = .dark
        uiViewController.parent?.setNeedsStatusBarAppearanceUpdate()
    }
}
