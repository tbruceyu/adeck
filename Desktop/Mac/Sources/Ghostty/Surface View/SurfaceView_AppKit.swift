import AppKit
import Combine
import SwiftUI
import CoreText
import IOSurface
import UserNotifications
import AdeckHUD
import AdeckCore
import GhosttyKit

extension Ghostty {
    /// The NSView implementation for a terminal surface.
    class SurfaceView: OSSurfaceView, Codable, Identifiable {
        // The current title of the surface as defined by the pty. This can be
        // changed with escape codes.
        @Published private(set) var title: String = "" {
            didSet {
                if !title.isEmpty {
                    titleFallbackTimer?.invalidate()
                    titleFallbackTimer = nil
                }
                if title != oldValue {
                    sshConnectionCache.invalidate()
                }
                AgentSessionTitleStore.shared.noteSurfaceTitle(surfaceID: id, title: title)
            }
        }

        override var pwd: String? {
            didSet {
                if pwd != oldValue {
                    sshConnectionCache.invalidate()
                }
            }
        }

        // The progress report (if any)
        override var progressReport: Action.ProgressReport? {
            didSet {
                // Cancel any existing timer
                progressReportTimer?.invalidate()
                progressReportTimer = nil

                // If we have a new progress report, start a timer to remove it after 15 seconds
                if progressReport != nil {
                    progressReportTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: false) { [weak self] _ in
                        self?.progressReport = nil
                        self?.progressReportTimer = nil
                    }
                }
            }
        }

        // The currently active key sequence. The sequence is not active if this is empty.
        @Published var keySequence: [KeyboardShortcut] = []

