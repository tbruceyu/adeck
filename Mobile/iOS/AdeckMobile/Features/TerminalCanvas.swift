import SwiftUI
import UIKit
import WebKit

@MainActor
final class TerminalCanvasController: ObservableObject {
    @Published var isScrolledUp = false
    @Published var hasUnreadOutput = false
    @Published var isSelectionMode = false
    @Published var isKeyboardVisible = false
    @Published var mirroredModes = TerminalMirroredModes()
    @Published var engineError: String?
    @Published var toastMessage: String?
    @Published var toastStyle: MobileToastStyle = .success

    var scrollToBottomAction: (() -> Void)?
    var focusAction: (() -> Void)?
    var resignFocusAction: (() -> Void)?
    var resetZoomAction: (() -> Void)?
    var cancelSelectionAction: (() -> Void)?
    var selectAllAction: (() -> Void)?
    var reloadEngineAction: (() -> Void)?
    var foregroundRecoveryAction: (() -> Void)?
    var markInteractiveAction: (() -> Void)?

    private var toastTask: Task<Void, Never>?
    nonisolated(unsafe) private var keyboardObservers: [NSObjectProtocol] = []

    init() {
        let show = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillShowNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isKeyboardVisible = true
            }
        }
        let hide = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isKeyboardVisible = false
            }
        }
        keyboardObservers = [show, hide]
    }

    deinit {
        for observer in keyboardObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func jumpToBottom() {
        isScrolledUp = false
        hasUnreadOutput = false
        scrollToBottomAction?()
    }

    func focusTerminal() {
        focusAction?()
    }

    func resignTerminalFocus() {
        resignFocusAction?()
    }

    func toggleKeyboard() {
        if isKeyboardVisible {
            resignFocusAction?()
        } else {
            focusAction?()
        }
    }

    func resetZoom() {
        resetZoomAction?()
    }

    func cancelSelection() {
        cancelSelectionAction?()
    }

    func selectAll() {
        selectAllAction?()
    }

    func reloadEngine() {
        engineError = nil
        reloadEngineAction?()
    }

    func prepareForForegroundRecovery() {
        foregroundRecoveryAction?()
    }

    func markInteractive() {
        markInteractiveAction?()
    }

    func showToast(_ message: String, style: MobileToastStyle = .success) {
        toastTask?.cancel()
        toastStyle = style
        toastMessage = message
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.0))
            guard !Task.isCancelled, let self else { return }
            self.toastMessage = nil
        }
    }
}

