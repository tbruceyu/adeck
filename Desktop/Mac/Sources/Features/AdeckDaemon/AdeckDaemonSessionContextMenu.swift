#if os(macOS)
import AppKit
import Foundation
import SwiftUI

/// Shared native AppKit `NSMenu` builder for AdeckDaemon sessions, the AdeckDaemon
/// sidebar header, and the Projects sidebar header. Reused across Level-1 active rows,
/// Level-1 compact tiles, and Level-2 history rows so right-click capabilities have
/// complete parity everywhere and never emit an empty menu.
@MainActor
enum AdeckDaemonSessionContextMenu {
    static func makeSessionMenu(
        session: AdeckDaemonConversationSummary,
        anchorWindow: NSWindow?,
        ghostty: Ghostty.App?,
        adeckDaemonStore: AdeckDaemonStore = .shared,
        railStore: AdeckDaemonRailWorkspaceStore = .shared,
        isInActiveList: Bool = true
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let actions = SessionMenuActions(
            session: session,
            anchorWindow: anchorWindow,
            ghostty: ghostty,
            adeckDaemonStore: adeckDaemonStore,
            railStore: railStore
        )

        func add(
            _ title: String,
            _ selector: Selector,
            symbol: String? = nil,
            enabled: Bool = true,
            represented: AnyObject? = nil
        ) {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = actions
            item.representedObject = represented ?? actions
            item.isEnabled = enabled
            if let symbol { item.setImageIfDesired(systemSymbolName: symbol) }
            menu.addItem(item)
        }

        let isRunning = adeckDaemonStore.isConversationActivelyRunning(session.id)
        let isTerminalShown = railStore.isTerminalShown(for: session.id)
        let isPinned = railStore.isPinned(session.id)
        let attachableDispatches = adeckDaemonStore.attachableDispatches(forConversationID: session.id)
        let sharedChildTabs = (AdeckDaemonWindowController.existingShared?.childTabs ?? [])
            .filter { $0.conversationID == session.id }

        let hasWorkerTerminals = !attachableDispatches.isEmpty || !sharedChildTabs.isEmpty

        // Primary view & terminal actions
        add(
            String(localized: "Open Session"),
            #selector(SessionMenuActions.openSession(_:)),
            symbol: "bubble.left.and.bubble.right"
        )
        if hasWorkerTerminals || isTerminalShown {
            add(
                isTerminalShown ? String(localized: "Hide Worker Terminal") : String(localized: "View Worker Terminal"),
                #selector(SessionMenuActions.toggleTerminal(_:)),
                symbol: "terminal"
            )
        }

        if hasWorkerTerminals {
            let workerSubmenuItem = NSMenuItem(
                title: String(localized: "Worker Terminals"),
                action: nil,
                keyEquivalent: ""
            )
            workerSubmenuItem.setImageIfDesired(systemSymbolName: "rectangle.split.2x1")
            let submenu = NSMenu()
            submenu.autoenablesItems = false

            if !sharedChildTabs.isEmpty {
                let childItem = NSMenuItem(
                    title: sharedChildTabs.count > 1
                        ? String(format: String(localized: "Shared Worker Terminals (%lld)"), Int64(sharedChildTabs.count))
                        : (sharedChildTabs.first?.title ?? String(localized: "Shared Worker Terminal")),
                    action: #selector(SessionMenuActions.viewChildTabsTerminal(_:)),
                    keyEquivalent: ""
                )
                childItem.target = actions
                childItem.representedObject = actions
                childItem.setImageIfDesired(systemSymbolName: "terminal.fill")
                submenu.addItem(childItem)
            }

            for dispatch in attachableDispatches {
                let title = AdeckDaemonRailWorkspaceStore.dispatchDisplayLabel(dispatch)
                let box = DispatchMenuBox(actions: actions, dispatchID: dispatch.id, label: title)
                let item = NSMenuItem(
                    title: "tmux · \(title)",
                    action: #selector(SessionMenuActions.viewSpecificDispatchTerminal(_:)),
                    keyEquivalent: ""
                )
                item.target = actions
                item.representedObject = box
                item.setImageIfDesired(systemSymbolName: "terminal")
                submenu.addItem(item)
            }

            workerSubmenuItem.submenu = submenu
            menu.addItem(workerSubmenuItem)
        }

        if ghostty != nil {
            add(
                hasWorkerTerminals
                    ? String(localized: "Open Terminal in New Project Tab")
                    : String(localized: "Open Workspace in New Tab"),
                #selector(SessionMenuActions.openTerminalInNewTab(_:)),
                symbol: "plus.rectangle.on.rectangle"
            )
            add(
                String(localized: "Open in Standalone Window"),
                #selector(SessionMenuActions.openStandaloneWindow(_:)),
                symbol: "macwindow.on.rectangle"
            )
        }

        menu.addItem(.separator())

        // Lifecycle & organization actions
        add(
            String(localized: "New Parallel Session"),
            #selector(SessionMenuActions.createNewSession(_:)),
            symbol: "square.and.pencil"
        )
        add(
            String(localized: "Bot Settings & Channels…"),
            #selector(SessionMenuActions.openBotSettings(_:)),
            symbol: "slider.horizontal.3"
        )
        add(
            isPinned ? String(localized: "Unpin from Active Sessions") : String(localized: "Pin to Active Sessions"),
            #selector(SessionMenuActions.togglePin(_:)),
            symbol: isPinned ? "pin.slash" : "pin"
        )
        if isInActiveList && !isRunning {
            add(
                String(localized: "Hide from Active List"),
                #selector(SessionMenuActions.hideFromActiveList(_:)),
                symbol: "eye.slash"
            )
        }
        add(
            String(localized: "Rename Session…"),
            #selector(SessionMenuActions.renameSession(_:)),
            symbol: "pencil.line"
        )
        if isRunning {
            add(
                String(localized: "Stop Running Turn"),
                #selector(SessionMenuActions.stopRunningTurn(_:)),
                symbol: "stop.circle"
            )
        }

        menu.addItem(.separator())

        // Reference & copy actions
        add(
            String(localized: "Copy Session ID"),
            #selector(SessionMenuActions.copySessionID(_:)),
            symbol: "doc.on.clipboard"
        )
        if let workspace = session.effectiveWorkspacePath, !workspace.isEmpty {
            add(
                String(localized: "Copy Working Directory"),
                #selector(SessionMenuActions.copyWorkingDirectory(_:)),
                symbol: "doc.on.doc"
            )
            if FileManager.default.fileExists(atPath: workspace) {
                add(
                    String(localized: "Reveal Workspace in Finder"),
                    #selector(SessionMenuActions.revealWorkspace(_:)),
                    symbol: "folder"
                )
            }
        }
        if let firstDispatch = attachableDispatches.first {
            let box = DispatchMenuBox(
                actions: actions,
                dispatchID: firstDispatch.id,
                label: AdeckDaemonRailWorkspaceStore.dispatchDisplayLabel(firstDispatch)
            )
            add(
                String(localized: "Copy Worker Attach Command"),
                #selector(SessionMenuActions.copyAttachCommand(_:)),
                symbol: "terminal",
                represented: box
            )
        }
        if adeckDaemonStore.latestAssistantReply(forConversationID: session.id) != nil {
            add(
                String(localized: "Copy Latest Reply"),
                #selector(SessionMenuActions.copyLatestReply(_:)),
                symbol: "text.quote"
            )
        }

        menu.addItem(.separator())

        // Destructive action (confirmation enforced in action handler)
        add(
            String(localized: "Delete Session…"),
            #selector(SessionMenuActions.deleteSession(_:)),
            symbol: "trash"
        )

        return menu
    }

