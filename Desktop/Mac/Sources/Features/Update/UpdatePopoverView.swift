import AppKit
import AdeckHUD
import Combine
import Sparkle
import SwiftUI

/// App-wide update dialog pinned on top of all Adeck windows and tabs while
/// Adeck is active:
/// - Background checks surface unobtrusively in the titlebar pill (`Update <ver> ⌘U | Dismiss ⌥⇧U`).
/// - Clicking the pill, pressing `⌘U`, or triggering Check for Updates / local Sparkle
///   upgrade opens this dialog as an independent floating window above the entire
///   Adeck application (never bound to a single tab via `addChildWindow`), so
///   switching tabs or windows keeps the update dialog continuously visible on top,
///   while dropping back to normal level when another macOS app becomes active.
@MainActor
final class UpdateDialogWindowController: NSWindowController, NSWindowDelegate {
    static let shared = UpdateDialogWindowController()

    private static let releaseNotesDefaultSize = NSSize(width: 520, height: 460)
    private static let releaseNotesMinSize = NSSize(width: 440, height: 340)
    private static let releaseNotesMaxSize = NSSize(width: 760, height: 760)
    private static let compactDefaultWidth: CGFloat = 460
    private static let compactMinSize = NSSize(width: 420, height: 180)
    private static let inWindowMargin: CGFloat = 16
    private static let defaultHostTopInset: CGFloat = 38

    private weak var observedModel: UpdateViewModel?
    /// Most recently active Adeck window, used only for initial centering,
    /// screen/display following, appearance mirroring, and z-order reference
    /// (never as an `NSWindow` child-window parent tied to one tab).
    private weak var referenceHostWindow: NSWindow?
    private var stateCancellable: AnyCancellable?
    private var appLifecycleObservers: [NSObjectProtocol] = []
    private var hostWindowObservers: [NSObjectProtocol] = []
    private var hostAppearanceObservation: NSKeyValueObservation?
    private var hostingController: NSHostingController<UpdatePopoverView>?
    /// Tracks whether the last sized state was `.updateAvailable` so arriving
    /// release notes keep the user's current window size without re-expanding.
    private var lastSizedWasReleaseNotes = false
    /// Prevents double-handling Sparkle dismissal when closing programmatically.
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

    /// Presents or focuses the app-wide update dialog pinned above Adeck.
    func present(model: UpdateViewModel) {
        guard model.state != .idle else {
            closeDialog()
            return
        }

        let rootView = UpdatePopoverView(
            model: model,
            onDismiss: { [weak self] in
                self?.closeDialog()
            }
        )

        if let window, observedModel === model, let hostingController {
            hostingController.rootView = rootView
            let screenChanged = syncReferenceHostWindow(dialogWindow: window)
            applySizing(
                for: model.state,
                window: window,
                preserveOrigin: window.isVisible && !screenChanged
            )
            bringToFront(window)
            return
        }

        observedModel = model
        observeStateChanges(for: model)

        let hosting = NSHostingController(rootView: rootView)
        // Disable automatic SwiftUI->NSWindow sizing constraints so
        // `.frame(maxHeight: .infinity)` inside the release-notes layout never
        // stretches the window to fill the entire display height.
        hosting.sizingOptions = []
        hostingController = hosting

        let dialogWindow: EscapeClosableWindow
        if let existing = window as? EscapeClosableWindow {
            dialogWindow = existing
            dialogWindow.contentViewController = hosting
        } else {
            dialogWindow = EscapeClosableWindow(
                contentRect: NSRect(origin: .zero, size: Self.releaseNotesDefaultSize),
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            dialogWindow.title = String(localized: "Update Adeck")
            dialogWindow.identifier = .init(rawValue: "dev.adeck.mac.update")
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
                self?.handleUserClose()
                return true
            }
            Self.configureDialogTrafficLights(on: dialogWindow)
            dialogWindow.contentViewController = hosting
            self.window = dialogWindow
        }

        _ = syncReferenceHostWindow(dialogWindow: dialogWindow)
        applySizing(for: model.state, window: dialogWindow, preserveOrigin: false)
        bringToFront(dialogWindow)
    }

    func closeDialog() {
        isClosingProgrammatically = true
        defer { isClosingProgrammatically = false }
        clearReferenceHostWindow()
        window?.orderOut(nil)
    }

    private func handleUserClose() {
        applyDismissSideEffectsForClose()
        closeDialog()
    }

    func windowWillClose(_ notification: Notification) {
        clearReferenceHostWindow()
        guard !isClosingProgrammatically else { return }
        applyDismissSideEffectsForClose()
    }