struct TerminalCanvas: UIViewRepresentable {
    @ObservedObject var connection: MobileTerminalConnection
    @ObservedObject var controller: TerminalCanvasController
    let activeTerminalID: String?
    let fontScale: Double
    let fontChoice: TerminalFontChoice
    let inputMode: TerminalInputMode
    let resizePolicy: TerminalResizePolicy
    @Binding var latches: TerminalModifierLatches
    let onFontScaleChange: (Double) -> Void
    let paste: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            connection: connection,
            controller: controller,
            onFontScaleChange: onFontScaleChange,
            paste: paste
        )
    }

    func makeUIView(context: Context) -> TerminalHostContainerView {
        let container = TerminalHostContainerView(frame: .zero)
        let coordinator = context.coordinator
        coordinator.container = container
        coordinator.fontScale = fontScale
        coordinator.fontChoice = fontChoice
        coordinator.inputMode = inputMode
        coordinator.resizePolicy = resizePolicy
        coordinator.bindLatches($latches)
        coordinator.installLiveInput(in: container)
        coordinator.updateCanSend(connection.state == .connected)
        container.onLayoutBoundsChanged = { [weak coordinator] size in
            coordinator?.handleContainerSizeChanged(size)
        }
        coordinator.bindConnection()
        if let activeTerminalID {
            coordinator.activateTerminal(id: activeTerminalID)
        } else {
            coordinator.deactivateTerminal()
        }
        return container
    }

    func updateUIView(_ container: TerminalHostContainerView, context: Context) {
        let coordinator = context.coordinator
        coordinator.paste = paste
        coordinator.onFontScaleChange = onFontScaleChange
        coordinator.bindLatches($latches)
        coordinator.updateCanSend(connection.state == .connected)
        coordinator.updateInputMode(inputMode)
        coordinator.updateFontScale(fontScale)
        coordinator.updateFontChoice(fontChoice)
        coordinator.updateResizePolicy(resizePolicy)
        if let activeTerminalID {
            coordinator.activateTerminal(id: activeTerminalID)
        } else {
            coordinator.deactivateTerminal()
        }
    }

    static func dismantleUIView(_ uiView: TerminalHostContainerView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    @MainActor
    final class Coordinator: NSObject {
        private static let maxPooledViews = 4

        let connection: MobileTerminalConnection
        let controller: TerminalCanvasController
        var onFontScaleChange: (Double) -> Void
        var paste: (String) -> Void

        weak var container: TerminalHostContainerView?
        var fontScale: Double = TerminalFontScale.defaultScale
        var fontChoice: TerminalFontChoice = .system
        var inputMode: TerminalInputMode = .live
        var resizePolicy: TerminalResizePolicy = .preserveDesktop

        private let liveInputView = OrcaTerminalLiveInputView()
        private var latchesBinding: Binding<TerminalModifierLatches>?
        private var pooledHosts: [String: OrcaTerminalWebViewHost] = [:]
        private var lruOrder: [String] = []
        private var appliedSizes: [String: (Int, Int)] = [:]
        private var activeTerminalID: String?
        private var canSend = false
        private var lastContainerSize: CGSize = .zero
        private var resizeDebounceTask: Task<Void, Never>?
        private var lastBlockedToastAt = Date.distantPast

        init(
            connection: MobileTerminalConnection,
            controller: TerminalCanvasController,
            onFontScaleChange: @escaping (Double) -> Void,
            paste: @escaping (String) -> Void
        ) {
            self.connection = connection
            self.controller = controller
            self.onFontScaleChange = onFontScaleChange
            self.paste = paste
            super.init()

            controller.scrollToBottomAction = { [weak self] in
                guard let self, let id = self.activeTerminalID else { return }
                self.pooledHosts[id]?.scrollToBottom()
            }
            controller.focusAction = { [weak self] in
                self?.focusLiveKeyboard()
            }
            controller.resignFocusAction = { [weak self] in
                self?.liveInputView.resignFirstResponder()
            }
            controller.resetZoomAction = { [weak self] in
                guard let self, let id = self.activeTerminalID else { return }
                self.pooledHosts[id]?.resetZoom()
            }
            controller.cancelSelectionAction = { [weak self] in
                guard let self, let id = self.activeTerminalID else { return }
                self.pooledHosts[id]?.cancelSelection()
            }
            controller.selectAllAction = { [weak self] in
                guard let self, let id = self.activeTerminalID else { return }
                self.pooledHosts[id]?.selectAll()
            }
            controller.reloadEngineAction = { [weak self] in
                guard let self, let id = self.activeTerminalID else { return }
                self.connection.invalidateResumeCursor(terminalID: id)
                self.pooledHosts[id]?.reloadEngine()
            }
            controller.foregroundRecoveryAction = { [weak self] in
                guard let self else { return }
                for host in self.pooledHosts.values {
                    host.prepareForForegroundRecovery()
                }
            }
            controller.markInteractiveAction = { [weak self] in
                guard let self, let id = self.activeTerminalID else { return }
                self.pooledHosts[id]?.markInteractive()
            }
        }

        func installLiveInput(in container: TerminalHostContainerView) {
            liveInputView.canSend = canSend
            liveInputView.directKeyboardEnabled = (inputMode == .live)
            liveInputView.onSendBytes = { [weak self] data in
                guard let self else { return }
                guard self.canSend else {
                    self.notifyInputBlockedIfNeeded()
                    return
                }
                if let id = self.activeTerminalID {
                    self.pooledHosts[id]?.markInteractive()
                }
                let result = self.connection.sendInput(data)
                if result == .payloadTooLarge {
                    MobileHaptics.warning()
                    self.controller.showToast(
                        String(localized: "Paste is too large (max 64 KB)."),
                        style: .warning
                    )
                }
            }
            liveInputView.onModifierEncode = { [weak self] text in
                guard let self, let binding = self.latchesBinding else { return nil }
                var current = binding.wrappedValue
                guard let encoded = current.consumeAndEncode(text: text) else { return nil }
                binding.wrappedValue = current
                return encoded
            }
            liveInputView.onEncodeArrow = { [weak self] arrow in
                guard let self else { return Data("\u{1b}[A".utf8) }
                let modes = self.activeModes()
                if let binding = self.latchesBinding {
                    var current = binding.wrappedValue
                    let encoded = current.consumeAndEncodeArrow(arrow, modes: modes)
                    binding.wrappedValue = current
                    return encoded
                }
                var empty = TerminalModifierLatches()
                return empty.consumeAndEncodeArrow(arrow, modes: modes)
            }
            liveInputView.onEncodeSpecialKey = { [weak self] raw in
                guard let self else { return raw }
                return self.activeModes().encodeKey(raw)
            }
            liveInputView.onPasteText = { [weak self] text in
                self?.paste(text)
            }
            liveInputView.onKeyboardStateChanged = { [weak self] visible in
                self?.controller.isKeyboardVisible = visible
            }
            container.addSubview(liveInputView)
        }

        func bindLatches(_ binding: Binding<TerminalModifierLatches>) {
            latchesBinding = binding
        }

        func bindConnection() {
            connection.attachFrameSink { [weak self] frame in
                self?.applyFrame(frame)
            }
        }

        func teardown() {
            resizeDebounceTask?.cancel()
            resizeDebounceTask = nil
            connection.attachFrameSink(nil)
            liveInputView.resignFirstResponder()
            for (id, host) in pooledHosts {
                host.teardown()
                host.webView.removeFromSuperview()
                connection.markViewMounted(terminalID: id, mounted: false)
            }
            pooledHosts.removeAll()
            lruOrder.removeAll()
            appliedSizes.removeAll()
        }

        func updateCanSend(_ value: Bool) {
            guard canSend != value else { return }
            canSend = value
            liveInputView.canSend = value
        }

        func updateInputMode(_ mode: TerminalInputMode) {
            guard inputMode != mode else { return }
            inputMode = mode
            liveInputView.directKeyboardEnabled = (mode == .live)
            if mode == .commandBar && liveInputView.isFirstResponder {
                liveInputView.resignFirstResponder()
            }
        }

        private func focusLiveKeyboard() {
            // Sync mode eagerly so switching Command Bar -> Live never drops focus
            // before SwiftUI runs `updateUIView`.
            inputMode = .live
            liveInputView.directKeyboardEnabled = true
            if liveInputView.isFirstResponder {
                if !controller.isKeyboardVisible {
                    _ = liveInputView.resignFirstResponder()
                    _ = liveInputView.becomeFirstResponder()
                }
            } else {
                _ = liveInputView.becomeFirstResponder()
            }
        }

        func updateFontScale(_ newScale: Double) {
            let snapped = TerminalFontScale.snapped(newScale)
            guard abs(snapped - fontScale) > 0.001 else { return }
            fontScale = snapped
            for host in pooledHosts.values {
                host.setFontScale(snapped)
            }
            recomputeFitMobileSizeIfNeeded()
        }

        func updateFontChoice(_ newChoice: TerminalFontChoice) {
            guard newChoice != fontChoice else { return }
            fontChoice = newChoice
            for host in pooledHosts.values {
                host.setFontChoice(newChoice)
            }
            recomputeFitMobileSizeIfNeeded()
        }

        func updateResizePolicy(_ policy: TerminalResizePolicy) {
            guard policy != resizePolicy else { return }
            resizePolicy = policy
            recomputeFitMobileSizeIfNeeded()
        }

        func handleContainerSizeChanged(_ size: CGSize) {
            guard size.width > 0 && size.height > 0 else { return }
            guard abs(size.width - lastContainerSize.width) > 0.5
                    || abs(size.height - lastContainerSize.height) > 0.5 else { return }
            lastContainerSize = size
            scheduleRecomputeFitMobileSize()
        }

        func deactivateTerminal() {
            guard activeTerminalID != nil else { return }
            activeTerminalID = nil
            for host in pooledHosts.values {
                host.webView.isHidden = true
                host.setInteractionActive(false)
            }
            controller.isScrolledUp = false
            controller.hasUnreadOutput = false
            controller.isSelectionMode = false
        }

        func activateTerminal(id: String) {
            guard activeTerminalID != id || pooledHosts[id] == nil else { return }
            let previousID = activeTerminalID
            activeTerminalID = id

            let targetHost = ensureHost(for: id)
            for (otherID, host) in pooledHosts {
                let isTarget = (otherID == id)
                if host.webView.isHidden == isTarget {
                    host.webView.isHidden = !isTarget
                }
                host.setInteractionActive(isTarget)
            }
            touchLRU(id)
            evictOverflowIfNeeded(keeping: id)

            if previousID != id {
                controller.isScrolledUp = targetHost.isScrolledUp
                controller.hasUnreadOutput = false
                controller.isSelectionMode = false
                controller.mirroredModes = targetHost.mirroredModes
                controller.engineError = nil
                recomputeFitMobileSizeIfNeeded()
            }
        }

        private func ensureHost(for terminalID: String) -> OrcaTerminalWebViewHost {
            if let existing = pooledHosts[terminalID] {
                return existing
            }
            let isTarget = (terminalID == activeTerminalID)
            let host = OrcaTerminalWebViewHost(
                terminalID: terminalID,
                fontScale: fontScale,
                fontChoice: fontChoice,
                shownAtMount: isTarget
            )
            let webView = host.webView
            webView.isHidden = !isTarget
            webView.frame = container?.bounds ?? .zero
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            if let container {
                container.addSubview(webView)
                webView.frame = container.bounds
            }

            host.onWebReady = { [weak self] _ in
                guard let self, self.activeTerminalID == terminalID else { return }
                self.controller.engineError = nil
                self.recomputeFitMobileSizeIfNeeded()
            }
            host.onCellBoxChange = { [weak self] _ in
                guard let self, self.activeTerminalID == terminalID else { return }
                self.recomputeFitMobileSizeIfNeeded()
            }
            host.onModesChanged = { [weak self] modes in
                guard let self, self.activeTerminalID == terminalID else { return }
                self.controller.mirroredModes = modes
            }
            host.onScrolledUpChange = { [weak self] scrolledUp in
                guard let self, self.activeTerminalID == terminalID else { return }
                if self.controller.isScrolledUp != scrolledUp {
                    self.controller.isScrolledUp = scrolledUp
                }
                if !scrolledUp && self.controller.hasUnreadOutput {
                    self.controller.hasUnreadOutput = false
                }
            }
            host.onTerminalInput = { [weak self] bytes in
                guard let self, self.activeTerminalID == terminalID, self.canSend else { return }
                self.connection.sendInput(Data(bytes.utf8))
            }
            host.onTerminalTap = { [weak self] in
                guard let self, self.activeTerminalID == terminalID else { return }
                if self.inputMode == .live {
                    if !self.canSend {
                        self.notifyInputBlockedIfNeeded()
                        return
                    }
                    self.focusLiveKeyboard()
                }
            }
            host.onSelectionModeChange = { [weak self] enabled in
                guard let self, self.activeTerminalID == terminalID else { return }
                self.controller.isSelectionMode = enabled
            }
            host.onSelectionCopy = { [weak self] text in
                guard let self else { return }
                UIPasteboard.general.string = text
                self.triggerHaptic("success")
                self.pooledHosts[terminalID]?.cancelSelection()
                self.controller.showToast(String(localized: "Copied to clipboard"))
            }
            host.onClipboardWrite = { [weak self] text in
                UIPasteboard.general.string = text
                self?.triggerHaptic("success")
                self?.controller.showToast(String(localized: "Copied to clipboard"))
            }
            host.onOpenURL = { url in
                UIApplication.shared.open(url)
            }
            host.onHaptic = { [weak self] kind in
                self?.triggerHaptic(kind)
            }
            host.onFontScaleChanged = { [weak self] scale in
                guard let self else { return }
                let snapped = TerminalFontScale.snapped(scale)
                if abs(snapped - self.fontScale) > 0.001 {
                    self.fontScale = snapped
                    self.onFontScaleChange(snapped)
                    self.recomputeFitMobileSizeIfNeeded()
                }
            }
            host.onEngineError = { [weak self] message in
                guard let self, self.activeTerminalID == terminalID else { return }
                self.controller.engineError = message
            }
            host.onRecoveredReload = { [weak self] in
                guard let self else { return }
                self.connection.invalidateResumeCursor(terminalID: terminalID)
                if self.activeTerminalID == terminalID {
                    self.connection.requestFreshSnapshot()
                }
            }

            pooledHosts[terminalID] = host
            connection.markViewMounted(terminalID: terminalID, mounted: true)
            return host
        }

        private func applyFrame(_ frame: TerminalFrame) {
            let host = ensureHost(for: frame.terminalID)
            let isActive = (frame.terminalID == activeTerminalID)
            let viewportSize = container?.bounds.size ?? lastContainerSize

            let payload = RemoteTerminalFrame.renderableOptimized(
                frame.data,
                isFullSnapshot: frame.kind == .snapshot
            )
            let decoded = String(decoding: payload, as: UTF8.self)

            switch frame.kind {
            case .snapshot:
                let preserveScroll = host.hasInitializedSnapshot
                appliedSizes[frame.terminalID] = (frame.cols, frame.rows)
                host.applySnapshot(
                    decoded,
                    cols: frame.cols,
                    rows: frame.rows,
                    preserveScroll: preserveScroll,
                    viewportSize: viewportSize
                )
                if isActive && !preserveScroll {
                    controller.isScrolledUp = false
                    controller.hasUnreadOutput = false
                }

            case .delta:
                let previousSize = appliedSizes[frame.terminalID]
                if previousSize == nil || previousSize?.0 != frame.cols || previousSize?.1 != frame.rows {
                    appliedSizes[frame.terminalID] = (frame.cols, frame.rows)
                    host.resize(cols: frame.cols, rows: frame.rows, viewportSize: viewportSize)
                }
                host.writeDelta(decoded)
                if isActive && controller.isScrolledUp && !controller.hasUnreadOutput {
                    controller.hasUnreadOutput = true
                }
            }
        }

        private func scheduleRecomputeFitMobileSize() {
            guard resizePolicy == .fitMobile else { return }
            resizeDebounceTask?.cancel()
            resizeDebounceTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled, let self else { return }
                self.recomputeFitMobileSizeIfNeeded()
            }
        }

        private func notifyInputBlockedIfNeeded() {
            let now = Date()
            guard now.timeIntervalSince(lastBlockedToastAt) > 1.8 else { return }
            lastBlockedToastAt = now
            MobileHaptics.warning()
            controller.showToast(
                String(localized: "Terminal is disconnected"),
                style: .warning
            )
        }

        private func recomputeFitMobileSizeIfNeeded() {
            guard resizePolicy == .fitMobile,
                  let id = activeTerminalID,
                  let host = pooledHosts[id],
                  let cellBox = host.measuredCellBox else { return }
            let size = container?.bounds.size ?? lastContainerSize
            guard size.width > 0 && size.height > 0 else { return }
            guard let fit = TerminalGridFit.fitDimensions(
                cellWidth: cellBox.cellWidth,
                cellHeight: cellBox.cellHeight,
                viewportWidth: Double(size.width),
                viewportHeight: Double(size.height)
            ) else { return }
            connection.resize(cols: fit.cols, rows: fit.rows)
        }

        private func activeModes() -> TerminalMirroredModes {
            if let id = activeTerminalID, let host = pooledHosts[id] {
                return host.mirroredModes
            }
            return controller.mirroredModes
        }

        private func touchLRU(_ id: String) {
            lruOrder.removeAll { $0 == id }
            lruOrder.append(id)
        }

        private func evictOverflowIfNeeded(keeping activeID: String) {
            while lruOrder.count > Self.maxPooledViews {
                guard let candidate = lruOrder.first(where: { $0 != activeID }) else { break }
                lruOrder.removeAll { $0 == candidate }
                if let removed = pooledHosts.removeValue(forKey: candidate) {
                    removed.teardown()
                    removed.webView.removeFromSuperview()
                }
                appliedSizes.removeValue(forKey: candidate)
                connection.markViewMounted(terminalID: candidate, mounted: false)
            }
        }

        private func triggerHaptic(_ kind: String) {
            switch kind {
            case "selection":
                MobileHaptics.selection()
            case "success":
                MobileHaptics.success()
            case "error":
                MobileHaptics.error()
            case "edge-bump":
                MobileHaptics.light()
            default:
                break
            }
        }
    }
}

final class TerminalHostContainerView: UIView {
    var onLayoutBoundsChanged: ((CGSize) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = TerminalThemePalette.backgroundUIColor
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for subview in subviews {
            if let webView = subview as? WKWebView {
                if webView.frame != bounds {
                    webView.frame = bounds
                }
                if !webView.scrollView.isScrollEnabled, webView.scrollView.contentOffset != .zero {
                    webView.scrollView.setContentOffset(.zero, animated: false)
                }
            }
        }
        onLayoutBoundsChanged?(bounds.size)
    }
}