        // The current search state. When non-nil, the search overlay should be shown.
        override var searchState: SearchState? {
            didSet {
                if let searchState {
                    // I'm not a Combine expert so if there is a better way to do this I'm
                    // all ears. What we're doing here is grabbing the latest needle. If the
                    // needle is less than 3 chars, we debounce it for a few hundred ms to
                    // avoid kicking off expensive searches.
                    searchNeedleCancellable = searchState.$needle
                        .map(\.text)
                        .removeDuplicates()
                        .map { needle -> AnyPublisher<String, Never> in
                            if needle.isEmpty || needle.count >= 3 {
                                return Just(needle).eraseToAnyPublisher()
                            } else {
                                return Just(needle)
                                    .delay(for: .milliseconds(300), scheduler: DispatchQueue.main)
                                    .eraseToAnyPublisher()
                            }
                        }
                        .switchToLatest()
                        .sink { [weak self] needle in
                            guard let surface = self?.surface else { return }
                            let action = "search:\(needle)"
                            ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8)))
                        }
                } else if oldValue != nil {
                    searchNeedleCancellable = nil
                    guard let surface = self.surface else { return }
                    let action = "end_search"
                    ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8)))
                }
            }
        }

        // Cancellable for search state needle changes
        private var searchNeedleCancellable: AnyCancellable?

        // Cancellable for the debounced accessibility selection-change post.
        private var accessibilitySelectionCancellable: AnyCancellable?

        // Whether the pointer should be visible or not
        @Published private(set) var pointerStyle: CursorStyle = .horizontalText
        private var corePointerStyle: CursorStyle = .horizontalText
        private var isHoveringAttachmentChip = false
        private var lastAttachmentHoverRow: Int?
        private var lastAttachmentHoverChip: TerminalAttachmentChip?
        private var lastAttachmentHoverCheckedAt: Date = .distantPast
        private var pendingAttachmentClickDownPoint: NSPoint?

        // Whether the mouse is currently over this surface
        @Published private(set) var mouseOverSurface: Bool = false

        // The last known mouse location in the surface's local coordinate space,
        // used by overlays such as the split drag handle reveal region.
        @Published private(set) var mouseLocationInSurface: CGPoint?

        // Whether the cursor is currently visible (not hidden by typing, etc.)
        @Published private(set) var cursorVisible: Bool = true

        /// Whether the belonging window is visible.
        ///
        /// Matches libghostty's initial `Surface.visible = true` /
        /// `Thread.flags.visible = true` default so the very first occlusion
        /// sync to `false` (for background or tool-covered surfaces) always
        /// notifies libghostty instead of getting skipped as a no-op.
        var isWindowVisible = true

        /// Marks the backing `IOSurface` as kernel-purgeable (`Volatile`) while
        /// this surface is hidden in a background/occluded tab. When system RAM
        /// is plentiful the pixels stay intact for 0ms tab switches; under memory
        /// pressure macOS reclaims the physical pages automatically.
        @discardableResult
        func markBackingSurfacePurgeableVolatile() -> Bool {
            guard let ioSurface = layer?.contents as? IOSurface else { return false }
            var oldState = IOSurfacePurgeabilityState(rawValue: 0)
            let kr = ioSurface.setPurgeable(.purgeableVolatile, oldState: &oldState)
            return kr == KERN_SUCCESS
        }

        /// Promotes a volatile backing `IOSurface` back to `NonVolatile` before
        /// Core Animation composites it. Returns `true` when the surface is
        /// missing or its pages were already reclaimed by the kernel
        /// (`kIOSurfacePurgeableEmpty`), signalling that an immediate
        /// synchronous redraw is needed.
        func restoreBackingSurfaceOrCheckPurged() -> Bool {
            guard let contents = layer?.contents else { return true }
            guard let ioSurface = contents as? IOSurface else { return false }
            var oldState = IOSurfacePurgeabilityState(rawValue: 0)
            // Empty option set (`[]`, rawValue 0) corresponds to `kIOSurfacePurgeableNonVolatile`.
            let kr = ioSurface.setPurgeable([], oldState: &oldState)
            guard kr == KERN_SUCCESS else { return true }
            return oldState == .purgeableEmpty
        }

        /// Returns `true` when the backing `IOSurfaceLayer` has no presented
        /// `IOSurface` or its retained `IOSurface` is no longer non-volatile
        /// (`kIOSurfacePurgeableVolatile` or `kIOSurfacePurgeableEmpty`, e.g.
        /// after GPU render targets were released while hidden or occluded).
        var hasPurgedOrMissingBackingSurface: Bool {
            guard let contents = layer?.contents else { return true }
            guard let ioSurface = contents as? IOSurface else { return false }
            var state = IOSurfacePurgeabilityState(rawValue: 0)
            let kr = ioSurface.setPurgeable(.purgeableKeepCurrent, oldState: &state)
            return kr == KERN_SUCCESS && state.rawValue != 0
        }

        /// Ensures the view and its backing `IOSurfaceLayer` are unhidden with
        /// full opacity and up-to-date `contentsScale`, and requests an immediate
        /// synchronous layer display (`IOSurfaceLayer.display` -> `drawFrame(true)`)
        /// plus async renderer refresh when attached and visible with non-zero bounds.
        func ensureVisibleLayerAndRedraw() {
            if isHidden {
                isHidden = false
            }
            if alphaValue < 1 {
                alphaValue = 1
            }

            if let layer {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if layer.isHidden {
                    layer.isHidden = false
                }
                if layer.opacity < 1 {
                    layer.opacity = 1
                }
                if let window {
                    layer.contentsScale = window.backingScaleFactor
                }
                CATransaction.commit()
            }

            guard let surface = self.surface else { return }
            if let displayID = window?.screen?.displayID {
                ghostty_surface_set_display_id(surface, displayID)
            }
            ghostty_surface_refresh(surface)

            guard window != nil,
                  !isHiddenOrHasHiddenAncestor,
                  bounds.width > 0,
                  bounds.height > 0,
                  let layer else { return }

            let needsImmediateDisplay = restoreBackingSurfaceOrCheckPurged()
            layer.setNeedsDisplay()
            if needsImmediateDisplay {
                // Synchronously invoke `IOSurfaceLayer.display` ->
                // `renderer.drawFrame(true)` -> `setSurfaceSync` before Core
                // Animation commits to WindowServer. Without this, WindowServer
                // can composite the purged `IOSurface` as a blank background
                // (`Received purged IOSurface ID`) whenever deferred display
                // does not run immediately.
                layer.displayIfNeeded()
            }
        }

        /// The configuration derived from the Ghostty config so we don't need to rely on references.
        @Published private(set) var derivedConfig: DerivedConfig

        /// The background color within the color palette of the surface. This is only set if it is
        /// dynamically updated. Otherwise, the background color is the default background color.
        @Published private(set) var backgroundColor: Color?

        /// True when the bell is active. This is set inactive on focus or event.
        @Published private(set) var bell: Bool = false

        /// True when an unfocused Agent running in this surface finished a turn
        /// normally via terminal OSC notification and has not yet been viewed.
        @Published private(set) var unseenAgentCompletion: Bool = false

        /// A clipboard confirmation waiting to be handled by its controller.
        @Published var pendingClipboardConfirmation: ClipboardConfirmationRequest? {
            didSet {
                pendingClipboardConfirmationDidChange(from: oldValue)
            }
        }

        // An initial size to request for a window. This will only affect
        // then the view is moved to a new window.
        var initialSize: NSSize?

        // A content size received through sizeDidChange that may in some cases
        // be different from the frame size.
        private var contentSizeBacking: NSSize?
        private var contentSize: NSSize {
            get { return contentSizeBacking ?? frame.size }
            set { contentSizeBacking = newValue }
        }

        // Set whether the surface is currently on a password input or not. This is
        // detected with the set_password_input_cb on the Ghostty state.
        var passwordInput: Bool = false {
            didSet {
                // We need to update our state within the SecureInput manager.
                let input = SecureInput.shared
                let id = ObjectIdentifier(self)
                if passwordInput {
                    input.setScoped(id, focused: focused)
                } else {
                    input.removeScoped(id)
                }
            }
        }

        // Returns true if quit confirmation is required for this surface to
        // exit safely.
        var needsConfirmQuit: Bool {
            guard let surface = self.surface else { return false }
            return ghostty_surface_needs_confirm_quit(surface)
        }

        // Returns true if the process in this surface has exited.
        var processExited: Bool {
            guard let surface = self.surface else { return true }
            return ghostty_surface_process_exited(surface)
        }

        // Returns the inspector instance for this surface, or nil if the
        // surface has been closed or no inspector is active.
        var inspector: Ghostty.Inspector? {
            guard let surface = self.surface else { return nil }
            guard let cInspector = ghostty_surface_inspector(surface) else { return nil }
            return Ghostty.Inspector(cInspector: cInspector)
        }

        // True if the inspector should be visible
        @Published var inspectorVisible: Bool = false {
            didSet {
                if oldValue && !inspectorVisible {
                    guard let surface = self.surface else { return }
                    ghostty_inspector_free(surface)
                }
            }
        }

        /// Returns the data model for this surface.
        ///
        /// Note: eventually, all surface access will be through this, but presently its in a transition
        /// state so we're mixing this with direct surface access.
        private(set) var surfaceModel: Ghostty.Surface?

        /// Returns the underlying C value for the surface. See "note" on surfaceModel.
        override var surface: ghostty_surface_t? {
            surfaceModel?.unsafeCValue
        }

        private var sshConnectionCache = SSHConnectionCache()
        private var remotePromptDirectoryCache = RemotePromptDirectoryCache()
        private var lastObservedSSHRemote = false

        /// Authoritative remote working directory reported via OSC 7 (`file://<remote-host><path>` or `ssh://`).
        /// Kept strictly separate from local `pwd` so local filesystem consumers never read a remote path.
        @Published var remotePwd: String?
        /// Remote hostname accompanying `remotePwd` (from OSC 7).
        @Published var remoteHostName: String?

        /// Active or recent local-to-remote SSH image upload status displayed as a
        /// lightweight non-focus-stealing pill on top of this terminal surface.
        @Published var remoteImageUploadState: RemoteSSHImageUploadState? {
            didSet {
                syncSurfacePillSuppressionWithCoordinator()
            }
        }
        private var remoteImageUploadTask: Task<Void, Never>?
        private var remoteImageUploadDismissTask: Task<Void, Never>?
        private var pendingEnterAfterRemoteImageUpload: Bool = false
        private var pendingEnterTimeoutTask: Task<Void, Never>?

        /// Cached endpoint metadata survives agent title changes and expires on foreground transitions.
        @MainActor
        var sshConnectionState: SSHConnectionState {
            guard !processExited else {
                if lastObservedSSHRemote {
                    lastObservedSSHRemote = false
                    clearRemoteWorkspaceState()
                }
                sshConnectionCache = SSHConnectionCache()
                remotePromptDirectoryCache.reset()
                return .local
            }
            let state = sshConnectionCache.state(
                groupID: surfaceModel?.foregroundPID,
                now: ProcessInfo.processInfo.systemUptime,
                load: Ghostty.Surface.sshConnectionState(processGroupID:))
            switch state {
            case .remote:
                lastObservedSSHRemote = true
            case .local:
                if lastObservedSSHRemote {
                    lastObservedSSHRemote = false
                    clearRemoteWorkspaceState()
                }
            case .unknown:
                break
            }
            return state
        }

        @MainActor
        func clearRemoteWorkspaceState() {
            if remotePwd != nil { remotePwd = nil }
            if remoteHostName != nil { remoteHostName = nil }
            remotePromptDirectoryCache.reset()
            AdeckHUDManager.shared.handleRemoteSSHExited(surfaceId: id.uuidString)
        }

        /// Falls back to the visible remote shell prompt when a remote host does not emit OSC 0/2 title updates.
        @MainActor
        func remotePromptDirectory(
            for endpoint: SSHConnectionIdentity,
            localHostnames: Set<String>,
            ttl: TimeInterval = 0.45
        ) -> String? {
            remotePromptDirectoryCache.directory(
                for: endpoint,
                now: ProcessInfo.processInfo.systemUptime,
                ttl: ttl
            ) {
                guard let text = visibleContentsSnapshot(), !text.isEmpty else { return nil }
                return RemotePromptDirectoryParser.parse(
                    visibleText: text,
                    endpoint: endpoint,
                    localHostnames: localHostnames)
            }
        }

        @MainActor
        func recordRemotePromptDirectory(_ directory: String, for endpoint: SSHConnectionIdentity) {
            remotePromptDirectoryCache.record(
                directory: directory,
                for: endpoint,
                now: ProcessInfo.processInfo.systemUptime)
        }

        @MainActor
        func clearRemotePromptDirectory() {
            remotePromptDirectoryCache.reset()
        }

        /// Resolves the active remote SSH working directory on demand so cloned
        /// SSH tabs/splits can land in the same remote directory immediately.
        @MainActor
        func currentRemoteWorkingDirectory() -> String? {
            guard case .remote(let endpoint) = sshConnectionState else { return nil }
            if let remotePwd, !remotePwd.isEmpty {
                return remotePwd
            }
            let localHostnames = VerticalTabRail.localHostnames
            let candidates = [title, window?.title].compactMap { $0 }.filter { !$0.isEmpty }
            if let titlePath = VerticalTabRail.remoteTitlePath(
                from: candidates,
                sshState: .remote(endpoint),
                localHostnames: localHostnames) {
                recordRemotePromptDirectory(titlePath, for: endpoint)
                return titlePath
            }
            return remotePromptDirectory(
                for: endpoint,
                localHostnames: localHostnames,
                ttl: 0)
        }

        /// The working directory to scope directory-aware UI to. Prefers the
        /// shell-reported ``pwd`` (OSC 7) but falls back to the foreground
        /// process's real cwd when no OSC 7 has arrived yet — e.g. a restored
        /// window, or one where an agent CLI took over the PTY before the shell
        /// printed a prompt. Without this fallback the right sidebar's directory
        /// (and its agent/session sections) stay empty until the next prompt.
        @MainActor
        var effectivePwd: String? {
            if let pwd, !pwd.isEmpty { return pwd }
            return surfaceModel?.terminalShellCwd ?? surfaceModel?.foregroundCwd
        }
        /// Current scrollbar state, cached here for persistence across rebuilds
        /// of the SwiftUI view hierarchy, for example when changing splits
        var scrollbar: Ghostty.Action.Scrollbar?

        /// Command history decoded from a persisted session. The core's live
        /// history (tracked pins) can't be serialized, so this holds the
        /// snapshot captured at save time. The history sidebar shows it until
        /// the restored shell reports live commands. Empty for fresh surfaces.
        private(set) var restoredCommandHistory: [PersistedHistoryItem] = []

        /// Saved agent identity survives scrollback replay for the tab's resume action.
        private(set) var restoredAgentSession: TerminalRestoredAgentSession?
        private var restoredAgentSessionTitle: String?
        private var autoResumeScheduler: AgentAutoResumeScheduler?
        private var resumeQuickRecall = RestoredResumeQuickRecall()
        /// True while `Control+P` has staged the restored agent resume command in
        /// the prompt and a second `Control+P` will switch back to the shell's last command.
        @Published private(set) var isResumeQuickRecallStaged: Bool = false

        /// True while the interactive P0 `^P` resume quick-recall floating bubble is
        /// currently visible on this surface (retires permanently once the user acts on it).
        @Published private(set) var isResumeQuickRecallHintVisible: Bool = false {
            didSet {
                if isResumeQuickRecallHintVisible != oldValue {
                    syncSurfacePillSuppressionWithCoordinator()
                }
            }
        }
        private var resumeQuickRecallHintDismissTimer: Timer?
        private var isHoveringResumeQuickRecallHint = false

        /// True while the bottom-right `⌘@` Bot-mention onboarding hint pill is visible.
        @Published private(set) var isBotMentionHintVisible: Bool = false {
            didSet {
                if isBotMentionHintVisible != oldValue {
                    syncSurfacePillSuppressionWithCoordinator()
                }
            }
        }
        /// Non-nil while the compact cursor-anchored Bot mention popover (`⌘@`) is open.
        @Published private(set) var botMentionPickerState: TerminalBotMentionPickerState?
        private var atMentionTracker = TerminalAtMentionTracker()
        private var botMentionHintDismissTimer: Timer?
        private var isHoveringBotMentionHint = false
        private var botMentionHintDismissedObserver: NSObjectProtocol?
        private var pendingTableDragStartPoint: NSPoint?

        var isBotMentionPickerVisible: Bool {
            botMentionPickerState != nil
        }

        private func syncSurfacePillSuppressionWithCoordinator() {
            let suppressed = isBotMentionHintVisible
                || isResumeQuickRecallHintVisible
                || remoteImageUploadState != nil
            FloatingBubbleCoordinator.shared.setSurfacePillSuppression(suppressed, for: window)
        }

        private var canShowBotMentionOnboardingHint: Bool {
            guard ExperimentalFeaturesSettings.shared.adeckDaemonEnabled else { return false }
            guard !TerminalBotMentionHintPreferences.isPermanentlyDismissed() else { return false }
            guard !isResumeQuickRecallHintVisible else { return false }
            guard FloatingBubbleCoordinator.shared.canShowImmediateP0(
                FloatingBubbleID.botMention,
                activeSurface: .rawTerminal
            ) else { return false }
            let bots = AdeckDaemonStore.shared.bots
            if bots.isEmpty {
                AdeckDaemonStore.shared.refreshBots()
                return false
            }
            return bots.contains { $0.enabled && $0.deletedAt == nil }
        }

        func consumePendingStandaloneAtForBotMention() -> Bool {
            atMentionTracker.hasPendingStandaloneAt
        }

        func currentCursorRectInSurfaceCoordinates() -> CGRect {
            let fallbackH = max(cellSize.height, 16)
            let fallbackW = max(cellSize.width, 8)
            guard let surface else {
                return CGRect(
                    x: 16,
                    y: max(16, frame.height - 44),
                    width: fallbackW,
                    height: fallbackH
                )
            }
            var x: Double = 0
            var y: Double = 0
            var width: Double = cellSize.width
            var height: Double = cellSize.height
            ghostty_surface_ime_point(surface, &x, &y, &width, &height)
            let resolvedW = max(width, fallbackW)
            let resolvedH = max(height, fallbackH)
            if x <= 0 && y <= 0 {
                return CGRect(
                    x: 16,
                    y: max(16, frame.height - 44),
                    width: resolvedW,
                    height: resolvedH
                )
            }
            // `ghostty_surface_ime_point` returns top-left coordinates where `y` is the
            // bottom edge of the cursor cell (matching `firstRect(forCharacterRange:)`).
            let topY = max(0, y - resolvedH)
            return CGRect(x: x, y: topY, width: resolvedW, height: resolvedH)
        }

        func toggleBotMentionPicker() {
            if isBotMentionPickerVisible {
                dismissBotMentionPicker(restoreFocus: true)
            } else {
                openBotMentionPickerFromSurface()
            }
        }

        func openBotMentionPickerFromSurface() {
            let replaceAt = atMentionTracker.hasPendingStandaloneAt
            let cursorRect = currentCursorRectInSurfaceCoordinates()
            dismissBotMentionHint()
            TerminalBotMentionHintPreferences.markUsedShortcut()
            FloatingBubbleCoordinator.shared.noteFeatureUsed(FloatingBubbleID.botMention)
            if let controller = window?.windowController as? BaseTerminalController {
                controller.commandPaletteIsShowing = false
            }
            botMentionPickerState = TerminalBotMentionPickerState(
                cursorRect: cursorRect,
                replacePrecedingAt: replaceAt
            )
            _ = resignFirstResponder()
        }

        func dismissBotMentionPicker(restoreFocus: Bool = true) {
            guard botMentionPickerState != nil else { return }
            botMentionPickerState = nil
            if restoreFocus {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.window?.makeFirstResponder(self)
                }
            }
        }

        func dismissBotMentionHint() {
            botMentionHintDismissTimer?.invalidate()
            botMentionHintDismissTimer = nil
            isHoveringBotMentionHint = false
            if isBotMentionHintVisible {
                isBotMentionHintVisible = false
            }
        }

        func dismissBotMentionHintTemporarily() {
            dismissBotMentionHint()
            FloatingBubbleCoordinator.shared.noteImmediateP0Dismissed(
                FloatingBubbleID.botMention,
                in: window
            )
            if let window, window.firstResponder !== self {
                window.makeFirstResponder(self)
            }
        }

        func dismissBotMentionHintPermanently() {
            TerminalBotMentionHintPreferences.dismissPermanently()
            FloatingBubbleCoordinator.shared.noteImmediateP0NeverShowAgain(
                FloatingBubbleID.botMention,
                in: window
            )
            dismissBotMentionHint()
            if let window, window.firstResponder !== self {
                window.makeFirstResponder(self)
            }
        }

        func setBotMentionHintHovering(_ hovering: Bool) {
            guard isHoveringBotMentionHint != hovering else { return }
            isHoveringBotMentionHint = hovering
            guard isBotMentionHintVisible else { return }
            if hovering {
                botMentionHintDismissTimer?.invalidate()
                botMentionHintDismissTimer = nil
            } else {
                scheduleBotMentionHintAutoDismiss(delay: 3.0)
            }
        }

        private func scheduleBotMentionHintAutoDismiss(delay: TimeInterval) {
            botMentionHintDismissTimer?.invalidate()
            botMentionHintDismissTimer = Timer.scheduledTimer(
                withTimeInterval: delay,
                repeats: false
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isHoveringBotMentionHint, self.isBotMentionHintVisible else {
                        return
                    }
                    self.dismissBotMentionHint()
                    FloatingBubbleCoordinator.shared.noteImmediateP0AutoDismissed(
                        FloatingBubbleID.botMention,
                        in: self.window
                    )
                }
            }
        }

        func insertBotMention(_ bot: AgentComposerBotMention, replacePrecedingAt: Bool) {
            let insertion = TerminalAtMentionTracker.mentionInsertionText(for: bot)
            atMentionTracker.noteInsertedBotMention()
            dismissBotMentionHint()
            guard let model = surfaceModel else { return }
            if replacePrecedingAt {
                // Delete the standalone `@` first so CLI TUI file pickers close cleanly
                // before bracketed-pasting `@<handle> `.
                model.sendKeyEvent(.init(key: .backspace))
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(25)) { [weak self] in
                    self?.surfaceModel?.sendText(insertion)
                }
            } else {
                model.sendText(insertion)
            }
        }

        private func applyBotMentionHintAction(_ action: TerminalAtMentionTracker.HintAction) {
            switch action {
            case .none:
                break
            case .showHint:
                isHoveringBotMentionHint = false
                isBotMentionHintVisible = true
                FloatingBubbleCoordinator.shared.noteImmediateP0Shown(
                    FloatingBubbleID.botMention,
                    in: window
                )
                scheduleBotMentionHintAutoDismiss(delay: TerminalAtMentionTracker.hintAutoDismissDelay)
            case .dismissHint:
                dismissBotMentionHint()
            }
        }

        private func noteTerminalCommittedTextForBotMention(_ text: String) {
            FloatingBubbleCoordinator.shared.noteTerminalInteraction(
                in: window?.windowController as? TerminalController
            )
            let action = atMentionTracker.noteCommittedText(
                text,
                now: ProcessInfo.processInfo.systemUptime,
                canShowOnboardingHint: canShowBotMentionOnboardingHint
            )
            applyBotMentionHintAction(action)
        }

        func hideResumeQuickRecallHint() {
            resumeQuickRecallHintDismissTimer?.invalidate()
            resumeQuickRecallHintDismissTimer = nil
            isHoveringResumeQuickRecallHint = false
            if isResumeQuickRecallHintVisible {
                isResumeQuickRecallHintVisible = false
            }
        }

        func showResumeQuickRecallHintIfEligible() {
            guard FloatingBubbleCoordinator.shared.canShowImmediateP0(
                FloatingBubbleID.resumeQuickRecall,
                activeSurface: .rawTerminal
            ) else {
                hideResumeQuickRecallHint()
                return
            }
            isHoveringResumeQuickRecallHint = false
            isResumeQuickRecallHintVisible = true
            FloatingBubbleCoordinator.shared.noteImmediateP0Shown(
                FloatingBubbleID.resumeQuickRecall,
                in: window
            )
            scheduleResumeQuickRecallHintAutoDismiss(delay: 8.0)
        }

        func runStagedResumeQuickRecallFromBubble() {
            guard resumeQuickRecall.isStagedInPrompt, let model = surfaceModel else {
                hideResumeQuickRecallHint()
                return
            }
            FloatingBubbleCoordinator.shared.noteFeatureUsed(FloatingBubbleID.resumeQuickRecall)
            disarmRestoredResumeQuickRecall()
            model.sendKeyEvent(.init(key: .enter))
            if let window, window.firstResponder !== self {
                window.makeFirstResponder(self)
            }
        }

        func dismissResumeQuickRecallHintTemporarily() {
            hideResumeQuickRecallHint()
            FloatingBubbleCoordinator.shared.noteImmediateP0Dismissed(
                FloatingBubbleID.resumeQuickRecall,
                in: window
            )
            if let window, window.firstResponder !== self {
                window.makeFirstResponder(self)
            }
        }

        func dismissResumeQuickRecallHintPermanently() {
            hideResumeQuickRecallHint()
            FloatingBubbleCoordinator.shared.noteImmediateP0NeverShowAgain(
                FloatingBubbleID.resumeQuickRecall,
                in: window
            )
            if let window, window.firstResponder !== self {
                window.makeFirstResponder(self)
            }
        }

        func setResumeQuickRecallHintHovering(_ hovering: Bool) {
            guard isHoveringResumeQuickRecallHint != hovering else { return }
            isHoveringResumeQuickRecallHint = hovering
            guard isResumeQuickRecallHintVisible else { return }
            if hovering {
                resumeQuickRecallHintDismissTimer?.invalidate()
                resumeQuickRecallHintDismissTimer = nil
            } else {
                scheduleResumeQuickRecallHintAutoDismiss(delay: 3.0)
            }
        }

        private func scheduleResumeQuickRecallHintAutoDismiss(delay: TimeInterval) {
            resumeQuickRecallHintDismissTimer?.invalidate()
            resumeQuickRecallHintDismissTimer = Timer.scheduledTimer(
                withTimeInterval: delay,
                repeats: false
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self,
                          !self.isHoveringResumeQuickRecallHint,
                          self.isResumeQuickRecallHintVisible else {
                        return
                    }
                    self.hideResumeQuickRecallHint()
                    FloatingBubbleCoordinator.shared.noteImmediateP0AutoDismissed(
                        FloatingBubbleID.resumeQuickRecall,
                        in: self.window
                    )
                }
            }
        }

        func disarmRestoredResumeQuickRecall() {
            resumeQuickRecall.disarm()
            if isResumeQuickRecallStaged {
                isResumeQuickRecallStaged = false
            }
            hideResumeQuickRecallHint()
        }

        func restoreAgentSessionIfNeeded(from saved: RestoredAgentSession) {
            guard restoredAgentSession == nil,
                  saved.surfaceId == id.uuidString else { return }
            let session = TerminalRestoredAgentSession(
                agentID: saved.source,
                sessionID: saved.sessionId,
                title: restoredAgentSessionTitle ?? title,
                permissionMode: saved.permissionMode
            )
            restoredAgentSession = session
            if let session, autoResumeScheduler == nil, surfaceModel?.commandBlocks().isEmpty != false {
                resumeQuickRecall.arm(command: session.command)
                isResumeQuickRecallStaged = false
            }
        }

        /// Records the explicitly resumed Agent session on this surface (e.g. for Visual Resume)
        /// without arming idle shell quick-recall so foreground matching works before the first hook.
        func setResumedAgentSession(_ session: TerminalRestoredAgentSession) {
            restoredAgentSession = session
            disarmRestoredResumeQuickRecall()
        }

        /// Clears stale resumed-session metadata once the live Agent conversation on
        /// this surface is reset (e.g. `/clear`, `/new`, or `/reset`).
        func clearResumedAgentSession() {
            restoredAgentSession = nil
            restoredAgentSessionTitle = nil
            disarmRestoredResumeQuickRecall()
        }

        /// Scrollback + restore-notice ingredients captured during decode, held
        /// until the surface knows its real terminal width. Restore runs before
        /// the view is laid out, when the surface is still at its default grid,
        /// so the full-width notice box can't be sized correctly yet. We flush
        /// this once, on the first `setSurfaceSize` with a real column count.
        private var pendingRestoreReplay: PendingRestoreReplay?

        struct PendingRestoreReplay {
            /// Scrollback VT (already CRLF-normalized) to replay first.
            let scrollback: String
            let savedAtSecs: Int64?
            let lastCommand: String?
            let resumeCommand: String?
            let isAutoResuming: Bool

            init(
                scrollback: String,
                savedAtSecs: Int64?,
                lastCommand: String?,
                resumeCommand: String?,
                isAutoResuming: Bool = false
            ) {
                self.scrollback = scrollback
                self.savedAtSecs = savedAtSecs
                self.lastCommand = lastCommand
                self.resumeCommand = resumeCommand
                self.isAutoResuming = isAutoResuming
            }
        }

        // Notification identifiers associated with this surface
        var notificationIdentifiers: Set<String> = []

        private var markedText: NSMutableAttributedString
        // Must start false: `focusDidChange` early-returns when the value is
        // unchanged, and the false→true edge is what posts
        // `ghosttySurfaceDidBecomeFocused` (right sidebar / split focus). A
        // default of `true` swallowed the first becomeFirstResponder, so a
        // freshly opened (or newly split) pane never updated
        // `lastFocusedSurface` until a later blur→focus cycle — which is why
        // Traecli/agents in the original pane were invisible in the Info
        // sidebar until a sibling split gained and lost focus.
        private(set) var focused: Bool = false
        private var prevPressureStage: Int = 0
        private var appearanceObserver: NSKeyValueObservation?

        // This is set to non-null during keyDown to accumulate insertText contents
        private var keyTextAccumulator: [String]?
        /// Temporary lead surrogate that's waiting for the trail
        private var leadSurrogate: LeadSurrogate?

        // True when we've consumed a left mouse-down only to move focus and
        // should suppress the matching mouse-up from being reported.
        private var suppressNextLeftMouseUp: Bool = false

        // A small delay that is introduced before a title change to avoid flickers
        private var titleChangeTimer: Timer?

        // A timer to fallback to ghost emoji if no title is set within the grace period
        private var titleFallbackTimer: Timer?

        // Timer to remove progress report after 15 seconds
        private var progressReportTimer: Timer?

        // This is the title from the terminal. This is nil if we're currently using
        // the terminal title as the main title property. If the title is set manually
        // by the user, this is set to the prior value (which may be empty, but non-nil).
        private var titleFromTerminal: String?

        // The cached contents of the screen.
        private(set) var cachedScreenContents: CachedValue<String>
        private(set) var cachedVisibleContents: CachedValue<String>

        /// Reads the visible viewport without using the 500 ms content cache.
        /// Used when a caller must detect a short-lived terminal response.
        @MainActor
        func visibleContentsSnapshot() -> String? {
            guard let surface else { return nil }
            var text = ghostty_text_s()
            let selection = ghostty_selection_s(
                top_left: ghostty_point_s(
                    tag: GHOSTTY_POINT_VIEWPORT,
                    coord: GHOSTTY_POINT_COORD_TOP_LEFT,
                    x: 0,
                    y: 0
                ),
                bottom_right: ghostty_point_s(
                    tag: GHOSTTY_POINT_VIEWPORT,
                    coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
                    x: 0,
                    y: 0
                ),
                rectangle: false
            )
            guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
            defer { ghostty_surface_free_text(surface, &text) }
            return String(cString: text.text)
        }

        /// Event monitor (see individual events for why)
        private var eventMonitor: Any?

        // We need to support being a first responder so that we can get input events
        override var acceptsFirstResponder: Bool { return true }

        init(_ app: ghostty_app_t, baseConfig: SurfaceConfiguration? = nil, uuid: UUID? = nil) {
            self.markedText = NSMutableAttributedString()

            // Our initial config always is our application wide config.
            if let appDelegate = NSApplication.shared.delegate as? AppDelegate {
                self.derivedConfig = DerivedConfig(appDelegate.ghostty.config)
            } else {
                self.derivedConfig = DerivedConfig()
            }

            // We need to initialize this so it does something but we want to set
            // it back up later so we can reference `self`. This is a hack we should
            // fix at some point.
            self.cachedScreenContents = .init(duration: .milliseconds(500)) { "" }
            self.cachedVisibleContents = self.cachedScreenContents

            // Initialize with some default frame size. The important thing is that this
            // is non-zero so that our layer bounds are non-zero so that our renderer
            // can do SOMETHING.
            super.init(id: uuid, frame: NSRect(x: 0, y: 0, width: 800, height: 600))

            // Our cache of screen data
            cachedScreenContents = .init(duration: .milliseconds(500)) { [weak self] in
                guard let self else { return "" }
                guard let surface = self.surface else { return "" }
                var text = ghostty_text_s()
                let sel = ghostty_selection_s(
                    top_left: ghostty_point_s(
                        tag: GHOSTTY_POINT_SCREEN,
                        coord: GHOSTTY_POINT_COORD_TOP_LEFT,
                        x: 0,
                        y: 0),
                    bottom_right: ghostty_point_s(
                        tag: GHOSTTY_POINT_SCREEN,
                        coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
                        x: 0,
                        y: 0),
                    rectangle: false)
                guard ghostty_surface_read_text(surface, sel, &text) else { return "" }
                defer { ghostty_surface_free_text(surface, &text) }
                return String(cString: text.text)
            }
            cachedVisibleContents = .init(duration: .milliseconds(500)) { [weak self] in
                guard let self else { return "" }
                guard let surface = self.surface else { return "" }
                var text = ghostty_text_s()
                let sel = ghostty_selection_s(
                    top_left: ghostty_point_s(
                        tag: GHOSTTY_POINT_VIEWPORT,
                        coord: GHOSTTY_POINT_COORD_TOP_LEFT,
                        x: 0,
                        y: 0),
                    bottom_right: ghostty_point_s(
                        tag: GHOSTTY_POINT_VIEWPORT,
                        coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
                        x: 0,
                        y: 0),
                    rectangle: false)
                guard ghostty_surface_read_text(surface, sel, &text) else { return "" }
                defer { ghostty_surface_free_text(surface, &text) }
                return String(cString: text.text)
            }

            // Set a timer to show the ghost emoji after 500ms if no title is set
            titleFallbackTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
                if let self = self, self.title.isEmpty {
                    self.title = "👻"
                }
            }

            botMentionHintDismissedObserver = NotificationCenter.default.addObserver(
                forName: .terminalBotMentionHintPermanentlyDismissed,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.dismissBotMentionHint()
                }
            }

            // A drag can emit multiple selection changes. Debounce so screen
            // readers hear one announcement once the selection settles.
            accessibilitySelectionCancellable = NotificationCenter.default
                // The publisher retains its object, so filtering with a weak capture
                // avoids a cycle between self and the stored cancellable.
                // But we also need to be careful to do the map below (see
                // comment below)
                .publisher(for: .ghosttySelectionDidChange)
                .filter { [weak self] notification in
                    guard let self else { return false }
                    return notification.object as AnyObject? === self
                }
                .map { _ in
                    // Debounce retains its latest upstream value. In this
                    // case its a Notification, which retains its object,
                    // which is a surface. So this creates a retain cycle.
                    // This discards the notification before debounce.
                }
                .debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
                .sink { [weak self] in
                    guard let self else { return }
                    NSAccessibility.post(element: self, notification: .selectedTextChanged)
                }

            // Before we initialize the surface we want to register our notifications
            // so there is no window where we can't receive them.
            let center = NotificationCenter.default
            center.addObserver(
                self,
                selector: #selector(onUpdateRendererHealth),
                name: Ghostty.Notification.didUpdateRendererHealth,
                object: self)
            center.addObserver(
                self,
                selector: #selector(ghosttyDidContinueKeySequence),
                name: Ghostty.Notification.didContinueKeySequence,
                object: self)
            center.addObserver(
                self,
                selector: #selector(ghosttyDidEndKeySequence),
                name: Ghostty.Notification.didEndKeySequence,
                object: self)
            center.addObserver(
                self,
                selector: #selector(ghosttyDidChangeKeyTable),
                name: Ghostty.Notification.didChangeKeyTable,
                object: self)
            center.addObserver(
                self,
                selector: #selector(ghosttyConfigDidChange(_:)),
                name: .ghosttyConfigDidChange,
                object: self)
            center.addObserver(
                self,
                selector: #selector(ghosttyColorDidChange(_:)),
                name: .ghosttyColorDidChange,
                object: self)
            center.addObserver(
                self,
                selector: #selector(ghosttyBellDidRing(_:)),
                name: .ghosttyBellDidRing,
                object: self)
            center.addObserver(
                self,
                selector: #selector(windowDidChangeScreen),
                name: NSWindow.didChangeScreenNotification,
                object: nil)

            // Listen for local events that we need to know of outside of
            // single surface handlers.
            self.eventMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [
                    // We need keyUp because command+key events don't trigger keyUp.
                    .keyUp,

                    // We need leftMouseDown to determine if we should focus ourselves
                    // when the app/window isn't in focus. We do this instead of
                    // "acceptsFirstMouse" because that forces us to also handle the
                    // event and encode the event to the pty which we want to avoid.
                    // (Issue 2595)
                    .leftMouseDown,
                ]
            ) { [weak self] event in self?.localEventHandler(event) }

            // Setup our surface. This will also initialize all the terminal IO.
            var surface_cfg = baseConfig ?? SurfaceConfiguration()
            surface_cfg.environmentVariables["ADECK_SURFACE_ID"] = self.id.uuidString
            surface_cfg.environmentVariables["ADECK_HOOK_SOCKET_PATH"] = SocketPath.hostPath
            surface_cfg.environmentVariables["ADECK_CTL_SOCKET_PATH"] = SocketPath.ctlHostPath()
            surface_cfg.environmentVariables["ADECK_AGENT_SOCKET_PATH"] = SocketPath.agentHostPath()
            RemoteSSHChannelBroker.shared.registerLiveSurface(self.id.uuidString)
            if let rpcSock = RemoteSSHChannelBroker.shared.socketPath ?? RemoteSSHChannelBroker.shared.start() {
                surface_cfg.environmentVariables["ADECK_SSH_RPC_SOCK"] = rpcSock
            }
            if let cwd = surface_cfg.workingDirectory, !cwd.isEmpty {
                self.pwd = cwd
                surface_cfg.environmentVariables["ADECK_CWD"] = cwd
                AdeckHUDManager.shared.updateSurfaceWorkingDirectory(
                    cwd,
                    forSurfaceId: self.id.uuidString
                )
            }
            let surface = surface_cfg.withCValue(view: self) { surface_cfg_c in
                ghostty_surface_new(app, &surface_cfg_c)
            }
            guard let surface = surface else {
                self.error = Ghostty.Error.apiFailed
                return
            }
            self.surfaceModel = Ghostty.Surface(cSurface: surface)

            // Setup our tracking area so we get mouse moved events
            updateTrackingAreas()

            // The UTTypes that can be dragged onto this view.
            registerForDraggedTypes(Array(Self.dropTypes))
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not supported for this view")
        }

        deinit {
            // Resolve clipboard callback state while surfaceModel is still
            // alive. The request's weak SurfaceView reference is already nil
            // during deinit, so didSet passes this instance explicitly.
            pendingClipboardConfirmation = nil

            // Remove all of our notificationcenter subscriptions
            let center = NotificationCenter.default
            center.removeObserver(self)

            // Remove our event monitor
            if let eventMonitor {
                NSEvent.removeMonitor(eventMonitor)
            }

            // Whenever the surface is removed, we need to note that our restorable
            // state is invalid to prevent the surface from being restored.
            invalidateRestorableState()

            trackingAreas.forEach { removeTrackingArea($0) }

            // Remove ourselves from secure input if we have to
            SecureInput.shared.removeScoped(ObjectIdentifier(self))

            // Remove any notifications associated with this surface
            let identifiers = Array(self.notificationIdentifiers)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)

            // Clear any pending agent-attention badge for this surface. We hop
            // to the main actor (deinit is nonisolated) and avoid capturing
            // self by copying the id.
            let surfaceID = self.id
            RemoteSSHChannelBroker.shared.unregisterLiveSurface(surfaceID.uuidString)
            remoteImageUploadTask?.cancel()
            remoteImageUploadDismissTask?.cancel()
            pendingEnterTimeoutTask?.cancel()
            Task { @MainActor in Ghostty.AgentAttentionCenter.shared.clear(surfaceID) }

            // The surface is gone for good (a move between windows reuses the
            // view, so it never deinits here). Notify so any agent session
            // bound to this surface is dropped from the Agent Status panel
            // instead of lingering until the idle-timeout sweep.
            Task { @MainActor in
                NotificationCenter.default.post(
                    name: .ghosttySurfaceDidDealloc,
                    object: nil,
                    // Inside `extension Ghostty`, `Notification` means
                    // `Ghostty.Notification` — use the bare string key.
                    userInfo: ["dev.adeck.mac.surfaceID": surfaceID.uuidString]
                )
            }

            // Cancel progress report timer
            progressReportTimer?.invalidate()
            botMentionHintDismissTimer?.invalidate()
            if let botMentionHintDismissedObserver {
                NotificationCenter.default.removeObserver(botMentionHintDismissedObserver)
            }
        }

        override func endSearch() {
            Ghostty.moveFocus(to: self)
            super.endSearch()
        }

        override func focusDidChange(_ focused: Bool) {
            guard let surface = self.surface else { return }
            guard self.focused != focused else { return }
            self.focused = focused

            // If we lost our focus then remove the mouse event suppression so
            // our mouse release event leaving the surface can properly be
            // sent to stop things like mouse selection.
            if !focused {
                suppressNextLeftMouseUp = false
                pendingAttachmentClickDownPoint = nil
                clearAttachmentHoverState()
                applyBotMentionHintAction(atMentionTracker.resetForFocusChange())
            }

            // Notify libghostty
            ghostty_surface_set_focus(surface, focused)

            // Update our secure input state if we are a password input
            if passwordInput {
                SecureInput.shared.setScoped(ObjectIdentifier(self), focused: focused)
            }

            if focused {
                // On macOS 13+ we can store our continuous clock...
                focusInstant = ContinuousClock.now

                // We unset our bell and unseen-completion state if we gained focus
                bell = false
                unseenAgentCompletion = false

                // Remove any notifications for this surface once we gain focus.
                if !notificationIdentifiers.isEmpty {
                    UNUserNotificationCenter.current()
                        .removeDeliveredNotifications(
                            withIdentifiers: Array(notificationIdentifiers))
                    self.notificationIdentifiers = []
                }

                // Clear any pending agent-attention badge for this surface now
                // that the user is looking at it.
                Ghostty.AgentAttentionCenter.shared.clear(self.id)

                // Broadcast that we gained focus. This is the one focus signal
                // that fires reliably for *every* path (mouse click, programmatic
                // `moveFocus`, split creation, focus-follows-mouse, keyboard split
                // navigation). SwiftUI's `@FocusedValue` does NOT reliably update
                // for the first-responder-driven paths, so surfaces that must
                // track split focus (e.g. the right sidebar) observe this instead.
                // The `self.focused != focused` guard above ensures we only post
                // on the false→true edge, so this won't re-fire from the
                // `syncFocusToSurfaceTree()` re-entrancy path.
                NotificationCenter.default.post(
                    name: .ghosttySurfaceDidBecomeFocused,
                    object: self)
            }
        }

        override func sizeDidChange(_ size: CGSize) {
            // Ghostty wants to know the actual framebuffer size... It is very important
            // here that we use "size" and NOT the view frame. If we're in the middle of
            // an animation (i.e. a fullscreen animation), the frame will not yet be updated.
            // The size represents our final size we're going for.
            let scaledSize = self.convertToBacking(size)
            setSurfaceSize(width: UInt32(scaledSize.width), height: UInt32(scaledSize.height))
            // Store this size so we can reuse it when backing properties change
            contentSize = size
        }

        private func setSurfaceSize(width: UInt32, height: UInt32) {
            guard let surface = self.surface else { return }

            // Update our core surface
            ghostty_surface_set_size(surface, width, height)

            // Update our cached size metrics
            let size = ghostty_surface_size(surface)

            // Flush any deferred restore replay now that the surface has a real
            // terminal width, so the full-width notice box matches the window.
            // Only fires once (the pending state is cleared after printing).
            if let pending = pendingRestoreReplay, size.columns > 0 {
                pendingRestoreReplay = nil
                let cols = Int(size.columns)
                var output = pending.scrollback
                output += Self.restoreNotice(
                    savedAtSecs: pending.savedAtSecs,
                    lastCommand: pending.lastCommand,
                    resumeCommand: pending.resumeCommand,
                    isAutoResuming: pending.isAutoResuming,
                    columns: cols)
                output.withCString { ptr in
                    ghostty_surface_print(surface, ptr, UInt(output.utf8.count))
                }
            }

            DispatchQueue.main.async {
                // DispatchQueue required since this may be called by SwiftUI off
                // the main thread and Published changes need to be on the main
                // thread. This caused a crash on macOS <= 14.
                guard self.surfaceSize?.columns != size.columns ||
                        self.surfaceSize?.rows != size.rows ||
                        self.surfaceSize?.width_px != size.width_px ||
                        self.surfaceSize?.height_px != size.height_px ||
                        self.surfaceSize?.cell_width_px != size.cell_width_px ||
                        self.surfaceSize?.cell_height_px != size.cell_height_px
                else {
                    return
                }
                self.surfaceSize = size
            }
        }

        func setCursorShape(_ shape: ghostty_action_mouse_shape_e) {
            let nextStyle: CursorStyle
            switch shape {
            case GHOSTTY_MOUSE_SHAPE_DEFAULT:
                nextStyle = .default

            case GHOSTTY_MOUSE_SHAPE_TEXT:
                nextStyle = .horizontalText

            case GHOSTTY_MOUSE_SHAPE_GRAB:
                nextStyle = .grabIdle

            case GHOSTTY_MOUSE_SHAPE_GRABBING:
                nextStyle = .grabActive

            case GHOSTTY_MOUSE_SHAPE_POINTER:
                nextStyle = .link

            case GHOSTTY_MOUSE_SHAPE_W_RESIZE:
                nextStyle = .resizeLeft

            case GHOSTTY_MOUSE_SHAPE_E_RESIZE:
                nextStyle = .resizeRight

            case GHOSTTY_MOUSE_SHAPE_N_RESIZE:
                nextStyle = .resizeUp

            case GHOSTTY_MOUSE_SHAPE_S_RESIZE:
                nextStyle = .resizeDown

            case GHOSTTY_MOUSE_SHAPE_NS_RESIZE:
                nextStyle = .resizeUpDown

            case GHOSTTY_MOUSE_SHAPE_EW_RESIZE:
                nextStyle = .resizeLeftRight

            case GHOSTTY_MOUSE_SHAPE_VERTICAL_TEXT:
                nextStyle = .verticalText

            case GHOSTTY_MOUSE_SHAPE_CONTEXT_MENU:
                nextStyle = .contextMenu

            case GHOSTTY_MOUSE_SHAPE_CROSSHAIR:
                nextStyle = .crosshair

            case GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED:
                nextStyle = .operationNotAllowed

            default:
                // We ignore unknown shapes.
                return
            }

            corePointerStyle = nextStyle
            if !isHoveringAttachmentChip {
                pointerStyle = nextStyle
            }
        }

        func setCursorVisibility(_ visible: Bool) {
            cursorVisible = visible
            // Technically this action could be called anytime we want to
            // change the mouse visibility but at the time of writing this
            // mouse-hide-while-typing is the only use case so this is the
            // preferred method.
            NSCursor.setHiddenUntilMouseMoves(!visible)
        }

        // MARK: - Title

        /// Set the title by prompting the user.
        func promptTitle() {
            // Create an alert dialog
            let alert = NSAlert()
            alert.messageText = String(localized: "Change Terminal Title")
            alert.informativeText = String(localized: "Leave blank to restore the default.")
            alert.alertStyle = .informational

            // Add a text field to the alert
            let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 250, height: 24))
            textField.stringValue = title
            alert.accessoryView = textField

            // Add buttons
            alert.addButton(withTitle: String(localized: "OK"))
            alert.addButton(withTitle: String(localized: "Cancel"))

            // Make the text field the first responder so it gets focus
            alert.window.initialFirstResponder = textField

            let completionHandler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard let self else { return }

                // Check if the user clicked "OK"
                guard response == .alertFirstButtonReturn  else { return }

                // Get the input text
                let newTitle = textField.stringValue
                self.titleOverride = newTitle.isEmpty ? nil : newTitle
            }

            // We prefer to run our alert in a sheet modal if we have a window.
            if let window {
                alert.beginSheetModal(for: window, completionHandler: completionHandler)
            } else {
                // On macOS 26 RC, this codepath results in the "OK" button not being
                // visible. The above codepath should be taken most times but I'm just
                // noting this as something I noticed consistently.
                completionHandler(alert.runModal())
            }
        }

        /// An override title for the surface set by the user or via AppleScript.
        /// When set, this takes precedence over the title reported by pty.
        /// This computed property is placed here for code locality.
        var titleOverride: String? {
            get {
                titleFromTerminal != nil ? title : nil
            }

            set {
                if let newValue, !newValue.isEmpty {
                    // Set the title and prevent it from being changed automatically
                    if titleFromTerminal == nil {
                        // Only capture titleFromTerminal from pty, skip if it was set before by the user
                        titleFromTerminal = title
                    }
                    title = newValue
                    return
                }

                // Otherwise, set the title to be updated automatically
                // We also need to reload the config for the "title" property to be
                // used again by this surface, but only restore if an override was actually active.
                guard let prevTitle = titleFromTerminal else { return }
                titleFromTerminal = nil
                setTitle(prevTitle)
            }
        }

        func setTitle(_ title: String) {
            // This fixes an issue where very quick changes to the title could
            // cause an unpleasant flickering. We set a timer so that we can
            // coalesce rapid changes. The timer is short enough that it still
            // feels "instant".
            titleChangeTimer?.invalidate()
            titleChangeTimer = Timer.scheduledTimer(
                withTimeInterval: 0.075,
                repeats: false
            ) { [weak self] _ in
                // Set the title if it wasn't manually set.
                guard self?.titleFromTerminal == nil else {
                    self?.titleFromTerminal = title
                    return
                }
                self?.title = title
            }
        }

        // MARK: Local Events

        private func localEventHandler(_ event: NSEvent) -> NSEvent? {
            return switch event.type {
            case .keyUp:
                localEventKeyUp(event)

            case .leftMouseDown:
                localEventLeftMouseDown(event)

            default:
                event
            }
        }

        private func localEventLeftMouseDown(_ event: NSEvent) -> NSEvent? {
            let isOverlayPaletteVisible = (event.window?.windowController as? BaseTerminalController)?
                .isOverlayPaletteShowing == true || isBotMentionPickerVisible
            guard !isOverlayPaletteVisible else {
                // We don't want to process events that
                // are supposed to be handled by CommandPaletteView or TerminalBotMentionPickerView
                return event
            }

            // We only want to process events that are on this window.
            guard let window,
                  event.window != nil,
                  window == event.window else { return event }

            // The clicked location in this window should be this view.
            guard
                let location = window.contentView?.convert(event.locationInWindow, from: nil)
            else {
                return event
            }
            // We should use window to perform hitTest here,
            // because there could be some other overlays on top, like search bar
            guard window.contentView?.hitTest(location) == self else { return event }

            // We always assume that we're resetting our mouse suppression
            // unless we see the specific scenario below to set it.
            suppressNextLeftMouseUp = false

            // If we're already the first responder then no focus transfer is
            // happening, so the click should continue as normal.
            guard window.firstResponder !== self else {
                return event
            }

            // If our window/app is already focused, then this click is only
            // being used to transfer split focus. Consume it so it does not
            // get forwarded to the terminal as a mouse click.
            if NSApp.isActive && window.isKeyWindow {
                window.makeFirstResponder(self)
                suppressNextLeftMouseUp = true
                return nil
            }

            // Make ourselves the first responder
            window.makeFirstResponder(self)

            // We have to keep processing the event so that AppKit can properly
            // focus the window and dispatch events. If you return nil here then
            // nobody gets a windowDidBecomeKey event and so on.
            return event
        }

        private func localEventKeyUp(_ event: NSEvent) -> NSEvent? {
            // We only care about events with "command" because all others will
            // trigger the normal responder chain.
            if !event.modifierFlags.contains(.command) { return event }

            // Command keyUp events are never sent to the normal responder chain
            // so we send them here.
            guard focused else { return event }
            self.keyUp(with: event)
            return nil
        }

        // MARK: - Notifications

        @objc private func onUpdateRendererHealth(notification: SwiftUI.Notification) {
            guard let healthAny = notification.userInfo?["health"] else { return }
            guard let health = healthAny as? ghostty_action_renderer_health_e else { return }
            DispatchQueue.main.async { [weak self] in
                self?.healthy = health == GHOSTTY_RENDERER_HEALTH_HEALTHY
            }
        }

        @objc private func ghosttyDidContinueKeySequence(notification: SwiftUI.Notification) {
            guard let keyAny = notification.userInfo?[Ghostty.Notification.KeySequenceKey] else { return }
            guard let key = keyAny as? KeyboardShortcut else { return }
            DispatchQueue.main.async { [weak self] in
                self?.keySequence.append(key)
            }
        }

        @objc private func ghosttyDidEndKeySequence(notification: SwiftUI.Notification) {
            DispatchQueue.main.async { [weak self] in
                self?.keySequence = []
            }
        }

        @objc private func ghosttyDidChangeKeyTable(notification: SwiftUI.Notification) {
            guard let action = notification.userInfo?[Ghostty.Notification.KeyTableKey] as? Ghostty.Action.KeyTable else { return }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch action {
                case .activate(let name):
                    self.keyTables.append(name)
                case .deactivate:
                    _ = self.keyTables.popLast()
                case .deactivateAll:
                    self.keyTables.removeAll()
                }
            }
        }

        @objc private func ghosttyConfigDidChange(_ notification: SwiftUI.Notification) {
            // Get our managed configuration object out
            guard let config = notification.userInfo?[
                SwiftUI.Notification.Name.GhosttyConfigChangeKey
            ] as? Ghostty.Config else { return }

            // Update our derived config
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.derivedConfig = DerivedConfig(config)

                // If the cached OSC 11 background color disagrees with the new
                // config-derived background, drop it so window chrome follows
                // the new config (e.g., on light/dark theme auto-switch). The
                // cached value is restored next time the terminal emits a
                // color_change.
                if let cached = self.backgroundColor,
                   cached != self.derivedConfig.backgroundColor {
                    self.backgroundColor = nil
                }
            }
        }

        @objc private func ghosttyColorDidChange(_ notification: SwiftUI.Notification) {
            guard let change = notification.userInfo?[
                SwiftUI.Notification.Name.GhosttyColorChangeKey
            ] as? Ghostty.Action.ColorChange else { return }

            switch change.kind {
            case .background:
                DispatchQueue.main.async { [weak self] in
                    self?.backgroundColor = change.color
                }

            default:
                // We don't do anything for the other colors yet.
                break
            }
        }

        /// True when the user is actively viewing this surface in the active key
        /// window — either directly focused as a terminal or presented via a
        /// Visual Agent overlay covering this pane.
        var isActivelyViewedInKeyWindow: Bool {
            if focused { return true }
            guard NSApp.isActive, let window, window.isKeyWindow else { return false }
            if let controller = window.windowController as? BaseTerminalController {
                let isBotCovering = AdeckDaemonRailWorkspaceStore.shared.presentedConversationID(for: window) != nil
                    && AdeckDaemonRailWorkspaceStore.shared.isPresentingGraphicalOnly(for: window)
                if isBotCovering || controller.isTerminalCoveredByToolTab {
                    return false
                }
                return controller.isPaneShowingVisualAgent(id) || !isHiddenOrHasHiddenAncestor
            }
            return false
        }

        /// Clears all unseen per-tab status indicators (`bell`,
        /// `unseenAgentCompletion`, `AgentAttentionCenter`, and delivered user
        /// notifications) when the user selects or views this surface's tab.
        func clearUnseenAlertsForViewing() {
            if bell {
                bell = false
            }
            if unseenAgentCompletion {
                unseenAgentCompletion = false
            }
            if !notificationIdentifiers.isEmpty {
                UNUserNotificationCenter.current()
                    .removeDeliveredNotifications(
                        withIdentifiers: Array(notificationIdentifiers))
                self.notificationIdentifiers = []
            }
            Ghostty.AgentAttentionCenter.shared.clear(self.id)
        }

        @objc private func ghosttyBellDidRing(_ notification: SwiftUI.Notification) {
            // When this surface is hidden behind an actively viewed Visual Agent
            // overlay in the active key window, BellBorderOverlay isn't visible
            // and the user is already looking at the session — avoid stranding a
            // yellow bell dot on the selected tab.
            if !focused && isActivelyViewedInKeyWindow {
                return
            }
            // Bell state goes to true
            bell = true
        }

        /// Marks the surface's unseen agent-completion indicator (green dot)
        /// without replaying audio bell features (used when a terminal OSC
        /// completion notification arrives on a surface that isn't actively viewed).
        func markUnseenAgentCompletion() {
            guard !isActivelyViewedInKeyWindow else { return }
            unseenAgentCompletion = true
        }

        @objc private func windowDidChangeScreen(notification: SwiftUI.Notification) {
            guard let window = self.window else { return }
            guard let object = notification.object as? NSWindow, window == object else { return }
            guard let screen = window.screen else { return }
            guard let surface = self.surface else { return }

            // When the window changes screens, we need to update libghostty with the screen
            // ID. If vsync is enabled, this will be used with the CVDisplayLink to ensure
            // the proper refresh rate is going.
            ghostty_surface_set_display_id(surface, screen.displayID ?? 0)

            // We also just trigger a backing property change. Just in case the screen has
            // a different scaling factor, this ensures that we update our content scale.
            // Issue: https://github.com/ghostty-org/ghostty/issues/2731
            DispatchQueue.main.async { [weak self] in
                self?.viewDidChangeBackingProperties()
            }
        }

        // MARK: - NSView

        override func becomeFirstResponder() -> Bool {
            let result = super.becomeFirstResponder()
            if result {
                if window?.isKeyWindow == true {
                    let alreadyFocused = self.focused
                    focusDidChange(true)
                    // If we were already marked focused (e.g. a prior resign failed
                    // during Cmd+D), `focusDidChange` early-returns and skips the
                    // sidebar notification — so re-post it here so History rebinds
                    // to the pane the user actually clicked back into.
                    if alreadyFocused {
                        NotificationCenter.default.post(
                            name: .ghosttySurfaceDidBecomeFocused,
                            object: self)
                    }
                } else {
                    // When a non-key window assigns firstResponder (e.g. pre-key
                    // tab-switch restoration), avoid emitting a spurious
                    // `focusDidChange(true)` pulse that would clear unread
                    // notifications/badges before the window actually becomes key.
                    NotificationCenter.default.post(
                        name: .ghosttySurfaceDidBecomeFocused,
                        object: self)
                }
            }
            return result
        }

        override func resignFirstResponder() -> Bool {
            let result = super.resignFirstResponder()

            // We sometimes call this manually (see SplitView / moveFocus) as a
            // way to force us to yield our focus state. Always clear the flag
            // even when AppKit refuses the resign — otherwise the next
            // becomeFirstResponder is a no-op and sidebar focus stays stuck on
            // the sibling split.
            focusDidChange(false)

            return result
        }

        override func updateTrackingAreas() {
            // To update our tracking area we just recreate it all.
            trackingAreas.forEach { removeTrackingArea($0) }

            // This tracking area is across the entire frame to notify us of mouse movements.
            addTrackingArea(NSTrackingArea(
                rect: frame,
                options: [
                    .mouseEnteredAndExited,
                    .mouseMoved,

                    // Only send mouse events that happen in our visible (not obscured) rect
                    .inVisibleRect,

                    // We want active always because we want to still send mouse reports
                    // even if we're not focused or key.
                    .activeAlways,
                ],
                owner: self,
                userInfo: nil))
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()

            guard let window else { return }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contentsScale = window.backingScaleFactor
            CATransaction.commit()

            if let surface = self.surface {
                if let displayID = window.screen?.displayID {
                    ghostty_surface_set_display_id(surface, displayID)
                }
                if frame.size.width > 0 && frame.size.height > 0 {
                    let fbFrame = convertToBacking(frame)
                    let xScale = fbFrame.size.width / frame.size.width
                    let yScale = fbFrame.size.height / frame.size.height
                    ghostty_surface_set_content_scale(surface, xScale, yScale)
                }
            }

            // When a visible surface is reparented into a window (for example
            // across fast-path <-> embedded tool deck switches or cross-window
            // split moves), immediately recover any purged or missing IOSurface.
            if isWindowVisible && !isHiddenOrHasHiddenAncestor {
                ensureVisibleLayerAndRedraw()
            }
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()

            // The Core Animation compositing engine uses the layer's contentsScale property
            // to determine whether to scale its contents during compositing. When the window
            // moves between a high DPI display and a low DPI display, or the user modifies
            // the DPI scaling for a display in the system settings, this can result in the
            // layer being scaled inappropriately. Since we handle the adjustment of scale
            // and resolution ourselves below, we update the layer's contentsScale property
            // to match the window's backingScaleFactor, so as to ensure it is not scaled by
            // the compositor.
            //
            // Ref: High Resolution Guidelines for OS X
            // https://developer.apple.com/library/archive/documentation/GraphicsAnimation/Conceptual/HighResolutionOSX/CapturingScreenContents/CapturingScreenContents.html#//apple_ref/doc/uid/TP40012302-CH10-SW27
            if let window = window {
                CATransaction.begin()
                // Disable the implicit transition animation that Core Animation applies to
                // property changes. Otherwise it will apply a scale animation to the layer
                // contents which looks pretty janky.
                CATransaction.setDisableActions(true)
                layer?.contentsScale = window.backingScaleFactor
                CATransaction.commit()
            }

            guard let surface = self.surface else { return }

            // Detect our X/Y scale factor so we can update our surface. Guard
            // against zero frame dimensions during transient mount or reparent
            // passes so we never divide by zero (`0 / 0 = NaN`) and corrupt
            // libghostty's content scale in Release builds.
            let xScale: Double
            let yScale: Double
            if self.frame.size.width > 0 && self.frame.size.height > 0 {
                let fbFrame = self.convertToBacking(self.frame)
                xScale = fbFrame.size.width / self.frame.size.width
                yScale = fbFrame.size.height / self.frame.size.height
            } else {
                let fallback = window?.backingScaleFactor ?? 1.0
                xScale = fallback
                yScale = fallback
            }
            ghostty_surface_set_content_scale(surface, xScale, yScale)

            // When our scale factor changes, so does our fb size so we send that too
            if contentSize.width > 0 && contentSize.height > 0 {
                let scaledSize = self.convertToBacking(contentSize)
                if scaledSize.width > 0 && scaledSize.height > 0 {
                    setSurfaceSize(width: UInt32(scaledSize.width), height: UInt32(scaledSize.height))
                }
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard let surface = self.surface else { return }
            let location = convert(event.locationInWindow, from: nil)
            if event.clickCount == 1,
               Self.isAttachmentLinkModifierActive(event.modifierFlags),
               isAntigravitySurface() {
                pendingAttachmentClickDownPoint = location
            } else {
                pendingAttachmentClickDownPoint = nil
            }
            let tableClickCycle = event.clickCount >= 1 ? ((event.clickCount - 1) % 3) + 1 : 0
            if event.clickCount == 1 {
                pendingTableDragStartPoint = location
            } else {
                pendingTableDragStartPoint = nil
            }
            if tableClickCycle == 2 {
                if ghostty_surface_select_cell(
                    surface,
                    location.x,
                    frame.height - location.y
                ) {
                    FloatingBubbleCoordinator.shared.noteFeatureUsed(FloatingBubbleID.terminalTableCopy)
                    suppressNextLeftMouseUp = true
                    return
                }
            } else if tableClickCycle == 3 {
                if ghostty_surface_select_table(
                    surface,
                    location.x,
                    frame.height - location.y
                ) {
                    FloatingBubbleCoordinator.shared.noteFeatureUsed(FloatingBubbleID.terminalTableCopy)
                    suppressNextLeftMouseUp = true
                    return
                }
            }

            let mods = Ghostty.ghosttyMods(event.modifierFlags)
            ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, mods)
        }

        override func mouseUp(with event: NSEvent) {
            let downPoint = pendingAttachmentClickDownPoint
            pendingAttachmentClickDownPoint = nil
            let tableDragStart = pendingTableDragStartPoint
            pendingTableDragStartPoint = nil

            // If this mouse-up corresponds to a focus-only click transfer,
            // suppress it so we don't emit a release without a press.
            if suppressNextLeftMouseUp {
                suppressNextLeftMouseUp = false
                return
            }

            // Always reset our pressure when the mouse goes up
            prevPressureStage = 0

            // If we have an active surface, report the event
            guard let surface = self.surface else { return }
            let mods = Ghostty.ghosttyMods(event.modifierFlags)
            ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, mods)

            // Release pressure
            ghostty_surface_mouse_pressure(surface, 0, 0)

            // Open Antigravity attachment chips (`1 media attached` / `1 image(s)`)
            // only on a non-drag Command+click, matching Ghostty/cursor-agent links.
            let upPoint = convert(event.locationInWindow, from: nil)
            if let downPoint,
               event.clickCount == 1,
               Self.isAttachmentLinkModifierActive(event.modifierFlags) {
                let distance = hypot(upPoint.x - downPoint.x, upPoint.y - downPoint.y)
                if distance <= 4.0 {
                    _ = openAntigravityAttachmentIfHit(at: upPoint)
                }
            } else if let tableDragStart,
                      event.clickCount == 1,
                      hypot(upPoint.x - tableDragStart.x, upPoint.y - tableDragStart.y) > 6.0 {
                let topLeft = NSPoint(x: upPoint.x, y: frame.height - upPoint.y)
                if ghostty_surface_has_table(surface, topLeft.x, topLeft.y) {
                    FloatingBubbleCoordinator.shared.noteTerminalTableSelected(
                        in: self,
                        topLeftPoint: topLeft
                    )
                }
            }
            updateAttachmentHoverCursor(at: upPoint, modifierFlags: event.modifierFlags)
        }

        override func otherMouseDown(with event: NSEvent) {
            guard let surface = self.surface else { return }
            let mods = Ghostty.ghosttyMods(event.modifierFlags)
            let button = Ghostty.Input.MouseButton(fromNSEventButtonNumber: event.buttonNumber)
            ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, button.cMouseButton, mods)
        }

        override func otherMouseUp(with event: NSEvent) {
            guard let surface = self.surface else { return }
            let mods = Ghostty.ghosttyMods(event.modifierFlags)
            let button = Ghostty.Input.MouseButton(fromNSEventButtonNumber: event.buttonNumber)
            ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, button.cMouseButton, mods)
        }

        override func rightMouseDown(with event: NSEvent) {
            guard let surface = self.surface else { return super.rightMouseDown(with: event) }

            let mods = Ghostty.ghosttyMods(event.modifierFlags)
            if ghostty_surface_mouse_button(
                surface,
                GHOSTTY_MOUSE_PRESS,
                GHOSTTY_MOUSE_RIGHT,
                mods
            ) {
                // Consumed
                return
            }

            // Mouse event not consumed
            super.rightMouseDown(with: event)
        }

        override func rightMouseUp(with event: NSEvent) {
            guard let surface = self.surface else { return super.rightMouseUp(with: event) }

            let mods = Ghostty.ghosttyMods(event.modifierFlags)
            if ghostty_surface_mouse_button(
                surface,
                GHOSTTY_MOUSE_RELEASE,
                GHOSTTY_MOUSE_RIGHT,
                mods
            ) {
                // Handled
                return
            }

            // Mouse event not consumed
            super.rightMouseUp(with: event)
        }

        override func mouseEntered(with event: NSEvent) {
            mouseOverSurface = true
            super.mouseEntered(with: event)

            let pos = self.convert(event.locationInWindow, from: nil)
            mouseLocationInSurface = pos

            guard let surfaceModel else { return }

            // On mouse enter we need to reset our cursor position. This is
            // super important because we set it to -1/-1 on mouseExit and
            // lots of mouse logic (i.e. whether to send mouse reports) depend
            // on the position being in the viewport if it is.
            let mouseEvent = Ghostty.Input.MousePosEvent(
                x: pos.x,
                y: frame.height - pos.y,
                mods: .init(nsFlags: event.modifierFlags)
            )
            surfaceModel.sendMousePos(mouseEvent)
            updateAttachmentHoverCursor(at: pos, modifierFlags: event.modifierFlags)
        }

        override func mouseExited(with event: NSEvent) {
            mouseOverSurface = false
            mouseLocationInSurface = nil
            clearAttachmentHoverState()
            guard let surfaceModel else { return }

            // If the mouse is being dragged then we don't have to emit
            // this because we get mouse drag events even if we've already
            // exited the viewport (i.e. mouseDragged)
            if NSEvent.pressedMouseButtons != 0 {
                return
            }

            // Negative values indicate cursor has left the viewport
            let mouseEvent = Ghostty.Input.MousePosEvent(
                x: -1,
                y: -1,
                mods: .init(nsFlags: event.modifierFlags)
            )
            surfaceModel.sendMousePos(mouseEvent)
        }

        override func mouseMoved(with event: NSEvent) {
            let pos = self.convert(event.locationInWindow, from: nil)
            mouseLocationInSurface = pos

            guard let surfaceModel else { return }

            // Convert window position to view position. Note (0, 0) is bottom left.
            let mouseEvent = Ghostty.Input.MousePosEvent(
                x: pos.x,
                y: frame.height - pos.y,
                mods: .init(nsFlags: event.modifierFlags)
            )
            surfaceModel.sendMousePos(mouseEvent)
            updateAttachmentHoverCursor(at: pos, modifierFlags: event.modifierFlags)

            // Handle focus-follows-mouse
            if let window,
               let controller = window.windowController as? BaseTerminalController,
               !controller.isOverlayPaletteShowing,
               window.isKeyWindow &&
                    !self.focused &&
                    controller.focusFollowsMouse {
                Ghostty.moveFocus(to: self)
            }
        }

        override func mouseDragged(with event: NSEvent) {
            self.mouseMoved(with: event)
        }

        override func rightMouseDragged(with event: NSEvent) {
            self.mouseMoved(with: event)
        }

        override func otherMouseDragged(with event: NSEvent) {
            self.mouseMoved(with: event)
        }

        override func scrollWheel(with event: NSEvent) {
            guard let surfaceModel else { return }

            var x = event.scrollingDeltaX
            var y = event.scrollingDeltaY
            let precision = event.hasPreciseScrollingDeltas

            if precision {
                // We do a 2x speed multiplier. This is subjective, it "feels" better to me.
                x *= 2
                y *= 2

                // TODO(mitchellh): do we have to scale the x/y here by window scale factor?
            }

            let scrollEvent = Ghostty.Input.MouseScrollEvent(
                x: x,
                y: y,
                mods: .init(precision: precision, momentum: .init(event.momentumPhase))
            )
            surfaceModel.sendMouseScroll(scrollEvent)
            clearAttachmentHoverState()
        }

        override func pressureChange(with event: NSEvent) {
            guard let surface = self.surface else { return }

            // Notify Ghostty first. We do this because this will let Ghostty handle
            // state setup that we'll need for later pressure handling (such as
            // QuickLook)
            ghostty_surface_mouse_pressure(surface, UInt32(event.stage), Double(event.pressure))

            // Pressure stage 2 is force click. We only want to execute this on the
            // initial transition to stage 2, and not for any repeated events.
            guard self.prevPressureStage < 2 else { return }
            prevPressureStage = event.stage
            guard event.stage == 2 else { return }

            // If the user has force click enabled then we do a quick look. There
            // is no public API for this as far as I can tell.
            guard UserDefaults.ghostty.bool(forKey: "com.apple.trackpad.forceClick") else { return }
            quickLook(with: event)
        }

        override func keyDown(with event: NSEvent) {
            if !event.modifierFlags.contains(.command) {
                autoResumeScheduler?.cancelForUserInput()
            }
            // While an SSH remote image upload is in flight:
            // - Esc cancels the upload cleanly without pasting.
            // - Bare Return is briefly queued so hitting Enter right after Cmd+V
            //   submits after the remote path arrives (avoiding Orca #41502).
            if remoteImageUploadTask != nil, markedText.length == 0 {
                let cleanMods = event.modifierFlags.intersection([.command, .control, .option, .shift])
                if cleanMods.isEmpty, event.keyCode == 53 {
                    cancelRemoteImageUpload(useLocalPath: false)
                    return
                }
                if cleanMods.isEmpty, event.keyCode == 36 || event.keyCode == 76 {
                    queueEnterForPendingRemoteImageUpload()
                    return
                }
            }
            if isPasteKeyChord(event) {
                if resumeQuickRecall.isStagedInPrompt {
                    disarmRestoredResumeQuickRecall()
                }
                if handleRemoteSSHImagePasteIfNeeded(from: .general) {
                    return
                }
                applyBotMentionHintAction(atMentionTracker.notePastedText(
                    NSPasteboard.general.string(forType: .string) ?? "pasted"
                ))
                TerminalStagedImageStore.shared.recordClipboardIfImage(forSurface: self.id)
            }
            if handleRestoredResumeQuickRecallKeyDown(event) {
                return
            }
            guard let surface = self.surface else {
                self.interpretKeyEvents([event])
                return
            }

            // On any keyDown event we unset our bell and unseen-completion state
            bell = false
            unseenAgentCompletion = false

            // Detect interactive Ctrl+C or bare Esc so stuck agent spinners
            // (CLIs that omit Stop on cancel) converge cleanly after quiet window.
            let cleanMods = event.modifierFlags.intersection([.control, .option, .command, .shift])
            if markedText.length == 0 {
                if cleanMods == .control,
                   event.charactersIgnoringModifiers?.lowercased() == "c" {
                    applyBotMentionHintAction(atMentionTracker.noteControlKey(.lineReset))
                    AdeckHUDManager.shared.noteSurfaceInterruptKey(
                        surfaceId: self.id.uuidString,
                        kind: .ctrlC,
                        isAtIdlePrompt: { [weak self] in
                            self?.surfaceModel?.isAtEmptyPrompt == true
                        }
                    )
                } else if cleanMods.isEmpty, event.keyCode == 53 {
                    applyBotMentionHintAction(atMentionTracker.noteControlKey(.escape))
                    AdeckHUDManager.shared.noteSurfaceInterruptKey(
                        surfaceId: self.id.uuidString,
                        kind: .escape,
                        isAtIdlePrompt: { [weak self] in
                            self?.surfaceModel?.isAtEmptyPrompt == true
                        }
                    )
                } else if cleanMods.isEmpty, event.keyCode == 51 {
                    applyBotMentionHintAction(atMentionTracker.noteControlKey(.backspace))
                } else if (cleanMods.isEmpty || cleanMods == .shift),
                          event.keyCode == 36 || event.keyCode == 76 {
                    applyBotMentionHintAction(atMentionTracker.noteControlKey(.enter))
                } else if cleanMods.isEmpty, event.keyCode == 48 {
                    applyBotMentionHintAction(atMentionTracker.noteControlKey(.tab))
                } else if cleanMods == .control,
                          let ch = event.charactersIgnoringModifiers?.lowercased(),
                          ch == "u" || ch == "w" || ch == "d" {
                    applyBotMentionHintAction(atMentionTracker.noteControlKey(.lineReset))
                } else if cleanMods.isEmpty,
                          event.keyCode == 123 || event.keyCode == 124 ||
                          event.keyCode == 125 || event.keyCode == 126 ||
                          event.keyCode == 115 || event.keyCode == 119 ||
                          event.keyCode == 116 || event.keyCode == 121 {
                    applyBotMentionHintAction(atMentionTracker.noteControlKey(.navigation))
                }
            }

            // We need to translate the mods (maybe) to handle configs such as option-as-alt
            let translationModsGhostty = Ghostty.eventModifierFlags(
                mods: ghostty_surface_key_translation_mods(
                    surface,
                    Ghostty.ghosttyMods(event.modifierFlags)
                )
            )

            // There are hidden bits set in our event that matter for certain dead keys
            // so we can't use translationModsGhostty directly. Instead, we just check
            // for exact states and set them.
            var translationMods = event.modifierFlags
            for flag in [NSEvent.ModifierFlags.shift, .control, .option, .command] {
                if translationModsGhostty.contains(flag) {
                    translationMods.insert(flag)
                } else {
                    translationMods.remove(flag)
                }
            }

            // If the translation modifiers are not equal to our original modifiers
            // then we need to construct a new NSEvent. If they are equal we reuse the
            // old one. IMPORTANT: we MUST reuse the old event if they're equal because
            // this keeps things like Korean input working. There must be some object
            // equality happening in AppKit somewhere because this is required.
            let translationEvent: NSEvent
            if translationMods == event.modifierFlags {
                translationEvent = event
            } else {
                translationEvent = NSEvent.keyEvent(
                    with: event.type,
                    location: event.locationInWindow,
                    modifierFlags: translationMods,
                    timestamp: event.timestamp,
                    windowNumber: event.windowNumber,
                    context: nil,
                    characters: event.characters(byApplyingModifiers: translationMods) ?? "",
                    charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                    isARepeat: event.isARepeat,
                    keyCode: event.keyCode
                ) ?? event
            }

            let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS

            // By setting this to non-nil, we note that we're in a keyDown event. From here,
            // we call interpretKeyEvents so that we can handle complex input such as Korean
            // language.
            keyTextAccumulator = []
            defer { keyTextAccumulator = nil }

            // We need to know what the length of marked text was before this event to
            // know if these events cleared it.
            let markedTextBefore = markedText.length > 0

            // We need to know the keyboard layout before below because some keyboard
            // input events will change our keyboard layout and we don't want those
            // going to the terminal.
            let keyboardIdBefore: String? = if !markedTextBefore {
                KeyboardLayout.id
            } else {
                nil
            }

            // If we are in a keyDown then we don't need to redispatch a command-modded
            // key event (see docs for this field) so reset this to nil because
            // `interpretKeyEvents` may dispatch it.
            self.lastPerformKeyEvent = nil

            self.interpretKeyEvents([translationEvent])

            // If our keyboard changed from this we just assume an input method
            // grabbed it and do nothing.
            if !markedTextBefore && keyboardIdBefore != KeyboardLayout.id {
                return
            }

            // If we have marked text, we're in a preedit state. The order we
            // do this and the key event callbacks below doesn't matter since
            // we control the preedit state only through the preedit API.
            syncPreedit(clearIfNeeded: markedTextBefore)

            // We're composing if we have preedit (the obvious case). But we're also
            // composing if we don't have preedit and we had marked text before,
            // because this input probably just reset the preedit state. It shouldn't
            // be encoded. Example: Japanese begin composing, then press backspace
            // or ctrl+h. This should only cancel the composing state but not
            // actually delete the prior input characters (prior to the composing).
            let composing = markedText.length > 0 || markedTextBefore

            // The input method may commit all or part of the preedit text via
            // insertText while handling a key that should not itself be
            // encoded. Send that committed text separately, then only replay
            // keys that should still affect the terminal after committing.
            if markedTextBefore,
               let list = keyTextAccumulator,
               list.count > 0 {
                for text in list {
                    if Ghostty.SurfaceView.shouldSuppressComposingControlInput(
                        text,
                        composing: composing
                    ) {
                        continue
                    }

                    _ = committedTextAction(action, text: text)
                }

                if shouldReplayCommittedPreeditKey(translationEvent) {
                    _ = keyAction(
                        action,
                        event: event,
                        translationEvent: translationEvent,
                        composing: false
                    )
                }
                return
            }

            if let list = keyTextAccumulator, list.count > 0 {
                // Accumulated text from interpretKeyEvents (committed by the IME).
                for text in list {
                    // Drop bare control characters the IME accumulated while
                    // composing so they don't leak through to the terminal.
                    if Ghostty.SurfaceView.shouldSuppressComposingControlInput(
                        text,
                        composing: composing
                    ) {
                        continue
                    }

                    // We've composed a character; send it down. keyAction's
                    // default composing=false applies because this is the
                    // committed result of a composition, not in-progress preedit.
                    _ = keyAction(
                        action,
                        event: event,
                        translationEvent: translationEvent,
                        text: text
                    )
                }
            } else {
                // Raw control characters (e.g. ctrl+h) arriving during
                // composition belong to the IME, not the terminal.
                if Ghostty.SurfaceView.shouldSuppressComposingControlInput(
                    event.characters,
                    composing: composing
                ) {
                    return
                }

                // We have no accumulated text so this is a normal key event.
                _ = keyAction(
                    action,
                    event: event,
                    translationEvent: translationEvent,
                    text: translationEvent.ghosttyCharacters,
                    composing: composing
                )
            }
        }

        override func keyUp(with event: NSEvent) {
            _ = keyAction(GHOSTTY_ACTION_RELEASE, event: event)
        }

        /// Records the timestamp of the last event to performKeyEquivalent that we need to save.
        /// We currently save all commands with command or control set.
        ///
        /// For command+key inputs, the AppKit input stack calls performKeyEquivalent to give us a chance
        /// to handle them first. If we return "false" then it goes through the standard AppKit responder chain.
        /// For an NSTextInputClient, that may redirect some commands _before_ our keyDown gets called.
        /// Concretely: Command+Period will do: performKeyEquivalent, doCommand ("cancel:"). In doCommand,
        /// we need to know that we actually want to handle that in keyDown, so we send it back through the
        /// event dispatch system and use this timestamp as an identity to know to actually send it to keyDown.
        ///
        /// Why not send it to keyDown always? Because if the user rebinds a command to something we
        /// actually handle then we do want the standard response chain to handle the key input. Unfortunately,
        /// we can't know what a command is bound to at a system level until we let it flow through the system.
        /// That's the crux of the problem.
        ///
        /// So, we have to send it back through if we didn't handle it.
        ///
        /// The next part of the problem is comparing NSEvent identity seems pretty nasty. I couldn't
        /// find a good way to do it. I originally stored a weak ref and did identity comparison but that
        /// doesn't work and for reasons I couldn't figure out the value gets mangled (fields don't match
        /// before/after the assignment). I suspect it has something to do with the fact an NSEvent is wrapping
        /// a lower level event pointer and its just not surviving the Swift runtime somehow. I don't know.
        ///
        /// The best thing I could find was to store the event timestamp which has decent granularity
        /// and compare that. To further complicate things, some events are synthetic and have a zero
        /// timestamp so we have to protect against that. Fun!
        var lastPerformKeyEvent: TimeInterval?

        /// Special case handling for some control keys
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            // We only care about key down events. It might not even be possible
            // to receive any other event type here.
            guard event.type == .keyDown else { return false }

            // Only process events if we're focused. Some key events like C-/ macOS
            // appears to send to the first view in the hierarchy rather than the
            // the first responder (I don't know why). This prevents us from handling it.
            // Besides C-/, its important we don't process key equivalents if unfocused
            // because there are other event listeners for that (i.e. AppDelegate's
            // local event handler).
            if !focused {
                return false
            }

            // Get information about if this is a binding.
            let bindingFlags = surfaceModel.flatMap { surface in
                var ghosttyEvent = event.ghosttyKeyEvent(GHOSTTY_ACTION_PRESS)
                return (event.characters ?? "").withCString { ptr in
                    ghosttyEvent.text = ptr
                    return surface.keyIsBinding(ghosttyEvent)
                }
            }

            // If this is a binding then we want to perform it.
            if let bindingFlags {
                // Attempt to trigger a menu item for this key binding. We only do this if:
                //   - We're not in a key sequence or table (those are separate bindings)
                //   - The binding is NOT `all` (menu uses FirstResponder chain)
                //   - The binding is NOT `performable` (menu will always consume)
                //   - The binding is `consumed` (unconsumed bindings should pass through
                //     to the terminal, so we must not intercept them for the menu)
                if keySequence.isEmpty,
                   keyTables.isEmpty,
                   bindingFlags.isDisjoint(with: [.all, .performable]),
                   bindingFlags.contains(.consumed) {
                    if let appDelegate = NSApp.delegate as? AppDelegate,
                       appDelegate.performGhosttyBindingMenuKeyEquivalent(with: event) {
                        return true
                    }
                }

                self.keyDown(with: event)
                return true
            }

            if TerminalBotMentionShortcut.matches(event),
               ExperimentalFeaturesSettings.shared.adeckDaemonEnabled {
                toggleBotMentionPicker()
                return true
            }

            let equivalent: String
            switch event.charactersIgnoringModifiers {
            case "\r":
                // Pass C-<return> through verbatim
                // (prevent the default context menu equivalent)
                if !event.modifierFlags.contains(.control) {
                    return false
                }

                equivalent = "\r"

            case "/":
                // Treat C-/ as C-_. We do this because C-/ makes macOS make a beep
                // sound and we don't like the beep sound.
                if !event.modifierFlags.contains(.control) ||
                    !event.modifierFlags.isDisjoint(with: [.shift, .command, .option]) {
                    return false
                }

                equivalent = "_"

            default:
                // It looks like some part of AppKit sometimes generates synthetic NSEvents
                // with a zero timestamp. We never process these at this point. Concretely,
                // this happens for me when pressing Cmd+period with default bindings. This
                // binds to "cancel" which goes through AppKit to produce a synthetic "escape".
                //
                // Question: should we be ignoring all synthetic events? Should we be finding
                // synthetic escape and ignoring it? I feel like Cmd+period could map to a
                // escape binding by accident, but it hasn't happened yet...
                if event.timestamp == 0 {
                    return false
                }

                // All of this logic here re: lastCommandEvent is to workaround some
                // nasty behavior. See the docs for lastCommandEvent for more info.

                // Ignore all other non-command events. This lets the event continue
                // through the AppKit event systems.
                if !event.modifierFlags.contains(.command) &&
                    !event.modifierFlags.contains(.control) {
                    // Reset since we got a non-command event.
                    lastPerformKeyEvent = nil
                    return false
                }

                // If we have a prior command binding and the timestamp matches exactly
                // then we pass it through to keyDown for encoding.
                if let lastPerformKeyEvent {
                    self.lastPerformKeyEvent = nil
                    if lastPerformKeyEvent == event.timestamp {
                        equivalent = event.characters ?? ""
                        break
                    }
                }

                lastPerformKeyEvent = event.timestamp
                return false
            }

            let finalEvent = NSEvent.keyEvent(
                with: .keyDown,
                location: event.locationInWindow,
                modifierFlags: event.modifierFlags,
                timestamp: event.timestamp,
                windowNumber: event.windowNumber,
                context: nil,
                characters: equivalent,
                charactersIgnoringModifiers: equivalent,
                isARepeat: event.isARepeat,
                keyCode: event.keyCode
            )

            self.keyDown(with: finalEvent!)
            return true
        }

        override func flagsChanged(with event: NSEvent) {
            let mod: UInt32
            switch event.keyCode {
            case 0x39: mod = GHOSTTY_MODS_CAPS.rawValue
            case 0x38, 0x3C: mod = GHOSTTY_MODS_SHIFT.rawValue
            case 0x3B, 0x3E: mod = GHOSTTY_MODS_CTRL.rawValue
            case 0x3A, 0x3D: mod = GHOSTTY_MODS_ALT.rawValue
            case 0x37, 0x36: mod = GHOSTTY_MODS_SUPER.rawValue
            default:
                updateAttachmentHoverForCurrentMouse(modifierFlags: event.modifierFlags)
                return
            }

            // If we're in the middle of a preedit, don't do anything with mods.
            if hasMarkedText() {
                clearAttachmentHoverState()
                return
            }

            // The keyAction function will do this AGAIN below which sucks to repeat
            // but this is super cheap and flagsChanged isn't that common.
            let mods = Ghostty.ghosttyMods(event.modifierFlags)

            // If the key that pressed this is active, its a press, else release.
            var action = GHOSTTY_ACTION_RELEASE
            if mods.rawValue & mod != 0 {
                // If the key is pressed, its slightly more complicated, because we
                // want to check if the pressed modifier is the correct side. If the
                // correct side is pressed then its a press event otherwise its a release
                // event with the opposite modifier still held.
                let sidePressed: Bool
                switch event.keyCode {
                case 0x3C:
                    sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICERSHIFTKEYMASK) != 0
                case 0x3E:
                    sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICERCTLKEYMASK) != 0
                case 0x3D:
                    sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICERALTKEYMASK) != 0
                case 0x36:
                    sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICERCMDKEYMASK) != 0
                default:
                    sidePressed = true
                }

                if sidePressed {
                    action = GHOSTTY_ACTION_PRESS
                }
            }

            _ = keyAction(action, event: event)
            updateAttachmentHoverForCurrentMouse(modifierFlags: event.modifierFlags)
        }

        private func keyAction(
            _ action: ghostty_input_action_e,
            event: NSEvent,
            translationEvent: NSEvent? = nil,
            text: String? = nil,
            composing: Bool = false
        ) -> Bool {
            guard let surface = self.surface else { return false }

            var key_ev = event.ghosttyKeyEvent(action, translationMods: translationEvent?.modifierFlags)
            key_ev.composing = composing

            if let text = text?.keyEventText {
                if (action == GHOSTTY_ACTION_PRESS || action == GHOSTTY_ACTION_REPEAT),
                   !composing,
                   event.modifierFlags.isDisjoint(with: [.command, .control]) {
                    noteTerminalCommittedTextForBotMention(text)
                }
                return text.withCString { ptr in
                    key_ev.text = ptr
                    return ghostty_surface_key(surface, key_ev)
                }
            } else {
                return ghostty_surface_key(surface, key_ev)
            }
        }

        private func shouldReplayCommittedPreeditKey(_ event: NSEvent) -> Bool {
            guard let key = Ghostty.Input.Key(keyCode: event.keyCode) else { return false }
            switch key {
            case .arrowDown, .arrowRight, .arrowUp:
                return true
            case .arrowLeft:
                // Don't replay plain left-arrow because AppKit already leaves
                // the caret in place after Korean IMEs commit preedit text.
                return !event.modifierFlags.isDisjoint(with: [.shift, .control, .option, .command])
            default:
                return false
            }
        }

        private func committedTextAction(
            _ action: ghostty_input_action_e,
            text: String
        ) -> Bool {
            guard let surface = self.surface else { return false }

            if action == GHOSTTY_ACTION_PRESS || action == GHOSTTY_ACTION_REPEAT {
                noteTerminalCommittedTextForBotMention(text)
            }

            var key_ev = ghostty_input_key_s()
            key_ev.action = action
            key_ev.keycode = 0
            key_ev.text = nil
            key_ev.composing = false
            key_ev.mods = GHOSTTY_MODS_NONE
            key_ev.consumed_mods = GHOSTTY_MODS_NONE
            key_ev.unshifted_codepoint = 0

            return text.withCString { ptr in
                key_ev.text = ptr
                return ghostty_surface_key(surface, key_ev)
            }
        }

        override func quickLook(with event: NSEvent) {
            guard let surface = self.surface else { return super.quickLook(with: event) }

            // Grab the text under the cursor
            var text = ghostty_text_s()
            guard ghostty_surface_quicklook_word(surface, &text) else { return super.quickLook(with: event) }
            defer { ghostty_surface_free_text(surface, &text) }
            guard text.text_len > 0  else { return super.quickLook(with: event) }

            // If we can get a font then we use the font. This should always work
            // since we always have a primary font. The only scenario this doesn't
            // work is if someone is using a non-CoreText build which would be
            // unofficial.
            var attributes: [ NSAttributedString.Key: Any ] = [:]
            if let fontRaw = ghostty_surface_quicklook_font(surface) {
                // Memory management here is wonky: ghostty_surface_quicklook_font
                // will create a copy of a CTFont, Swift will auto-retain the
                // unretained value passed into the dict, so we release the original.
                let font = Unmanaged<CTFont>.fromOpaque(fontRaw)
                attributes[.font] = font.takeUnretainedValue()
                font.release()
            }

            // Ghostty coordinate system is top-left, convert to bottom-left for AppKit
            let pt = NSPoint(x: text.tl_px_x, y: frame.size.height - text.tl_px_y)
            let str = NSAttributedString.init(string: String(cString: text.text), attributes: attributes)
            self.showDefinition(for: str, at: pt)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            // We only support right-click menus
            switch event.type {
            case .rightMouseDown:
                // Good
                break

            case .leftMouseDown:
                if !event.modifierFlags.contains(.control) {
                    return nil
                }

                // In this case, AppKit calls menu BEFORE calling any mouse events.
                // If mouse capturing is enabled then we never show the context menu
                // so that we can handle ctrl+left-click in the terminal app.
                guard let surfaceModel else { return nil }
                if surfaceModel.mouseCaptured {
                    return nil
                }

                // If we return a non-nil menu then mouse events will never be
                // processed by the core, so we need to manually send a right
                // mouse down event.
                //
                // Note this never sounds a right mouse up event but that's the
                // same as normal right-click with capturing disabled from AppKit.
                surfaceModel.sendMouseButton(.init(
                    action: .press,
                    button: .right,
                    mods: .init(nsFlags: event.modifierFlags)))

            default:
                return nil
            }

            let menu = NSMenu()

            // We just use a floating var so we can easily setup metadata on each item
            // in a row without storing it all.
            var item: NSMenuItem

            // If we have a selection, add copy
            if let text = self.accessibilitySelectedText(), text.count > 0 {
                menu.addItem(withTitle: String(localized: "Copy"), action: #selector(copy(_:)), keyEquivalent: "")
            }
            menu.addItem(withTitle: String(localized: "Paste"), action: #selector(paste(_:)), keyEquivalent: "")
            menu.addItem(withTitle: String(localized: "Select All"), action: #selector(selectAll(_:)), keyEquivalent: "")
            item = menu.addItem(withTitle: String(localized: "Find…"), action: #selector(find(_:)), keyEquivalent: "")
            item.setImageIfDesired(systemSymbolName: "magnifyingglass")

            // If the user right-clicked inside a terminal table (bordered or AGY-style
            // borderless Markdown table), offer direct cell/table copy and selection actions.
            if let surface = self.surface {
                let location = convert(event.locationInWindow, from: nil)
                let topLeftPoint = NSPoint(x: location.x, y: frame.height - location.y)
                if ghostty_surface_has_table(surface, topLeftPoint.x, topLeftPoint.y) {
                    let pointBox = NSValue(point: topLeftPoint)
                    menu.addItem(.separator())

                    var probeCell = ghostty_text_s()
                    if ghostty_surface_read_cell(surface, topLeftPoint.x, topLeftPoint.y, &probeCell) {
                        let hasCellText = probeCell.text_len > 0
                        ghostty_surface_free_text(surface, &probeCell)
                        if hasCellText {
                            item = menu.addItem(
                                withTitle: String(localized: "Copy Table Cell"),
                                action: #selector(copyTableCellFromMenu(_:)),
                                keyEquivalent: ""
                            )
                            item.representedObject = pointBox
                            item.setImageIfDesired(systemSymbolName: "doc.on.doc")
                        }
                    }

                    item = menu.addItem(
                        withTitle: String(localized: "Copy Table as Markdown"),
                        action: #selector(copyTableAsMarkdownFromMenu(_:)),
                        keyEquivalent: ""
                    )
                    item.representedObject = pointBox
                    item.setImageIfDesired(systemSymbolName: "tablecells")

                    item = menu.addItem(
                        withTitle: String(localized: "Copy Table as TSV"),
                        action: #selector(copyTableAsTSVFromMenu(_:)),
                        keyEquivalent: ""
                    )
                    item.representedObject = pointBox
                    item.setImageIfDesired(systemSymbolName: "list.bullet.rectangle")

                    item = menu.addItem(
                        withTitle: String(localized: "Select Table"),
                        action: #selector(selectTableFromMenu(_:)),
                        keyEquivalent: ""
                    )
                    item.representedObject = pointBox
                    item.setImageIfDesired(systemSymbolName: "rectangle.dashed")
                }
            }

            if let pwd = self.effectivePwd, !pwd.isEmpty {
                menu.addItem(.separator())
                item = menu.addItem(
                    withTitle: String(localized: "Copy Working Directory"),
                    action: #selector(copyWorkingDirectoryFromMenu(_:)),
                    keyEquivalent: ""
                )
                item.setImageIfDesired(systemSymbolName: "doc.on.doc")
                if FileManager.default.fileExists(atPath: pwd) {
                    item = menu.addItem(
                        withTitle: String(localized: "Reveal Directory in Finder"),
                        action: #selector(revealWorkingDirectoryInFinderFromMenu(_:)),
                        keyEquivalent: ""
                    )
                    item.setImageIfDesired(systemSymbolName: "folder")
                }
            }

            menu.addItem(.separator())
            item = menu.addItem(withTitle: String(localized: "Split Right"), action: #selector(splitRight(_:)), keyEquivalent: "")
            item.setImageIfDesired(systemSymbolName: "rectangle.righthalf.inset.filled")
            item = menu.addItem(withTitle: String(localized: "Split Left"), action: #selector(splitLeft(_:)), keyEquivalent: "")
            item.setImageIfDesired(systemSymbolName: "rectangle.leadinghalf.inset.filled")
            item = menu.addItem(withTitle: String(localized: "Split Down"), action: #selector(splitDown(_:)), keyEquivalent: "")
            item.setImageIfDesired(systemSymbolName: "rectangle.bottomhalf.inset.filled")
            item = menu.addItem(withTitle: String(localized: "Split Up"), action: #selector(splitUp(_:)), keyEquivalent: "")
            item.setImageIfDesired(systemSymbolName: "rectangle.tophalf.inset.filled")
            menu.addItem(.separator())
            item = menu.addItem(withTitle: String(localized: "Close Split"), action: #selector(closeSurface(_:)), keyEquivalent: "")
            item.setImageIfDesired(systemSymbolName: "xmark.rectangle")

            menu.addItem(.separator())
            item = menu.addItem(withTitle: String(localized: "Clear Screen"), action: #selector(clearScreenFromMenu(_:)), keyEquivalent: "")
            item.setImageIfDesired(systemSymbolName: "trash")
            item = menu.addItem(withTitle: String(localized: "Reset Terminal"), action: #selector(resetTerminal(_:)), keyEquivalent: "")
            item.setImageIfDesired(systemSymbolName: "arrow.trianglehead.2.clockwise")
            item = menu.addItem(withTitle: String(localized: "Toggle Terminal Inspector"), action: #selector(toggleTerminalInspector(_:)), keyEquivalent: "")
            item.setImageIfDesired(systemSymbolName: "scope")
            item = menu.addItem(withTitle: String(localized: "Terminal Read-only"), action: #selector(toggleReadonly(_:)), keyEquivalent: "")
            item.setImageIfDesired(systemSymbolName: "eye.fill")
            item.state = readonly ? .on : .off
            menu.addItem(.separator())
            item = menu.addItem(withTitle: String(localized: "Rename Tab…"), action: #selector(BaseTerminalController.changeTabTitle(_:)), keyEquivalent: "")
            item.setImageIfDesired(systemSymbolName: "pencil.line")
            item = menu.addItem(withTitle: String(localized: "Change Terminal Title…"), action: #selector(changeTitle(_:)), keyEquivalent: "")

            return menu
        }

        @objc private func copyTableCellFromMenu(_ sender: NSMenuItem) {
            guard let surface = self.surface,
                  let pt = (sender.representedObject as? NSValue)?.pointValue else { return }
            var text = ghostty_text_s()
            guard ghostty_surface_read_cell(surface, pt.x, pt.y, &text) else { return }
            defer { ghostty_surface_free_text(surface, &text) }
            guard text.text_len > 0, let ptr = text.text else { return }
            let value = String(cString: ptr)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        }

        @objc private func copyTableAsMarkdownFromMenu(_ sender: NSMenuItem) {
            copyTableFromMenu(sender, format: GHOSTTY_TABLE_FORMAT_MARKDOWN)
        }

        @objc private func copyTableAsTSVFromMenu(_ sender: NSMenuItem) {
            copyTableFromMenu(sender, format: GHOSTTY_TABLE_FORMAT_TSV)
        }

        private func copyTableFromMenu(_ sender: NSMenuItem, format: ghostty_table_format_e) {
            guard let surface = self.surface,
                  let pt = (sender.representedObject as? NSValue)?.pointValue else { return }
            var text = ghostty_text_s()
            guard ghostty_surface_read_table(surface, pt.x, pt.y, format, &text) else { return }
            defer { ghostty_surface_free_text(surface, &text) }
            guard text.text_len > 0, let ptr = text.text else { return }
            let value = String(cString: ptr)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            FloatingBubbleCoordinator.shared.noteFeatureUsed(FloatingBubbleID.terminalTableCopy)
        }

        @discardableResult
        func copyTableAsMarkdown(atTopLeftPoint pt: NSPoint) -> Bool {
            guard let surface = self.surface else { return false }
            _ = ghostty_surface_select_table(surface, pt.x, pt.y)
            var text = ghostty_text_s()
            guard ghostty_surface_read_table(surface, pt.x, pt.y, GHOSTTY_TABLE_FORMAT_MARKDOWN, &text) else {
                return false
            }
            defer { ghostty_surface_free_text(surface, &text) }
            guard text.text_len > 0, let ptr = text.text else { return false }
            let value = String(cString: ptr)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            FloatingBubbleCoordinator.shared.noteFeatureUsed(FloatingBubbleID.terminalTableCopy)
            return true
        }

        @objc private func selectTableFromMenu(_ sender: NSMenuItem) {
            guard let surface = self.surface,
                  let pt = (sender.representedObject as? NSValue)?.pointValue else { return }
            _ = ghostty_surface_select_table(surface, pt.x, pt.y)
            FloatingBubbleCoordinator.shared.noteFeatureUsed(FloatingBubbleID.terminalTableCopy)
        }

        @objc private func copyWorkingDirectoryFromMenu(_ sender: Any?) {
            guard let pwd = self.effectivePwd, !pwd.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(pwd, forType: .string)
        }

        @objc private func revealWorkingDirectoryInFinderFromMenu(_ sender: Any?) {
            guard let pwd = self.effectivePwd,
                  !pwd.isEmpty,
                  FileManager.default.fileExists(atPath: pwd) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: pwd)])
        }

        @objc private func clearScreenFromMenu(_ sender: Any?) {
            guard let surface = self.surface else { return }
            let action = "clear_screen"
            _ = ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8)))
        }

        // MARK: Menu Handlers

        @IBAction func copy(_ sender: Any?) {
            guard let surface = self.surface else { return }
            let action = "copy_to_clipboard"
            if !ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8))) {
                AppDelegate.logger.warning("action failed action=\(action, privacy: .public)")
            }
        }

        @IBAction func paste(_ sender: Any?) {
            autoResumeScheduler?.cancelForUserInput()
            if handleRemoteSSHImagePasteIfNeeded(from: .general) {
                return
            }
            TerminalStagedImageStore.shared.recordClipboardIfImage(forSurface: self.id)
            guard let surface = self.surface else { return }
            let action = "paste_from_clipboard"
            if !ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8))) {
                AppDelegate.logger.warning("action failed action=\(action, privacy: .public)")
            }
        }

        @IBAction func pasteAsPlainText(_ sender: Any?) {
            autoResumeScheduler?.cancelForUserInput()
            if handleRemoteSSHImagePasteIfNeeded(from: .general) {
                return
            }
            TerminalStagedImageStore.shared.recordClipboardIfImage(forSurface: self.id)
            guard let surface = self.surface else { return }
            let action = "paste_from_clipboard"
            if !ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8))) {
                AppDelegate.logger.warning("action failed action=\(action, privacy: .public)")
            }
        }

        @IBAction func pasteSelection(_ sender: Any?) {
            autoResumeScheduler?.cancelForUserInput()
            guard let surface = self.surface else { return }
            let action = "paste_from_selection"
            if !ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8))) {
                AppDelegate.logger.warning("action failed action=\(action, privacy: .public)")
            }
        }

        @IBAction override func selectAll(_ sender: Any?) {
            guard let surface = self.surface else { return }
            let action = "select_all"
            if !ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8))) {
                AppDelegate.logger.warning("action failed action=\(action, privacy: .public)")
            }
        }

        @IBAction func find(_ sender: Any?) {
            guard let surface = self.surface else { return }
            let action = "start_search"
            if !ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8))) {
                AppDelegate.logger.warning("action failed action=\(action, privacy: .public)")
            }
        }

        @IBAction func selectionForFind(_ sender: Any?) {
            guard let surface = self.surface else { return }
            let action = "search_selection"
            if !ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8))) {
                AppDelegate.logger.warning("action failed action=\(action, privacy: .public)")
            }
        }

        @IBAction func scrollToSelection(_ sender: Any?) {
            guard let surface = self.surface else { return }
            let action = "scroll_to_selection"
            if !ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8))) {
                AppDelegate.logger.warning("action failed action=\(action, privacy: .public)")
            }
        }

        @IBAction func findNext(_ sender: Any?) {
            _ = self.navigateSearchToNext()
        }

        @IBAction func findPrevious(_ sender: Any?) {
            _ = navigateSearchToPrevious()
        }

        @IBAction func findHide(_ sender: Any?) {
            guard let surface = self.surface else { return }
            let action = "end_search"
            if !ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8))) {
                AppDelegate.logger.warning("action failed action=\(action, privacy: .public)")
            }
        }

        @IBAction func toggleReadonly(_ sender: Any?) {
            guard let surface = self.surface else { return }
            let action = "toggle_readonly"
            if !ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8))) {
                AppDelegate.logger.warning("action failed action=\(action, privacy: .public)")
            }
        }

        @IBAction func splitRight(_ sender: Any) {
            guard let surface = self.surface else { return }
            ghostty_surface_split(surface, GHOSTTY_SPLIT_DIRECTION_RIGHT)
        }

        @IBAction func splitLeft(_ sender: Any) {
            guard let surface = self.surface else { return }
            ghostty_surface_split(surface, GHOSTTY_SPLIT_DIRECTION_LEFT)
        }

        @IBAction func splitDown(_ sender: Any) {
            guard let surface = self.surface else { return }
            ghostty_surface_split(surface, GHOSTTY_SPLIT_DIRECTION_DOWN)
        }

        @IBAction func splitUp(_ sender: Any) {
            guard let surface = self.surface else { return }
            ghostty_surface_split(surface, GHOSTTY_SPLIT_DIRECTION_UP)
        }

        @IBAction func closeSurface(_ sender: Any?) {
            guard let surface = self.surface else { return }
            let action = "close_surface"
            if !ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8))) {
                AppDelegate.logger.warning("action failed action=\(action, privacy: .public)")
            }
        }

        @objc func resetTerminal(_ sender: Any) {
            guard let surface = self.surface else { return }
            let action = "reset"
            if !ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8))) {
                AppDelegate.logger.warning("action failed action=\(action, privacy: .public)")
            }
        }

        @objc func toggleTerminalInspector(_ sender: Any) {
            guard let surface = self.surface else { return }
            let action = "inspector:toggle"
            if !ghostty_surface_binding_action(surface, action, UInt(action.lengthOfBytes(using: .utf8))) {
                AppDelegate.logger.warning("action failed action=\(action, privacy: .public)")
            }
        }

        @IBAction func changeTitle(_ sender: Any) {
            promptTitle()
        }

        /// Show a user notification and associate it with this surface.
        ///
        /// When the notification has been classified as a semantic agent event
        /// (needs-confirmation / completed / error) we compose a richer title
        /// ("🟠 Claude · myproject — Needs your input"), group notifications by
        /// surface, and attach the appropriate action category so the user can
        /// respond directly from Notification Center.
        func showUserNotification(
            title: String,
            body: String,
            kind: Ghostty.AgentEventKind = .unknown,
            agent: Ghostty.AgentKind = .unknown,
            project: String? = nil,
            requireFocus: Bool = true,
            fromTerminalOSC: Bool = true
        ) {
            if AdeckHUDManager.shared.shouldSuppressTerminalAgentNotification(
                surfaceId: self.id.uuidString,
                isAgentEvent: kind.isAgentEvent,
                isAgentIdentified: agent != .unknown,
                isCompletionEvent: kind == .turnComplete,
                isFromTerminalOSC: fromTerminalOSC,
                isSurfaceFocused: self.focused
            ) {
                return
            }

            let content = UNMutableNotificationContent()

            if kind.isAgentEvent {
                let name = agent.displayName ?? title
                var heading = name
                if let project, !project.isEmpty {
                    heading = "\(name) · \(project)"
                }
                if !kind.symbol.isEmpty {
                    heading = "\(kind.symbol) \(heading)"
                }
                content.title = "\(heading) — \(kind.label)"
                content.subtitle = self.title
                content.body = body.isEmpty ? kind.label : body

                // Group an agent's notifications by the surface that produced
                // them so repeated events collapse together.
                content.threadIdentifier = self.id.uuidString
                content.categoryIdentifier = kind.notificationCategory

                // Let confirmation prompts and errors break through Focus modes
                // where the user has allowed it.
                if kind == .needsConfirmation || kind == .error {
                    content.interruptionLevel = .timeSensitive
                }
            } else {
                content.title = title
                content.subtitle = self.title
                content.body = body
                content.categoryIdentifier = Ghostty.userNotificationCategory
            }

            content.sound = UNNotificationSound.default
            content.userInfo = [
                "surface": self.id.uuidString,
                "requireFocus": requireFocus,
            ]

            // Hoisted out of the @Sendable completion closure below so we only
            // capture trivially-Sendable Bools rather than the enum.
            let isUrgentAgentEvent = kind == .needsConfirmation || kind == .error
            let isCompletionEvent = kind == .turnComplete

            let uuid = UUID().uuidString
            let request = UNNotificationRequest(
                identifier: uuid,
                content: content,
                trigger: nil
            )

            // Schedule through the async API so notification state remains main-actor isolated.
            Task { @MainActor [weak self] in
                do {
                    try await UNUserNotificationCenter.current().add(request)

                    guard let self else {
                        UNUserNotificationCenter.current()
                            .removeDeliveredNotifications(withIdentifiers: [uuid])
                        return
                    }

                    self.notificationIdentifiers.insert(uuid)
                    if !self.isActivelyViewedInKeyWindow {
                        if isUrgentAgentEvent {
                            Ghostty.AgentAttentionCenter.shared.mark(self.id)
                        } else if isCompletionEvent {
                            self.markUnseenAgentCompletion()
                        }
                    }

                    // If we're focused then we schedule to remove the notification
                    // after a few seconds. If we gain focus we automatically remove it
                    // in focusDidChange.
                    if self.focused {
                        try? await Task.sleep(for: .seconds(3))
                        self.notificationIdentifiers.remove(uuid)
                        UNUserNotificationCenter.current()
                            .removeDeliveredNotifications(withIdentifiers: [uuid])
                    }
                } catch {
                    AppDelegate.logger.error("Error scheduling user notification: \(error, privacy: .public)")
                }
            }
        }

        /// Handle a user notification click
        func handleUserNotification(notification: UNNotification, focus: Bool) {
            let id = notification.request.identifier
            guard self.notificationIdentifiers.remove(id) != nil else { return }
            if focus {
                presentAndFocus()
            }
        }

        /// Handle an agent confirmation quick action ("Approve"/"Reject").
        ///
        /// We bring the originating surface to the foreground (so the user can
        /// see what they're acting on) and then inject a best-effort keystroke:
        /// Enter to accept the default/approve option, Escape to reject. This is
        /// intentionally simple; different agents have different confirmation
        /// UIs, so see `dist/agent-tty/README.md` for caveats. Sending raw PTY
        /// text rather than a synthetic key event keeps this independent of the
        /// keyboard layout.
        func handleAgentResponse(notification: UNNotification, approve: Bool) {
            let id = notification.request.identifier
            _ = self.notificationIdentifiers.remove(id)

            // Always surface the session so the user can confirm the outcome.
            presentAndFocus()

            guard let surfaceModel else { return }
            surfaceModel.sendKeyEvent(.init(key: approve ? .enter : .escape))
        }

        /// Bring this surface's window, tab, and split to the foreground and
        /// give it keyboard focus.
        ///
        /// This is used when the user interacts with an agent notification so
        /// they land exactly on the session that needs attention. Previously
        /// clicking a notification originating from a split pane could fail to
        /// focus the correct pane (and even spawn a new window); this walks the
        /// full window -> tab -> split hierarchy to land precisely.
        func presentAndFocus() {
            // Ensure the app is active so the window actually comes forward even
            // when Ghostty was in the background.
            NSApp.activate(ignoringOtherApps: true)

            guard let window = self.window else { return }

            // If the window participates in a tab group, select its tab.
            if let tabGroup = window.tabGroup, tabGroup.selectedWindow != window {
                tabGroup.selectedWindow = window
            }

            // If this tab (or this specific split pane) is currently showing a Visual
            // Agent canvas, reveal the live native terminal canvas before focusing.
            if let controller = window.windowController as? BaseTerminalController,
               controller.visualAgentPresentation != nil || controller.isPaneShowingVisualAgent(self.id) {
                controller.showTerminalCanvas(focusing: self)
            }

            window.makeKeyAndOrderFront(self)

            // Focus the specific split surface within the window.
            Ghostty.moveFocus(to: self)
        }

        struct DerivedConfig {
            let backgroundColor: Color
            let backgroundOpacity: Double
            let backgroundBlur: Ghostty.Config.BackgroundBlur
            let macosWindowShadow: Bool
            let windowTitleFontFamily: String?
            let windowAppearance: NSAppearance?
            let scrollbar: Ghostty.Config.Scrollbar

            init() {
                self.backgroundColor = Color(NSColor.windowBackgroundColor)
                self.backgroundOpacity = 1
                self.backgroundBlur = .disabled
                self.macosWindowShadow = true
                self.windowTitleFontFamily = nil
                self.windowAppearance = nil
                self.scrollbar = .system
            }

            init(_ config: Ghostty.Config) {
                self.backgroundColor = config.backgroundColor
                self.backgroundOpacity = config.backgroundOpacity
                self.backgroundBlur = config.backgroundBlur
                self.macosWindowShadow = config.macosWindowShadow
                self.windowTitleFontFamily = config.windowTitleFontFamily
                self.windowAppearance = .init(ghosttyConfig: config)
                self.scrollbar = config.scrollbar
            }
        }

        // MARK: - Codable

        /// True while a periodic autosave is encoding. Autosaves capture a
        /// smaller slice of scrollback and skip the resume-hint transcript
        /// scan so they stay cheap on the main thread; the final save on quit
        /// captures the full amount. Only touched on the main thread.
        nonisolated(unsafe) static var isEncodingAutosave = false

        /// Scrollback captured per surface by the final save on quit.
        private static let fullScrollbackBytes = 256 * 1024

        /// Scrollback captured per surface by periodic autosaves.
        private static let autosaveScrollbackBytes = 64 * 1024

        enum CodingKeys: String, CodingKey {
            case pwd
            case uuid
            case title
            case isUserSetTitle
            case scrollback
            case scrollbackVT
            case commandHistory
            case restoreSavedAtSecs
            case resumeAgentID
            case resumeSessionID
            case wasAgentRunningAtSave
            case resumeLaunchArguments
            case resumeExecutableOverride
            case resumePermissionMode
        }

        /// Capture styled VT scrollback for external snapshot consumers (such as AdeckDaemon handover).
        @MainActor
        func captureScrollbackVT(maxBytes: Int = 128 * 1024) -> String? {
            screenContentsVT(maxBytes: maxBytes)
        }

        /// Install deferred scrollback replay for a freshly created surface (used by
        /// AdeckDaemon child sub-tab handover recovery).
        @MainActor
        func installRestoredScrollback(
            _ scrollbackVT: String,
            savedAtSecs: Int64?,
            resumeCommand: String? = nil,
            isAutoResuming: Bool = false
        ) {
            guard surface != nil else { return }
            var output = scrollbackVT
            if !output.isEmpty && output.utf8.last != 0x0A {
                output += "\r\n"
            }
            output += "\u{1B}[0m"
            pendingRestoreReplay = PendingRestoreReplay(
                scrollback: output,
                savedAtSecs: savedAtSecs,
                lastCommand: nil,
                resumeCommand: resumeCommand,
                isAutoResuming: isAutoResuming
            )
            if !isAutoResuming {
                resumeQuickRecall.arm(command: resumeCommand)
                isResumeQuickRecallStaged = false
            } else {
                disarmRestoredResumeQuickRecall()
            }
        }

        required convenience init(from decoder: Decoder) throws {
            guard let appDel = NSApplication.shared.delegate as? AppDelegate,
                  let app = appDel.ghostty.app else {
                throw TerminalRestoreError.delegateInvalid
            }
            self.init(app, restoring: try TerminalSurfaceRestorationSnapshot(from: decoder))
        }

        static func shouldAutoResumeRestoredAgent(
            hasRestoredSession: Bool,
            wasAgentRunningAtSave: Bool,
            allowAutoResume: Bool,
            isAutoResumeSettingEnabled: Bool,
            allowAutoContinue: Bool
        ) -> Bool {
            hasRestoredSession
                && wasAgentRunningAtSave
                && allowAutoResume
                && isAutoResumeSettingEnabled
                && allowAutoContinue
        }

        /// Prepared data can cross actors; native views and terminal creation cannot.
        convenience init(
            _ app: ghostty_app_t,
            restoring snapshot: TerminalSurfaceRestorationSnapshot,
            allowAutoResume: Bool = false
        ) {
            let restoredSession = TerminalRestoredAgentSession(
                agentID: snapshot.resumeAgentID,
                sessionID: snapshot.resumeSessionID,
                title: snapshot.title,
                wasAgentRunningAtSave: snapshot.wasAgentRunningAtSave,
                launchArguments: snapshot.resumeLaunchArguments,
                executableOverride: snapshot.resumeExecutableOverride,
                permissionMode: snapshot.resumePermissionMode
            )
            let shouldAutoResume = Self.shouldAutoResumeRestoredAgent(
                hasRestoredSession: restoredSession != nil,
                wasAgentRunningAtSave: snapshot.wasAgentRunningAtSave,
                allowAutoResume: allowAutoResume,
                isAutoResumeSettingEnabled: RecoveryCrashLoopGuard.shared.isAutoResumeAgentsEnabled,
                allowAutoContinue: RecoveryCrashLoopGuard.shared.allowAutoContinue
            )

            var config = Ghostty.SurfaceConfiguration()
            config.workingDirectory = snapshot.workingDirectory
            if shouldAutoResume, let restoredSession {
                // Pass the expected auto-resume command to Ghostty shell integration
                // so it can suppress that one-shot command from shell history before
                // stripping this env var from the shell environment.
                config.environmentVariables[AgentAutoResumeScheduler.autoResumeCommandEnvVar] = restoredSession.command
            }
            self.init(app, baseConfig: config, uuid: UUID(uuidString: snapshot.uuidString))

            if let title = snapshot.title {
                self.title = title
                if snapshot.isUserSetTitle { self.titleFromTerminal = title }
            }
            restoredCommandHistory = snapshot.history
            if snapshot.resumeAgentID == nil || snapshot.resumeSessionID == nil {
                restoredAgentSessionTitle = snapshot.title
            }
            restoredAgentSession = restoredSession

            // Replay still waits for the first real layout so the saved output uses the correct grid.
            if surface != nil {
                pendingRestoreReplay = PendingRestoreReplay(
                    scrollback: snapshot.scrollback,
                    savedAtSecs: snapshot.savedAtSecs,
                    lastCommand: snapshot.history.last?.command,
                    resumeCommand: restoredSession?.command,
                    isAutoResuming: shouldAutoResume)
            }

            if shouldAutoResume, let restoredSession {
                let scheduler = AgentAutoResumeScheduler()
                autoResumeScheduler = scheduler
                scheduler.start(surface: self, session: restoredSession)
            } else if let restoredSession {
                resumeQuickRecall.arm(command: restoredSession.command)
                isResumeQuickRecallStaged = false
            }
        }

        private func handleRestoredResumeQuickRecallKeyDown(_ event: NSEvent) -> Bool {
            guard resumeQuickRecall.phase != .disarmed else { return false }
            guard !processExited, let model = surfaceModel else {
                disarmRestoredResumeQuickRecall()
                return false
            }
            guard let intent = RestoredResumeQuickRecall.KeyIntent.from(event: event) else {
                return false
            }

            let isShellForeground: Bool = {
                guard let path = model.foregroundExecutablePath else { return false }
                let name = (path as NSString).lastPathComponent.lowercased()
                return AgentAutoResumeScheduler.knownShellNames.contains(name)
            }()
            let wasStaged = resumeQuickRecall.isStagedInPrompt
            let hasExecutedCommand = !model.commandBlocks().isEmpty
            let action = resumeQuickRecall.handle(
                intent: intent,
                isAtEmptyPrompt: model.isAtEmptyPrompt,
                isWaitingForInput: model.isWaitingForInput,
                isShellForeground: isShellForeground,
                hasExecutedCommand: hasExecutedCommand
            )
            isResumeQuickRecallStaged = resumeQuickRecall.isStagedInPrompt

            if wasStaged {
                // Once the user acts on the staged resume command (`Enter`, second `^P`,
                // `^N`, or interrupt), permanently retire the onboarding bubble so it
                // never appears again while `^P` quick-recall itself keeps working silently.
                switch intent {
                case .submitOrInterrupt, .controlP, .controlN:
                    FloatingBubbleCoordinator.shared.noteFeatureUsed(FloatingBubbleID.resumeQuickRecall)
                    hideResumeQuickRecallHint()
                case .otherInput:
                    if !isResumeQuickRecallStaged {
                        hideResumeQuickRecallHint()
                    }
                }
            } else if isResumeQuickRecallStaged {
                showResumeQuickRecallHintIfEligible()
            } else {
                hideResumeQuickRecallHint()
            }

            switch action {
            case .passThrough:
                return false
            case .insertResumeCommand(let command):
                bell = false
                unseenAgentCompletion = false
                model.sendText(command)
                return true
            case .clearAndPassThrough:
                model.sendKeyEvent(.init(
                    key: .u,
                    mods: .ctrl,
                    unshiftedCodepoint: UInt32(UnicodeScalar("u").value)
                ))
                return false
            case .clearOnly:
                bell = false
                unseenAgentCompletion = false
                model.sendKeyEvent(.init(
                    key: .u,
                    mods: .ctrl,
                    unshiftedCodepoint: UInt32(UnicodeScalar("u").value)
                ))
                return true
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(pwd, forKey: .pwd)
            try container.encode(id.uuidString, forKey: .uuid)
            try container.encode(title, forKey: .title)
            try container.encode(titleFromTerminal != nil, forKey: .isUserSetTitle)
            try container.encode(Int64(Date().timeIntervalSince1970), forKey: .restoreSavedAtSecs)

            // Capture the scrollback so it can be displayed on restore after a
            // crash/force-quit. We read the screen content (including
            // scrollback history) as VT output so cell colors and text
            // attributes survive replay. Keep the old plaintext key as a
            // decode fallback for sessions saved by earlier app versions.
            // Formatting holds the terminal lock on the main thread, so
            // periodic autosaves capture less than the final save.
            let isAutosave = Self.isEncodingAutosave
            try container.encodeIfPresent(
                screenContentsVT(maxBytes: isAutosave ? Self.autosaveScrollbackBytes : Self.fullScrollbackBytes),
                forKey: .scrollbackVT)

            // Snapshot the live command history (from shell integration) so the
            // history sidebar can display it after restore. The core's tracked
            // pins can't be serialized, so we persist the display fields only.
            let history = surfaceModel?.commandBlocks().compactMap { block -> PersistedHistoryItem? in
                let command = block.command.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !command.isEmpty else { return nil }
                return PersistedHistoryItem(
                    command: command,
                    cwdAfter: block.cwdAfter,
                    timestampSecs: block.timestamp.map { Int64($0.timeIntervalSince1970) },
                    directoryChanged: block.directoryChanged)
            } ?? []
            // `commandBlocks()` is newest-first; store oldest-first so restore
            // can rehydrate in natural order.
            if !history.isEmpty {
                try container.encode(Array(history.reversed()), forKey: .commandHistory)
            }

            // Capture the live or last agent session at save time, never during
            // restore or menu presentation. Keep the saved identity when this
            // restored shell has not supplied a newer resume hint.
            if restoredAgentSession == nil,
               let saved = AdeckHUDManager.shared.restoredSession(forSurfaceId: id.uuidString) {
                restoreAgentSessionIfNeeded(from: saved)
            }
            let preservedHint = restoredAgentSession.map {
                ResolvedResumeHint(
                    agentID: $0.agentID,
                    sessionID: $0.sessionID,
                    wasAgentRunningAtSave: false,
                    launchArguments: $0.launchArguments,
                    executableOverride: $0.executableOverride,
                    permissionMode: $0.permissionMode
                )
            }
            if let hint = resolveResumeHintForSave(
                newestCommand: history.first?.command,
                allowTranscriptScan: !isAutosave
            ) ?? preservedHint {
                restoredAgentSession = TerminalRestoredAgentSession(
                    agentID: hint.agentID,
                    sessionID: hint.sessionID,
                    title: title,
                    wasAgentRunningAtSave: hint.wasAgentRunningAtSave,
                    launchArguments: hint.launchArguments,
                    executableOverride: hint.executableOverride,
                    permissionMode: hint.permissionMode
                )
                restoredAgentSessionTitle = nil
                try container.encode(hint.agentID, forKey: .resumeAgentID)
                try container.encode(hint.sessionID, forKey: .resumeSessionID)
                if hint.wasAgentRunningAtSave {
                    try container.encode(true, forKey: .wasAgentRunningAtSave)
                }
                if !hint.launchArguments.isEmpty {
                    try container.encode(hint.launchArguments, forKey: .resumeLaunchArguments)
                }
                try container.encodeIfPresent(hint.executableOverride, forKey: .resumeExecutableOverride)
                try container.encodeIfPresent(hint.permissionMode, forKey: .resumePermissionMode)
            }
        }

        private struct ResolvedResumeHint {
            let agentID: String
            let sessionID: String
            let wasAgentRunningAtSave: Bool
            let launchArguments: [String]
            let executableOverride: String?
            let permissionMode: String?
        }

        /// Resolve the agent identity, session ID, live-running status, and safe
        /// launch flags for this surface by combining foreground process inspection
        /// (`KERN_PROCARGS2`), AdeckHUD hook state, shell command history, and
        /// (on final quit save) on-disk transcript discovery.
        @MainActor
        private func resolveResumeHintForSave(
            newestCommand: String?,
            allowTranscriptScan: Bool
        ) -> ResolvedResumeHint? {
            // 1. Inspect live foreground process group to detect active agents and flags.
            let foregroundProcesses: [Ghostty.Surface.ProcessIdentity] = {
                guard let fgPID = surfaceModel?.foregroundPID else { return [] }
                return Ghostty.Surface.processIdentitiesByGroup([fgPID])[fgPID] ?? []
            }()
            var extracted = AgentLaunchFlagsExtractor.extract(from: foregroundProcesses)
            let hookMatch = AdeckHUDManager.shared.session(forSurfaceId: id.uuidString)
            let hookAgentID = hookMatch.map {
                AgentResumeCommand.canonicalAgentID(
                    AgentSessionRecord.source(forSessionSource: $0.session.source).id
                )
            }
            let hookSessionID = hookMatch.flatMap {
                $0.session.realProviderSessionId(sessionId: $0.sessionId)
            }
            let hookProcessIdentity: Ghostty.Surface.ProcessIdentity? = {
                guard let cliPid = hookMatch?.session.cliPid, cliPid > 0 else { return nil }
                return foregroundProcesses.first(where: { $0.pid == Int(cliPid) })
                    ?? Ghostty.Surface.processIdentity(forPID: Int(cliPid))
            }()
            if extracted == nil, let hookProcessIdentity {
                extracted = AgentLaunchFlagsExtractor.extract(from: [hookProcessIdentity])
            }
            let hookMatchesForeground: Bool = {
                guard let hookMatch else { return false }
                if let cliPid = hookMatch.session.cliPid,
                   foregroundProcesses.contains(where: { $0.pid == Int(cliPid) }) {
                    return true
                }
                if hookProcessIdentity != nil {
                    return true
                }
                return false
            }()

            // Determine whether an agent is actively running right now.
            let liveAgentID: String? = extracted?.agentID ?? (hookMatchesForeground ? hookAgentID : nil)
            let wasAgentRunningAtSave = liveAgentID != nil

            let trimmedCommand = newestCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let historyExtracted = trimmedCommand.isEmpty
                ? nil
                : AgentLaunchFlagsExtractor.extract(fromShellCommand: trimmedCommand)
            let historyAgentID = historyExtracted?.agentID
                ?? (trimmedCommand.isEmpty ? nil : AgentResumeCommand.agentID(forShellCommand: trimmedCommand))

            guard let agentID = liveAgentID ?? historyAgentID else { return nil }
            let invocation: AgentLaunchFlagsExtractor.ExtractedAgentInvocation? = {
                if let extracted, extracted.agentID == agentID {
                    return extracted
                }
                if let historyExtracted, historyExtracted.agentID == agentID {
                    return historyExtracted
                }
                return nil
            }()

            // Resolve session ID in priority order:
            // (a) AdeckHUD hook bound to this exact surface for the same agent
            // (b) Explicit `--resume` / `--session` ID from live argv or last shell command
            // (c) On-disk transcript scan on final quit save
            var resolvedSessionID: String?
            if let hookAgentID, hookAgentID == agentID,
               let sid = hookSessionID, !sid.isEmpty {
                resolvedSessionID = sid
            }
            if resolvedSessionID == nil,
               let argvSID = invocation?.sessionIDFromArgv,
               !SessionSnapshot.isSyntheticSessionId(argvSID) {
                resolvedSessionID = argvSID
            }
            if resolvedSessionID == nil,
               allowTranscriptScan,
               (wasAgentRunningAtSave || !AgentResumeCommand.commandSpecifiesSession(trimmedCommand)),
               let cwd = effectivePwd, !cwd.isEmpty,
               let source = AgentRegistry.shared.source(id: agentID),
               let record = AgentSessionScanner.sessions(source: source, cwd: cwd, limit: 1).first {
                resolvedSessionID = record.id
            }
            guard let sessionID = resolvedSessionID, !sessionID.isEmpty else { return nil }

            // Resolve permission mode: live hook / explicit viewport > startup argv / shell history.
            let matchingHookSession = (hookAgentID == agentID) ? hookMatch?.session : nil
            let liveViewport = wasAgentRunningAtSave ? visibleContentsSnapshot() : nil
            let resolvedPermission = AgentLaunchFlagsExtractor.resolveLivePermissionMode(
                hookPermissionMode: matchingHookSession?.permissionMode,
                hookIsYoloMode: matchingHookSession?.isYoloMode,
                liveViewport: liveViewport,
                argvPermissionMode: invocation?.permissionMode
            )

            let launchArgs = AgentLaunchFlagsExtractor.mergingPermissionMode(
                resolvedPermission.permissionMode,
                forAgentID: agentID,
                into: invocation?.safeArguments ?? [],
                overrideExisting: resolvedPermission.isLiveOverride
            )
            let persistedPermissionMode: String? = {
                if agentID == "agy",
                   launchArgs.contains("--dangerously-skip-permissions"),
                   resolvedPermission.permissionMode == AgentLivePermissionMode.defaultMode.rawValue {
                    return AgentLivePermissionMode.fullAccess.rawValue
                }
                return resolvedPermission.permissionMode
            }()

            let resolvedHint = ResolvedResumeHint(
                agentID: agentID,
                sessionID: sessionID,
                wasAgentRunningAtSave: wasAgentRunningAtSave,
                launchArguments: launchArgs,
                executableOverride: invocation?.executableOverride,
                permissionMode: persistedPermissionMode
            )
            AgentSessionLaunchProfileStore.shared.save(
                agentID: resolvedHint.agentID,
                sessionID: resolvedHint.sessionID,
                permissionMode: resolvedHint.permissionMode,
                launchArguments: resolvedHint.launchArguments,
                executableOverride: resolvedHint.executableOverride,
                mergeWithExisting: true
            )
            return resolvedHint
        }

        /// Returns the most recent `maxBytes` of screen content (including
        /// scrollback) as VT output so colors and attributes can be replayed
        /// during restore.
        private func screenContentsVT(maxBytes: Int) -> String? {
            guard let surface = self.surface else { return nil }
            var text = ghostty_text_s()
            let sel = ghostty_selection_s(
                top_left: ghostty_point_s(
                    tag: GHOSTTY_POINT_SCREEN,
                    coord: GHOSTTY_POINT_COORD_TOP_LEFT,
                    x: 0,
                    y: 0),
                bottom_right: ghostty_point_s(
                    tag: GHOSTTY_POINT_SCREEN,
                    coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
                    x: 0,
                    y: 0),
                rectangle: false)
            guard ghostty_surface_read_text_vt(surface, sel, UInt(maxBytes), &text),
                  let bytes = text.text else { return nil }
            defer { ghostty_surface_free_text(surface, &text) }
            let data = Data(bytes: bytes, count: Int(text.text_len))
            return String(data: data, encoding: .utf8)
        }

        private static func restoreNotice(
            savedAtSecs: Int64?,
            lastCommand: String?,
            resumeCommand: String?,
            isAutoResuming: Bool = false,
            columns: Int
        ) -> String {
            let savedAt = savedAtSecs.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            var lines = [
                "",
                "──── >_* Quitted at \(restoreNoticeTime(savedAt)) ────",
                "",
                "──── >_* Restored at \(restoreNoticeTime(Date())) ────",
                "",
            ]
            let command = lastCommand?
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let trimmedResume = resumeCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
            if command.isEmpty && (trimmedResume?.isEmpty ?? true) {
                // No command from the prior run: a full-width divider is enough
                // to mark the boundary between restored history and the fresh
                // session — no box to frame.
                lines.append(dividerLine(columns: columns))
            } else {
                lines.append(contentsOf: lastCommandBox(
                    command,
                    resumeCommand: trimmedResume,
                    isAutoResuming: isAutoResuming,
                    columns: columns))
            }
            lines.append("")
            // Joined with CRLF: ghostty_surface_print runs the bytes through
            // the VT parser, where a bare LF does not return to column 0.
            return lines.joined(separator: "\r\n")
        }

        /// A single full-width horizontal rule in the frame color, used as the
        /// restore boundary when the prior run had no last command to box.
        private static func dividerLine(columns: Int) -> String {
            let frame = "\u{1B}[1;36m"
            let reset = "\u{1B}[0m"
            let width = max(1, columns)
            return "\(frame)\(String(repeating: "─", count: width))\(reset)"
        }

        /// Marks the last executed command as the boundary between the restored
        /// history above and the fresh session below. Uses full-width horizontal
        /// rules (a labeled top rule + a plain bottom rule) with the command and
        /// optional resume line as indented, colored text between them.
        ///
        /// Deliberately avoids side/corner box borders: the notice is printed
        /// once into static scrollback and can't be redrawn, so when the window
        /// is later narrowed the terminal reflows each line. A boxed layout has
        /// its right border and corners pushed onto a wrap line and falls apart;
        /// horizontal rules just reflow into more dashes, and the text reflows
        /// normally, so this survives resizing. For the same reason the content
        /// lines are NOT hard-wrapped — the terminal reflows them to whatever
        /// the current width is.
        ///
        /// When `resumeCommand` is set (the last command launched a resumable
        /// agent without naming a session), a "resume" line is shown so the user
        /// can copy it to pick the previous agent session back up.
        private static func lastCommandBox(
            _ rawCommand: String,
            resumeCommand: String?,
            isAutoResuming: Bool = false,
            columns: Int
        ) -> [String] {
            // SGR: bold + bright cyan for the rules/label, bold for the command,
            // bold + bright green for the resume line. Reset after every colored
            // run — the VT formatter resets style before newlines, so each line
            // must carry its own color codes.
            let frame = "\u{1B}[1;36m"
            let bold = "\u{1B}[1m"
            let resume = "\u{1B}[1;32m"
            let dim = "\u{1B}[2m"
            let reset = "\u{1B}[0m"

            let width = max(8, columns)
            let label = rawCommand.isEmpty ? " session restore " : " last command "
            let prefix = "──\(label)"
            let top: String
            if displayWidth(prefix) < width {
                let fill = width - displayWidth(prefix)
                top = "\(frame)\(prefix)\(String(repeating: "─", count: fill))\(reset)"
            } else {
                top = "\(frame)\(String(repeating: "─", count: width))\(reset)"
            }
            let bottom = "\(frame)\(String(repeating: "─", count: width))\(reset)"

            var rows = [top]
            // Two-space indent; no manual wrapping so the terminal reflows the
            // full command/resume text on resize.
            if !rawCommand.isEmpty {
                rows.append("  \(bold)\(rawCommand)\(reset)")
            }
            if let resumeCommand, !resumeCommand.isEmpty {
                let prefixLabel = isAutoResuming ? "↪ auto-resuming:" : "↪ resume:"
                rows.append("  \(resume)\(prefixLabel) \(resumeCommand)\(reset)")
                if !isAutoResuming {
                    let hint = String(localized: "Press ^P to fill resume command (^P again for last command)")
                    rows.append("  \(dim)\(hint)\(reset)")
                }
            }
            rows.append(bottom)
            return rows
        }

        /// Approximates a string's terminal column width, counting East Asian
        /// wide and emoji scalars as two columns and everything else as one.
        /// Good enough for framing shell commands, which are mostly ASCII.
        private static func displayWidth(_ text: String) -> Int {
            var width = 0
            for scalar in text.unicodeScalars {
                let v = scalar.value
                let wide =
                    (0x1100...0x115F).contains(v) ||   // Hangul Jamo
                    (0x2E80...0xA4CF).contains(v) ||    // CJK, Kana, etc.
                    (0xAC00...0xD7A3).contains(v) ||    // Hangul syllables
                    (0xF900...0xFAFF).contains(v) ||    // CJK compat ideographs
                    (0xFE30...0xFE4F).contains(v) ||    // CJK compat forms
                    (0xFF00...0xFF60).contains(v) ||    // fullwidth forms
                    (0xFFE0...0xFFE6).contains(v) ||    // fullwidth signs
                    (0x1F300...0x1FAFF).contains(v) ||  // emoji / pictographs
                    (0x20000...0x3FFFD).contains(v)     // CJK ext. B+
                width += wide ? 2 : 1
            }
            return width
        }

        private static func restoreNoticeTime(_ date: Date?) -> String {
            guard let date else { return "previous run" }
            let formatter = DateFormatter()
            formatter.dateFormat = "MM/dd HH:mm"
            return formatter.string(from: date)
        }
    }
}