    private func applyDismissSideEffectsForClose() {
        guard let model = observedModel else { return }
        let hasTerminalPillTarget = NSApp.windows.contains { window in
            window is TerminalWindow && window.isVisible
        }

        switch model.state {
        case .notFound(let notFound):
            notFound.acknowledgement()
            model.state = .idle
        case .error(let err):
            err.dismiss()
            model.state = .idle
        case .updateAvailable, .readyToInstall, .permissionRequest:
            // Keep the titlebar pill alive when a terminal window is visible so
            // Escape or the close button simply tucks the dialog away; if no
            // terminal window exists, dismiss cleanly so Sparkle does not hang.
            if !hasTerminalPillTarget {
                model.state.dismissBanner()
            }
        case .checking:
            if !hasTerminalPillTarget {
                model.state.cancel()
                model.state = .idle
            }
        default:
            break
        }
    }

    private func observeStateChanges(for model: UpdateViewModel) {
        stateCancellable = model.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] newState in
                guard let self, let window = self.window else { return }
                if newState == .idle {
                    self.closeDialog()
                    return
                }
                guard window.isVisible else { return }
                self.applySizing(for: newState, window: window, preserveOrigin: true)
            }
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
        if active {
            _ = syncReferenceHostWindow(dialogWindow: dialogWindow)
        }
        syncPinnedWindowLevel(appActive: active)
    }

    private func handleActiveWindowChanged(_ candidate: NSWindow?) {
        guard let dialogWindow = window,
              dialogWindow.isVisible,
              let candidate,
              isEligibleHostWindow(candidate, excluding: dialogWindow) else {
            return
        }
        let previousScreen = referenceHostWindow?.screen ?? dialogWindow.screen
        if candidate !== referenceHostWindow {
            setReferenceHostWindow(candidate, dialogWindow: dialogWindow)
        }
        syncPinnedWindowLevel(appActive: NSApp.isActive)
        if let state = observedModel?.state,
           let newScreen = candidate.screen,
           previousScreen !== newScreen {
            applySizing(for: state, window: dialogWindow, preserveOrigin: false)
        }
    }

    static func configureDialogTrafficLights(on window: NSWindow) {
        window.standardWindowButton(.closeButton)?.isHidden = false
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
    }

    private func isEligibleHostWindow(_ candidate: NSWindow, excluding dialogWindow: NSWindow) -> Bool {
        guard candidate !== dialogWindow,
              candidate.isVisible,
              !candidate.isMiniaturized,
              !(candidate is NSPanel),
              candidate.canBecomeMain,
              candidate.frame.width >= 320,
              candidate.frame.height >= 240 else {
            return false
        }
        return true
    }

    private func resolveHostWindow(excluding dialogWindow: NSWindow) -> NSWindow? {
        if let key = NSApp.keyWindow, isEligibleHostWindow(key, excluding: dialogWindow) {
            return key
        }
        if let main = NSApp.mainWindow, isEligibleHostWindow(main, excluding: dialogWindow) {
            return main
        }
        if let terminal = NSApp.orderedWindows.first(where: {
            $0 is TerminalWindow && isEligibleHostWindow($0, excluding: dialogWindow)
        }) {
            return terminal
        }
        return NSApp.orderedWindows.first {
            isEligibleHostWindow($0, excluding: dialogWindow)
        }
    }

    /// Updates the active Adeck reference window without welding `dialogWindow`
    /// as a child of a single tab. Returns `true` when the target screen changed.
    @discardableResult
    private func syncReferenceHostWindow(dialogWindow: NSWindow) -> Bool {
        let previousScreen = referenceHostWindow?.screen ?? dialogWindow.screen
        let targetHost = resolveHostWindow(excluding: dialogWindow)

        if targetHost !== referenceHostWindow {
            setReferenceHostWindow(targetHost, dialogWindow: dialogWindow)
        }

        // Ensure no legacy child-window parent keeps the dialog tied to a single tab.
        dialogWindow.parent?.removeChildWindow(dialogWindow)
        syncPinnedWindowLevel(appActive: NSApp.isActive)

        guard let newScreen = targetHost?.screen else { return false }
        return previousScreen !== newScreen
    }

    private func setReferenceHostWindow(_ host: NSWindow?, dialogWindow: NSWindow) {
        clearReferenceHostWindow()
        referenceHostWindow = host
        if let host {
            observeHostWindow(host)
            dialogWindow.appearance = host.effectiveAppearance
        } else {
            dialogWindow.appearance = nil
        }
    }

    private func clearReferenceHostWindow() {
        for observer in hostWindowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        hostWindowObservers.removeAll()
        hostAppearanceObservation?.invalidate()
        hostAppearanceObservation = nil
        if let dialogWindow = window {
            referenceHostWindow?.removeChildWindow(dialogWindow)
            dialogWindow.parent?.removeChildWindow(dialogWindow)
        }
        referenceHostWindow = nil
    }

    private func observeHostWindow(_ host: NSWindow) {
        let center = NotificationCenter.default
        let closeObserver = center.addObserver(
            forName: NSWindow.willCloseNotification,
            object: host,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reanchorAfterHostUnavailable(closingHost: host)
            }
        }
        let miniaturizeObserver = center.addObserver(
            forName: NSWindow.willMiniaturizeNotification,
            object: host,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reanchorAfterHostUnavailable(closingHost: host)
            }
        }
        hostWindowObservers = [closeObserver, miniaturizeObserver]

        hostAppearanceObservation = host.observe(\.effectiveAppearance, options: [.new]) { [weak self] observedHost, _ in
            Task { @MainActor [weak self] in
                guard let self, self.referenceHostWindow === observedHost else { return }
                self.window?.appearance = observedHost.effectiveAppearance
            }
        }
    }

    private func reanchorAfterHostUnavailable(closingHost: NSWindow) {
        guard referenceHostWindow === closingHost,
              let dialogWindow = window,
              dialogWindow.isVisible else {
            clearReferenceHostWindow()
            return
        }
        let nextHost = NSApp.orderedWindows.first {
            $0 !== closingHost && isEligibleHostWindow($0, excluding: dialogWindow)
        }
        setReferenceHostWindow(nextHost, dialogWindow: dialogWindow)
        syncPinnedWindowLevel(appActive: NSApp.isActive)
    }

    nonisolated static func pinnedWindowLevel(
        forHostLevel hostLevel: NSWindow.Level?,
        appActive: Bool
    ) -> NSWindow.Level {
        let baseLevel = hostLevel ?? .normal
        if appActive {
            return NSWindow.Level(rawValue: max(baseLevel.rawValue, NSWindow.Level.floating.rawValue))
        }
        return baseLevel
    }

    nonisolated static func collectionBehavior(appActive: Bool) -> NSWindow.CollectionBehavior {
        appActive
            ? [.moveToActiveSpace, .fullScreenAuxiliary]
            : [.fullScreenAuxiliary]
    }

    private func syncPinnedWindowLevel(appActive: Bool) {
        guard let dialogWindow = window else { return }
        let targetBehavior = Self.collectionBehavior(appActive: appActive)
        if dialogWindow.collectionBehavior != targetBehavior {
            dialogWindow.collectionBehavior = targetBehavior
        }
        let targetLevel = Self.pinnedWindowLevel(
            forHostLevel: referenceHostWindow?.level,
            appActive: appActive
        )
        if dialogWindow.level != targetLevel {
            dialogWindow.level = targetLevel
        }
        guard dialogWindow.isVisible else { return }
        if appActive {
            dialogWindow.orderFront(nil)
            if let host = referenceHostWindow, host.isVisible {
                dialogWindow.order(.above, relativeTo: host.windowNumber)
            }
        } else if let host = referenceHostWindow, host.isVisible {
            // Keep the dialog immediately above Adeck's own window in the
            // background stack without floating over other active macOS apps.
            dialogWindow.order(.above, relativeTo: host.windowNumber)
        }
    }

    private func applySizing(for state: UpdateState, window: NSWindow, preserveOrigin: Bool) {
        let referenceScreen = referenceHostWindow?.screen ?? window.screen ?? NSScreen.main
        let visibleFrame = referenceScreen?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        if case .updateAvailable = state {
            window.minSize = Self.releaseNotesMinSize
            window.maxSize = Self.releaseNotesMaxSize

            let currentContentSize = window.contentRect(forFrameRect: window.frame).size
            let preferredSize: NSSize
            if preserveOrigin,
               lastSizedWasReleaseNotes,
               currentContentSize.width >= Self.releaseNotesMinSize.width,
               currentContentSize.height >= Self.releaseNotesMinSize.height {
                preferredSize = currentContentSize
            } else {
                preferredSize = Self.releaseNotesDefaultSize
            }
            lastSizedWasReleaseNotes = true
            position(
                window: window,
                desiredContentSize: preferredSize,
                minSize: Self.releaseNotesMinSize,
                maxSize: Self.releaseNotesMaxSize,
                visibleFrame: visibleFrame,
                preserveOrigin: preserveOrigin
            )
            return
        }

        lastSizedWasReleaseNotes = false
        let compactMaxSize = NSSize(width: 560, height: 420)
        window.minSize = Self.compactMinSize
        window.maxSize = compactMaxSize
        let compactHeight: CGFloat = switch state {
        case .readyToInstall, .downloading, .extracting, .installing:
            250
        case .error:
            290
        case .permissionRequest, .checking, .notFound, .idle:
            196
        case .updateAvailable:
            Self.releaseNotesDefaultSize.height
        }
        position(
            window: window,
            desiredContentSize: NSSize(width: Self.compactDefaultWidth, height: compactHeight),
            minSize: Self.compactMinSize,
            maxSize: compactMaxSize,
            visibleFrame: visibleFrame,
            preserveOrigin: preserveOrigin
        )
    }

    nonisolated static func clampedContentSize(
        _ desired: NSSize,
        minSize: NSSize,
        maxSize: NSSize,
        visibleFrame: NSRect
    ) -> NSSize {
        let maxAllowedWidth = min(maxSize.width, max(minSize.width, floor(visibleFrame.width * 0.85)))
        let maxAllowedHeight = min(maxSize.height, max(minSize.height, floor(visibleFrame.height * 0.72)))
        return NSSize(
            width: min(max(desired.width, minSize.width), maxAllowedWidth),
            height: min(max(desired.height, minSize.height), maxAllowedHeight)
        )
    }

    /// Computes a dialog frame clamped strictly inside `hostFrame` (when attached to
    /// an Adeck window) or centered within `visibleFrame` (when standalone).
    nonisolated static func inWindowFrame(
        desiredContentSize: NSSize,
        minSize: NSSize,
        maxSize: NSSize,
        hostFrame: NSRect?,
        hostTopInset: CGFloat = defaultHostTopInset,
        visibleFrame: NSRect,
        preserveOrigin: Bool,
        currentFrame: NSRect?
    ) -> NSRect {
        let baseContentSize = clampedContentSize(
            desiredContentSize,
            minSize: minSize,
            maxSize: maxSize,
            visibleFrame: visibleFrame
        )

        let containerRect: NSRect
        let targetSize: NSSize
        if let hostFrame, hostFrame.width > 0, hostFrame.height > 0 {
            let intersection = hostFrame.intersection(visibleFrame)
            let anchorBounds = (!intersection.isNull && intersection.width >= 200 && intersection.height >= 160)
                ? intersection
                : hostFrame
            let horizontalInset = min(inWindowMargin, floor(anchorBounds.width * 0.08))
            let bottomInset = min(inWindowMargin, floor(anchorBounds.height * 0.08))
            let topInset = min(max(hostTopInset, inWindowMargin), floor(anchorBounds.height * 0.18))
            containerRect = NSRect(
                x: anchorBounds.minX + horizontalInset,
                y: anchorBounds.minY + bottomInset,
                width: max(200, anchorBounds.width - horizontalInset * 2),
                height: max(140, anchorBounds.height - bottomInset - topInset)
            )
            targetSize = NSSize(
                width: min(baseContentSize.width, containerRect.width),
                height: min(baseContentSize.height, containerRect.height)
            )
        } else {
            containerRect = NSRect(
                x: visibleFrame.minX + inWindowMargin,
                y: visibleFrame.minY + inWindowMargin,
                width: max(200, visibleFrame.width - inWindowMargin * 2),
                height: max(140, visibleFrame.height - inWindowMargin * 2)
            )
            targetSize = NSSize(
                width: min(baseContentSize.width, containerRect.width),
                height: min(baseContentSize.height, containerRect.height)
            )
        }

        var origin: NSPoint
        if preserveOrigin, let currentFrame {
            origin = NSPoint(
                x: currentFrame.origin.x,
                y: currentFrame.maxY - targetSize.height
            )
        } else {
            let verticalLift = min(20, max(0, (containerRect.height - targetSize.height) * 0.14))
            origin = NSPoint(
                x: containerRect.midX - targetSize.width / 2,
                y: containerRect.midY - targetSize.height / 2 + verticalLift
            )
        }

        let minX = containerRect.minX
        let maxX = max(minX, containerRect.maxX - targetSize.width)
        let minY = containerRect.minY
        let maxY = max(minY, containerRect.maxY - targetSize.height)
        origin.x = floor(min(max(origin.x, minX), maxX))
        origin.y = floor(min(max(origin.y, minY), maxY))

        return NSRect(origin: origin, size: targetSize)
    }

    private func position(
        window: NSWindow,
        desiredContentSize: NSSize,
        minSize: NSSize,
        maxSize: NSSize,
        visibleFrame: NSRect,
        preserveOrigin: Bool
    ) {
        let hostTopInset: CGFloat = {
            guard let host = referenceHostWindow else { return Self.defaultHostTopInset }
            let chromeTop = max(0, host.frame.maxY - host.contentLayoutRect.maxY)
            return max(Self.defaultHostTopInset, chromeTop + 8)
        }()

        let targetFrame = Self.inWindowFrame(
            desiredContentSize: desiredContentSize,
            minSize: minSize,
            maxSize: maxSize,
            hostFrame: referenceHostWindow?.frame,
            hostTopInset: hostTopInset,
            visibleFrame: visibleFrame,
            preserveOrigin: preserveOrigin,
            currentFrame: window.frame
        )

        // Allow shrinking below the preferred minSize only if the host window itself is compact.
        window.minSize = NSSize(
            width: min(minSize.width, targetFrame.width),
            height: min(minSize.height, targetFrame.height)
        )
        window.setFrame(targetFrame, display: true, animate: false)
    }

    private func bringToFront(_ window: NSWindow) {
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        Self.configureDialogTrafficLights(on: window)
        window.parent?.removeChildWindow(window)
        syncPinnedWindowLevel(appActive: true)
        window.makeKeyAndOrderFront(nil)
        if let host = referenceHostWindow, host.isVisible {
            window.order(.above, relativeTo: host.windowNumber)
        }
    }
}

