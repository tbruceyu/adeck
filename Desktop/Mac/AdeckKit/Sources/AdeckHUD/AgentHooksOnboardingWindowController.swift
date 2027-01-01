import AppKit
import SwiftUI

/// Escape-closable window used for the app-wide Agent Hooks onboarding dialog.
private final class AgentHooksOnboardingWindow: NSWindow {
    var onHandleEscape: (() -> Bool)?

    override func cancelOperation(_ sender: Any?) {
        if onHandleEscape?() == true {
            return
        }
        super.cancelOperation(sender)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
           onHandleEscape?() == true {
            return
        }
        super.keyDown(with: event)
    }
}

/// App-wide floating dialog guiding the user through one-click Agent Hook setup.
///
/// Ownership and layering strictly follow the app-wide dialog contract:
/// - Never attaches to any `TerminalWindow` via `addChildWindow` (so tab
///   switches never trap or hide the dialog).
/// - Uses `tabbingMode = .disallowed`.
/// - Pins above Adeck windows while `NSApp.isActive`, and yields level and
///   Space movement when another macOS app is frontmost.
/// - Follows the active configured terminal theme (light or dark).
@MainActor
final class AgentHooksOnboardingWindowController: NSWindowController, NSWindowDelegate {
    static let shared = AgentHooksOnboardingWindowController()

    private static let defaultSize = NSSize(width: 500, height: 520)

    private weak var referenceHostWindow: NSWindow?
    private var appLifecycleObservers: [NSObjectProtocol] = []
    private var hostWindowObservers: [NSObjectProtocol] = []
    private var hostAppearanceObservation: NSKeyValueObservation?
    private var hostingController: NSHostingController<AgentHooksOnboardingView>?
    private var isClosingProgrammatically = false