// MARK: Clipboard Confirmation

extension Ghostty.SurfaceView {
    /// Cancel the request that a new published value replaces or clears.
    private func pendingClipboardConfirmationDidChange(
        from previous: Ghostty.ClipboardConfirmationRequest?
    ) {
        guard previous !== pendingClipboardConfirmation else { return }
        previous?.cancel(from: self)
    }
}

// MARK: - NSTextInputClient

extension Ghostty.SurfaceView: NSTextInputClient {
    func hasMarkedText() -> Bool {
        return markedText.length > 0
    }

    func markedRange() -> NSRange {
        guard markedText.length > 0 else { return NSRange() }
        return NSRange(0...(markedText.length-1))
    }

    func selectedRange() -> NSRange {
        guard let surface = self.surface else { return NSRange() }

        // Get our range from the Ghostty API. There is a race condition between getting the
        // range and actually using it since our selection may change but there isn't a good
        // way I can think of to solve this for AppKit.
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else { return NSRange() }
        defer { ghostty_surface_free_text(surface, &text) }
        return NSRange(location: Int(text.offset_start), length: Int(text.offset_len))
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        switch string {
        case let v as NSAttributedString:
            self.markedText = NSMutableAttributedString(attributedString: v)

        case let v as String:
            self.markedText = NSMutableAttributedString(string: v)

        default:
            print("unknown marked text: \(string)")
        }

        // If we're not in a keyDown event, then we want to update our preedit
        // text immediately. This can happen due to external events, for example
        // changing keyboard layouts while composing: (1) set US intl (2) type '
        // to enter dead key state (3)
        if keyTextAccumulator == nil {
            syncPreedit()
        }
    }