/// Update dialog content displaying version summary, embedded release notes,
/// download/extraction progress, handover notice, and action buttons.
struct UpdatePopoverView: View {
    /// The update view model that provides the current state and information.
    @ObservedObject var model: UpdateViewModel

    /// Explicit dismiss handler when hosted in `UpdateDialogWindowController`.
    var onDismiss: (() -> Void)? = nil

    /// Environment value for dismissing when hosted in a SwiftUI popover/sheet.
    @Environment(\.dismiss) private var environmentDismiss

    private func performDismiss() {
        if let onDismiss {
            onDismiss()
        } else {
            environmentDismiss()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            UpdateWindowTitlebar()

            switch model.state {
            case .idle:
                EmptyView()

            case .permissionRequest(let request):
                PermissionRequestView(request: request, dismiss: performDismiss)

            case .checking(let checking):
                CheckingView(checking: checking, dismiss: performDismiss)

            case .updateAvailable(let update):
                UpdateAvailableView(
                    model: model,
                    update: update,
                    dismiss: performDismiss
                )

            case .downloading(let download):
                DownloadingView(download: download, dismiss: performDismiss)

            case .extracting(let extracting):
                ExtractingView(extracting: extracting)

            case .readyToInstall(let ready):
                ReadyToInstallView(
                    model: model,
                    ready: ready,
                    dismiss: performDismiss
                )

            case .installing:
                InstallingView()

            case .notFound(let notFound):
                NotFoundView(model: model, notFound: notFound, dismiss: performDismiss)

            case .error(let error):
                UpdateErrorView(model: model, error: error, dismiss: performDismiss)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .ignoresSafeArea(.container, edges: .top)
    }
}

/// Native titlebar header aligned into the transparent titlebar band alongside
/// the standard macOS top-left close traffic light (no duplicate web-style `×`).
private struct UpdateWindowTitlebar: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 13, weight: .semibold))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, AdeckHighlight.solidFill)

            Text("Update Adeck")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, minHeight: 30, alignment: .center)
        .padding(.horizontal, 44)
        .padding(.top, 2)
        .padding(.bottom, 4)
    }
}

