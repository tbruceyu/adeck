import AppKit
import AdeckHUD
import AdeckCore
import Combine
import GhosttyKit
import SwiftUI

/// The base class for all standalone, "normal" terminal windows. This sets the basic
/// style and configuration of the window based on the app configuration.
class TerminalWindow: NSWindow {
    enum TitlebarLayout {
        static let titlebarButtonWidth: CGFloat = 24
        static let controlSpacing: CGFloat = 4
        static let sidebarLeading: CGFloat = 88
        static let sidebarTrailing: CGFloat = 10
        static let accessorySpacing: CGFloat = 8
        static let titleHorizontalPadding: CGFloat = 12
        static let trafficLightsTrailing: CGFloat = 78
        static let hiddenButtonsLeadingMargin: CGFloat = 16
        static let resetZoomAccessoryWidth: CGFloat = 30
        static let globalStatusFallbackWidth: CGFloat = 104

        static func sidebarReservation(measuredControlsWidth: CGFloat = 0) -> CGFloat {
            if measuredControlsWidth > 0 {
                return measuredControlsWidth + sidebarTrailing + accessorySpacing
            }
            return globalStatusFallbackWidth
                + controlSpacing
                + titlebarButtonWidth
                + sidebarTrailing
                + accessorySpacing
        }

        static func leadingTitleInset(
            showsLeftSidebarButton: Bool,
            hidesWindowButtons: Bool
        ) -> CGFloat {
            if showsLeftSidebarButton {
                return sidebarLeading + titlebarButtonWidth + titleHorizontalPadding
            }
            if hidesWindowButtons {
                return hiddenButtonsLeadingMargin
            }
            return trafficLightsTrailing + titleHorizontalPadding
        }

        static func trailingTitleInset(
            measuredControlsWidth: CGFloat,
            updatePillWidth: CGFloat,
            supportsUpdateAccessory: Bool,
            includesResetZoomAccessory: Bool,
            isSurfaceZoomed: Bool,
            measuredRightOccupancy: CGFloat = 0
        ) -> CGFloat {
            let controlsReservation = sidebarReservation(
                measuredControlsWidth: measuredControlsWidth
            )
            let visibleUpdatePillWidth = (supportsUpdateAccessory && updatePillWidth > 0)
                ? updatePillWidth
                : 0
            let resetZoomWidth = (includesResetZoomAccessory && isSurfaceZoomed)
                ? resetZoomAccessoryWidth
                : 0
            let modelOccupiedFromRight: CGFloat
            if visibleUpdatePillWidth > 0 {
                modelOccupiedFromRight = controlsReservation + visibleUpdatePillWidth + resetZoomWidth
            } else {
                modelOccupiedFromRight = (controlsReservation - accessorySpacing) + resetZoomWidth
            }
            let effectiveOccupied = max(modelOccupiedFromRight, measuredRightOccupancy)
            return effectiveOccupied + titleHorizontalPadding
        }
    }

    /// Posted when a terminal window awakes from nib.
    static let terminalDidAwake = Notification.Name("TerminalWindowDidAwake")

    /// Posted when a terminal window will close
    static let terminalWillCloseNotification = Notification.Name("TerminalWindowWillClose")

    /// This is the key in UserDefaults to use for the default `level` value. This is
    /// used by the manual float on top menu item feature.
    static let defaultLevelKey: String = "TerminalDefaultLevel"

    /// The view model for SwiftUI views
    private var viewModel = ViewModel()

    /// Non-conflicting accessor for `TabGroupChromeCoordinator` shared titlebar controls.
    var titlebarViewModel: ViewModel { viewModel }

    /// Reset split zoom button in titlebar
    private let resetZoomAccessory = NSTitlebarAccessoryViewController()

    /// Update notification UI in titlebar
    private let updateAccessory = NSTitlebarAccessoryViewController()

    /// Sidebar toggles installed in the titlebar without extending the rails into it.
    private var leftSidebarTitlebarView: NSView?
    private var rightSidebarTitlebarView: NSView?
    private var centeredTitleLabel: CenteredTerminalTitleLabel?
    private var verticalSidebarControlsEnabled = false
    private var rightControlsWidthObserver: AnyCancellable?

    /// Visual indicator that mirrors the selected tab color.
    private lazy var tabColorIndicator: NSHostingView<TabColorIndicatorView> = {
        let view = NSHostingView(rootView: TabColorIndicatorView(tabColor: tabColor))
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    /// The configuration derived from the Ghostty config so we don't need to rely on references.
    private(set) var derivedConfig: DerivedConfig = .init()

    /// Sets up our tab context menu
    private var tabMenuObserver: NSObjectProtocol?

    /// Handles inline tab title editing for this host window.
    private(set) lazy var tabTitleEditor = TabTitleEditor(
        hostWindow: self,
        delegate: self
    )

    /// Whether this window supports the update accessory. If this is false, then views within this
    /// window should determine how to show update notifications.
    var supportsUpdateAccessory: Bool {
        // Native window supports it.
        true
    }

    /// Glass effect view for liquid glass background when transparency is enabled
    private var glassEffectView: NSView?

    /// Gets the terminal controller from the window controller.
    var terminalController: TerminalController? {
        windowController as? TerminalController
    }

    /// The color assigned to this window's tab. Setting this updates the tab color indicator
    /// and marks the window's restorable state as dirty.
    var tabColor: TerminalTabColor = .none {
        didSet {
            guard tabColor != oldValue else { return }
            tabColorIndicator.rootView = TabColorIndicatorView(tabColor: tabColor)
            invalidateRestorableState()
        }
    }

    // MARK: NSWindow Overrides

    override var toolbar: NSToolbar? {
        didSet {
            DispatchQueue.main.async {
                // When we have a toolbar, our SwiftUI view needs to know for layout
                self.viewModel.hasToolbar = self.toolbar != nil
            }
        }
    }

    override func awakeFromNib() {
        // Notify that this terminal window has loaded
        NotificationCenter.default.post(name: Self.terminalDidAwake, object: self)

        // This is fragile, but there doesn't seem to be an official API for customizing
        // native tab bar menus.
        tabMenuObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name(rawValue: "NSMenuWillOpenNotification"),
            object: nil,
            queue: .main
        ) { [weak self] n in
            guard let self, let menu = n.object as? NSMenu else { return }
            self.configureTabContextMenuIfNeeded(menu)
        }

        // This is required so that window restoration properly creates our tabs
        // again. I'm not sure why this is required. If you don't do this, then
        // tabs restore as separate windows.
        tabbingMode = .preferred
        DispatchQueue.main.async {
            self.tabbingMode = .automatic
        }

        // All new windows are based on the app config at the time of creation.
        guard let appDelegate = NSApp.delegate as? AppDelegate else { return }
        let config = appDelegate.ghostty.config

        // Setup our initial config
        derivedConfig = .init(config)

        // If there is a hardcoded title in the configuration, we set that
        // immediately. Future `set_title` apprt actions will override this
        // if necessary but this ensures our window loads with the proper
        // title immediately rather than on another event loop tick (see #5934)
        if let title = derivedConfig.title {
            self.title = title
        }

        // If window decorations are disabled, remove our title
        if !config.windowDecorations { styleMask.remove(.titled) }

        // NOTE: setInitialWindowPosition is NOT called here because subclass
        // awakeFromNib may add decorations (e.g. toolbar for tabs style) that
        // change the frame. It is called from TerminalController.windowDidLoad
        // after the window is fully set up.

        // If our traffic buttons should be hidden, then hide them
        if config.macosWindowButtons == .hidden {
            hideWindowButtons()
        }

        // Create our reset zoom titlebar accessory. We have to have a title
        // to do this or AppKit triggers an assertion.
        if styleMask.contains(.titled) {
            resetZoomAccessory.layoutAttribute = .right
            resetZoomAccessory.view = NSHostingView(rootView: ResetZoomAccessoryView(
                viewModel: viewModel,
                action: { [weak self] in
                    guard let self else { return }
                    self.terminalController?.splitZoom(self)
                }))
            addTitlebarAccessoryViewController(resetZoomAccessory)
            resetZoomAccessory.view.translatesAutoresizingMaskIntoConstraints = false

            // Create update notification accessory
            if supportsUpdateAccessory {
                updateAccessory.layoutAttribute = .right
                let updateView = NonDraggableHostingView(rootView: UpdateAccessoryView(
                    viewModel: viewModel,
                    model: appDelegate.updateViewModel
                ))
                updateView.sizingOptions = [.intrinsicContentSize]
                updateView.onLayout = { [weak self] in
                    self?.refreshCenteredTitleInsets()
                }
                updateAccessory.view = updateView
                addTitlebarAccessoryViewController(updateAccessory)
                updateAccessory.view.translatesAutoresizingMaskIntoConstraints = false
            }

            DispatchQueue.main.async { [weak self] in
                self?.installLeftSidebarTitlebarButtonIfNeeded()
                self?.installRightSidebarTitlebarButtonIfNeeded()
                self?.syncWindowTitleAppearance()
            }

            // Combine `@Published` emits in `willSet` before the stored properties
            // mutate, so forward the emitted values directly instead of re-reading
            // `viewModel.*` (which would see stale widths).
            installRightControlsWidthObserverIfNeeded()
        }

        // Setup the accessory view for tabs that shows our keyboard shortcuts,
        // zoomed state, etc. Note I tried to use SwiftUI here but ran into issues
        // where buttons were not clickable on macOS 15.
        tabColorIndicator.rootView = TabColorIndicatorView(tabColor: tabColor)

        let stackView = NSStackView()
        stackView.orientation = .horizontal
        stackView.setHuggingPriority(.defaultHigh, for: .horizontal)
        stackView.spacing = 4
        stackView.alignment = .centerY
        stackView.addArrangedSubview(tabColorIndicator)
        stackView.addArrangedSubview(keyEquivalentLabel)
        stackView.addArrangedSubview(resetZoomTabButton)
        tab.accessoryView = stackView

        // Get our saved level
        level = UserDefaults.ghostty.value(forKey: Self.defaultLevelKey) as? NSWindow.Level ?? .normal
    }

    // Both of these must be true for windows without decorations to be able to
    // still become key/main and receive events.
    override var canBecomeKey: Bool { return true }
    override var canBecomeMain: Bool { return true }