    private init() {
        super.init(window: nil)
        installAppLifecycleObservers()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    var isVisible: Bool {
        window?.isVisible == true
    }

    func present() {
        let rootView = AgentHooksOnboardingView(
            onDismiss: { [weak self] in
                self?.handleUserDismiss()
            },
            onEnabledSuccessfully: { [weak self] in
                self?.closeDialog()
            }
        )

        if let existing = window as? AgentHooksOnboardingWindow, let hostingController {
            hostingController.rootView = rootView
            let screenChanged = syncReferenceHostWindow(dialogWindow: existing)
            if !existing.isVisible || screenChanged {
                center(existing, over: referenceHostWindow)
            }
            bringToFront(existing)
            return
        }

        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []
        hostingController = hosting

        let dialogWindow = AgentHooksOnboardingWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        dialogWindow.title = L10n.shared["agent_hooks_onboarding_title"]
        dialogWindow.identifier = .init(rawValue: "dev.adeck.mac.agentHooksOnboarding")
        dialogWindow.titleVisibility = .hidden
        dialogWindow.titlebarAppearsTransparent = true
        dialogWindow.isMovableByWindowBackground = true
        dialogWindow.backgroundColor = .windowBackgroundColor
        dialogWindow.isReleasedWhenClosed = false
        dialogWindow.hasShadow = true
        dialogWindow.tabbingMode = .disallowed
        dialogWindow.collectionBehavior = Self.collectionBehavior(appActive: NSApp.isActive)
        dialogWindow.delegate = self
        dialogWindow.onHandleEscape = { [weak self] in
            self?.handleUserDismiss()
            return true
        }
        Self.configureDialogTrafficLights(on: dialogWindow)
        dialogWindow.contentViewController = hosting
        dialogWindow.setContentSize(Self.defaultSize)
        self.window = dialogWindow

        _ = syncReferenceHostWindow(dialogWindow: dialogWindow)
        center(dialogWindow, over: referenceHostWindow)
        bringToFront(dialogWindow)
    }

    func closeDialog() {
        isClosingProgrammatically = true
        defer { isClosingProgrammatically = false }
        clearReferenceHostWindow()
        window?.orderOut(nil)
    }

    private func handleUserDismiss() {
        AgentHooksSettings.shared.markOnboardingCompleted()
        closeDialog()
    }

    func windowWillClose(_ notification: Notification) {
        clearReferenceHostWindow()
        guard !isClosingProgrammatically else { return }
        AgentHooksSettings.shared.markOnboardingCompleted()
    }

    // MARK: - App-Wide Layering & Tab Following

    private static func collectionBehavior(appActive: Bool) -> NSWindow.CollectionBehavior {
        appActive ? [.moveToActiveSpace, .fullScreenAuxiliary] : [.fullScreenAuxiliary]
    }

    private static func configureDialogTrafficLights(on window: NSWindow) {
        window.standardWindowButton(.closeButton)?.isHidden = false
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
    }

    private func installAppLifecycleObservers() {
        let center = NotificationCenter.default
        let activeObserver = center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppActivationChange(active: true)
            }
        }
        let resignObserver = center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppActivationChange(active: false)
            }
        }
        let mainWindowObserver = center.addObserver(
            forName: NSWindow.didBecomeMainNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let candidate = notification.object as? NSWindow
            Task { @MainActor [weak self] in
                self?.handleActiveWindowChanged(candidate)
            }
        }
        let keyWindowObserver = center.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let candidate = notification.object as? NSWindow
            Task { @MainActor [weak self] in
                self?.handleActiveWindowChanged(candidate)
            }
        }
        appLifecycleObservers = [
            activeObserver,
            resignObserver,
            mainWindowObserver,
            keyWindowObserver,
        ]
    }

    private func handleAppActivationChange(active: Bool) {
        guard let dialogWindow = window, dialogWindow.isVisible else { return }
        applyWindowPinning(dialogWindow: dialogWindow, appActive: active)
    }

    private func handleActiveWindowChanged(_ candidate: NSWindow?) {
        guard let dialogWindow = window, dialogWindow.isVisible else { return }
        guard let candidate, isEligibleHostWindow(candidate, excluding: dialogWindow) else {
            return
        }
        let previousScreen = referenceHostWindow?.screen
        bindReferenceHostWindow(candidate, dialogWindow: dialogWindow)
        if let newScreen = candidate.screen, newScreen != previousScreen {
            center(dialogWindow, over: candidate)
        }
        applyWindowPinning(dialogWindow: dialogWindow, appActive: NSApp.isActive)
    }

    private func isEligibleHostWindow(_ candidate: NSWindow, excluding dialogWindow: NSWindow) -> Bool {
        guard candidate !== dialogWindow else { return false }
        guard candidate.isVisible, !candidate.isMiniaturized else { return false }
        guard candidate.className != "NSStatusBarWindow" else { return false }
        return candidate.styleMask.contains(.titled)
    }

    private func resolveReferenceHostWindow(excluding dialogWindow: NSWindow) -> NSWindow? {
        if let main = NSApp.mainWindow, isEligibleHostWindow(main, excluding: dialogWindow) {
            return main
        }
        if let key = NSApp.keyWindow, isEligibleHostWindow(key, excluding: dialogWindow) {
            return key
        }
        if let existing = referenceHostWindow, isEligibleHostWindow(existing, excluding: dialogWindow) {
            return existing
        }
        return NSApp.orderedWindows.first { isEligibleHostWindow($0, excluding: dialogWindow) }
    }

    @discardableResult
    private func syncReferenceHostWindow(dialogWindow: NSWindow) -> Bool {
        let previousScreen = referenceHostWindow?.screen
        let resolved = resolveReferenceHostWindow(excluding: dialogWindow)
        bindReferenceHostWindow(resolved, dialogWindow: dialogWindow)
        return resolved?.screen != previousScreen
    }

    private func bindReferenceHostWindow(_ host: NSWindow?, dialogWindow: NSWindow) {
        clearReferenceHostWindow()
        referenceHostWindow = host
        dialogWindow.appearance = host?.effectiveAppearance ?? NSApp.appearance

        guard let host else { return }
        hostAppearanceObservation = host.observe(\.effectiveAppearance, options: [.new]) {
            [weak self] observedHost, _ in
            Task { @MainActor [weak self] in
                guard let self, self.referenceHostWindow === observedHost else { return }
                self.window?.appearance = observedHost.effectiveAppearance
            }
        }
        let center = NotificationCenter.default
        let closeObserver = center.addObserver(
            forName: NSWindow.willCloseNotification,
            object: host,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reanchorAfterHostUnavailable()
            }
        }
        let miniObserver = center.addObserver(
            forName: NSWindow.didMiniaturizeNotification,
            object: host,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reanchorAfterHostUnavailable()
            }
        }
        hostWindowObservers = [closeObserver, miniObserver]
    }

    private func reanchorAfterHostUnavailable() {
        guard let dialogWindow = window, dialogWindow.isVisible else { return }
        let replacement = NSApp.orderedWindows.first {
            $0 !== referenceHostWindow && isEligibleHostWindow($0, excluding: dialogWindow)
        }
        bindReferenceHostWindow(replacement, dialogWindow: dialogWindow)
        applyWindowPinning(dialogWindow: dialogWindow, appActive: NSApp.isActive)
    }

    private func clearReferenceHostWindow() {
        hostAppearanceObservation?.invalidate()
        hostAppearanceObservation = nil
        for observer in hostWindowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        hostWindowObservers = []
        referenceHostWindow = nil
    }

    private func applyWindowPinning(dialogWindow: NSWindow, appActive: Bool) {
        dialogWindow.collectionBehavior = Self.collectionBehavior(appActive: appActive)
        let hostLevel = referenceHostWindow?.level ?? .normal
        if appActive {
            dialogWindow.level = hostLevel.rawValue > NSWindow.Level.floating.rawValue
                ? hostLevel
                : .floating
            if let host = referenceHostWindow, host.isVisible {
                dialogWindow.order(.above, relativeTo: host.windowNumber)
            } else {
                dialogWindow.orderFront(nil)
            }
        } else {
            dialogWindow.level = hostLevel
            if let host = referenceHostWindow, host.isVisible {
                dialogWindow.order(.above, relativeTo: host.windowNumber)
            }
        }
    }

    private func bringToFront(_ dialogWindow: NSWindow) {
        // Explicit user-initiated presentation (e.g. from the non-activating
        // menu-bar Agent Status panel or status-item menu) should activate
        // Adeck so the configuration dialog cleanly receives key focus.
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        applyWindowPinning(dialogWindow: dialogWindow, appActive: true)
        dialogWindow.makeKeyAndOrderFront(nil)
    }

    private func center(_ dialogWindow: NSWindow, over host: NSWindow?) {
        let targetSize = dialogWindow.frame.size
        if let host, host.isVisible {
            let hostFrame = host.frame
            let visible = host.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            var origin = NSPoint(
                x: hostFrame.midX - targetSize.width / 2,
                y: hostFrame.midY - targetSize.height / 2
            )
            if let visible {
                origin.x = min(max(origin.x, visible.minX + 16), visible.maxX - targetSize.width - 16)
                origin.y = min(max(origin.y, visible.minY + 16), visible.maxY - targetSize.height - 16)
            }
            dialogWindow.setFrameOrigin(origin)
        } else {
            dialogWindow.center()
        }
    }
}