enum UpdateVersionFormatting {
    static var currentShortVersion: String? {
        let short = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (short?.isEmpty == false) ? short : nil
    }

    static var currentBuildVersion: String? {
        let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (build?.isEmpty == false) ? build : nil
    }

    static var currentVersionString: String? {
        formatVersion(short: currentShortVersion, build: currentBuildVersion, includeBuild: true)
    }

    static func targetVersionString(for item: SUAppcastItem) -> String {
        let short = item.displayVersionString.trimmingCharacters(in: .whitespacesAndNewlines)
        let build = item.versionString.trimmingCharacters(in: .whitespacesAndNewlines)
        return formatVersion(
            short: short.isEmpty ? nil : short,
            build: build.isEmpty ? nil : build,
            includeBuild: true
        ) ?? item.displayVersionString
    }

    /// Formats concise display versions for comparison (e.g., `1.6.5` vs `1.6.2`).
    /// Appends the build number in parentheses only when both marketing versions match.
    static func comparisonVersions(
        targetShort: String?,
        targetBuild: String?,
        currentShort: String?,
        currentBuild: String?
    ) -> (target: String, current: String?) {
        let cleanTargetShort = targetShort?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTargetBuild = targetBuild?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCurrentShort = currentShort?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCurrentBuild = currentBuild?.trimmingCharacters(in: .whitespacesAndNewlines)

        let sameShort = (cleanTargetShort?.isEmpty == false)
            && cleanTargetShort == cleanCurrentShort

        let target = formatVersion(
            short: cleanTargetShort,
            build: cleanTargetBuild,
            includeBuild: sameShort
        ) ?? cleanTargetShort ?? cleanTargetBuild ?? ""

        let current = formatVersion(
            short: cleanCurrentShort,
            build: cleanCurrentBuild,
            includeBuild: sameShort
        )

        return (target, current)
    }