    func unmarkText() {
        if self.markedText.length > 0 {
            self.markedText.mutableString.setString("")
            syncPreedit()
        }
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        return []
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        // Ghostty.logger.warning("pressure substring range=\(range) selectedRange=\(self.selectedRange())")
        guard let surface = self.surface else { return nil }

        // If the range is empty then we don't need to return anything
        guard range.length > 0 else { return nil }

        // I used to do a bunch of testing here that the range requested matches the
        // selection range or contains it but a lot of macOS system behaviors request
        // bogus ranges I truly don't understand so we just always return the
        // attributed string containing our selection which is... weird but works?

        // Get our selection text
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }

        // If we can get a font then we use the font. This should always work
        // since we always have a primary font. The only scenario this doesn't
        // work is if someone is using a non-CoreText build which would be
        // unofficial.
        var attributes: [ NSAttributedString.Key: Any ] = [:]
        if let fontRaw = ghostty_surface_quicklook_font(surface) {
            // Memory management here is wonky: ghostty_surface_quicklook_font
            // will create a copy of a CTFont, Swift will auto-retain the
            // unretained value passed into the dict, so we release the original.
            let font = Unmanaged<CTFont>.fromOpaque(fontRaw)
            attributes[.font] = font.takeUnretainedValue()
            font.release()
        }