// MARK: - SwiftUI Content

private struct AgentHooksOnboardingView: View {
    let onDismiss: () -> Void
    let onEnabledSuccessfully: () -> Void

    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var hooksSettings = AgentHooksSettings.shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var cliStatuses: [ConfigInstaller.ManagedCLIStatus] = []
    @State private var isLoadingCLIs = true
    @State private var showAllCLIs = false

    private var detectedCLIs: [ConfigInstaller.ManagedCLIStatus] {
        cliStatuses.filter(\.isInstalledOnMachine)
    }

    private var displayedCLIs: [ConfigInstaller.ManagedCLIStatus] {
        if showAllCLIs || detectedCLIs.isEmpty {
            return cliStatuses
        }
        return detectedCLIs
    }

    private var hasUndetectedCLIs: Bool {
        !detectedCLIs.isEmpty && detectedCLIs.count < cliStatuses.count
    }

    private var enabledCount: Int {
        cliStatuses.filter(\.isEnabled).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
                .padding(.horizontal, 22)
                .padding(.top, 4)
                .padding(.bottom, 16)

            Divider().opacity(0.6)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 14) {
                    highlightsStrip
                    cliListSection
                    reassuranceNote
                    if let error = hooksSettings.lastError, !error.isEmpty {
                        errorBanner(error)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
            }

            Divider().opacity(0.6)

            footerSection
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            loadCLIs()
        }
    }

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(AdeckHighlight.accent(for: colorScheme).opacity(colorScheme == .dark ? 0.22 : 0.12))
                    .frame(width: 40, height: 40)
                Image(systemName: "bolt.horizontal.circle.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(l10n["agent_hooks_onboarding_title"])
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(l10n["agent_hooks_onboarding_subtitle"])
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
    }

    private var highlightsStrip: some View {
        HStack(spacing: 8) {
            highlightPill(
                icon: "waveform.path.ecg",
                title: l10n["agent_hooks_benefit_status"]
            )
            highlightPill(
                icon: "bell.badge",
                title: l10n["agent_hooks_benefit_notifications"]
            )
            highlightPill(
                icon: "checkmark.shield",
                title: l10n["agent_hooks_benefit_reversible"]
            )
        }
    }

    private func highlightPill(icon: String, title: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(AdeckHighlight.foreground)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07), lineWidth: 0.75)
        )
    }

    private var cliListSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if isLoadingCLIs {
                    Text(l10n["agent_hooks_detecting_agents"])
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    ProgressView()
                        .controlSize(.mini)
                } else if !detectedCLIs.isEmpty {
                    Text(String(format: l10n["agent_hooks_detected_count"], detectedCLIs.count))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                } else {
                    Text(l10n["agent_hooks_supported_agents"])
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                }

                Spacer()

                if hasUndetectedCLIs {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            showAllCLIs.toggle()
                        }
                    } label: {
                        Text(showAllCLIs ? l10n["agent_hooks_show_detected_only"] : l10n["agent_hooks_show_all_agents"])
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AdeckHighlight.foreground)
                    }
                    .buttonStyle(.plain)
                }
            }

            if !isLoadingCLIs {
                VStack(spacing: 0) {
                    ForEach(Array(displayedCLIs.enumerated()), id: \.element.id) { index, cli in
                        cliRow(cli)
                        if index < displayedCLIs.count - 1 {
                            Divider()
                                .padding(.leading, 40)
                                .opacity(0.5)
                        }
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.045 : 0.03))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08), lineWidth: 0.75)
                )
            }
        }
    }

    private func cliRow(_ cli: ConfigInstaller.ManagedCLIStatus) -> some View {
        HStack(spacing: 10) {
            AgentBrandIcon(source: cli.source, size: 18)
                .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 6) {
                    Text(verbatim: cli.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                    if cli.isInstalledOnMachine {
                        Text(l10n["agent_hooks_detected_badge"])
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                Capsule().fill(Color.green.opacity(colorScheme == .dark ? 0.18 : 0.12))
                            )
                    }
                }
                Text(verbatim: cli.displayConfigPath)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            Toggle("", isOn: cliToggleBinding(for: cli))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(hooksSettings.isApplying)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private func cliToggleBinding(for cli: ConfigInstaller.ManagedCLIStatus) -> Binding<Bool> {
        Binding(
            get: {
                cliStatuses.first(where: { $0.source == cli.source })?.isEnabled ?? cli.isEnabled
            },
            set: { newValue in
                guard let idx = cliStatuses.firstIndex(where: { $0.source == cli.source }) else { return }
                let existing = cliStatuses[idx]
                cliStatuses[idx] = ConfigInstaller.ManagedCLIStatus(
                    source: existing.source,
                    name: existing.name,
                    displayConfigPath: existing.displayConfigPath,
                    isInstalledOnMachine: existing.isInstalledOnMachine,
                    isEnabled: newValue,
                    isHookInstalled: existing.isHookInstalled
                )
                if hooksSettings.isEnabled {
                    Task.detached(priority: .userInitiated) {
                        _ = ConfigInstaller.setEnabled(source: cli.source, enabled: newValue)
                    }
                } else {
                    ConfigInstaller.setPreferenceOnly(source: cli.source, enabled: newValue)
                }
            }
        )
    }

    private var reassuranceNote: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "info.circle")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .padding(.top, 1)
            Text(l10n["agent_hooks_onboarding_reassurance"])
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.orange)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.10))
        )
    }

    private var footerSection: some View {
        HStack(spacing: 10) {
            Button(action: onDismiss) {
                Text(hooksSettings.isEnabled ? l10n["done"] : l10n["agent_hooks_not_now"])
                    .font(.system(size: 12.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(hooksSettings.isApplying)

            Spacer()

            Button {
                Task { @MainActor in
                    let ok = await AdeckHUDManager.shared.enableAgentHooks(markOnboardingCompleted: true)
                    if ok {
                        onEnabledSuccessfully()
                    } else {
                        loadCLIs()
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if hooksSettings.isApplying {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                        Text(l10n["agent_hooks_enabling"])
                    } else {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text(
                            hooksSettings.isEnabled
                                ? l10n["agent_hooks_reapply_button"]
                                : l10n["agent_hooks_enable_one_click"]
                        )
                    }
                }
                .font(.system(size: 12.5, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(hooksSettings.isApplying || (!isLoadingCLIs && enabledCount == 0))
            .keyboardShortcut(.defaultAction)
        }
    }

    private func loadCLIs() {
        isLoadingCLIs = true
        Task.detached(priority: .userInitiated) {
            let list = ConfigInstaller.manageableCLIs()
            await MainActor.run {
                cliStatuses = list
                isLoadingCLIs = false
            }
        }
    }
}