    static func availableHeadline(
        targetShort: String?,
        targetBuild: String?,
        currentShort: String? = currentShortVersion,
        currentBuild: String? = currentBuildVersion
    ) -> String {
        let versions = comparisonVersions(
            targetShort: targetShort,
            targetBuild: targetBuild,
            currentShort: currentShort,
            currentBuild: currentBuild
        )
        if let current = versions.current, !current.isEmpty, !versions.target.isEmpty {
            return String(
                format: String(localized: "Adeck %@ is available — you have %@."),
                versions.target,
                current
            )
        }
        if !versions.target.isEmpty {
            return String(
                format: String(localized: "Adeck %@ is available."),
                versions.target
            )
        }
        return String(localized: "A New Version of Adeck is Available")
    }

    static func formatVersion(short: String?, build: String?, includeBuild: Bool) -> String? {
        let s = (short?.isEmpty == false) ? short : nil
        let b = (build?.isEmpty == false) ? build : nil
        switch (s, b) {
        case let (s?, b?) where includeBuild && s != b:
            return "\(s) (\(b))"
        case let (s?, _):
            return s
        case let (_, b?):
            return b
        default:
            return nil
        }
    }
}

/// Prominent callout reminding the user that running Agents and terminal sessions
/// are preserved and automatically restored after the update restarts Adeck.
private struct AgentAutoResumeNoticeCard: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(AdeckHighlight.foreground)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text("Running Agents Will Auto-Resume")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.primary)

                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(AdeckHighlight.accent.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(AdeckHighlight.accent.opacity(0.24), lineWidth: 1)
        )
    }
}