        return .init(string: String(cString: text.text), attributes: attributes)
    }

    func characterIndex(for point: NSPoint) -> Int {
        return 0
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface = self.surface else {
            return NSRect(x: frame.origin.x, y: frame.origin.y, width: 0, height: 0)
        }

        // Ghostty will tell us where it thinks an IME keyboard should render.
        var x: Double = 0
        var y: Double = 0
        var width: Double = cellSize.width
        var height: Double = cellSize.height

        // QuickLook never gives us a matching range to our selection so if we detect
        // this then we return the top-left selection point rather than the cursor point.
        // This is hacky but I can't think of a better way to get the right IME vs. QuickLook
        // point right now. I'm sure I'm missing something fundamental...
        if range.length > 0 && range != self.selectedRange() {
            // QuickLook
            var text = ghostty_text_s()
            if ghostty_surface_read_selection(surface, &text) {
                // The -2/+2 here is subjective. QuickLook seems to offset the rectangle
                // a bit and I think these small adjustments make it look more natural.
                x = text.tl_px_x - 2
                y = text.tl_px_y + 2

                // Free our text
                ghostty_surface_free_text(surface, &text)
            } else {
                ghostty_surface_ime_point(surface, &x, &y, &width, &height)
            }
        } else {
            ghostty_surface_ime_point(surface, &x, &y, &width, &height)
        }
        if range.length == 0, width > 0 {
            // This fixes #8493 while speaking
            // My guess is that positive width doesn't make sense
            // for the dictation microphone indicator
            width = 0
            x += cellSize.width * Double(range.location + range.length)
        }
        // Ghostty coordinates are in top-left (0, 0) so we have to convert to
        // bottom-left since that is what AppKit expects
        // when there's is no characters selected,
        // width should be 0 so that dictation indicator
        // can start in the right place
        let viewRect = NSRect(
            x: x,
            y: frame.size.height - y,
            width: width,
            height: max(height, cellSize.height))

        // Convert the point to the window coordinates
        let winRect = self.convert(viewRect, to: nil)

        // Convert from view to screen coordinates
        guard let window = self.window else { return winRect }
        return window.convertToScreen(winRect)
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        autoResumeScheduler?.cancelForUserInput()
        // We must have an associated event
        guard NSApp.currentEvent != nil else { return }

        // We want the string view of the any value
        var chars = ""
        switch string {
        case let v as NSAttributedString:
            chars = v.string
        case let v as NSString:
            if let leadSurrogate = LeadSurrogate(v) {
                self.leadSurrogate = leadSurrogate
                chars = ""
            } else if let trail = TrailSurrogate(v) {
                // We ignore trail surrogate without a lead like Terminal.app.
                chars = leadSurrogate?.encode(trail: trail) ?? ""
                leadSurrogate = nil
            } else {
                chars = v as String
                // Clear whenever other text got inserted.
                // Ideally we should encode any adjacent lead and trail surrogate into one,
                // but getting the cursor position and reading could be rather expensive to do.
                leadSurrogate = nil
            }
        default:
            return
        }

        // If insertText is called, our preedit must be over.
        unmarkText()

        // If we have an accumulator we're in another key event so we just
        // accumulate and return.
        if var acc = keyTextAccumulator {
            acc.append(chars)
            keyTextAccumulator = acc
            return
        }

        // All committed text (IME, dictation, etc.) must be sent as key
        // events so programs treat it as typed input, never as a paste.
        if !chars.isEmpty {
            _ = committedTextAction(GHOSTTY_ACTION_PRESS, text: chars)
        }
    }

    /// This function needs to exist for two reasons:
    /// 1. Prevents an audible NSBeep for unimplemented actions.
    /// 2. Allows us to properly encode super+key input events that we don't handle
    override func doCommand(by selector: Selector) {
        // If we are being processed by performKeyEquivalent with a command binding,
        // we send it back through the event system so it can be encoded.
        if let lastPerformKeyEvent,
           let current = NSApp.currentEvent,
           lastPerformKeyEvent == current.timestamp {
            NSApp.sendEvent(current)
        }
    }

    /// Sync the preedit state based on the markedText value to libghostty
    private func syncPreedit(clearIfNeeded: Bool = true) {
        guard let surface else { return }

        if markedText.length > 0 {
            let str = markedText.string
            let len = str.utf8CString.count
            if len > 0 {
                markedText.string.withCString { ptr in
                    // Subtract 1 for the null terminator
                    ghostty_surface_preedit(surface, ptr, UInt(len - 1))
                }
            }
        } else if clearIfNeeded {
            // If we had marked text before but don't now, we're no longer
            // in a preedit state so we can clear it.
            ghostty_surface_preedit(surface, nil, 0)
        }
    }

    /// True when `text` is a single C0 control character (U+0000-U+001F)
    /// arriving while the IME is composing. Such input belongs to the IME
    /// and must not be forwarded to the terminal.
    static func shouldSuppressComposingControlInput(
        _ text: String?,
        composing: Bool
    ) -> Bool {
        guard composing, let text else { return false }
        let scalars = text.unicodeScalars
        guard let scalar = scalars.first,
              scalars.index(after: scalars.startIndex) == scalars.endIndex else {
            return false
        }
        return scalar.value < 0x20
    }
}