    override func selectPreviousTab(_ sender: Any?) {
        if let controller = terminalController, controller.usesVerticalTabs {
            _ = controller.selectTab(tab: GHOSTTY_GOTO_TAB_PREVIOUS, requireKeyWindow: false)
            return
        }
        if terminalController?.selectTab(tab: GHOSTTY_GOTO_TAB_PREVIOUS, requireKeyWindow: false) == true {
            return
        }
        super.selectPreviousTab(sender)
    }

    override func selectNextTab(_ sender: Any?) {
        if let controller = terminalController, controller.usesVerticalTabs {
            _ = controller.selectTab(tab: GHOSTTY_GOTO_TAB_NEXT, requireKeyWindow: false)
            return
        }
        if terminalController?.selectTab(tab: GHOSTTY_GOTO_TAB_NEXT, requireKeyWindow: false) == true {
            return
        }
        super.selectNextTab(sender)
    }

    /// True only when the window's first responder is a visible, uncovered
    /// `Ghostty.SurfaceView` that can receive AppKit key equivalents.
    ///
    /// When the backing terminal surface is hidden behind full-tab Visual Agent
    /// Mode or an AdeckDaemon overlay, AppKit skips hidden views during
    /// `performKeyEquivalent`, so window-level shortcuts must treat focus as
    /// non-surface.
    var hasActiveVisibleSurfaceResponder: Bool {
        guard let surfaceView = firstResponder as? Ghostty.SurfaceView else {
            return false
        }
        guard !surfaceView.isHiddenOrHasHiddenAncestor else {
            return false
        }
        if terminalController?.isTerminalCoveredByToolTab == true {
            return false
        }
        return true
    }