private struct PermissionRequestView: View {
    let request: UpdateState.PermissionRequest
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Enable automatic updates?")
                    .font(.system(size: 14, weight: .semibold))

                Text("Adeck can automatically check for updates in the background.")
                    .font(.system(size: 12.5))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button("Not Now") {
                    request.reply(SUUpdatePermissionResponse(
                        automaticUpdateChecks: false,
                        sendSystemProfile: false))
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Allow") {
                    request.reply(SUUpdatePermissionResponse(
                        automaticUpdateChecks: true,
                        sendSystemProfile: false))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 18)
    }
}

private struct CheckingView: View {
    let checking: UpdateState.Checking
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Checking for updates…")
                    .font(.system(size: 14, weight: .semibold))

                if let currentVersion = UpdateVersionFormatting.currentVersionString {
                    Text(String(format: String(localized: "Current version: %@"), currentVersion))
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }

            ProgressView()
                .progressViewStyle(.linear)

            HStack {
                Spacer()
                Button("Cancel") {
                    checking.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 18)
    }
}

private struct UpdateAvailableView: View {
    @ObservedObject var model: UpdateViewModel
    let update: UpdateState.UpdateAvailable
    let dismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var handoverMessage: String = ""

    private var headlineText: String {
        UpdateVersionFormatting.availableHeadline(
            targetShort: update.appcastItem.displayVersionString,
            targetBuild: update.appcastItem.versionString
        )
    }

    private var primaryButtonTitle: String {
        if update.appcastItem.isInformationOnlyUpdate {
            return String(localized: "Learn More")
        }
        if update.stage == .downloaded || update.stage == .installing {
            return String(localized: "Install and Relaunch")
        }
        return String(localized: "Download Update")
    }

    private var resolvedNoticeMessage: String {
        if !handoverMessage.isEmpty {
            return handoverMessage
        }
        return String(localized: "Running coding agents and terminal sessions will be saved and automatically restored after restart.")
    }

    private var releaseNotesInsetBackground: Color {
        colorScheme == .dark
            ? Color.black.opacity(0.24)
            : Color.black.opacity(0.03)
    }