// MARK: Services

// https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/SysServices/Articles/using.html
extension Ghostty.SurfaceView: NSServicesMenuRequestor {
    override func validRequestor(
        forSendType sendType: NSPasteboard.PasteboardType?,
        returnType: NSPasteboard.PasteboardType?
    ) -> Any? {
        // This function confused me a bit so I'm going to add my own commentary on
        // how this works. macOS sends this callback with the given send/return types and
        // we must return the responder capable of handling the COMBINATION of those send
        // and return types (or super up if we can't handle it).
        //
        // The "COMBINATION" bit is key: we might get sent a string (we can handle that)
        // but get requested an image (we can't handle that at the time of writing this),
        // so we must bubble up.

        // Types we can receive
        let receivable: [NSPasteboard.PasteboardType] = [.string, .init("public.utf8-plain-text")]

        // Types that we can send. Currently the same as receivable but I'm separating
        // this out so we can modify this in the future.
        let sendable: [NSPasteboard.PasteboardType] = receivable

        // The sendable types that require a selection (currently all)
        let sendableRequiresSelection = sendable

        // If we expect no data to be sent/received we can obviously handle it (that's
        // the nil check), otherwise it must conform to the types we support on both sides.
        if (returnType == nil || receivable.contains(returnType!)) &&
            (sendType == nil || sendable.contains(sendType!)) {
            // If we're expected to send back a type that requires selection, then
            // verify that we have a selection. We do this within this block because
            // validateRequestor is called a LOT and we want to prevent unnecessary
            // performance hits because `ghostty_surface_has_selection` isn't free.
            if let sendType, sendableRequiresSelection.contains(sendType) {
                if surface == nil || !ghostty_surface_has_selection(surface) {
                    return super.validRequestor(forSendType: sendType, returnType: returnType)
                }
            }

            return self
        }

        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    func writeSelection(
        to pboard: NSPasteboard,
        types: [NSPasteboard.PasteboardType]
    ) -> Bool {
        guard let surface = self.surface else { return false }

        // Read the selection
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else { return false }
        defer { ghostty_surface_free_text(surface, &text) }

        pboard.declareTypes([.string], owner: nil)
        pboard.setString(String(cString: text.text), forType: .string)
        return true
    }

    func readSelection(from pboard: NSPasteboard) -> Bool {
        guard let str = pboard.getOpinionatedStringContents() else { return false }

        let len = str.utf8CString.count
        if len == 0 { return true }
        str.withCString { ptr in
            // len includes the null terminator so we do len - 1
            ghostty_surface_text(surface, ptr, UInt(len - 1))
        }

        return true
    }
}

// MARK: NSMenuItemValidation

extension Ghostty.SurfaceView: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(pasteSelection):
            let pb = NSPasteboard.ghosttySelection
            guard let str = pb.getOpinionatedStringContents() else { return false }
            return !str.isEmpty

