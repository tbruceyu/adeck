#if os(macOS)
import AppKit
import AdeckHUD
import Combine
import SwiftUI

/// Lightweight child-tab descriptor kept for resource monitor compatibility.
@MainActor
final class AdeckDaemonChildTab: ObservableObject, Identifiable {
    let id: String
    let dispatchID: String
    let conversationID: String
    let surface: Ghostty.SurfaceView
    @Published var surfaceTree: SplitTree<Ghostty.SurfaceView>
    @Published var title: String

    init(
        dispatchID: String,
        conversationID: String,
        surface: Ghostty.SurfaceView,
        title: String
    ) {
        self.id = surface.id.uuidString
        self.dispatchID = dispatchID
        self.conversationID = conversationID
        self.surface = surface
        self.surfaceTree = SplitTree<Ghostty.SurfaceView>(view: surface)
        self.title = title
    }
}

final class AdeckDaemonWindow: NSWindow {
    var onCommandEnter: (() -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if StandardTextEditingShortcuts.route(event, in: self) {
            return true
        }
        if attachedSheet == nil,
           CommandEnterShortcut.shouldSubmit(for: event, in: self),
           onCommandEnter?() == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if EscapeClosableWindow.shouldDismiss(for: event),
           attachedSheet == nil,
           !(firstResponder is Ghostty.SurfaceView) {
            performClose(nil)
            return
        }
        super.sendEvent(event)
    }
}

/// Hosts Adeck's native AdeckDaemon window (Chat, Rust Cron v2, Rust Dispatches,
/// and Personal AI Vault) backed by the standalone headless Rust `adeck-daemon` daemon.
@MainActor
final class AdeckDaemonWindowController: NSWindowController, NSWindowDelegate {
    private static var instance: AdeckDaemonWindowController?
    private static var pendingInitialSection: AdeckDaemonChatView.WorkspaceSection?

    @Published private(set) var childTabs: [AdeckDaemonChildTab] = []

    static var existingShared: AdeckDaemonWindowController? { instance }

    static func consumePendingInitialSection() -> AdeckDaemonChatView.WorkspaceSection? {
        let value = pendingInitialSection
        pendingInitialSection = nil
        return value
    }

    static var activeChildTabCount: Int {
        instance?.childTabs.count ?? 0
    }

    static func shared(_ ghostty: Ghostty.App) -> AdeckDaemonWindowController {
        if let existing = instance {
            return existing
        }
        let controller = AdeckDaemonWindowController(ghostty: ghostty)
        instance = controller
        return controller
    }

    static func shutdownShared() {
        instance?.window?.orderOut(nil)
        instance?.childTabs.removeAll()
        instance = nil
    }

    private let ghostty: Ghostty.App
    private var selectedConversationCancellable: AnyCancellable?

    private init(ghostty: Ghostty.App) {
        self.ghostty = ghostty
        let window = AdeckDaemonWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1060, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Bots")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 780, height: 520)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("AdeckAdeckDaemonWindow")

        super.init(window: window)
        window.delegate = self

        let rootView = AdeckDaemonChatView()
            .environmentObject(ghostty)
        window.contentView = NSHostingView(rootView: rootView)
        window.center()

        window.onCommandEnter = {
            guard AdeckDaemonStore.shared.canSubmit else { return false }
            AdeckDaemonStore.shared.sendMessage()
            return true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present(
        conversationID: String? = nil,
        section: AdeckDaemonChatView.WorkspaceSection? = nil
    ) {
        guard ExperimentalFeaturesSettings.isAdeckDaemonEnabled() else { return }
        if let section {
            Self.pendingInitialSection = section
        }
        if let conversationID, !conversationID.isEmpty {
            AdeckDaemonStore.shared.selectSession(conversationID)
        }
        AdeckDaemonStore.shared.refresh()
        AdeckDaemonStore.shared.refreshCronJobs()
        AdeckDaemonStore.shared.refreshDispatches()
        AdeckDaemonStore.shared.refreshDaemonChannels()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if section == .cron {
            NotificationCenter.default.post(
                name: AdeckDaemonChatNotificationKeys.openScheduledTasksNotification,
                object: nil
            )
        }
    }

    @discardableResult
    func attachChildTab(
        surface: Ghostty.SurfaceView,
        conversationID: String,
        runID: String? = nil,
        ticketID: String? = nil,
        dispatchID: String = "",
        agentID: String = "",
        agentDisplayName: String = "",
        workspacePath: String = "",
        title: String? = nil
    ) -> AdeckDaemonChildTab {
        let tab = AdeckDaemonChildTab(
            dispatchID: dispatchID,
            conversationID: conversationID,
            surface: surface,
            title: title ?? (agentDisplayName.isEmpty ? "Worker" : agentDisplayName)
        )
        childTabs.append(tab)
        return tab
    }

    func windowDidBecomeKey(_ notification: Notification) {
        syncVisibleBotConversation()
        selectedConversationCancellable = AdeckDaemonStore.shared.$selectedConversationID
            .sink { [weak self] conversationID in
                guard let self, self.window?.isKeyWindow == true else { return }
                AdeckHUDManager.shared.updateVisibleBotConversation(id: conversationID)
            }
    }

    func windowDidResignKey(_ notification: Notification) {
        selectedConversationCancellable = nil
        AdeckHUDManager.shared.updateVisibleBotConversation(id: nil)
    }

    func windowWillClose(_ notification: Notification) {
        selectedConversationCancellable = nil
        AdeckHUDManager.shared.updateVisibleBotConversation(id: nil)
        // Keep the window controller reusable; the Rust daemon continues running headlessly.
    }

    private func syncVisibleBotConversation() {
        guard window?.isKeyWindow == true else { return }
        AdeckHUDManager.shared.updateVisibleBotConversation(
            id: AdeckDaemonStore.shared.selectedConversationID
        )
    }
}

#endif