    private var releaseNotesInsetBorder: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.10)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(headlineText)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20)
                .padding(.top, 4)
                .padding(.bottom, 12)

            releaseNotesCard
                .padding(.horizontal, 20)

            footerInfoStrip
                .padding(.horizontal, 20)
                .padding(.top, 10)

            HStack(spacing: 10) {
                Button("Skip This Version") {
                    model.state.skip()
                    dismiss()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("Remind Me Later") {
                    model.state.dismissBanner()
                    dismiss()
                }
                .buttonStyle(.bordered)

                Button(primaryButtonTitle) {
                    handlePrimaryAction()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
        .onAppear {
            handoverMessage = UpdateHandoverCoordinator.shared.activeWorkHandoverMessage() ?? ""
        }
    }

    private var releaseNotesCard: some View {
        Group {
            if let content = update.releaseNotesContent {
                UpdateReleaseNotesWebView(content: content, colorScheme: colorScheme)
            } else {
                releaseNotesFallback
            }
        }
        .frame(maxWidth: .infinity, minHeight: 140, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(releaseNotesInsetBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(releaseNotesInsetBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var releaseNotesFallback: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("No release notes are available for this update.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 5) {
                    metadataRow(
                        label: String(localized: "Version:"),
                        value: UpdateVersionFormatting.targetVersionString(for: update.appcastItem)
                    )
                    if let current = UpdateVersionFormatting.currentVersionString {
                        metadataRow(
                            label: String(localized: "Current:"),
                            value: current
                        )
                    }
                    if update.appcastItem.contentLength > 0 {
                        metadataRow(
                            label: String(localized: "Size:"),
                            value: ByteCountFormatter.string(
                                fromByteCount: Int64(update.appcastItem.contentLength),
                                countStyle: .file
                            )
                        )
                    }
                    if let date = update.appcastItem.date {
                        metadataRow(
                            label: String(localized: "Released:"),
                            value: date.formatted(date: .abbreviated, time: .omitted)
                        )
                    }
                }
                .textSelection(.enabled)

                if let notes = update.releaseNotes {
                    Link(destination: notes.url) {
                        HStack(spacing: 4) {
                            Text(notes.label)
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .font(.system(size: 12, weight: .medium))
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .contextMenu {
            if let notes = update.releaseNotes {
                Button {
                    NSWorkspace.shared.open(notes.url)
                } label: {
                    Text(notes.label)
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(notes.url.absoluteString, forType: .string)
                } label: {
                    Text("Copy Release Notes URL")
                }
            }
        }
    }

    private func metadataRow(label: String, value: String) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .foregroundStyle(.secondary)
            Text(value)
                .foregroundStyle(.primary)
        }
        .font(.system(size: 12))
    }

    private var footerInfoStrip: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(AdeckHighlight.foreground)

            Text(resolvedNoticeMessage)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .textSelection(.enabled)

            Spacer(minLength: 4)

            if let notes = update.releaseNotes {
                Link(destination: notes.url) {
                    HStack(spacing: 3) {
                        Text("View on GitHub")
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 9.5, weight: .medium))
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .fixedSize()
                .contextMenu {
                    Button {
                        NSWorkspace.shared.open(notes.url)
                    } label: {
                        Text(notes.label)
                    }
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(notes.url.absoluteString, forType: .string)
                    } label: {
                        Text("Copy Release Notes URL")
                    }
                }
            }
        }
    }

    private func handlePrimaryAction() {
        if update.appcastItem.isInformationOnlyUpdate {
            if let infoURL = update.appcastItem.infoURL {
                NSWorkspace.shared.open(infoURL)
            }
            model.state.dismissBanner()
            dismiss()
            return
        }

        if update.stage == .downloaded || update.stage == .installing {
            UpdateHandoverCoordinator.shared.markPendingRelaunch(
                reason: .sparkleUpdate,
                targetVersion: update.appcastItem.displayVersionString
            )
        }
        update.reply(.install)
    }
}

private struct DownloadingView: View {
    let download: UpdateState.Downloading
    let dismiss: () -> Void

    private var titleText: String {
        if let version = download.appcastItem?.displayVersionString, !version.isEmpty {
            return String(format: String(localized: "Downloading Adeck %@…"), version)
        }
        return String(localized: "Downloading Update")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(titleText)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)

            if let expectedLength = download.expectedLength, expectedLength > 0 {
                let progress = min(1, max(0, Double(download.progress) / Double(expectedLength)))
                let downloadedStr = ByteCountFormatter.string(
                    fromByteCount: Int64(download.progress),
                    countStyle: .file
                )
                let totalStr = ByteCountFormatter.string(
                    fromByteCount: Int64(expectedLength),
                    countStyle: .file
                )
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: progress)
                    HStack {
                        Text(String(format: "%.0f%%", progress * 100))
                        Spacer()
                        Text("\(downloadedStr) / \(totalStr)")
                    }
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .monospacedDigit()
                }
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }

            AgentAutoResumeNoticeCard(
                message: String(localized: "Running coding agents and terminal sessions will be saved and automatically restored after restart.")
            )

            HStack {
                Spacer()
                Button("Cancel") {
                    download.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 18)
    }
}