        case #selector(findHide):
            return searchState != nil

        case #selector(toggleReadonly):
            item.state = readonly ? .on : .off
            return true

        case #selector(copy(_:)):
            // We only enable copy menu item when there're actual selected text
            if let text = self.accessibilitySelectedText(), text.count > 0 {
                return true
            } else {
                return false
            }

        default:
            return true
        }
    }
}

// MARK: NSDraggingDestination

extension Ghostty.SurfaceView {
    static let dropTypes: Set<NSPasteboard.PasteboardType> = [
        .string,
        .fileURL,
    ]

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let types = sender.draggingPasteboard.types else { return [] }

        // If the dragging object contains none of our types then we return none.
        // This shouldn't happen because AppKit should guarantee that we only
        // receive types we registered for but its good to check.
        if Set(types).isDisjoint(with: Self.dropTypes) {
            return []
        }

        // We use copy to get the proper icon
        return .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let pb = sender.draggingPasteboard
        if handleRemoteSSHImageDropIfNeeded(from: pb) {
            return true
        }
        TerminalStagedImageStore.shared.recordDraggedPasteboard(pb, forSurface: self.id)

        let content = pb.getOpinionatedStringContents()

        if let content {
            DispatchQueue.main.async {
                // Dropped text is untrusted, so it goes through the same
                // paste protection as a clipboard paste.
                self.surfaceModel?.pasteText(content)
            }
            return true
        }

        return false
    }
}

// MARK: Remote SSH Image Upload

struct RemoteSSHImageUploadState: Equatable {
    enum Phase: Equatable {
        case uploading(host: String, count: Int, progress: Double)
        case succeeded(host: String, remotePath: String, count: Int)
        case failed(host: String, message: String)
    }

    let id: UUID
    let phase: Phase
    let localFallbackPaths: [String]
}

extension Ghostty.SurfaceView {
    @MainActor
    func handleRemoteSSHImagePasteIfNeeded(from pasteboard: NSPasteboard) -> Bool {
        guard case .remote(let endpoint) = sshConnectionState else { return false }
        let payload = AgentComposerAttachmentStore.preferredPastePayload(from: pasteboard)
        switch payload {
        case .imagePNG(let pngData):
            let displayHost = remoteHostName ?? endpoint.groupLabel
            guard let prepared = Self.prepareClipboardImageForRemoteUpload(pngData) else {
                presentRemoteUploadFailure(
                    host: displayHost,
                    message: String(localized: "Unsupported or corrupted image data"),
                    localFallbackPaths: []
                )
                return true
            }
            TerminalStagedImageStore.shared.recordClipboardIfImage(from: pasteboard, forSurface: self.id)
            startRemoteSSHImageUpload(items: [prepared], displayHost: displayHost)
            return true

        case .fileURLs(let urls):
            guard !urls.isEmpty, urls.allSatisfy(AgentComposerAttachmentStore.isImageURL) else {
                return false
            }
            let displayHost = remoteHostName ?? endpoint.groupLabel
            TerminalStagedImageStore.shared.recordClipboardIfImage(from: pasteboard, forSurface: self.id)
            startRemoteSSHImageUpload(fileURLs: urls, displayHost: displayHost)
            return true

        case .promptBundle, .plainText:
            return false
        }
    }