    /// Recognizes standard macOS Cmd+Shift+[ / Cmd+Shift+] tab cycling when
    /// focus is outside a visible `Ghostty.SurfaceView` (e.g. Visual Agent
    /// canvas, right sidebar, composer, editor, AdeckDaemon view, or a deferred
    /// tab) so it always follows the left rail's visual order instead of
    /// AppKit's raw tabGroup order, including under CJK/non-Latin IMEs.
    static func nonSurfaceTabNavigationAction(for event: NSEvent) -> ghostty_action_goto_tab_e? {
        guard event.type == .keyDown else { return nil }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard mods == [.command, .shift] else { return nil }

        if let chars = event.charactersIgnoringModifiers, !chars.isEmpty {
            switch chars {
            case "[", "{", "【", "「", "『":
                return GHOSTTY_GOTO_TAB_PREVIOUS
            case "]", "}", "】", "」", "』":
                return GHOSTTY_GOTO_TAB_NEXT
            default:
                // Respect concrete non-bracket ASCII characters reported by
                // non-ANSI Latin layouts (e.g. `+` on keyCode 30 in German
                // QWERTZ) rather than falling back to ANSI hardware keyCodes.
                if chars.unicodeScalars.allSatisfy({ $0.value <= 0x7F }) {
                    return nil
                }
            }
        }

        // Non-Latin IMEs (Chinese, Japanese, Korean, Cyrillic, etc.) may report
        // non-ASCII or empty `charactersIgnoringModifiers`. Resolve against the
        // underlying ASCII-capable keyboard layout first, matching macOS shortcut
        // dispatch, then fall back to ANSI `[` (33) / `]` (30) key codes.
        if let ascii = KeyboardLayout.asciiCapableCharacter(forKeyCode: event.keyCode) {
            switch ascii {
            case "[", "{":
                return GHOSTTY_GOTO_TAB_PREVIOUS
            case "]", "}":
                return GHOSTTY_GOTO_TAB_NEXT
            default:
                if ascii.unicodeScalars.allSatisfy({ $0.value <= 0x7F }) {
                    return nil
                }
            }
        }

        switch event.keyCode {
        case 33: // kVK_ANSI_LeftBracket
            return GHOSTTY_GOTO_TAB_PREVIOUS
        case 30: // kVK_ANSI_RightBracket
            return GHOSTTY_GOTO_TAB_NEXT
        default:
            return nil
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if attachedSheet == nil,
           !hasActiveVisibleSurfaceResponder,
           let tabAction = Self.nonSurfaceTabNavigationAction(for: event),
           let controller = terminalController {
            if controller.selectTab(tab: tabAction) {
                return true
            }
            if controller.usesVerticalTabs, (tabGroup?.windows.count ?? 0) > 1 {
                return true
            }
        }
        let railStore = AdeckDaemonRailWorkspaceStore.shared
        let isAdeckDaemonActive = railStore.isPresentingAdeckDaemon(for: self)
            || railStore.isShowingHistoryPage(for: self)
        let isVisualAgentActive = terminalController?.visualAgentPresentation != nil
            || terminalController?.paneVisualAgentSessions.isEmpty == false
        if (isAdeckDaemonActive || isVisualAgentActive), !hasActiveVisibleSurfaceResponder {
            if StandardTextEditingShortcuts.route(event, in: self) {
                return true
            }
            if isAdeckDaemonActive,
               attachedSheet == nil,
               railStore.isPresentingAdeckDaemon(for: self),
               CommandEnterShortcut.shouldSubmit(for: event, in: self),
               AdeckDaemonStore.shared.canSubmit {
                if let convID = railStore.presentedConversationID(for: self),
                   AdeckDaemonStore.shared.selectedConversationID != convID {
                    AdeckDaemonStore.shared.selectSession(convID)
                }
                AdeckDaemonStore.shared.sendMessage()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if (event.type == .leftMouseDown || event.type == .rightMouseDown),
           terminalController?.usesVerticalTabs == true {
            terminalController?.applyVerticalTabsStyleIfNeeded()
        }
        if attachedSheet == nil,
           EscapeClosableWindow.shouldDismiss(for: event),
           !hasActiveVisibleSurfaceResponder,
           AdeckDaemonRailWorkspaceStore.shared.handleEscape(for: self) {
            return
        }
        if tabTitleEditor.handleMouseDown(event) {
            return
        }

        if tabTitleEditor.handleRightMouseDown(event) {
            return
        }

        super.sendEvent(event)
    }

    override func close() {
        stopStatusSpinner()
        tabTitleEditor.finishEditing(commit: true)
        NotificationCenter.default.post(name: Self.terminalWillCloseNotification, object: self)
        super.close()
    }

    override func becomeKey() {
        super.becomeKey()
        resetZoomTabButton.contentTintColor = AdeckHighlight.nsAccent
        syncWindowTitleAppearance()
        (NSApp.delegate as? AppDelegate)?.updateEditMenuForTextInput(
            firstResponder is NSText || firstResponder is WincInlineMarkdownNSView
        )
    }

    override func resignKey() {
        super.resignKey()
        resetZoomTabButton.contentTintColor = .secondaryLabelColor
        syncWindowTitleAppearance()
        tabTitleEditor.finishEditing(commit: true)
        TabHoverDetailController.shared.dismiss()
    }

    override func becomeMain() {
        super.becomeMain()

        // Its possible we miss the accessory titlebar call so we check again
        // whenever the window becomes main. Both of these are idempotent.
        if tabBarView != nil {
            tabBarDidAppear()
        } else {
            tabBarDidDisappear()
        }
        viewModel.isMainWindow = true
        installLeftSidebarTitlebarButtonIfNeeded()
        installRightSidebarTitlebarButtonIfNeeded()
        syncWindowTitleAppearance()
    }

    override func resignMain() {
        super.resignMain()
        viewModel.isMainWindow = false
        syncWindowTitleAppearance()
        DispatchQueue.main.async { [weak self] in
            self?.pruneHiddenBackgroundTabTitlebarControlsIfNeeded()
        }
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let result = super.makeFirstResponder(responder)

        // When a native text input (e.g. the search/find field or an inline tab-title
        // editor) becomes the first responder, the terminal surface yields focus and won't
        // route the standard editing shortcuts. Install/remove the macOS-standard
        // Cmd+X/C/V/A equivalents on the Edit menu accordingly. The field editor is an
        // NSText (NSTextView) subclass; the terminal SurfaceView is not.
        if isKeyWindow {
            (NSApp.delegate as? AppDelegate)?.updateEditMenuForTextInput(
                firstResponder is NSText || firstResponder is WincInlineMarkdownNSView
            )
        }

        return result
    }

    @discardableResult
    func beginInlineTabTitleEdit(for targetWindow: NSWindow) -> Bool {
        tabTitleEditor.beginEditing(for: targetWindow)
    }

    @objc private func renameTabFromContextMenu(_ sender: NSMenuItem) {
        let targetWindow = sender.representedObject as? NSWindow ?? self
        if beginInlineTabTitleEdit(for: targetWindow) {
            return
        }

        guard let targetController = targetWindow.windowController as? BaseTerminalController else { return }
        targetController.promptTabTitle()
    }

    override func toggleTabOverview(_ sender: Any?) {
        if let tabGroup, tabGroup.isOverviewVisible {
            TabOverviewMetricsCoordinator.shared.prepareForOverviewDismissal(for: tabGroup)
        }
        super.toggleTabOverview(sender)
    }

    override func mergeAllWindows(_ sender: Any?) {
        super.mergeAllWindows(sender)

        // It takes an event loop cycle to merge all the windows so we set a
        // short timer to relabel the tabs (issue #1902)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.terminalController?.relabelTabs()
        }
    }

    override func addTitlebarAccessoryViewController(_ childViewController: NSTitlebarAccessoryViewController) {
        super.addTitlebarAccessoryViewController(childViewController)

        // Tab bar is attached as a titlebar accessory view controller (layout bottom). We
        // can detect when it is shown or hidden by overriding add/remove and searching for
        // it. This has been verified to work on macOS 12 to 26
        if isTabBar(childViewController) {
            childViewController.identifier = Self.tabBarIdentifier

            // If the vertical tab rail is active, keep the native tab bar
            // collapsed so it doesn't reserve an empty strip above the content.
            // Hiding the accessory controller (vs. its view) reclaims the height.
            if terminalController?.usesVerticalTabs ?? false {
                childViewController.view.isHidden = true
                childViewController.isHidden = true
            }

            tabBarDidAppear()
        }
    }

    override func removeTitlebarAccessoryViewController(at index: Int) {
        if let childViewController = titlebarAccessoryViewControllers[safe: index], isTabBar(childViewController) {
            tabBarDidDisappear()
        }

        super.removeTitlebarAccessoryViewController(at: index)
    }

    // MARK: Tab Bar

    /// This identifier is attached to the tab bar view controller when we detect it being
    /// added.
    static let tabBarIdentifier: NSUserInterfaceItemIdentifier = .init("_ghosttyTabBar")

    func isTabBar(_ childViewController: NSTitlebarAccessoryViewController) -> Bool {
        if childViewController.identifier == nil {
            // The good case
            if childViewController.view.contains(className: "NSTabBar") {
                return true
            }

            // When a new window is attached to an existing tab group, AppKit adds
            // an empty NSView as an accessory view and adds the tab bar later. If
            // we're at the bottom and are a single NSView we assume its a tab bar.
            if childViewController.layoutAttribute == .bottom &&
                childViewController.view.className == "NSView" &&
                childViewController.view.subviews.isEmpty {
                return true
            }

            return false
        }

        // View controllers should be tagged with this as soon as possible to
        // increase our accuracy. We do this manually.
        return childViewController.identifier == Self.tabBarIdentifier
    }

    private func tabBarDidAppear() {
        // Remove our reset zoom accessory. For some reason having a SwiftUI
        // titlebar accessory causes our content view scaling to be wrong.
        // Removing it fixes it, we just need to remember to add it again later.
        if let idx = titlebarAccessoryViewControllers.firstIndex(of: resetZoomAccessory) {
            removeTitlebarAccessoryViewController(at: idx)
        }
        refreshCenteredTitleInsets()

        // We don't need to do this with the update accessory. I don't know why but
        // everything works fine.
    }

    private func tabBarDidDisappear() {
        if styleMask.contains(.titled) {
            if titlebarAccessoryViewControllers.firstIndex(of: resetZoomAccessory) == nil {
                addTitlebarAccessoryViewController(resetZoomAccessory)
            }
        }
        refreshCenteredTitleInsets()
    }

    // MARK: Tab Key Equivalents

    var keyEquivalent: String? {
        didSet {
            // When our key equivalent is set, we must update the tab label.
            guard let keyEquivalent else {
                keyEquivalentLabel.attributedStringValue = NSAttributedString()
                return
            }

            keyEquivalentLabel.attributedStringValue = NSAttributedString(
                string: "\(keyEquivalent) ",
                attributes: [
                    .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                    .foregroundColor: isKeyWindow ? NSColor.labelColor : NSColor.secondaryLabelColor,
                ])
        }
    }

    /// The label that has the key equivalent for tab views.
    private lazy var keyEquivalentLabel: NSTextField = {
        let label = NSTextField(labelWithAttributedString: NSAttributedString())
        label.setContentCompressionResistancePriority(.windowSizeStayPut, for: .horizontal)
        label.postsFrameChangedNotifications = true
        return label
    }()

    // MARK: Surface Zoom

    /// Set to true if a surface is currently zoomed to show the reset zoom button.
    var surfaceIsZoomed: Bool = false {
        didSet {
            // Show/hide our reset zoom button depending on if we're zoomed.
            // We want to show it if we are zoomed.
            resetZoomTabButton.isHidden = !surfaceIsZoomed

            DispatchQueue.main.async {
                self.viewModel.isSurfaceZoomed = self.surfaceIsZoomed
            }
        }
    }

    private lazy var resetZoomTabButton: NSButton = generateResetZoomButton()

    private func generateResetZoomButton() -> NSButton {
        let button = NSButton()
        button.isHidden = true
        button.target = terminalController
        button.action = #selector(TerminalController.splitZoom(_:))
        button.isBordered = false
        button.allowsExpansionToolTips = true
        button.toolTip = ShortcutTooltipFormatter.tooltip(
            String(localized: "Reset Zoom"),
            ghosttyAction: "toggle_split_zoom"
        )
        button.contentTintColor = isMainWindow ? AdeckHighlight.nsAccent : .secondaryLabelColor
        button.state = .on
        button.image = NSImage(named: "ResetZoom")
        button.frame = NSRect(x: 0, y: 0, width: 20, height: 20)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 20).isActive = true
        button.heightAnchor.constraint(equalToConstant: 20).isActive = true
        return button
    }

    // MARK: Title Text

    override var title: String {
        didSet {
            if title == oldValue {
                // Whenever we reassign the window title we still keep custom-font
                // tab titles in sync.
                tab.attributedTitle = attributedTitle
                return
            }

            syncWindowTitleAppearance()
        }
    }

    private var lastSyncedRemotePrompt: String?
    private var lastObservedRemoteOSCTitle: String?
    private var remoteOSCRenameSupersedesPrompt = false
    private var statusSpinnerConsumerID: UUID?
    private var statusSpinnerCancellable: AnyCancellable?

    private func activeAgentTitleContext(
        foregroundProcess: (() -> (pid: Int?, executablePath: String?))? = nil
    ) -> AgentTerminalTitleContext? {
        guard let controller = terminalController,
              let activeSurface = controller.focusedSurface ?? controller.surfaceTree.first,
              !activeSurface.processExited else {
            lastSyncedRemotePrompt = nil
            lastObservedRemoteOSCTitle = nil
            remoteOSCRenameSupersedesPrompt = false
            return nil
        }
        let resolvedForegroundProcess: () -> (pid: Int?, executablePath: String?) = foregroundProcess ?? {
            (
                pid: activeSurface.surfaceModel?.foregroundPID,
                executablePath: activeSurface.surfaceModel?.foregroundExecutablePath
            )
        }
        guard let context = AdeckHUDManager.shared.currentAgentTitleContext(
            forSurfaceId: activeSurface.id.uuidString,
            foregroundProcess: resolvedForegroundProcess
        ) else {
            lastSyncedRemotePrompt = nil
            lastObservedRemoteOSCTitle = nil
            remoteOSCRenameSupersedesPrompt = false
            return nil
        }

        // For remote SSH sessions without a local transcript file, detect
        // `/rename` via an OSC terminal title change that happens while the
        // prompt itself has not changed.
        if context.isRemote, context.renamedTitle == nil {
            let oscTitle = title.strippingBellPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
            if context.userPrompt != lastSyncedRemotePrompt {
                lastSyncedRemotePrompt = context.userPrompt
                lastObservedRemoteOSCTitle = oscTitle
                remoteOSCRenameSupersedesPrompt = false
            } else if !oscTitle.isEmpty,
                      let previous = lastObservedRemoteOSCTitle,
                      oscTitle != previous,
                      !Self.isGenericAgentOSCTitle(oscTitle) {
                lastObservedRemoteOSCTitle = oscTitle
                remoteOSCRenameSupersedesPrompt = true
            }
            if remoteOSCRenameSupersedesPrompt, let remoteRenamed = lastObservedRemoteOSCTitle {
                return AgentTerminalTitleContext(
                    userPrompt: context.userPrompt,
                    renamedTitle: remoteRenamed,
                    renameSupersedesPrompt: true,
                    isRemote: true,
                    sessionTitle: context.sessionTitle,
                    status: context.status,
                    source: context.source
                )
            }
        } else {
            lastSyncedRemotePrompt = nil
            lastObservedRemoteOSCTitle = nil
            remoteOSCRenameSupersedesPrompt = false
        }

        return context
    }

    private static func isGenericAgentOSCTitle(_ title: String) -> Bool {
        let lower = title.lowercased()
        let genericNames: Set<String> = [
            "claude", "claude code", "codex", "cursor", "cursor-agent",
            "gemini", "agy", "antigravity", "google antigravity",
            "opencode", "trae", "traecli", "zsh", "bash", "fish", "sh",
        ]
        if genericNames.contains(lower) {
            return true
        }
        return title.contains("/") || title.contains(":~")
    }

    /// Presentation-only title; the window/tab title and saved metadata remain undecorated.
    var titlebarDisplayTitle: String {
        titlebarDisplayTitle(
            agentContext: activeAgentTitleContext(),
            statusFrameIndex: AgentStatusSpinnerClock.shared.frameIndex
        )
    }

    private func titlebarDisplayTitle(
        agentContext: AgentTerminalTitleContext?,
        statusFrameIndex: Int
    ) -> String {
        guard let controller = terminalController else { return title }
        if case .creating(let draft) = controller.visualAgentPresentation {
            return "\(String(localized: "New Agent Session")) · \(draft.workspaceDisplayName)"
        }
        if case .streamingSession(let binding) = controller.visualAgentPresentation {
            let label = binding.title ?? binding.displayName
            return "\(label) · \(binding.workspaceDisplayName)"
        }
        let executionStatus = AgentTabExecutionStatus(agentStatus: agentContext?.status)
        guard verticalSidebarControlsEnabled else {
            return TerminalWindowTitleFormatter.formatTopTabTitle(
                windowTitle: title,
                userPrompt: agentContext?.userPrompt,
                titleOverride: controller.titleOverride,
                renamedTitle: agentContext?.renamedTitle,
                renameSupersedesPrompt: agentContext?.renameSupersedesPrompt ?? false,
                agentExecutionStatus: executionStatus,
                statusFrameIndex: statusFrameIndex
            ) ?? title
        }
        let surfaces = controller.surfaceTree.map { $0 }
        let directory = controller.focusedSurface?.effectivePwd ?? surfaces.first?.effectivePwd
            ?? controller.deferredWorkingDirectory
        let tabTitle = activeTitlebarTabTitle(controller: controller, directory: directory)
        return VerticalTabRail.titlebarTitle(
            workingDirectory: directory,
            title: tabTitle,
            userPrompt: agentContext?.userPrompt,
            titleOverride: surfaces.count > 1 ? nil : controller.titleOverride,
            renamedTitle: agentContext?.renamedTitle,
            renameSupersedesPrompt: agentContext?.renameSupersedesPrompt ?? false,
            agentExecutionStatus: executionStatus,
            statusFrameIndex: statusFrameIndex
        )
    }

    private func activeTitlebarTabTitle(
        controller: TerminalController,
        directory: String? = nil
    ) -> String {
        let hasDirectory = !(directory?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let fallback = hasDirectory ? "" : String(localized: "Terminal")
        let surfaces = controller.surfaceTree.map { $0 }
        let deferred = controller.deferredSurfaceMetadata
        if surfaces.count > 1 {
            let focusedTitle = controller.focusedSurface?.title ?? surfaces.first?.title ?? ""
            return focusedTitle.isEmpty ? fallback : focusedTitle
        }
        if deferred.count > 1 {
            return deferred.first(where: \.isFocused)?.title ?? deferred.first?.title
                ?? fallback
        }
        return title.isEmpty ? fallback : title
    }

    // Used to set the titlebar font.
    var titlebarFont: NSFont? {
        didSet {
            let font = titlebarFont ?? NSFont.titleBarFont(ofSize: NSFont.systemFontSize)

            // We need to call this every time the font is set,
            // after entering or exiting fullscreen, or other cases,
            // AppKit will reset the font.
            syncWindowTitleAppearance(font: font)
        }
    }

    // Find the text fields responsible for the window title. Recent macOS
    // versions wrap the field in private intermediate views, so requiring its
    // immediate superview to be `NSTitlebarView` misses the visible title.
    private var titlebarTextFields: [NSTextField] {
        guard let titlebarView = titlebarContainer?
            .firstDescendant(withClassName: "NSTitlebarView") else { return [] }
        let candidates = titlebarView
            .descendants(withClassName: "NSTextField")
            .compactMap { $0 as? NSTextField }
            .filter { $0.firstSuperview(withClassName: "NSTabBar") == nil }
        let exactMatches = candidates.filter { $0.stringValue == title }
        return exactMatches.isEmpty ? candidates.filter { !$0.isEditable && !$0.isHidden } : exactMatches
    }

    // Return a styled representation of our title property.
    var attributedTitle: NSAttributedString? {
        let context = activeAgentTitleContext()
        let executionStatus = AgentTabExecutionStatus(agentStatus: context?.status)
        let displayTitle = TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: title,
            userPrompt: context?.userPrompt,
            titleOverride: terminalController?.titleOverride,
            renamedTitle: context?.renamedTitle,
            renameSupersedesPrompt: context?.renameSupersedesPrompt ?? false,
            agentExecutionStatus: executionStatus,
            statusFrameIndex: AgentStatusSpinnerClock.shared.frameIndex
        ) ?? title
        return attributedTitle(for: displayTitle)
    }

    private func attributedTitle(for displayTitle: String) -> NSAttributedString? {
        guard let titlebarFont = titlebarFont else { return nil }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: titlebarFont,
            .foregroundColor: isKeyWindow ? NSColor.labelColor : NSColor.secondaryLabelColor,
        ]
        return NSAttributedString(string: displayTitle, attributes: attributes)
    }