private struct ExtractingView: View {
    let extracting: UpdateState.Extracting

    private var titleText: String {
        if let version = extracting.appcastItem?.displayVersionString, !version.isEmpty {
            return String(format: String(localized: "Preparing Adeck %@…"), version)
        }
        return String(localized: "Preparing Update")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(titleText)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)

            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: min(1, max(0, extracting.progress)), total: 1.0)
                Text(String(format: "%.0f%%", min(1, max(0, extracting.progress)) * 100))
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }

            AgentAutoResumeNoticeCard(
                message: String(localized: "Running coding agents and terminal sessions will be saved and automatically restored after restart.")
            )
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 18)
    }
}

private struct ReadyToInstallView: View {
    @ObservedObject var model: UpdateViewModel
    let ready: UpdateState.ReadyToInstall
    let dismiss: () -> Void

    @State private var handoverMessage: String = ""

    private var headlineText: String {
        if let version = ready.appcastItem?.displayVersionString, !version.isEmpty {
            return String(format: String(localized: "Adeck %@ is ready to install."), version)
        }
        return String(localized: "Adeck update is ready to install.")
    }

    private var resolvedNoticeMessage: String {
        if !handoverMessage.isEmpty {
            return handoverMessage
        }
        return String(localized: "Running coding agents and terminal sessions will be saved and automatically restored after restart.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(headlineText)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)

                Text("The update is ready. Please restart the application to complete the installation.")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            AgentAutoResumeNoticeCard(message: resolvedNoticeMessage)

            HStack(spacing: 10) {
                Button("Cancel") {
                    ready.reply(.skip)
                    model.state = .idle
                    dismiss()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("Restart Later") {
                    model.state.dismissBanner()
                    dismiss()
                }
                .buttonStyle(.bordered)

                Button("Install and Relaunch") {
                    model.state.confirm()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 18)
        .onAppear {
            handoverMessage = UpdateHandoverCoordinator.shared.activeWorkHandoverMessage() ?? ""
        }
    }
}

private struct InstallingView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Installing Update…")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)

                Text("Adeck will relaunch automatically once installation finishes.")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ProgressView()
                .progressViewStyle(.linear)

            AgentAutoResumeNoticeCard(
                message: String(localized: "Running coding agents and terminal sessions will be saved and automatically restored after restart.")
            )
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 18)
    }
}

private struct NotFoundView: View {
    @ObservedObject var model: UpdateViewModel
    let notFound: UpdateState.NotFound
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("No Updates Found")
                    .font(.system(size: 13.5, weight: .semibold))

                Text("You're already running the latest version.")
                    .font(.system(size: 12.5))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let currentVersionString = UpdateVersionFormatting.currentVersionString {
                HStack(spacing: 6) {
                    Text("Current:")
                        .foregroundColor(.secondary)
                    Text(currentVersionString)
                        .fontWeight(.medium)
                        .textSelection(.enabled)
                }
                .font(.system(size: 12))
            }

            HStack {
                Spacer()
                Button("OK") {
                    notFound.acknowledgement()
                    model.state = .idle
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 18)
        .onExitCommand {
            notFound.acknowledgement()
            model.state = .idle
            dismiss()
        }
    }
}

private struct UpdateErrorView: View {
    @ObservedObject var model: UpdateViewModel
    let error: UpdateState.Error
    let dismiss: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var copied = false

    private var presentation: UpdateErrorPresentation {
        error.presentation
    }

    private func copyError() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(presentation.diagnosticCopyText, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            copied = false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.orange)
                Text(presentation.title)
                    .font(.system(size: 13.5, weight: .semibold))
            }

            Text(presentation.summary)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if !presentation.technicalDetail.isEmpty {
                Text(presentation.technicalDetail)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                    .textSelection(.enabled)
                    .contextMenu {
                        Button {
                            copyError()
                        } label: {
                            Label(String(localized: "Copy Details"), systemImage: "doc.on.doc")
                        }
                        Button {
                            openURL(presentation.releasesURL)
                        } label: {
                            Label(String(localized: "Open Releases"), systemImage: "safari")
                        }
                    }
            }

            HStack(spacing: 8) {
                Button(copied ? String(localized: "Copied") : String(localized: "Copy Details")) {
                    copyError()
                }
                .help(String(localized: "Copy update error details for troubleshooting"))

                Button(String(localized: "Open Releases")) {
                    openURL(presentation.releasesURL)
                }
                .help(presentation.releasesURL.absoluteString)

                Spacer()

                Button("OK") {
                    error.dismiss()
                    model.state = .idle
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Retry") {
                    error.retry()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 18)
    }
}