    @MainActor
    func handleRemoteSSHImageDropIfNeeded(from pasteboard: NSPasteboard) -> Bool {
        guard case .remote(let endpoint) = sshConnectionState else { return false }
        let urls = AgentComposerAttachmentStore.fileURLs(from: pasteboard)
        guard !urls.isEmpty, urls.allSatisfy(AgentComposerAttachmentStore.isImageURL) else {
            return false
        }
        let displayHost = remoteHostName ?? endpoint.groupLabel
        TerminalStagedImageStore.shared.recordDraggedPasteboard(pasteboard, forSurface: self.id)
        startRemoteSSHImageUpload(fileURLs: urls, displayHost: displayHost)
        return true
    }

    @MainActor
    func cancelRemoteImageUpload(useLocalPath: Bool) {
        let fallbackPaths = remoteImageUploadState?.localFallbackPaths ?? []
        remoteImageUploadTask?.cancel()
        remoteImageUploadTask = nil
        remoteImageUploadDismissTask?.cancel()
        remoteImageUploadDismissTask = nil
        remoteImageUploadState = nil

        if useLocalPath, !fallbackPaths.isEmpty {
            pasteFormattedPathsToTerminal(fallbackPaths)
            flushPendingEnterIfNeeded()
        } else {
            clearPendingEnterAfterRemoteImageUpload()
        }
    }

    @MainActor
    func pasteLocalFallbackForFailedRemoteUpload() {
        let fallbackPaths = remoteImageUploadState?.localFallbackPaths ?? []
        dismissRemoteImageUploadBanner()
        guard !fallbackPaths.isEmpty else { return }
        pasteFormattedPathsToTerminal(fallbackPaths)
    }

    @MainActor
    func dismissRemoteImageUploadBanner() {
        remoteImageUploadDismissTask?.cancel()
        remoteImageUploadDismissTask = nil
        remoteImageUploadState = nil
    }

    @MainActor
    private func queueEnterForPendingRemoteImageUpload() {
        pendingEnterAfterRemoteImageUpload = true
        pendingEnterTimeoutTask?.cancel()
        pendingEnterTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            self.pendingEnterAfterRemoteImageUpload = false
            self.pendingEnterTimeoutTask = nil
        }
    }

    @MainActor
    private func flushPendingEnterIfNeeded() {
        let shouldSend = pendingEnterAfterRemoteImageUpload
        clearPendingEnterAfterRemoteImageUpload()
        guard shouldSend else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
            self?.surfaceModel?.sendText(String(UnicodeScalar(0x0D)))
        }
    }

    @MainActor
    private func clearPendingEnterAfterRemoteImageUpload() {
        pendingEnterAfterRemoteImageUpload = false
        pendingEnterTimeoutTask?.cancel()
        pendingEnterTimeoutTask = nil
    }

    @MainActor
    private func pasteFormattedPathsToTerminal(_ paths: [String]) {
        let formatted = paths
            .map { RemoteSSHChannelProtocol.formatPathForTerminalPaste($0) }
            .joined(separator: " ")
        guard !formatted.isEmpty else { return }
        surfaceModel?.pasteText(formatted)
    }

    @MainActor
    private func startRemoteSSHImageUpload(fileURLs: [URL], displayHost: String) {
        let localPaths = fileURLs.map { $0.path(percentEncoded: false) }
        var prepared: [RemoteSSHPreparedImage] = []
        var totalBytes = 0

        for url in fileURLs {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                presentRemoteUploadFailure(
                    host: displayHost,
                    message: String(localized: "Failed to read local image file"),
                    localFallbackPaths: localPaths
                )
                return
            }
            if data.count > RemoteSSHChannelProtocol.maxSingleImageBytes {
                presentRemoteUploadFailure(
                    host: displayHost,
                    message: RemoteSSHChannelError.payloadTooLarge(
                        bytes: data.count,
                        limit: RemoteSSHChannelProtocol.maxSingleImageBytes
                    ).localizedDescription,
                    localFallbackPaths: localPaths
                )
                return
            }
            totalBytes += data.count
            if totalBytes > RemoteSSHChannelProtocol.maxBatchImageBytes {
                presentRemoteUploadFailure(
                    host: displayHost,
                    message: RemoteSSHChannelError.batchTooLarge(
                        bytes: totalBytes,
                        limit: RemoteSSHChannelProtocol.maxBatchImageBytes
                    ).localizedDescription,
                    localFallbackPaths: localPaths
                )
                return
            }
            guard let detectedExt = RemoteSSHChannelProtocol.detectImageExtension(from: data) else {
                presentRemoteUploadFailure(
                    host: displayHost,
                    message: RemoteSSHChannelError.invalidImageData.localizedDescription,
                    localFallbackPaths: localPaths
                )
                return
            }
            let ext = url.pathExtension.isEmpty ? detectedExt : url.pathExtension.lowercased()
            prepared.append(RemoteSSHPreparedImage(localURL: url, data: data, fileExtension: ext))
        }

        startRemoteSSHImageUpload(items: prepared, displayHost: displayHost)
    }

    @MainActor
    private func startRemoteSSHImageUpload(items: [RemoteSSHPreparedImage], displayHost: String) {
        guard !items.isEmpty else { return }
        let localPaths = items.map { $0.localURL.path(percentEncoded: false) }

        let surfaceId = self.id.uuidString
        let remoteEndpoint = WorkspaceTargetResolver.resolve(for: self)?.remoteEndpoint
        guard RemoteWorkspaceFS.hasLiveRemoteUploadTransport(
            surfaceId: surfaceId,
            endpoint: remoteEndpoint
        ) else {
            presentRemoteUploadFailure(
                host: displayHost,
                message: String(localized: "Remote upload unavailable (SSH ControlMaster connection is not ready)"),
                localFallbackPaths: localPaths
            )
            return
        }

        remoteImageUploadTask?.cancel()
        remoteImageUploadDismissTask?.cancel()
        clearPendingEnterAfterRemoteImageUpload()

        let uploadSessionId = UUID()
        let count = items.count
        remoteImageUploadState = RemoteSSHImageUploadState(
            id: uploadSessionId,
            phase: .uploading(host: displayHost, count: count, progress: 0),
            localFallbackPaths: localPaths
        )

        remoteImageUploadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var uploadedPaths: [String] = []
            let totalBytes = max(1, items.reduce(0) { $0 + $1.data.count })
            var completedBytes = 0

            do {
                for item in items {
                    try Task.checkCancellation()
                    let itemSize = item.data.count
                    let res = try await RemoteWorkspaceFS.uploadImage(
                        data: item.data,
                        preferredExtension: item.fileExtension,
                        surfaceId: surfaceId,
                        endpoint: remoteEndpoint,
                        timeout: 30
                    )
                    completedBytes += itemSize
                    uploadedPaths.append(res.remotePath)
                    let overall = min(1.0, Double(completedBytes) / Double(totalBytes))
                    if self.remoteImageUploadState?.id == uploadSessionId {
                        self.remoteImageUploadState = RemoteSSHImageUploadState(
                            id: uploadSessionId,
                            phase: .uploading(host: displayHost, count: count, progress: overall),
                            localFallbackPaths: localPaths
                        )
                    }
                }

                guard !Task.isCancelled else { return }
                self.remoteImageUploadTask = nil
                self.pasteFormattedPathsToTerminal(uploadedPaths)
                self.flushPendingEnterIfNeeded()

                let primaryRemote = uploadedPaths.first ?? ""
                self.remoteImageUploadState = RemoteSSHImageUploadState(
                    id: uploadSessionId,
                    phase: .succeeded(host: displayHost, remotePath: primaryRemote, count: uploadedPaths.count),
                    localFallbackPaths: localPaths
                )
                self.scheduleRemoteUploadBannerAutoDismiss(id: uploadSessionId, after: .milliseconds(2200))
            } catch is CancellationError {
                self.remoteImageUploadTask = nil
                self.clearPendingEnterAfterRemoteImageUpload()
            } catch RemoteSSHChannelError.cancelled {
                self.remoteImageUploadTask = nil
                self.clearPendingEnterAfterRemoteImageUpload()
            } catch {
                self.remoteImageUploadTask = nil
                self.clearPendingEnterAfterRemoteImageUpload()
                self.presentRemoteUploadFailure(
                    host: displayHost,
                    message: error.localizedDescription,
                    localFallbackPaths: localPaths
                )
            }
        }
    }

    @MainActor
    private func presentRemoteUploadFailure(host: String, message: String, localFallbackPaths: [String]) {
        let bannerId = UUID()
        remoteImageUploadState = RemoteSSHImageUploadState(
            id: bannerId,
            phase: .failed(host: host, message: message),
            localFallbackPaths: localFallbackPaths
        )
        scheduleRemoteUploadBannerAutoDismiss(id: bannerId, after: .seconds(8))
    }

    @MainActor
    private func scheduleRemoteUploadBannerAutoDismiss(id: UUID, after duration: Duration) {
        remoteImageUploadDismissTask?.cancel()
        remoteImageUploadDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self, self.remoteImageUploadState?.id == id else { return }
            self.remoteImageUploadState = nil
            self.remoteImageUploadDismissTask = nil
        }
    }

    /// Prepares raw clipboard PNG data for remote upload:
    /// - Preserves lossless PNG when <= 15 MiB.
    /// - Auto-re-encodes oversized Retina captures (> 15 MiB) to high-quality JPEG
    ///   (0.88, then 0.78) so they fit cleanly under the 20 MiB hard limit.
    nonisolated static func prepareClipboardImageForRemoteUpload(_ pngData: Data) -> RemoteSSHPreparedImage? {
        guard !pngData.isEmpty else { return nil }
        var uploadData = pngData
        var ext = "png"

        if uploadData.count > RemoteSSHChannelProtocol.clipboardAutoCompressThresholdBytes,
           let rep = NSBitmapImageRep(data: pngData) {
            for quality in [0.88, 0.78] {
                if let jpeg = rep.representation(
                    using: .jpeg,
                    properties: [.compressionFactor: NSNumber(value: quality)]
                ), !jpeg.isEmpty {
                    uploadData = jpeg
                    ext = "jpg"
                    if uploadData.count <= RemoteSSHChannelProtocol.maxSingleImageBytes {
                        break
                    }
                }
            }
        }

        let localURL = AgentComposerAttachmentStore.materializePastedImage(pngData)
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent(RemoteSSHChannelProtocol.makeSafeRemoteImageFilename(preferredExtension: ext))
        return RemoteSSHPreparedImage(localURL: localURL, data: uploadData, fileExtension: ext)
    }
}

// MARK: Accessibility

extension Ghostty.SurfaceView {
    /// Indicates that this view should be exposed to accessibility tools like VoiceOver.
    /// By returning true, we make the terminal surface accessible to screen readers
    /// and other assistive technologies.
    override func isAccessibilityElement() -> Bool {
         return true
     }

    /// Defines the accessibility role for this view, which helps assistive technologies
    /// understand what kind of content this view contains and how users can interact with it.
    override func accessibilityRole() -> NSAccessibility.Role? {
        /// We use .textArea because the terminal surface is essentially an editable text area
        /// where users can input commands and view output.
        return .textArea
    }

    override func accessibilityHelp() -> String? {
        return "Terminal content area"
    }

    override func accessibilityValue() -> Any? {
        return cachedScreenContents.get()
    }

    /// Returns the range of text that is currently selected in the terminal.
    /// This allows VoiceOver and other assistive technologies to understand
    /// what text the user has selected.
    override func accessibilitySelectedTextRange() -> NSRange {
        return selectedRange()
    }

    /// Returns the currently selected text as a string.
    /// This allows assistive technologies to read the selected content.
    override func accessibilitySelectedText() -> String? {
        guard let surface = self.surface else { return nil }

        // Attempt to read the selection
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }

        let str = String(cString: text.text)
        return str.isEmpty ? nil : str
    }

    /// Returns the number of characters in the terminal content.
    /// This helps assistive technologies understand the size of the content.
    override func accessibilityNumberOfCharacters() -> Int {
        let content = cachedScreenContents.get()
        return content.count
    }

    /// Returns the visible character range for the terminal.
    /// For terminals, we typically show all content as visible.
    override func accessibilityVisibleCharacterRange() -> NSRange {
        let content = cachedScreenContents.get()
        return NSRange(location: 0, length: content.count)
    }

    /// Returns the line number for a given character index.
    /// This helps assistive technologies navigate by line.
    override func accessibilityLine(for index: Int) -> Int {
        let content = cachedScreenContents.get()
        let substring = String(content.prefix(index))
        return substring.components(separatedBy: .newlines).count - 1
    }

    /// Returns a substring for the given range.
    /// This allows assistive technologies to read specific portions of the content.
    override func accessibilityString(for range: NSRange) -> String? {
        let content = cachedScreenContents.get()
        guard let swiftRange = Range(range, in: content) else { return nil }
        return String(content[swiftRange])
    }

    /// Returns an attributed string for the given range.
    ///
    /// Note: right now this only applies font information. One day it'd be nice to extend
    /// this to copy styling information as well but we need to augment Ghostty core to
    /// expose that.
    ///
    /// This provides styling information to assistive technologies.
    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        guard let surface = self.surface else { return nil }
        guard let plainString = accessibilityString(for: range) else { return nil }

        var attributes: [NSAttributedString.Key: Any] = [:]

        // Try to get the font from the surface
        if let fontRaw = ghostty_surface_quicklook_font(surface) {
            let font = Unmanaged<CTFont>.fromOpaque(fontRaw)
            attributes[.font] = font.takeUnretainedValue()
            font.release()
        }

        return NSAttributedString(string: plainString, attributes: attributes)
    }

}

// MARK: Antigravity Attachment Click Preview

extension Ghostty.SurfaceView {
    private func isAntigravitySurface() -> Bool {
        if let match = AdeckHUDManager.shared.session(forSurfaceId: id.uuidString),
           !match.session.isRemote,
           SessionSnapshot.normalizedSupportedSource(match.session.source) == "google-antigravity" {
            return true
        }
        if let path = surfaceModel?.foregroundExecutablePath,
           !path.isEmpty,
           CLIProcessResolver.inferSource(ancestry: [(pid: 1, executablePath: path)]) == "google-antigravity" {
            return true
        }
        return false
    }

    private func isPasteKeyChord(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        guard mods == .command || mods == .control else { return false }
        return event.charactersIgnoringModifiers?.lowercased() == "v"
    }

    /// Attachment chips require Command alone (matching Ghostty's `ctrlOrSuper`
    /// link hover/click modifier on macOS used by URLs and `[Image #N]` chips).
    nonisolated static func isAttachmentLinkModifierActive(
        _ modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        modifierFlags.intersection([.command, .control, .option, .shift]) == .command
    }

    private func clearAttachmentHoverState() {
        lastAttachmentHoverRow = nil
        lastAttachmentHoverChip = nil
        if isHoveringAttachmentChip {
            isHoveringAttachmentChip = false
            pointerStyle = corePointerStyle
        }
    }

    private func currentMouseLocationInSurface() -> NSPoint? {
        if let mouseLocationInSurface {
            return mouseLocationInSurface
        }
        guard let window, let contentView = window.contentView else { return nil }
        let windowPoint = window.mouseLocationOutsideOfEventStream
        let contentPoint = contentView.convert(windowPoint, from: nil)
        guard contentView.hitTest(contentPoint) === self else { return nil }
        let pos = convert(windowPoint, from: nil)
        guard bounds.contains(pos) else { return nil }
        return pos
    }

    private func updateAttachmentHoverForCurrentMouse(modifierFlags: NSEvent.ModifierFlags) {
        guard Self.isAttachmentLinkModifierActive(modifierFlags),
              let pos = currentMouseLocationInSurface() else {
            clearAttachmentHoverState()
            return
        }
        updateAttachmentHoverCursor(at: pos, modifierFlags: modifierFlags)
    }

    private func updateAttachmentHoverCursor(
        at pointInView: NSPoint,
        modifierFlags: NSEvent.ModifierFlags
    ) {
        guard Self.isAttachmentLinkModifierActive(modifierFlags) else {
            clearAttachmentHoverState()
            return
        }

        if NSEvent.pressedMouseButtons != 0 {
            guard let downPoint = pendingAttachmentClickDownPoint,
                  hypot(pointInView.x - downPoint.x, pointInView.y - downPoint.y) <= 4.0 else {
                clearAttachmentHoverState()
                return
            }
        }

        guard isAntigravitySurface(),
              let cell = surfaceCellPosition(for: pointInView) else {
            clearAttachmentHoverState()
            return
        }

        let now = Date()
        let chip: TerminalAttachmentChip?
        if lastAttachmentHoverRow == cell.row,
           now.timeIntervalSince(lastAttachmentHoverCheckedAt) < 0.25 {
            chip = lastAttachmentHoverChip
        } else {
            lastAttachmentHoverRow = cell.row
            lastAttachmentHoverCheckedAt = now
            let rowText = readViewportRow(cell.row, columns: cell.cols) ?? ""
            chip = TerminalAttachmentChip.parse(rowText: rowText)
            lastAttachmentHoverChip = chip
        }

        let hoveringChip = chip?.columnRange.contains(cell.col) == true
        if hoveringChip != isHoveringAttachmentChip {
            isHoveringAttachmentChip = hoveringChip
            pointerStyle = hoveringChip ? .link : corePointerStyle
        }
    }

    @discardableResult
    private func openAntigravityAttachmentIfHit(at pointInView: NSPoint) -> Bool {
        guard isAntigravitySurface(),
              let cell = surfaceCellPosition(for: pointInView),
              let rowText = readViewportRow(cell.row, columns: cell.cols),
              let chip = TerminalAttachmentChip.parse(rowText: rowText),
              chip.columnRange.contains(cell.col) else {
            return false
        }

        var rowsAbove: [String] = []
        if case .sentMedia = chip.kind, cell.row > 0 {
            let startRow = max(0, cell.row - 12)
            for rowIndex in startRow..<cell.row {
                if let text = readViewportRow(rowIndex, columns: cell.cols) {
                    rowsAbove.append(text)
                }
            }
        }

        let context = TerminalAntigravityImageResolver.captureContext(forSurface: self.id)
        let anchorWindow = self.window
        Task { @MainActor [weak anchorWindow] in
            let urls = await TerminalAntigravityImageResolver.resolveOffMain(
                chip: chip,
                rowsAbove: rowsAbove,
                context: context
            )
            guard !urls.isEmpty else { return }

            for url in urls {
                FilePreviewController.shared.present(
                    url: url,
                    systemOpenKind: .auto,
                    over: anchorWindow,
                    fallbackToSystemOpen: true
                )
            }
        }
        return true
    }

    private func surfaceCellPosition(for pointInView: NSPoint) -> (col: Int, row: Int, cols: Int, rows: Int)? {
        guard let surface = self.surface else { return nil }
        let size = ghostty_surface_size(surface)
        let cols = Int(size.columns)
        let rows = Int(size.rows)
        guard cols > 0, rows > 0, size.cell_width_px > 0, size.cell_height_px > 0 else {
            return nil
        }

        let scale = Double(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        let xPx = Double(pointInView.x) * scale
        let yPx = Double(frame.height - pointInView.y) * scale

        let gridWidthPx = Double(cols) * Double(size.cell_width_px)
        let gridHeightPx = Double(rows) * Double(size.cell_height_px)
        let padX = max(0, (Double(size.width_px) - gridWidthPx) / 2.0)
        let padY = max(0, (Double(size.height_px) - gridHeightPx) / 2.0)

        let col = Int((xPx - padX) / Double(size.cell_width_px))
        let row = Int((yPx - padY) / Double(size.cell_height_px))
        guard col >= 0, col < cols, row >= 0, row < rows else { return nil }
        return (col: col, row: row, cols: cols, rows: rows)
    }

    private func readViewportRow(_ row: Int, columns: Int) -> String? {
        guard let surface = self.surface, row >= 0, columns > 0 else { return nil }
        var text = ghostty_text_s()
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(
                tag: GHOSTTY_POINT_VIEWPORT,
                coord: GHOSTTY_POINT_COORD_EXACT,
                x: 0,
                y: UInt32(row)
            ),
            bottom_right: ghostty_point_s(
                tag: GHOSTTY_POINT_VIEWPORT,
                coord: GHOSTTY_POINT_COORD_EXACT,
                x: UInt32(columns - 1),
                y: UInt32(row)
            ),
            rectangle: false
        )
        guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        return String(cString: text.text)
    }
}

/// Caches a value for some period of time, evicting it automatically when that time expires.
/// We use this to cache our surface content. This probably should be extracted some day
/// to a more generic helper.
class CachedValue<T> {
    private let lock = NSLock()
    private var value: T?
    private let fetch: () -> T
    private let duration: Duration
    private var expiryTask: Task<Void, Never>?

    init(duration: Duration, fetch: @escaping () -> T) {
        self.duration = duration
        self.fetch = fetch
    }

    deinit {
        lock.lock()
        expiryTask?.cancel()
        lock.unlock()
    }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }

        if let value {
            return value
        }

        // We don't have a value (or it expired). Fetch and store.
        let result = fetch()
        let now = ContinuousClock.now
        let expires = now + duration
        self.value = result

        // Schedule a task to clear the value
        expiryTask = Task { [weak self] in
            do {
                try await Task.sleep(until: expires)
                self?.expire()
            } catch {
                // Task was cancelled, do nothing
            }
        }

        return result
    }

    private func expire() {
        lock.lock()
        defer { lock.unlock() }

        value = nil
        expiryTask = nil
    }
}

/// Check if a UTF16 text is a single lead surrogate character
struct LeadSurrogate {
    let char: UTF16Char

    init?(_ text: NSString) {
        guard text.length == 1 else {
            return nil
        }
        let char = text.character(at: 0)
        if UTF16.isLeadSurrogate(char) {
            self.char = char
        } else {
            return nil
        }
    }

    func encode(trail: TrailSurrogate) -> String {
        String(decoding: [char, trail.char], as: UTF16.self)
    }
}

/// Check if a UTF16 text is a single trail surrogate character
struct TrailSurrogate {
    let char: UTF16Char

    init?(_ text: NSString) {
        guard text.length == 1 else {
            return nil
        }
        let char = text.character(at: 0)
        if UTF16.isTrailSurrogate(char) {
            self.char = char
        } else {
            return nil
        }
    }
}