    private func syncNativeTabTitle(
        agentContext: AgentTerminalTitleContext?,
        statusFrameIndex: Int
    ) {
        let executionStatus = AgentTabExecutionStatus(agentStatus: agentContext?.status)
        let overrideTitle = TerminalWindowTitleFormatter.formatTopTabTitle(
            windowTitle: title,
            userPrompt: agentContext?.userPrompt,
            titleOverride: terminalController?.titleOverride,
            renamedTitle: agentContext?.renamedTitle,
            renameSupersedesPrompt: agentContext?.renameSupersedesPrompt ?? false,
            agentExecutionStatus: executionStatus,
            statusFrameIndex: statusFrameIndex
        )
        let titleChanged: Bool
        if let overrideTitle {
            titleChanged = tab.title != overrideTitle
            if titleChanged {
                tab.title = overrideTitle
            }
        } else {
            titleChanged = tab.title != title
            if titleChanged {
                tab.title = nil
            }
        }
        // When the native top tab bar is hidden (vertical left rail mode), avoid
        // rebuilding `NSAttributedString` on every key/main window transition
        // when the tab title itself did not change.
        if !verticalSidebarControlsEnabled || titleChanged || tab.attributedTitle == nil {
            tab.attributedTitle = attributedTitle(for: overrideTitle ?? title)
        }
    }

    var titlebarContainer: NSView? {
        // If we aren't fullscreen then the titlebar container is part of our window.
        if !styleMask.contains(.fullScreen) {
            return contentView?.firstViewFromRoot(withClassName: "NSTitlebarContainerView")
        }

        // If we are fullscreen, the titlebar container view is part of a separate
        // "fullscreen window", we need to find the window and then get the view.
        for window in NSApplication.shared.windows {
            // This is the private window class that contains the toolbar
            guard window.className == "NSToolbarFullScreenWindow" else { continue }

            // The parent will match our window. This is used to filter the correct
            // fullscreen window if we have multiple.
            guard window.parent == self else { continue }

            return window.contentView?.firstViewFromRoot(withClassName: "NSTitlebarContainerView")
        }

        return nil
    }

    /// True when this window is a hidden background tab in a tab group whose
    /// titlebar is not currently rendered by AppKit. Side-by-side standalone
    /// windows and the active tab return `false`.
    var isHiddenBackgroundTab: Bool {
        if let selected = tabGroup?.selectedWindow, selected !== self {
            return true
        }
        return false
    }