    static func makeBotMenu(
        bot: VaultAgentProfile,
        anchorWindow: NSWindow?,
        ghostty: Ghostty.App?,
        adeckDaemonStore: AdeckDaemonStore = .shared,
        railStore: AdeckDaemonRailWorkspaceStore = .shared
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let actions = BotMenuActions(
            bot: bot,
            anchorWindow: anchorWindow,
            ghostty: ghostty,
            adeckDaemonStore: adeckDaemonStore,
            railStore: railStore
        )

        func add(_ title: String, _ selector: Selector, symbol: String? = nil, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = actions
            item.representedObject = actions
            item.isEnabled = enabled
            if let symbol { item.setImageIfDesired(systemSymbolName: symbol) }
            menu.addItem(item)
        }

        let isExpanded = railStore.isBotExpanded(bot.id)

        add(
            String(localized: "Open Bot Workspace"),
            #selector(BotMenuActions.openBot(_:)),
            symbol: "bubble.left.and.bubble.right"
        )
        add(
            String(localized: "New Parallel Session"),
            #selector(BotMenuActions.newSessionInBot(_:)),
            symbol: "square.and.pencil"
        )
        menu.addItem(.separator())
        add(
            String(localized: "Scheduled Tasks…"),
            #selector(BotMenuActions.openScheduledTasks(_:)),
            symbol: "clock.badge.checkmark"
        )
        add(
            String(localized: "Bind Feishu / WeChat Channel…"),
            #selector(BotMenuActions.openChannelBinding(_:)),
            symbol: "paperplane"
        )
        add(
            String(localized: "Bot Settings & Soul…"),
            #selector(BotMenuActions.openProfileSettings(_:)),
            symbol: "slider.horizontal.3"
        )
        add(
            String(localized: "All Bot Sessions"),
            #selector(BotMenuActions.openBotHistory(_:)),
            symbol: "clock.arrow.circlepath"
        )
        menu.addItem(.separator())
        add(
            isExpanded ? String(localized: "Collapse Sessions") : String(localized: "Expand Sessions"),
            #selector(BotMenuActions.toggleExpand(_:)),
            symbol: isExpanded ? "chevron.up" : "chevron.down"
        )
        if ghostty != nil {
            add(
                String(localized: "Open in Standalone Window"),
                #selector(BotMenuActions.openStandaloneWindow(_:)),
                symbol: "macwindow.on.rectangle"
            )
        }
        add(
            String(localized: "Copy Bot ID"),
            #selector(BotMenuActions.copyBotID(_:)),
            symbol: "doc.on.clipboard"
        )
        if bot.id != "assistant" {
            menu.addItem(.separator())
            add(
                String(localized: "Delete Bot…"),
                #selector(BotMenuActions.deleteBot(_:)),
                symbol: "trash"
            )
        }
        return menu
    }