    private var hasCoordinatedTitlebarControls: Bool {
        TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: self)?
            .managesTitlebarControls(for: self) == true
    }

    private func pruneHiddenBackgroundTabTitlebarControlsIfNeeded() {
        guard isHiddenBackgroundTab else { return }
        leftSidebarTitlebarView?.removeFromSuperview()
        leftSidebarTitlebarView = nil
        rightSidebarTitlebarView?.removeFromSuperview()
        rightSidebarTitlebarView = nil
    }

    func installLeftSidebarTitlebarButtonIfNeeded() {
        if hasCoordinatedTitlebarControls {
            leftSidebarTitlebarView?.removeFromSuperview()
            leftSidebarTitlebarView = nil
            TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: self)?
                .syncTitlebarControls(
                    for: self,
                    isMainWindow: isMainWindow || isKeyWindow,
                    focusedQuotaProvider: viewModel.focusedQuotaProvider,
                    showsLeftSidebarButton: verticalSidebarControlsEnabled
                )
            return
        }
        guard !isHiddenBackgroundTab,
              verticalSidebarControlsEnabled,
              styleMask.contains(.titled),
              let titlebarContainer else {
            leftSidebarTitlebarView?.removeFromSuperview()
            leftSidebarTitlebarView = nil
            return
        }

        if leftSidebarTitlebarView?.superview === titlebarContainer {
            return
        }

        leftSidebarTitlebarView?.removeFromSuperview()

        let view = NonDraggableHostingView(rootView: LeftTitlebarControl(
            viewModel: viewModel,
            visibility: .shared,
            action: {
                withAnimation(.easeInOut(duration: 0.16)) {
                    LeftSidebarVisibility.shared.toggle()
                }
            }
        ))
        view.onLayout = { [weak self] in
            self?.refreshCenteredTitleInsets()
        }
        view.translatesAutoresizingMaskIntoConstraints = false
        titlebarContainer.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: titlebarContainer.topAnchor, constant: 6),
            view.leadingAnchor.constraint(
                equalTo: titlebarContainer.leadingAnchor,
                constant: TitlebarLayout.sidebarLeading
            ),
        ])
        leftSidebarTitlebarView = view
    }

    private func installRightSidebarTitlebarButtonIfNeeded() {
        if hasCoordinatedTitlebarControls {
            rightSidebarTitlebarView?.removeFromSuperview()
            rightSidebarTitlebarView = nil
            TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: self)?
                .syncTitlebarControls(
                    for: self,
                    isMainWindow: isMainWindow || isKeyWindow,
                    focusedQuotaProvider: viewModel.focusedQuotaProvider,
                    showsLeftSidebarButton: verticalSidebarControlsEnabled
                )
            return
        }
        guard !isHiddenBackgroundTab else {
            rightSidebarTitlebarView?.removeFromSuperview()
            rightSidebarTitlebarView = nil
            return
        }
        guard styleMask.contains(.titled), let titlebarContainer else { return }

        if rightSidebarTitlebarView?.superview === titlebarContainer {
            return
        }

        rightSidebarTitlebarView?.removeFromSuperview()

        let view = NonDraggableHostingView(rootView: RightTitlebarControls(
            viewModel: viewModel,
            visibility: .shared,
            sidebarAction: {
                withAnimation(.easeInOut(duration: 0.16)) {
                    RightSidebarVisibility.shared.toggle()
                }
            }
        ))
        view.sizingOptions = [.intrinsicContentSize]
        view.onLayout = { [weak self] in
            self?.refreshCenteredTitleInsets()
        }
        view.translatesAutoresizingMaskIntoConstraints = false
        titlebarContainer.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: titlebarContainer.topAnchor, constant: 6),
            view.trailingAnchor.constraint(
                equalTo: titlebarContainer.trailingAnchor,
                constant: -TitlebarLayout.sidebarTrailing
            ),
        ])
        rightSidebarTitlebarView = view
    }

    // MARK: Positioning And Styling

    /// Keep sidebar toggles and a centered title without changing the configured
    /// titlebar style. Sidebar backgrounds and separators stay in the content area.
    func enableVerticalSidebarTitlebarControls() {
        verticalSidebarControlsEnabled = true
        installLeftSidebarTitlebarButtonIfNeeded()
        installRightSidebarTitlebarButtonIfNeeded()
        syncWindowTitleAppearance()
    }

    func disableVerticalSidebarTitlebarControls() {
        verticalSidebarControlsEnabled = false
        leftSidebarTitlebarView?.removeFromSuperview()
        leftSidebarTitlebarView = nil
        syncWindowTitleAppearance()
    }

    /// Dismisses transient titlebar panels and reparents titlebar controls when
    /// switching between normal and native fullscreen titlebar containers.
    func handleFullscreenContainerChange() {
        GlobalStatusPanelController.shared.dismiss(for: self)
        CloudSyncExtensionRegistry.shared.service.dismissTitlebarPanel(for: self)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.installLeftSidebarTitlebarButtonIfNeeded()
            self.installRightSidebarTitlebarButtonIfNeeded()
            self.syncWindowTitleAppearance()
        }
    }

    /// Keep the title genuinely centered in the full window. AppKit's native
    /// field is constrained after the traffic lights and proxy icon, so moving
    /// its frame is immediately undone. A click-through overlay gives us a true
    /// center constraint while preserving the draggable titlebar underneath.
    func syncWindowTitleAppearance(font: NSFont? = nil) {
        syncWindowTitleAppearance(font: font, statusFrameIndex: nil)
    }

    private func resolveFocusedQuotaProvider(
        agentContext: AgentTerminalTitleContext?,
        foregroundProcess: () -> (pid: Int?, executablePath: String?)
    ) -> QuotaProviderID? {
        if let provider = QuotaProviderID.from(agentSource: agentContext?.source) {
            return provider
        }
        let proc = foregroundProcess()
        guard let pid = proc.pid,
              pid > 0,
              let path = proc.executablePath,
              !path.isEmpty else {
            return nil
        }
        let inferred = CLIProcessResolver.inferSource(
            ancestry: [(pid: pid_t(pid), executablePath: path)]
        )
        return QuotaProviderID.from(agentSource: inferred)
    }

    private func syncWindowTitleAppearance(font: NSFont? = nil, statusFrameIndex: Int?) {
        // Background tabs in a tabGroup do not display their own titlebar
        // controls or centered title overlay; exit immediately BEFORE running
        // foreground-process syscalls (`tcgetpgrp`/`proc_pidpath`) or building
        // attributed tab titles.
        if supportsCenteredTitleOverlay && isHiddenBackgroundTab {
            stopStatusSpinner()
            pruneHiddenBackgroundTabTitlebarControlsIfNeeded()
            return
        }

        var cachedForegroundProcess: (pid: Int?, executablePath: String?)?
        let resolveForegroundProcess: () -> (pid: Int?, executablePath: String?) = { [weak self] in
            if let cachedForegroundProcess { return cachedForegroundProcess }
            guard let self,
                  let controller = self.terminalController,
                  let activeSurface = controller.focusedSurface ?? controller.surfaceTree.first,
                  !activeSurface.processExited else {
                let empty: (pid: Int?, executablePath: String?) = (nil, nil)
                cachedForegroundProcess = empty
                return empty
            }
            let resolved = (
                pid: activeSurface.surfaceModel?.foregroundPID,
                executablePath: activeSurface.surfaceModel?.foregroundExecutablePath
            )
            cachedForegroundProcess = resolved
            return resolved
        }

        let agentContext = activeAgentTitleContext(foregroundProcess: resolveForegroundProcess)
        let focusedQuotaProvider = resolveFocusedQuotaProvider(
            agentContext: agentContext,
            foregroundProcess: resolveForegroundProcess
        )
        if viewModel.focusedQuotaProvider != focusedQuotaProvider {
            viewModel.focusedQuotaProvider = focusedQuotaProvider
        }
        if isMainWindow, GlobalStatusStore.shared.focusedProvider != focusedQuotaProvider {
            GlobalStatusStore.shared.focusedProvider = focusedQuotaProvider
        }
        if hasCoordinatedTitlebarControls {
            TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: self)?
                .syncTitlebarControls(
                    for: self,
                    isMainWindow: isMainWindow || isKeyWindow,
                    focusedQuotaProvider: focusedQuotaProvider,
                    showsLeftSidebarButton: verticalSidebarControlsEnabled
                )
        }
        let executionStatus = AgentTabExecutionStatus(agentStatus: agentContext?.status)
        let titleCandidate: String
        if let controller = terminalController, verticalSidebarControlsEnabled {
            titleCandidate = activeTitlebarTabTitle(controller: controller)
        } else {
            titleCandidate = title
        }
        let needsSpinner = executionStatus == .working
            && contentView != nil
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && VerticalTabRail.synthesizedExecutionStatus(
                for: titleCandidate,
                agentExecutionStatus: executionStatus
            ) == .working
        updateStatusSpinnerSubscription(needsSpinner: needsSpinner)

        let resolvedFrameIndex = statusFrameIndex ?? AgentStatusSpinnerClock.shared.frameIndex
        syncNativeTabTitle(agentContext: agentContext, statusFrameIndex: resolvedFrameIndex)

        guard supportsCenteredTitleOverlay else {
            titlebarTextFields.forEach { field in
                if let font { field.font = font }
            }
            return
        }

        installLeftSidebarTitlebarButtonIfNeeded()
        installRightSidebarTitlebarButtonIfNeeded()
        installCenteredWindowTitleIfNeeded()
        updateCenteredTitleInsets()
        guard let centeredTitleLabel else { return }
        let targetFont = font ?? titlebarFont ?? NSFont.titleBarFont(ofSize: NSFont.systemFontSize)
        if centeredTitleLabel.font != targetFont {
            centeredTitleLabel.font = targetFont
        }
        let targetColor: NSColor = isMainWindow ? .labelColor : .secondaryLabelColor
        if centeredTitleLabel.textColor != targetColor {
            centeredTitleLabel.textColor = targetColor
        }
        let displayedTitle = titlebarDisplayTitle(
            agentContext: agentContext,
            statusFrameIndex: resolvedFrameIndex
        )
        let usesTailTruncation = agentContext?.userPrompt != nil
            || agentContext?.renamedTitle != nil
            || terminalController?.titleOverride != nil
            || displayedTitle.contains(" -> ")
        let targetLineBreak: NSLineBreakMode = usesTailTruncation ? .byTruncatingTail : .byTruncatingMiddle
        if centeredTitleLabel.lineBreakMode != targetLineBreak {
            centeredTitleLabel.lineBreakMode = targetLineBreak
        }
        if centeredTitleLabel.stringValue != displayedTitle {
            centeredTitleLabel.stringValue = displayedTitle
            centeredTitleLabel.toolTip = displayedTitle
        }
    }

    private func updateStatusSpinnerSubscription(needsSpinner: Bool) {
        guard needsSpinner else {
            stopStatusSpinner()
            return
        }
        guard statusSpinnerConsumerID == nil else { return }
        let id = UUID()
        statusSpinnerConsumerID = id
        let clock = AgentStatusSpinnerClock.shared
        clock.addConsumer(id)
        statusSpinnerCancellable = clock.$frameIndex
            .dropFirst()
            .sink { [weak self] newFrameIndex in
                guard let self else { return }
                let isGroupVisible = self.isVisible || self.tabGroup?.selectedWindow?.isVisible == true
                guard isGroupVisible else { return }
                self.syncWindowTitleAppearance(statusFrameIndex: newFrameIndex)
            }
    }

    private func stopStatusSpinner() {
        statusSpinnerCancellable?.cancel()
        statusSpinnerCancellable = nil
        if let consumerID = statusSpinnerConsumerID {
            statusSpinnerConsumerID = nil
            AgentStatusSpinnerClock.shared.removeConsumer(consumerID)
        }
    }

    var supportsCenteredTitleOverlay: Bool {
        if verticalSidebarControlsEnabled { return true }
        switch derivedConfig.macosTitlebarStyle {
        case .native, .transparent: return true
        case .tabs, .hidden: return false
        }
    }

    private func installCenteredWindowTitleIfNeeded() {
        guard supportsCenteredTitleOverlay else {
            centeredTitleLabel?.removeFromSuperview()
            centeredTitleLabel = nil
            return
        }

        // Fast path: avoid walking the full window/titlebar view hierarchy on
        // every title or spinner tick when the overlay label is already mounted.
        if !styleMask.contains(.fullScreen),
           let existing = centeredTitleLabel,
           existing.superview != nil,
           existing.window === self {
            return
        }

        guard let titlebarView = titlebarContainer?
            .firstDescendant(withClassName: "NSTitlebarView") else {
            centeredTitleLabel?.removeFromSuperview()
            centeredTitleLabel = nil
            return
        }

        guard centeredTitleLabel?.superview !== titlebarView else { return }
        centeredTitleLabel?.removeFromSuperview()

        let label = CenteredTerminalTitleLabel(title: titlebarDisplayTitle)
        label.setAccessibilityIdentifier("centered-window-title")
        label.install(in: titlebarView)
        centeredTitleLabel = label
        installRightControlsWidthObserverIfNeeded()
        updateCenteredTitleInsets()
        titleVisibility = .hidden
    }

    private func installRightControlsWidthObserverIfNeeded() {
        guard rightControlsWidthObserver == nil else { return }
        rightControlsWidthObserver = Publishers.CombineLatest3(
            viewModel.$rightTitlebarControlsWidth.removeDuplicates(),
            viewModel.$updatePillWidth.removeDuplicates(),
            viewModel.$isSurfaceZoomed.removeDuplicates()
        )
        .sink { [weak self] rightControlsWidth, updatePillWidth, isSurfaceZoomed in
            guard let self else { return }
            self.updateCenteredTitleInsets(
                rightControlsWidth: rightControlsWidth,
                updatePillWidth: updatePillWidth,
                isSurfaceZoomed: isSurfaceZoomed
            )
        }
    }

    /// Recomputes and applies the centered title's safe leading and trailing
    /// insets against the active left and right titlebar functional areas.
    func refreshCenteredTitleInsets() {
        updateCenteredTitleInsets()
    }

    /// Hook allowing toolbar-backed subclasses to stay synchronized with the
    /// computed titlebar functional-area insets.
    func titlebarInsetsDidUpdate(leading: CGFloat, trailing: CGFloat) {}

    private func updateCenteredTitleInsets(
        rightControlsWidth: CGFloat? = nil,
        updatePillWidth: CGFloat? = nil,
        isSurfaceZoomed: Bool? = nil
    ) {
        let resolvedRightControlsWidth = rightControlsWidth ?? viewModel.rightTitlebarControlsWidth
        let resolvedUpdatePillWidth = updatePillWidth ?? viewModel.updatePillWidth
        let resolvedSurfaceZoomed = isSurfaceZoomed ?? viewModel.isSurfaceZoomed

        let leading = titleLeadingInset()
        let trailing = titleTrailingInset(
            rightControlsWidth: resolvedRightControlsWidth,
            updatePillWidth: resolvedUpdatePillWidth,
            isSurfaceZoomed: resolvedSurfaceZoomed
        )
        centeredTitleLabel?.updateLeadingInset(leading)
        centeredTitleLabel?.updateTrailingInset(trailing)
        titlebarInsetsDidUpdate(leading: leading, trailing: trailing)
    }

    private func titleLeadingInset() -> CGFloat {
        let modelLeading = TitlebarLayout.leadingTitleInset(
            showsLeftSidebarButton: verticalSidebarControlsEnabled,
            hidesWindowButtons: derivedConfig.macosWindowButtons == .hidden
        )
        guard let titlebarView = centeredTitleLabel?.superview else {
            return modelLeading
        }
        let measuredLeft = measuredLeftOccupancy(in: titlebarView)
        guard measuredLeft > 0 else { return modelLeading }
        return max(modelLeading, measuredLeft + TitlebarLayout.titleHorizontalPadding)
    }

    /// Trailing inset reserved for right-side titlebar controls plus the update
    /// pill and split-zoom button when visible so titles truncate cleanly with
    /// an ellipsis before overlapping any functional area.
    func titleTrailingInset(
        rightControlsWidth: CGFloat? = nil,
        updatePillWidth: CGFloat? = nil,
        isSurfaceZoomed: Bool? = nil
    ) -> CGFloat {
        let resolvedRightControlsWidth = rightControlsWidth ?? viewModel.rightTitlebarControlsWidth
        let resolvedUpdatePillWidth = updatePillWidth ?? viewModel.updatePillWidth
        let resolvedSurfaceZoomed = isSurfaceZoomed ?? viewModel.isSurfaceZoomed
        let includesResetZoom = styleMask.contains(.titled)
            && titlebarAccessoryViewControllers.contains(resetZoomAccessory)
        let updateModelIsHidden = (NSApp.delegate as? AppDelegate)?.updateViewModel.state.isHidden

        let measuredRight: CGFloat
        if let titlebarView = centeredTitleLabel?.superview
            ?? titlebarContainer?.firstDescendant(withClassName: "NSTitlebarView") {
            let isUpdatePillVisible = supportsUpdateAccessory && updateModelIsHidden == false
            measuredRight = measuredRightOccupancy(
                in: titlebarView,
                isUpdatePillVisible: isUpdatePillVisible,
                isResetZoomVisible: includesResetZoom && resolvedSurfaceZoomed
            )
        } else {
            measuredRight = 0
        }

        return TitlebarLayout.trailingTitleInset(
            measuredControlsWidth: resolvedRightControlsWidth,
            updatePillWidth: resolvedUpdatePillWidth,
            supportsUpdateAccessory: supportsUpdateAccessory,
            includesResetZoomAccessory: includesResetZoom,
            isSurfaceZoomed: resolvedSurfaceZoomed,
            measuredRightOccupancy: measuredRight
        )
    }

    private func measuredLeftOccupancy(in titlebarView: NSView) -> CGFloat {
        guard verticalSidebarControlsEnabled,
              titlebarView.bounds.width > 1 else {
            return 0
        }
        let leftView = leftSidebarTitlebarView
            ?? TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: self)?
                .currentLeftTitlebarView
        guard let leftView,
              leftView.window === titlebarView.window,
              !leftView.isHiddenOrHasHiddenAncestor,
              leftView.bounds.width > 1 else {
            return 0
        }
        let rect = titlebarView.convert(leftView.bounds, from: leftView)
        guard rect.width > 1, rect.maxX > 0, rect.maxX < titlebarView.bounds.width else {
            return 0
        }
        return rect.maxX
    }

    private func measuredRightOccupancy(
        in titlebarView: NSView,
        isUpdatePillVisible: Bool,
        isResetZoomVisible: Bool
    ) -> CGFloat {
        guard titlebarView.bounds.width > 1 else { return 0 }
        var occupied: CGFloat = 0

        if let rightView = rightSidebarTitlebarView
            ?? TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: self)?
                .currentRightTitlebarView {
            occupied = max(occupied, occupiedWidthFromRight(of: rightView, in: titlebarView))
        }

        if isUpdatePillVisible {
            occupied = max(occupied, occupiedWidthFromRight(of: updateAccessory.view, in: titlebarView))
        }

        if isResetZoomVisible {
            occupied = max(occupied, occupiedWidthFromRight(of: resetZoomAccessory.view, in: titlebarView))
        }

        return occupied
    }

    private func occupiedWidthFromRight(
        of view: NSView,
        in titlebarView: NSView
    ) -> CGFloat {
        guard view.window === titlebarView.window,
              !view.isHiddenOrHasHiddenAncestor,
              view.bounds.width > 1 else {
            return 0
        }
        let rect = titlebarView.convert(view.bounds, from: view)
        guard rect.width > 1,
              rect.minX > 0,
              rect.maxX <= titlebarView.bounds.maxX + 2 else {
            return 0
        }
        let occupied = titlebarView.bounds.maxX - rect.minX
        guard occupied > 0, occupied < titlebarView.bounds.width else {
            return 0
        }
        return occupied
    }

    /// This is called by the controller when there is a need to reset the window appearance.
    func syncAppearance(_ surfaceConfig: Ghostty.SurfaceView.DerivedConfig) {
        // If our window is not visible, then we do nothing. Some things such as blurring
        // have no effect if the window is not visible. Ultimately, we'll have this called
        // at some point when a surface becomes focused.
        guard isVisible else { return }
        defer { updateColorSchemeForSurfaceTree() }

        // Basic properties
        appearance = surfaceConfig.windowAppearance
        hasShadow = surfaceConfig.macosWindowShadow

        // Window transparency only takes effect if our window is not native fullscreen.
        // In native fullscreen we disable transparency/opacity because the background
        // becomes gray and widgets show through.
        //
        // Also check if the user has overridden transparency to be fully opaque.
        let forceOpaque = terminalController?.isBackgroundOpaque ?? false
        if !styleMask.contains(.fullScreen) &&
            !forceOpaque &&
            (surfaceConfig.backgroundOpacity < 1 || surfaceConfig.backgroundBlur.isGlassStyle) {
            isOpaque = false

            // This is weird, but we don't use ".clear" because this creates a look that
            // matches Terminal.app much more closer. This lets users transition from
            // Terminal.app more easily.
            backgroundColor = .white.withAlphaComponent(0.001)

            // We don't need to set blur when using glass
            if !surfaceConfig.backgroundBlur.isGlassStyle, let appDelegate = NSApp.delegate as? AppDelegate {
                ghostty_set_window_background_blur(
                    appDelegate.ghostty.app,
                    Unmanaged.passUnretained(self).toOpaque())
            }
        } else {
            isOpaque = true

            let backgroundColor = preferredBackgroundColor ?? NSColor(surfaceConfig.backgroundColor)
            self.backgroundColor = backgroundColor.withAlphaComponent(1)
        }
    }

    /// The preferred window background color. The current window background color may not be set
    /// to this, since this is dynamic based on the state of the surface tree.
    ///
    /// This background color will include alpha transparency if set. If the caller doesn't want that,
    /// change the alpha channel again manually.
    var preferredBackgroundColor: NSColor? {
        if let terminalController, !terminalController.surfaceTree.isEmpty {
            let surface: Ghostty.SurfaceView?

            // If our focused surface borders the top then we prefer its background color
            if let focusedSurface = terminalController.focusedSurface,
               let treeRoot = terminalController.surfaceTree.root,
               let focusedNode = treeRoot.node(view: focusedSurface),
               treeRoot.spatial().doesBorder(side: .up, from: focusedNode) {
                surface = focusedSurface
            } else {
                // If it doesn't border the top, we use the top-left leaf
                surface = terminalController.surfaceTree.root?.leftmostLeaf()
            }

            if let surface {
                let backgroundColor = surface.backgroundColor ?? surface.derivedConfig.backgroundColor
                let alpha = surface.derivedConfig.backgroundOpacity.clamped(to: 0.001...1)
                return NSColor(backgroundColor).withAlphaComponent(alpha)
            }
        }

        let alpha = derivedConfig.backgroundOpacity.clamped(to: 0.001...1)
        return derivedConfig.backgroundColor.withAlphaComponent(alpha)
    }

    func updateColorSchemeForSurfaceTree() {
        terminalController?.updateColorSchemeForSurfaceTree()
    }

    func setInitialWindowPosition(x: Int16?, y: Int16?) -> Bool {
        // If we don't have an X/Y then we try to use the previously saved window pos.
        guard let x = x, let y = y else {
            return false
        }

        // Prefer the screen our window is being placed on otherwise our primary screen.
        guard let screen = screen ?? NSScreen.screens.first else {
            return false
        }

        // Convert top-left coordinates to bottom-left origin using our utility extension
        let origin = screen.origin(
            fromTopLeftOffsetX: CGFloat(x),
            offsetY: CGFloat(y),
            windowSize: frame.size)

        // Clamp the origin to ensure the window stays fully visible on screen
        var safeOrigin = origin
        let vf = screen.visibleFrame
        safeOrigin.x = min(max(safeOrigin.x, vf.minX), vf.maxX - frame.width)
        safeOrigin.y = min(max(safeOrigin.y, vf.minY), vf.maxY - frame.height)

        setFrameOrigin(safeOrigin)
        return true
    }

    private func hideWindowButtons() {
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
    }

    deinit {
        statusSpinnerCancellable?.cancel()
        if let consumerID = statusSpinnerConsumerID {
            Task { @MainActor in
                AgentStatusSpinnerClock.shared.removeConsumer(consumerID)
            }
        }
        if let observer = tabMenuObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: Config

    struct DerivedConfig {
        let title: String?
        let backgroundBlur: Ghostty.Config.BackgroundBlur
        let backgroundColor: NSColor
        let backgroundOpacity: Double
        let macosWindowButtons: Ghostty.MacOSWindowButtons
        let macosTitlebarStyle: Ghostty.Config.MacOSTitlebarStyle
        let windowCornerRadius: CGFloat

        init() {
            self.title = nil
            self.backgroundColor = NSColor.windowBackgroundColor
            self.backgroundOpacity = 1
            self.macosWindowButtons = .visible
            self.backgroundBlur = .disabled
            self.macosTitlebarStyle = .default
            self.windowCornerRadius = 16
        }

        init(_ config: Ghostty.Config) {
            self.title = config.title
            self.backgroundColor = NSColor(config.backgroundColor)
            self.backgroundOpacity = config.backgroundOpacity
            self.macosWindowButtons = config.macosWindowButtons
            self.backgroundBlur = config.backgroundBlur
            self.macosTitlebarStyle = config.macosTitlebarStyle

            // Set corner radius based on macos-titlebar-style
            // Native, transparent, and hidden styles use 16pt radius
            // Tabs style uses 20pt radius
            switch config.macosTitlebarStyle {
            case .tabs:
                self.windowCornerRadius = 20
            default:
                self.windowCornerRadius = 16
            }
        }
    }
}

// MARK: SwiftUI View

extension TerminalWindow {
    class ViewModel: ObservableObject {
        @Published var isSurfaceZoomed: Bool = false
        @Published var hasToolbar: Bool = false
        @Published var isMainWindow: Bool = true
        @Published var rightTitlebarControlsWidth: CGFloat = 0
        @Published var updatePillWidth: CGFloat = 0
        @Published var focusedQuotaProvider: QuotaProviderID?

        /// Calculates the top padding based on toolbar visibility and macOS version
        fileprivate var accessoryTopPadding: CGFloat {
            if #available(macOS 26.0, *) {
                return hasToolbar ? 10 : 5
            } else {
                return hasToolbar ? 9 : 4
            }
        }
    }

    struct ResetZoomAccessoryView: View {
        @ObservedObject var viewModel: ViewModel
        let action: () -> Void

        var body: some View {
            if viewModel.isSurfaceZoomed {
                WindowCommandKeyActiveContainer { isCommandActive in
                    VStack {
                        HStack(spacing: 4) {
                            if isCommandActive,
                               let shortcut = ShortcutTooltipFormatter.shortcutDisplay(
                                   forGhosttyAction: "toggle_split_zoom",
                                   fallback: "⇧⌘⏎"
                               ) {
                                CommandShortcutKeycapBadge(
                                    shortcut: shortcut,
                                    style: .overlay,
                                    compact: true
                                )
                            }
                            Button(action: action) {
                                Image("ResetZoom")
                                    .foregroundColor(viewModel.isMainWindow ? AdeckHighlight.foreground : .secondary)
                            }
                            .buttonStyle(.plain)
                            .help(
                                ShortcutTooltipFormatter.tooltip(
                                    String(localized: "Reset Split Zoom"),
                                    ghosttyAction: "toggle_split_zoom"
                                )
                            )
                            .frame(width: 20, height: 20)
                        }
                        Spacer()
                    }
                    // With a toolbar, the window title is taller, so we need more padding
                    // to properly align.
                    .padding(.top, viewModel.accessoryTopPadding)
                    // We always need space at the end of the titlebar
                    .padding(.trailing, 10)
                }
            }
        }
    }

    private struct UpdatePillWidthKey: PreferenceKey {
        static var defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
            value = nextValue()
        }
    }

    /// A pill-shaped button that displays update status and provides access to update actions.
    struct UpdateAccessoryView: View {
        @ObservedObject var viewModel: ViewModel
        @ObservedObject var model: UpdateViewModel

        var body: some View {
            // We use the same top/trailing padding so that it hugs the same.
            UpdatePill(model: model)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: UpdatePillWidthKey.self,
                            value: model.state.isHidden ? 0 : proxy.size.width
                        )
                    }
                )
                .onPreferenceChange(UpdatePillWidthKey.self) { width in
                    let resolved = model.state.isHidden ? 0 : width
                    guard abs(resolved - viewModel.updatePillWidth) >= 0.5 else { return }
                    viewModel.updatePillWidth = resolved
                }
                .onChange(of: model.state.isHidden) { _, hidden in
                    if hidden, viewModel.updatePillWidth != 0 {
                        viewModel.updatePillWidth = 0
                    }
                }
                .padding(.top, viewModel.accessoryTopPadding)
                .padding(
                    .trailing,
                    TitlebarLayout.sidebarReservation(
                        measuredControlsWidth: viewModel.rightTitlebarControlsWidth
                    )
                )
        }
    }

    struct LeftTitlebarControl: View {
        @ObservedObject var viewModel: ViewModel
        @ObservedObject var visibility: LeftSidebarVisibility
        let action: () -> Void

        var body: some View {
            Button(action: action) {
                Image(systemName: "sidebar.left")
                    .foregroundColor(viewModel.isMainWindow ? .primary : .secondary)
                    .frame(
                        width: TitlebarLayout.titlebarButtonWidth,
                        height: TitlebarLayout.titlebarButtonWidth
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(helpText)
            .accessibilityLabel(helpText)
        }

        private var helpText: String {
            visibility.isExpanded
                ? String(localized: "Collapse left sidebar")
                : String(localized: "Expand left sidebar")
        }
    }

    private struct RightTitlebarControlsWidthKey: PreferenceKey {
        static var defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
            let next = nextValue()
            if next > 0 { value = next }
        }
    }

    struct RightTitlebarControls: View {
        @ObservedObject var viewModel: ViewModel
        @ObservedObject var visibility: RightSidebarVisibility
        @ObservedObject private var globalStatus = GlobalStatusStore.shared
        @ObservedObject private var experimental = ExperimentalFeaturesSettings.shared
        @ObservedObject private var cloudRegistry = CloudExtensionRegistry.shared
        @ObservedObject private var cloudSyncRegistry = CloudSyncExtensionRegistry.shared
        let sidebarAction: () -> Void

        var body: some View {
            HStack(spacing: TitlebarLayout.controlSpacing) {
                if cloudRegistry.isCloudAvailable && experimental.personalAIVaultEnabled,
                   let syncButton = cloudSyncRegistry.service.makeTitlebarSyncButton(
                       bridge: PersonalAIVaultCloudSyncBridge.shared.bridge,
                       isMainWindow: viewModel.isMainWindow
                   ) {
                    syncButton
                }

                GlobalStatusTitlebarCapsule(
                    store: globalStatus,
                    keepAwake: globalStatus.keepAwake,
                    resourceMonitor: globalStatus.resourceMonitor,
                    isMainWindow: viewModel.isMainWindow,
                    focusedProvider: viewModel.focusedQuotaProvider
                )

                Button(action: sidebarAction) {
                    Image(systemName: "sidebar.right")
                        .foregroundColor(viewModel.isMainWindow ? .primary : .secondary)
                        .frame(
                            width: TitlebarLayout.titlebarButtonWidth,
                            height: TitlebarLayout.titlebarButtonWidth
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(visibility.isExpanded ? "Collapse right sidebar" : "Expand right sidebar")
                .accessibilityLabel(visibility.isExpanded ? "Collapse right sidebar" : "Expand right sidebar")
                .accessibilityIdentifier("titlebar-toggle-right-sidebar")
            }
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: RightTitlebarControlsWidthKey.self,
                        value: proxy.size.width
                    )
                }
            )
            .onPreferenceChange(RightTitlebarControlsWidthKey.self) { width in
                guard width > 0, abs(width - viewModel.rightTitlebarControlsWidth) >= 0.5 else {
                    return
                }
                viewModel.rightTitlebarControlsWidth = width
            }
        }
    }

}