    static func makeSectionHeaderMenu(
        anchorWindow: NSWindow?,
        ghostty: Ghostty.App?,
        adeckDaemonStore: AdeckDaemonStore = .shared,
        railStore: AdeckDaemonRailWorkspaceStore = .shared
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let actions = SectionHeaderMenuActions(
            anchorWindow: anchorWindow,
            ghostty: ghostty,
            adeckDaemonStore: adeckDaemonStore,
            railStore: railStore
        )

        func add(_ title: String, _ selector: Selector, symbol: String? = nil) {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = actions
            item.representedObject = actions
            if let symbol { item.setImageIfDesired(systemSymbolName: symbol) }
            menu.addItem(item)
        }

        add(
            String(localized: "New Bot…"),
            #selector(SectionHeaderMenuActions.createNewBot(_:)),
            symbol: "plus.circle"
        )
        add(
            String(localized: "New Bot Session"),
            #selector(SectionHeaderMenuActions.createNewSession(_:)),
            symbol: "square.and.pencil"
        )
        add(
            String(localized: "Scheduled Tasks…"),
            #selector(SectionHeaderMenuActions.openScheduledTasks(_:)),
            symbol: "clock.badge.checkmark"
        )
        add(
            String(localized: "All Session History"),
            #selector(SectionHeaderMenuActions.openAllHistory(_:)),
            symbol: "clock.arrow.circlepath"
        )
        if ghostty != nil {
            add(
                String(localized: "Open in Standalone Window"),
                #selector(SectionHeaderMenuActions.openStandaloneWindow(_:)),
                symbol: "macwindow.on.rectangle"
            )
        }
        menu.addItem(.separator())
        add(
            String(localized: "Refresh"),
            #selector(SectionHeaderMenuActions.refreshSessions(_:)),
            symbol: "arrow.clockwise"
        )
        add(
            String(localized: "Bots Settings…"),
            #selector(SectionHeaderMenuActions.openSettings(_:)),
            symbol: "gearshape"
        )
        return menu
    }

    static func makeProjectsHeaderMenu(
        model: WindowTabsModel,
        anchorWindow: NSWindow?,
        railStore: AdeckDaemonRailWorkspaceStore = .shared
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let actions = ProjectsHeaderMenuActions(
            model: model,
            anchorWindow: anchorWindow,
            railStore: railStore
        )

        let newTab = NSMenuItem(
            title: String(localized: "New Tab"),
            action: #selector(ProjectsHeaderMenuActions.newTab(_:)),
            keyEquivalent: ""
        )
        newTab.target = actions
        newTab.representedObject = actions
        newTab.setImageIfDesired(systemSymbolName: "plus")
        menu.addItem(newTab)

        let groupItem = NSMenuItem(
            title: String(localized: "Group Tabs by Directory"),
            action: #selector(ProjectsHeaderMenuActions.toggleAutoGroup(_:)),
            keyEquivalent: ""
        )
        groupItem.target = actions
        groupItem.representedObject = actions
        groupItem.state = verticalTabRailAutoGroupEnabled() ? .on : .off
        groupItem.setImageIfDesired(systemSymbolName: "square.stack.3d.up")
        menu.addItem(groupItem)

        return menu
    }

    // MARK: - Native Confirmation / Rename Alerts

    static func presentRenameAlert(
        session: AdeckDaemonConversationSummary,
        anchorWindow: NSWindow?,
        adeckDaemonStore: AdeckDaemonStore = .shared
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Rename Session")
        alert.informativeText = String(localized: "Enter a new title for this session.")
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = session.hasExplicitTitle ? session.resolvedTitle : ""
        field.placeholderString = String(localized: "New Session")
        alert.accessoryView = field

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            let nextTitle = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !nextTitle.isEmpty else { return }
            adeckDaemonStore.renameSession(session.id, title: nextTitle)
        }