final class CenteredTerminalTitleLabel: NSTextField {
    static let defaultLeadingInset: CGFloat = 120
    static let defaultTrailingInset: CGFloat = 140
    static let minimumInset: CGFloat = 16

    private var leadingConstraint: NSLayoutConstraint?
    private var trailingConstraint: NSLayoutConstraint?

    /// Use a dedicated initializer instead of `NSTextField(labelWithString:)`,
    /// which runs after `init(frame:)` and resets horizontal compression
    /// resistance to `.defaultHigh` (750 > `.windowSizeStayPut` 500), allowing
    /// long directory/title updates to widen the host window.
    init(title: String) {
        super.init(frame: .zero)
        configure()
        stringValue = title
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    func install(in titlebarView: NSView) {
        translatesAutoresizingMaskIntoConstraints = false
        titlebarView.addSubview(self, positioned: .above, relativeTo: nil)

        // Keep ALL horizontal constraints strictly below `.windowSizeStayPut`
        // (500) so neither long titles nor wide right-side titlebar controls
        // can ever force the host window wider. Priority order:
        //   leading (495) > trailing (490) > hugging (450) > compression (400) > centerX (300)
        // - Short titles stay genuinely centered in the window.
        // - Longer titles expand leftward into free space before truncating.
        // - Ultra-narrow windows where `leading + trailing >= width` collapse
        //   the title cleanly to width 0 without widening the window or
        //   overlapping either side.
        let centerX = centerXAnchor.constraint(equalTo: titlebarView.centerXAnchor)
        centerX.priority = NSLayoutConstraint.Priority(300)

        let leading = leadingAnchor.constraint(
            greaterThanOrEqualTo: titlebarView.leadingAnchor,
            constant: Self.defaultLeadingInset
        )
        leading.priority = NSLayoutConstraint.Priority(495)
        leadingConstraint = leading

        let trailing = trailingAnchor.constraint(
            lessThanOrEqualTo: titlebarView.trailingAnchor,
            constant: -Self.defaultTrailingInset
        )
        trailing.priority = NSLayoutConstraint.Priority(490)
        trailingConstraint = trailing

        NSLayoutConstraint.activate([
            centerX,
            centerYAnchor.constraint(equalTo: titlebarView.centerYAnchor),
            leading,
            trailing,
            widthAnchor.constraint(lessThanOrEqualTo: titlebarView.widthAnchor, multiplier: 0.65),
        ])
    }

    override var alignmentRectInsets: NSEdgeInsets {
        NSEdgeInsetsZero
    }

    func updateLeadingInset(_ inset: CGFloat) {
        let clamped = max(Self.minimumInset, ceil(inset))
        guard let leadingConstraint, abs(leadingConstraint.constant - clamped) >= 0.5 else {
            return
        }
        leadingConstraint.constant = clamped
    }

    func updateTrailingInset(_ inset: CGFloat) {
        let clamped = max(Self.minimumInset, ceil(inset))
        guard let trailingConstraint, abs(trailingConstraint.constant + clamped) >= 0.5 else {
            return
        }
        trailingConstraint.constant = -clamped
    }

    private func configure() {
        isEditable = false
        isSelectable = false
        isBordered = false
        drawsBackground = false
        alignment = .center
        lineBreakMode = .byTruncatingMiddle
        maximumNumberOfLines = 1
        usesSingleLineMode = true
        cell?.isScrollable = false
        cell?.truncatesLastVisibleLine = true
        setContentHuggingPriority(NSLayoutConstraint.Priority(450), for: .horizontal)
        setContentCompressionResistancePriority(NSLayoutConstraint.Priority(400), for: .horizontal)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

/// A small circle indicator displayed in the tab accessory view that shows
/// the user-assigned tab color. When no color is set, the view is hidden.
private struct TabColorIndicatorView: View {
    /// The tab color to display.
    let tabColor: TerminalTabColor

    var body: some View {
        if let color = tabColor.displayColor {
            Circle()
                .fill(Color(color))
                .frame(width: 6, height: 6)
        } else {
            Circle()
                .fill(Color.clear)
                .frame(width: 6, height: 6)
                .hidden()
        }
    }
}

// MARK: - Tab Context Menu

extension TerminalWindow {
    private static let closeTabsOnRightMenuItemIdentifier = NSUserInterfaceItemIdentifier("dev.adeck.mac.closeTabsOnTheRightMenuItem")
    private static let changeTitleMenuItemIdentifier = NSUserInterfaceItemIdentifier("dev.adeck.mac.changeTitleMenuItem")
    private static let tabColorSeparatorIdentifier = NSUserInterfaceItemIdentifier("dev.adeck.mac.tabColorSeparator")
    private static let tabColorPaletteIdentifier = NSUserInterfaceItemIdentifier("dev.adeck.mac.tabColorPalette")
    private static let agentSessionSeparatorIdentifier = NSUserInterfaceItemIdentifier("dev.adeck.mac.agentSessionSeparator")
    private static let toggleVisualAgentMenuItemIdentifier = NSUserInterfaceItemIdentifier("dev.adeck.mac.toggleVisualAgentMenuItem")
    private static let copySessionIDMenuItemIdentifier = NSUserInterfaceItemIdentifier("dev.adeck.mac.copySessionIDMenuItem")
    private static let copyResumeCommandMenuItemIdentifier = NSUserInterfaceItemIdentifier("dev.adeck.mac.copyResumeCommandMenuItem")
    private static let forkSessionMenuItemIdentifier = NSUserInterfaceItemIdentifier("dev.adeck.mac.forkSessionMenuItem")
    private static let resumeLastSessionMenuItemIdentifier = NSUserInterfaceItemIdentifier("dev.adeck.mac.resumeLastSessionMenuItem")

    func configureTabContextMenuIfNeeded(_ menu: NSMenu) {
        guard isTabContextMenu(menu) else { return }

        // Get the target from an existing menu item. The native tab context menu items
        // target the specific window/controller that was right-clicked, not the focused one.
        // We need to use that same target so validation and action use the correct tab.
        let targetController = menu.items
            .first { $0.action == NSSelectorFromString("performClose:") }
            .flatMap { $0.target as? NSWindow }
            .flatMap { $0.windowController as? TerminalController }

        // Close tabs to the right
        let item = NSMenuItem(
            title: String(localized: "Close Tabs to the Right"),
            action: #selector(TerminalController.closeTabsOnTheRight(_:)),
            keyEquivalent: ""
        )
        item.identifier = Self.closeTabsOnRightMenuItemIdentifier
        item.target = targetController
        item.setImageIfDesired(systemSymbolName: "xmark")
        if menu.insertItem(item, after: NSSelectorFromString("performCloseOtherTabs:")) == nil,
           menu.insertItem(item, after: NSSelectorFromString("performClose:")) == nil {
            menu.addItem(item)
        }

        // Other close items should have the xmark to match Safari on macOS 26
        for menuItem in menu.items {
            if menuItem.action == NSSelectorFromString("performClose:") ||
                menuItem.action == NSSelectorFromString("performCloseOtherTabs:") {
                menuItem.setImageIfDesired(systemSymbolName: "xmark")
            }
        }

        appendAgentSessionSection(to: menu, target: targetController)
        appendTabModifierSection(to: menu, target: targetController)
    }

    private func isTabContextMenu(_ menu: NSMenu) -> Bool {
        guard NSApp.keyWindow === self else { return false }

        // These selectors must all exist for it to be a tab context menu.
        let requiredSelectors: Set<String> = [
            "performClose:",
            "performCloseOtherTabs:",
            "moveTabToNewWindow:",
            "toggleTabOverview:"
        ]

        let selectorNames = Set(menu.items.compactMap { $0.action }.map { NSStringFromSelector($0) })
        return requiredSelectors.isSubset(of: selectorNames)
    }

    private func appendAgentSessionSection(to menu: NSMenu, target: TerminalController?) {
        menu.removeItems(withIdentifiers: [
            Self.agentSessionSeparatorIdentifier,
            Self.toggleVisualAgentMenuItemIdentifier,
            Self.copySessionIDMenuItemIdentifier,
            Self.copyResumeCommandMenuItemIdentifier,
            Self.forkSessionMenuItemIdentifier,
            Self.resumeLastSessionMenuItemIdentifier,
        ])

        let resumeItem = AgentSessionActions.resumeLastSessionMenuItem(for: target)
        let binding = AgentSessionActions.binding(for: target)
        let visualToggleMode = target?.visualAgentTitlebarToggleMode ?? .hidden
        guard visualToggleMode != .hidden || resumeItem != nil || binding != nil else { return }

        func makeItem(
            title: String,
            action: Selector,
            identifier: NSUserInterfaceItemIdentifier,
            symbol: String
        ) -> NSMenuItem {
            let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
            menuItem.identifier = identifier
            menuItem.target = target
            menuItem.setImageIfDesired(systemSymbolName: symbol)
            return menuItem
        }

        let separator = NSMenuItem.separator()
        separator.identifier = Self.agentSessionSeparatorIdentifier
        var items = [separator]
        switch visualToggleMode {
        case .canSwitchToTerminal:
            items.append(makeItem(
                title: String(localized: "View in Terminal"),
                action: #selector(TerminalController.toggleVisualAgentView(_:)),
                identifier: Self.toggleVisualAgentMenuItemIdentifier,
                symbol: "terminal"))
        case .canSwitchToVisual:
            items.append(makeItem(
                title: String(localized: "Open Visual Agent View"),
                action: #selector(TerminalController.toggleVisualAgentView(_:)),
                identifier: Self.toggleVisualAgentMenuItemIdentifier,
                symbol: "sparkles"))
        case .hidden:
            break
        }
        if let resumeItem {
            resumeItem.identifier = Self.resumeLastSessionMenuItemIdentifier
            items.append(resumeItem)
        }
        if let binding {
            items.append(makeItem(
                title: String(localized: "Copy Session ID"),
                action: #selector(TerminalController.copyAgentSessionID(_:)),
                identifier: Self.copySessionIDMenuItemIdentifier,
                symbol: "doc.on.clipboard"))
            if AgentResumeCommand.command(agentID: binding.agentID, sessionID: binding.sessionID) != nil {
                items.append(makeItem(
                    title: String(localized: "Copy Resume Command"),
                    action: #selector(TerminalController.copyAgentResumeCommand(_:)),
                    identifier: Self.copyResumeCommandMenuItemIdentifier,
                    symbol: "terminal"))
            }
            if let forkItem = AgentSessionActions.forkSessionMenuItem(for: target) {
                forkItem.identifier = Self.forkSessionMenuItemIdentifier
                items.append(forkItem)
            }
        }

        let insertAt = menu.items.firstIndex {
            $0.action == NSSelectorFromString("toggleTabOverview:")
        }.map { $0 + 1 } ?? menu.items.count
        for (offset, item) in items.enumerated() {
            menu.insertItem(item, at: insertAt + offset)
        }
    }

    private func appendTabModifierSection(to menu: NSMenu, target: TerminalController?) {
        menu.removeItems(withIdentifiers: [
            Self.tabColorSeparatorIdentifier,
            Self.changeTitleMenuItemIdentifier,
            Self.tabColorPaletteIdentifier
        ])

        let separator = NSMenuItem.separator()
        separator.identifier = Self.tabColorSeparatorIdentifier
        menu.addItem(separator)

        // Rename Tab...
        let changeTitleItem = NSMenuItem(
            title: String(localized: "Rename Tab..."),
            action: #selector(TerminalWindow.renameTabFromContextMenu(_:)),
            keyEquivalent: ""
        )
        changeTitleItem.identifier = Self.changeTitleMenuItemIdentifier
        changeTitleItem.target = self
        changeTitleItem.representedObject = target?.window
        changeTitleItem.setImageIfDesired(systemSymbolName: "pencil.line")
        menu.addItem(changeTitleItem)

        let paletteItem = NSMenuItem()
        paletteItem.identifier = Self.tabColorPaletteIdentifier
        paletteItem.view = makeTabColorPaletteView(
            selectedColor: (target?.window as? TerminalWindow)?.tabColor ?? .none
        ) { [weak target] color in
            (target?.window as? TerminalWindow)?.tabColor = color
        }
        menu.addItem(paletteItem)
    }
}

private func makeTabColorPaletteView(
    selectedColor: TerminalTabColor,
    selectionHandler: @escaping (TerminalTabColor) -> Void
) -> NSView {
    let hostingView = NSHostingView(rootView: TabColorMenuView(
        selectedColor: selectedColor,
        onSelect: selectionHandler
    ))
    hostingView.frame.size = hostingView.intrinsicContentSize
    return hostingView
}

// MARK: - Inline Tab Title Editing

extension TerminalWindow: TabTitleEditorDelegate {
    func tabTitleEditor(
        _ editor: TabTitleEditor,
        canRenameTabFor targetWindow: NSWindow
    ) -> Bool {
        targetWindow.windowController is BaseTerminalController &&
            (targetWindow.windowController as? TerminalController)?.usesVerticalTabs != true
    }

    func tabTitleEditor(
        _ editor: TabTitleEditor,
        titleFor targetWindow: NSWindow
    ) -> String {
        guard let targetController = targetWindow.windowController as? BaseTerminalController else {
            return targetWindow.title
        }

        return targetController.titleOverride ?? targetWindow.title
    }

    func tabTitleEditor(
        _ editor: TabTitleEditor,
        didCommitTitle editedTitle: String,
        for targetWindow: NSWindow
    ) {
        guard let targetController = targetWindow.windowController as? BaseTerminalController else { return }
        targetController.titleOverride = editedTitle.isEmpty ? nil : editedTitle
    }

    func tabTitleEditor(
        _ editor: TabTitleEditor,
        performFallbackRenameFor targetWindow: NSWindow
    ) {
        guard let targetController = targetWindow.windowController as? BaseTerminalController else { return }
        targetController.promptTabTitle()
    }

    func tabTitleEditor(_ editor: TabTitleEditor, didFinishEditing targetWindow: NSWindow) {
        // After inline editing, the first responder is the window itself.
        // Restore focus to the terminal surface only when the terminal canvas is
        // visible and uncovered (not hidden behind Visual Agent / tool overlays).
        guard let controller = windowController as? BaseTerminalController,
              !controller.isTerminalCoveredByToolTab,
              let focusedSurface = controller.focusedSurface,
              !focusedSurface.isHiddenOrHasHiddenAncestor
        else { return }
        makeFirstResponder(focusedSurface)
    }
}