        if let anchorWindow {
            alert.beginSheetModal(for: anchorWindow) { response in
                MainActor.assumeIsolated { handleResponse(response) }
            }
            DispatchQueue.main.async {
                field.window?.makeFirstResponder(field)
                field.selectText(nil)
            }
        } else {
            alert.window.initialFirstResponder = field
            DispatchQueue.main.async {
                field.selectText(nil)
            }
            handleResponse(alert.runModal())
        }
    }

    static func presentDeleteConfirmation(
        session: AdeckDaemonConversationSummary,
        anchorWindow: NSWindow?,
        adeckDaemonStore: AdeckDaemonStore = .shared,
        railStore: AdeckDaemonRailWorkspaceStore = .shared
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Delete Session?")
        alert.informativeText = String(
            format: String(localized: "This permanently deletes \"%@\" and its conversation history."),
            session.resolvedTitle
        )
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        if let deleteButton = alert.buttons.first {
            deleteButton.hasDestructiveAction = true
        }

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            railStore.handleSessionDeleted(session.id)
            adeckDaemonStore.deleteSession(session.id)
        }

        if let anchorWindow {
            alert.beginSheetModal(for: anchorWindow) { response in
                MainActor.assumeIsolated { handleResponse(response) }
            }
        } else {
            handleResponse(alert.runModal())
        }
    }

    static func presentDeleteBotConfirmation(
        bot: VaultAgentProfile,
        anchorWindow: NSWindow?,
        adeckDaemonStore: AdeckDaemonStore = .shared
    ) {
        guard bot.id != "assistant" else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Delete Bot?")
        alert.informativeText = String(
            format: String(localized: "Remove \"%@\" (@%@)? Bound channels will fall back to the default Assistant until reassigned."),
            bot.title,
            bot.name
        )
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        if let deleteButton = alert.buttons.first {
            deleteButton.hasDestructiveAction = true
        }

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            Task { @MainActor in
                _ = try? await adeckDaemonStore.deleteBot(id: bot.id)
            }
        }

        if let anchorWindow {
            alert.beginSheetModal(for: anchorWindow) { response in
                MainActor.assumeIsolated { handleResponse(response) }
            }
        } else {
            handleResponse(alert.runModal())
        }
    }

    // MARK: - Action Targets

    private final class DispatchMenuBox: NSObject {
        let actions: SessionMenuActions
        let dispatchID: String
        let label: String

        init(actions: SessionMenuActions, dispatchID: String, label: String) {
            self.actions = actions
            self.dispatchID = dispatchID
            self.label = label
        }
    }

    @MainActor
    private final class SessionMenuActions: NSObject {
        private let session: AdeckDaemonConversationSummary
        private weak var anchorWindow: NSWindow?
        private weak var ghostty: Ghostty.App?
        private let adeckDaemonStore: AdeckDaemonStore
        private let railStore: AdeckDaemonRailWorkspaceStore

        init(
            session: AdeckDaemonConversationSummary,
            anchorWindow: NSWindow?,
            ghostty: Ghostty.App?,
            adeckDaemonStore: AdeckDaemonStore,
            railStore: AdeckDaemonRailWorkspaceStore
        ) {
            self.session = session
            self.anchorWindow = anchorWindow
            self.ghostty = ghostty
            self.adeckDaemonStore = adeckDaemonStore
            self.railStore = railStore
            super.init()
        }

        @objc func openSession(_ sender: Any?) {
            railStore.openSession(session.id, in: anchorWindow, adeckDaemonStore: adeckDaemonStore)
        }

        @objc func toggleTerminal(_ sender: Any?) {
            railStore.toggleTerminal(for: session.id, in: anchorWindow, adeckDaemonStore: adeckDaemonStore)
        }

        @objc func viewChildTabsTerminal(_ sender: Any?) {
            railStore.showTerminal(
                for: session.id,
                target: .childTabs(conversationID: session.id),
                in: anchorWindow,
                adeckDaemonStore: adeckDaemonStore
            )
        }

        @objc func viewSpecificDispatchTerminal(_ sender: Any?) {
            guard let item = sender as? NSMenuItem,
                  let box = item.representedObject as? DispatchMenuBox else { return }
            railStore.showTerminal(
                for: session.id,
                target: .dispatch(dispatchID: box.dispatchID, title: box.label),
                in: anchorWindow,
                adeckDaemonStore: adeckDaemonStore
            )
        }

        @objc func openTerminalInNewTab(_ sender: Any?) {
            guard let ghostty else { return }
            railStore.openTerminalInNewProjectTab(
                for: session.id,
                ghostty: ghostty,
                anchor: anchorWindow,
                adeckDaemonStore: adeckDaemonStore
            )
        }

        @objc func openStandaloneWindow(_ sender: Any?) {
            guard let ghostty else { return }
            AdeckDaemonWindowController.shared(ghostty).present(conversationID: session.id)
        }

        @objc func createNewSession(_ sender: Any?) {
            adeckDaemonStore.createNewSession(agentID: session.effectiveBotID) { [weak anchorWindow, railStore, adeckDaemonStore] createdID in
                railStore.openSession(createdID, in: anchorWindow, adeckDaemonStore: adeckDaemonStore)
            }
        }

        @objc func openBotSettings(_ sender: Any?) {
            let bot = adeckDaemonStore.resolvedBot(forID: session.effectiveBotID)
            railStore.openBotSettings(for: bot, tab: .channels)
        }

        @objc func togglePin(_ sender: Any?) {
            railStore.togglePin(session.id)
        }

        @objc func hideFromActiveList(_ sender: Any?) {
            railStore.deactivateSession(session.id, in: anchorWindow)
        }

        @objc func renameSession(_ sender: Any?) {
            AdeckDaemonSessionContextMenu.presentRenameAlert(
                session: session,
                anchorWindow: anchorWindow,
                adeckDaemonStore: adeckDaemonStore
            )
        }

        @objc func stopRunningTurn(_ sender: Any?) {
            adeckDaemonStore.cancelConversationRun(session.id)
        }

        @objc func copySessionID(_ sender: Any?) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(session.id, forType: .string)
            adeckDaemonStore.flashBanner(String(localized: "Copied session ID."))
        }

        @objc func copyWorkingDirectory(_ sender: Any?) {
            guard let workspace = session.effectiveWorkspacePath, !workspace.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(workspace, forType: .string)
            adeckDaemonStore.flashBanner(String(localized: "Copied working directory."))
        }

        @objc func revealWorkspace(_ sender: Any?) {
            guard let workspace = session.effectiveWorkspacePath,
                  FileManager.default.fileExists(atPath: workspace) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: workspace)])
        }

        @objc func copyAttachCommand(_ sender: Any?) {
            guard let item = sender as? NSMenuItem,
                  let box = item.representedObject as? DispatchMenuBox else { return }
            adeckDaemonStore.copyDispatchAttachCommand(id: box.dispatchID)
        }

        @objc func copyLatestReply(_ sender: Any?) {
            guard let reply = adeckDaemonStore.latestAssistantReply(forConversationID: session.id) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(reply, forType: .string)
            adeckDaemonStore.flashBanner(String(localized: "Copied latest reply."))
        }

        @objc func deleteSession(_ sender: Any?) {
            AdeckDaemonSessionContextMenu.presentDeleteConfirmation(
                session: session,
                anchorWindow: anchorWindow,
                adeckDaemonStore: adeckDaemonStore,
                railStore: railStore
            )
        }
    }

    @MainActor
    private final class BotMenuActions: NSObject {
        private let bot: VaultAgentProfile
        private weak var anchorWindow: NSWindow?
        private weak var ghostty: Ghostty.App?
        private let adeckDaemonStore: AdeckDaemonStore
        private let railStore: AdeckDaemonRailWorkspaceStore

        init(
            bot: VaultAgentProfile,
            anchorWindow: NSWindow?,
            ghostty: Ghostty.App?,
            adeckDaemonStore: AdeckDaemonStore,
            railStore: AdeckDaemonRailWorkspaceStore
        ) {
            self.bot = bot
            self.anchorWindow = anchorWindow
            self.ghostty = ghostty
            self.adeckDaemonStore = adeckDaemonStore
            self.railStore = railStore
            super.init()
        }

        @objc func openBot(_ sender: Any?) {
            if !railStore.isBotExpanded(bot.id) {
                withAnimation(AdeckDaemonBotDisclosureMotion.animation()) {
                    railStore.expandBot(bot.id)
                }
            }
            railStore.openBotWorkspace(bot, in: anchorWindow, adeckDaemonStore: adeckDaemonStore)
        }

        @objc func newSessionInBot(_ sender: Any?) {
            withAnimation(AdeckDaemonBotDisclosureMotion.animation()) {
                railStore.expandBot(bot.id)
            }
            adeckDaemonStore.createNewSession(agentID: bot.id) { [weak anchorWindow, railStore, adeckDaemonStore] createdID in
                railStore.openSession(createdID, in: anchorWindow, adeckDaemonStore: adeckDaemonStore)
            }
        }

        @objc func openScheduledTasks(_ sender: Any?) {
            railStore.openBotSettings(for: bot, tab: .schedules)
        }

        @objc func openChannelBinding(_ sender: Any?) {
            railStore.openBotSettings(for: bot, tab: .channels)
        }

        @objc func openProfileSettings(_ sender: Any?) {
            railStore.openBotSettings(for: bot, tab: .profile)
        }

        @objc func openBotHistory(_ sender: Any?) {
            railStore.openHistoryPage(for: anchorWindow, botID: bot.id, adeckDaemonStore: adeckDaemonStore)
        }

        @objc func toggleExpand(_ sender: Any?) {
            withAnimation(AdeckDaemonBotDisclosureMotion.animation()) {
                railStore.toggleBotExpanded(bot.id)
            }
        }

        @objc func openStandaloneWindow(_ sender: Any?) {
            guard let ghostty else { return }
            adeckDaemonStore.selectedBotID = bot.id
            let firstSession = adeckDaemonStore.sessions(forBotID: bot.id).first?.id
            AdeckDaemonWindowController.shared(ghostty).present(conversationID: firstSession)
        }

        @objc func copyBotID(_ sender: Any?) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(bot.id, forType: .string)
            adeckDaemonStore.flashBanner(String(localized: "Copied Bot ID."))
        }

        @objc func deleteBot(_ sender: Any?) {
            AdeckDaemonSessionContextMenu.presentDeleteBotConfirmation(
                bot: bot,
                anchorWindow: anchorWindow,
                adeckDaemonStore: adeckDaemonStore
            )
        }
    }

    @MainActor
    private final class SectionHeaderMenuActions: NSObject {
        private weak var anchorWindow: NSWindow?
        private weak var ghostty: Ghostty.App?
        private let adeckDaemonStore: AdeckDaemonStore
        private let railStore: AdeckDaemonRailWorkspaceStore

        init(
            anchorWindow: NSWindow?,
            ghostty: Ghostty.App?,
            adeckDaemonStore: AdeckDaemonStore,
            railStore: AdeckDaemonRailWorkspaceStore
        ) {
            self.anchorWindow = anchorWindow
            self.ghostty = ghostty
            self.adeckDaemonStore = adeckDaemonStore
            self.railStore = railStore
            super.init()
        }

        @objc func createNewBot(_ sender: Any?) {
            railStore.openBotSettings(for: nil, tab: .profile)
        }

        @objc func createNewSession(_ sender: Any?) {
            adeckDaemonStore.createNewSession(agentID: adeckDaemonStore.selectedBotID) { [weak anchorWindow, railStore, adeckDaemonStore] createdID in
                railStore.openSession(createdID, in: anchorWindow, adeckDaemonStore: adeckDaemonStore)
            }
        }

        @objc func openScheduledTasks(_ sender: Any?) {
            if let ghostty {
                AdeckDaemonWindowController.shared(ghostty).present(section: .cron)
            } else {
                AdeckDaemonHubStatus.shared.openSettings(tab: .schedules)
            }
        }

        @objc func openAllHistory(_ sender: Any?) {
            railStore.openHistoryPage(for: anchorWindow, botID: nil, adeckDaemonStore: adeckDaemonStore)
        }

        @objc func openStandaloneWindow(_ sender: Any?) {
            guard let ghostty else { return }
            AdeckDaemonWindowController.shared(ghostty).present()
        }

        @objc func refreshSessions(_ sender: Any?) {
            adeckDaemonStore.refresh()
            adeckDaemonStore.refreshBots()
            adeckDaemonStore.refreshDaemonChannels()
            adeckDaemonStore.refreshDispatches()
            adeckDaemonStore.refreshAttentions()
        }

        @objc func openSettings(_ sender: Any?) {
            AdeckDaemonHubStatus.shared.openSettings(tab: .channels)
        }
    }

    @MainActor
    private final class ProjectsHeaderMenuActions: NSObject {
        private weak var model: WindowTabsModel?
        private weak var anchorWindow: NSWindow?
        private let railStore: AdeckDaemonRailWorkspaceStore

        init(
            model: WindowTabsModel,
            anchorWindow: NSWindow?,
            railStore: AdeckDaemonRailWorkspaceStore
        ) {
            self.model = model
            self.anchorWindow = anchorWindow
            self.railStore = railStore
            super.init()
        }

        @objc func newTab(_ sender: Any?) {
            railStore.exitAdeckDaemonView(for: anchorWindow)
            model?.newTab()
        }

        @objc func toggleAutoGroup(_ sender: Any?) {
            UserDefaults.standard.set(
                !verticalTabRailAutoGroupEnabled(),
                forKey: verticalTabRailAutoGroupKey
            )
        }
    }
}

#endif
