import SwiftUI
import GhosttyKit
import AdeckHUD
import AdeckCore

func sortedTerminalPaletteOptions(_ options: [CommandOption]) -> [CommandOption] {
    options.sorted { lhs, rhs in
        let lhsTitle = lhs.title.replacingOccurrences(of: ":", with: "\t")
        let rhsTitle = rhs.title.replacingOccurrences(of: ":", with: "\t")
        let comparison = lhsTitle.localizedCaseInsensitiveCompare(rhsTitle)
        if comparison != .orderedSame {
            return comparison == .orderedAscending
        }
        if let lhsKey = lhs.sortKey, let rhsKey = rhs.sortKey {
            return lhsKey < rhsKey
        }
        return false
    }
}

struct TerminalCommandPaletteView: View {
    /// The surface that this command palette represents.
    let surfaceView: Ghostty.SurfaceView

    /// Set this to true to show the view, this will be set to false if any actions
    /// result in the view disappearing.
    @Binding var isPresented: Bool

    /// The configuration so we can lookup keyboard shortcuts.
    @ObservedObject var ghosttyConfig: Ghostty.Config

    /// The update view model for showing update commands.
    var updateViewModel: UpdateViewModel?

    /// The callback when an action is submitted.
    var onAction: ((String) -> Void)

    var body: some View {
        ZStack {
            if isPresented {
                GeometryReader { geometry in
                    VStack {
                        Spacer().frame(height: geometry.size.height * 0.05)

                        ResponderChainInjector(responder: surfaceView)
                            .frame(width: 0, height: 0)

                        CommandPaletteView(
                            isPresented: $isPresented,
                            backgroundColor: ghosttyConfig.backgroundColor,
                            options: commandOptions
                        )
                        .zIndex(1) // Ensure it's on top

                        Spacer()
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
                }
            }
        }
        .onChange(of: isPresented) { newValue in
            // When the command palette disappears we need to send focus back to the
            // surface view we were overlaid on top of. There's probably a better way
            // to handle the first responder state here but I don't know it.
            if !newValue {
                // Has to be on queue because onChange happens on a user-interactive
                // thread and Xcode is mad about this call on that.
                DispatchQueue.main.async {
                    surfaceView.window?.makeFirstResponder(surfaceView)
                }
            }
        }
    }

    /// All commands available in the command palette, combining update and terminal options.
    private var commandOptions: [CommandOption] {
        var options: [CommandOption] = []
        // Updates always appear first
        options.append(contentsOf: updateOptions)

        // Sort the rest. We replace ":" with a character that sorts before space
        // so that "Foo:" sorts before "Foo Bar:". Use sortKey as a tie-breaker
        // for stable ordering when titles are equal.
        options.append(contentsOf: sortedTerminalPaletteOptions(visualAgentOptions + jumpOptions + terminalOptions))
        return options
    }

    /// Commands for creating and toggling full-page Visual Agent sessions.
    private var visualAgentOptions: [CommandOption] {
        var options: [CommandOption] = [
            CommandOption(
                title: String(localized: "New Agent Session"),
                description: String(localized: "Create a visual Agent session with hidden terminal canvas"),
                symbols: ["⌥", "⌘", "T"],
                leadingIcon: "sparkles",
                searchAliases: ["New Agent Session", "Visual Agent", "新建 Agent 会话"]
            ) { [weak surfaceView] in
                _ = VisualAgentSessionLauncher.openCreationCanvas(
                    anchorWindow: surfaceView?.window
                )
            },
        ]

        if let controller = surfaceView.window?.windowController as? BaseTerminalController {
            switch controller.visualAgentTitlebarToggleMode {
            case .canSwitchToTerminal:
                options.append(CommandOption(
                    title: String(localized: "View in Terminal"),
                    description: String(localized: "Reveal the underlying native terminal canvas for this Agent session"),
                    symbols: ["⇧", "⌘", "E"],
                    leadingIcon: "terminal",
                    searchAliases: ["View in Terminal", "在终端中查看"]
                ) { [weak controller] in
                    controller?.showTerminalCanvas()
                })
            case .canSwitchToVisual:
                options.append(CommandOption(
                    title: String(localized: "Open Visual Agent View"),
                    description: String(localized: "Hide the terminal canvas and open this Agent session visually"),
                    symbols: ["⇧", "⌘", "E"],
                    leadingIcon: "sparkles",
                    searchAliases: ["Open Visual Agent View", "打开可视化 Agent 视图"]
                ) { [weak controller] in
                    _ = controller?.toggleVisualAgentAndTerminal()
                })
            case .hidden:
                break
            }
        }
        return options
    }

    /// Commands for installing or canceling available updates.
    private var updateOptions: [CommandOption] {
        var options: [CommandOption] = []

        guard let updateViewModel else {
            return options
        }

        if updateViewModel.state.isInstallable {
            let title: String
            switch updateViewModel.state {
            case .updateAvailable:
                title = String(localized: "Open Update Window")
            case .readyToInstall:
                title = String(localized: "Install and Relaunch")
            default:
                title = updateViewModel.text
            }

            options.append(CommandOption(
                title: title,
                description: updateViewModel.description,
                leadingIcon: updateViewModel.iconName ?? "arrow.down.circle.fill",
                badge: updateViewModel.badge,
                emphasis: true
            ) {
                if case .updateAvailable = updateViewModel.state {
                    UpdateDialogWindowController.shared.present(model: updateViewModel)
                } else {
                    (NSApp.delegate as? AppDelegate)?.updateController.viewModel.state.confirm()
                }
            })
        }

        if updateViewModel.state.isCancellable {
            if case .updateAvailable = updateViewModel.state {
                options.append(CommandOption(
                    title: String(localized: "Dismiss Update Banner"),
                    description: String(localized: "Remind Me Later")
                ) {
                    updateViewModel.state.dismissBanner()
                    UpdateDialogWindowController.shared.closeDialog()
                })
                options.append(CommandOption(
                    title: String(localized: "Skip This Version"),
                    description: String(localized: "Skip this version")
                ) {
                    updateViewModel.state.skip()
                    UpdateDialogWindowController.shared.closeDialog()
                })
            } else {
                options.append(CommandOption(
                    title: String(localized: "Cancel Update"),
                    description: String(localized: "Stop the current update process")
                ) {
                    updateViewModel.state.cancel()
                    UpdateDialogWindowController.shared.closeDialog()
                })
            }
        }

        return options
    }

    /// Custom commands from the command-palette-entry configuration.
    private var terminalOptions: [CommandOption] {
        guard let appDelegate = NSApp.delegate as? AppDelegate else { return [] }
        return appDelegate.ghostty.config.commandPaletteEntries
            .filter { $0.isSupported && !TerminalCommandPresentation.shouldExcludeFromPalette($0) }
            .map { c in
                let symbols = appDelegate.ghostty.config.keyboardShortcut(for: c.action)?.keyList
                let presented = TerminalCommandPresentation.present(c)
                return CommandOption(
                    title: presented.title,
                    description: presented.description,
                    symbols: symbols,
                    searchAliases: presented.aliases
                ) {
                    onAction(c.action)
                }
            }
    }

    /// Commands for jumping to other terminal surfaces.
    private var jumpOptions: [CommandOption] {
        struct RawJump {
            let baseTitle: String
            let subtitle: String?
            let description: String?
            let leadingIcon: String
            let leadingColor: Color?
            let badge: String?
            let surface: Ghostty.SurfaceView
            let disambiguator: String
        }

        var rawJumps: [RawJump] = []

        for controller in TerminalController.all {
            guard let window = controller.window else { continue }

            let color = (window as? TerminalWindow)?.tabColor
            let displayColor = color != TerminalTabColor.none ? color : nil
            let panes = Array(controller.surfaceTree)
            let isSplitTab = panes.count > 1

            for (paneIndex, surface) in panes.enumerated() {
                let liveMatch: (sessionId: String, session: SessionSnapshot)? = {
                    guard let match = AdeckHUDManager.shared.session(forSurfaceId: surface.id.uuidString),
                          AgentSessionActions.isLiveForegroundSession(surface: surface, session: match.session) else {
                        return nil
                    }
                    return match
                }()

                let rawPwd = liveMatch?.session.cwd ?? surface.pwd
                let pwd = rawPwd?.abbreviatedPath
                let paneTitle = surface.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let windowTitle = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let overrideTitle = controller.titleOverride?.trimmingCharacters(in: .whitespacesAndNewlines)

                let displayTitle: String
                let badge: String?
                let icon: String
                let disambiguator: String

                if let liveMatch {
                    let source = AgentSessionRecord.source(forSessionSource: liveMatch.session.source)
                    let displaySessionID = liveMatch.session.displaySessionId(sessionId: liveMatch.sessionId)
                    let sessionTitle = AgentTargetLabelFormatter.resolvedSessionTitle(
                        sourceID: source.id,
                        sessionID: displaySessionID,
                        session: liveMatch.session,
                        controllerTitleOverride: isSplitTab ? nil : overrideTitle,
                        surfaceTitle: paneTitle
                    )
                    let workspaceLabel = AgentTargetLabelFormatter.workspaceLabel(
                        cwd: rawPwd,
                        remoteHost: liveMatch.session.remoteHostName
                    )
                    var parts: [String] = []
                    if let sessionTitle, !sessionTitle.isEmpty {
                        parts.append(sessionTitle)
                    }
                    parts.append(source.displayName)
                    if let workspaceLabel, !workspaceLabel.isEmpty {
                        parts.append(workspaceLabel)
                    }
                    if isSplitTab {
                        parts.append(String(format: String(localized: "Pane %lld"), Int64(paneIndex + 1)))
                    }
                    displayTitle = parts.joined(separator: " · ")
                    badge = AgentTargetLabelFormatter.shortStatusLabel(for: liveMatch.session.status)
                    icon = "sparkles"
                    disambiguator = displaySessionID
                } else {
                    let base: String
                    if let overrideTitle, !overrideTitle.isEmpty {
                        if isSplitTab, !paneTitle.isEmpty, paneTitle != overrideTitle {
                            base = "\(overrideTitle) · \(paneTitle)"
                        } else if isSplitTab {
                            base = "\(overrideTitle) · \(String(format: String(localized: "Pane %lld"), Int64(paneIndex + 1)))"
                        } else {
                            base = overrideTitle
                        }
                    } else if !paneTitle.isEmpty {
                        base = isSplitTab
                            ? "\(paneTitle) · \(String(format: String(localized: "Pane %lld"), Int64(paneIndex + 1)))"
                            : paneTitle
                    } else if !windowTitle.isEmpty {
                        base = isSplitTab
                            ? "\(windowTitle) · \(String(format: String(localized: "Pane %lld"), Int64(paneIndex + 1)))"
                            : windowTitle
                    } else {
                        base = isSplitTab
                            ? "\(String(localized: "Untitled")) · \(String(format: String(localized: "Pane %lld"), Int64(paneIndex + 1)))"
                            : String(localized: "Untitled")
                    }
                    displayTitle = base
                    badge = nil
                    icon = isSplitTab ? "rectangle.split.2x1" : "rectangle.on.rectangle"
                    disambiguator = surface.id.uuidString
                }

                let subtitle: String? = if let pwd, !displayTitle.contains(pwd) {
                    pwd
                } else {
                    nil
                }

                rawJumps.append(RawJump(
                    baseTitle: "Focus: \(displayTitle)",
                    subtitle: subtitle,
                    description: rawPwd ?? displayTitle,
                    leadingIcon: icon,
                    leadingColor: displayColor?.displayColor.map { Color($0) },
                    badge: badge,
                    surface: surface,
                    disambiguator: disambiguator
                ))
            }
        }

        let finalTitles = AgentTargetLabelFormatter.disambiguatedLabels(
            baseLabels: rawJumps.map(\.baseTitle),
            sessionIDs: rawJumps.map(\.disambiguator)
        )

        return zip(rawJumps, finalTitles).map { item, title in
            CommandOption(
                title: title,
                subtitle: item.subtitle,
                description: item.description,
                leadingIcon: item.leadingIcon,
                leadingColor: item.leadingColor,
                badge: item.badge,
                sortKey: ObjectIdentifier(item.surface)
            ) {
                NotificationCenter.default.post(
                    name: Ghostty.Notification.ghosttyPresentTerminal,
                    object: item.surface
                )
            }
        }
    }

}

/// Filters out non-macOS/easter-egg/noisy built-in Ghostty palette entries and
/// provides localized English/Simplified Chinese titles, descriptions, and
/// bilingual search aliases while passing user-configured custom entries through.
enum TerminalCommandPresentation {
    /// Returns true if a built-in Ghostty command palette entry should be hidden
    /// from the macOS terminal command palette.
    static func shouldExcludeFromPalette(
        title: String,
        description: String,
        action: String,
        actionKey: String
    ) -> Bool {
        // Drop the upstream Ghostty ghost easter egg without blocking user custom `text:` entries.
        if actionKey == "text",
           title == "Adeck",
           description == "Put a little Adeck in your terminal." {
            return true
        }
        // X11 middle-click selection clipboard is unsupported on macOS.
        if actionKey == "paste_from_selection" {
            return true
        }
        // Keep plain-text temp-file exports, drop the 12 noisy HTML/ANSI variants.
        if (actionKey == "write_screen_file" || actionKey == "write_selection_file"),
           (action.contains(",html") || action.contains(",vt")) {
            return true
        }
        return false
    }

    static func shouldExcludeFromPalette(_ command: Ghostty.Command) -> Bool {
        shouldExcludeFromPalette(
            title: command.title,
            description: command.description,
            action: command.action,
            actionKey: command.actionKey
        )
    }

    static func present(_ command: Ghostty.Command) -> (title: String, description: String, aliases: [String]) {
        present(title: command.title, description: command.description)
    }

    static func present(
        title rawTitle: String,
        description rawDescription: String
    ) -> (title: String, description: String, aliases: [String]) {
        guard let localized = localizedBuiltIn(title: rawTitle) else {
            return (rawTitle, rawDescription, [])
        }
        let aliases = localized.title == rawTitle ? [] : [rawTitle]
        return (localized.title, localized.description, aliases)
    }

    private static func localizedBuiltIn(title: String) -> (title: String, description: String)? {
        switch title {
        case "Reset Terminal":
            return (String(localized: "Reset Terminal"), String(localized: "Reset the terminal to a clean state."))
        case "Copy to Clipboard":
            return (String(localized: "Copy to Clipboard"), String(localized: "Copy the selected text to the clipboard in both plain and styled formats."))
        case "Copy Selection as Plain Text to Clipboard":
            return (String(localized: "Copy Selection as Plain Text to Clipboard"), String(localized: "Copy the selected text as plain text to the clipboard."))
        case "Copy Selection as ANSI Sequences to Clipboard":
            return (String(localized: "Copy Selection as ANSI Sequences to Clipboard"), String(localized: "Copy the selected text as ANSI escape sequences to the clipboard."))
        case "Copy Selection as HTML to Clipboard":
            return (String(localized: "Copy Selection as HTML to Clipboard"), String(localized: "Copy the selected text as HTML to the clipboard."))
        case "Copy URL to Clipboard":
            return (String(localized: "Copy URL to Clipboard"), String(localized: "Copy the URL under the cursor to the clipboard."))
        case "Copy Terminal Title to Clipboard":
            return (String(localized: "Copy Terminal Title to Clipboard"), String(localized: "Copy the terminal title to the clipboard."))
        case "Paste from Clipboard":
            return (String(localized: "Paste from Clipboard"), String(localized: "Paste the contents of the clipboard."))
        case "Start Search":
            return (String(localized: "Start Search"), String(localized: "Start a search if one isn't already active."))
        case "Search Selection":
            return (String(localized: "Search Selection"), String(localized: "Start a search for the current text selection."))
        case "End Search":
            return (String(localized: "End Search"), String(localized: "End the current search and hide the search bar."))
        case "Next Search Result":
            return (String(localized: "Next Search Result"), String(localized: "Navigate to the next search result."))
        case "Previous Search Result":
            return (String(localized: "Previous Search Result"), String(localized: "Navigate to the previous search result."))
        case "Increase Font Size":
            return (String(localized: "Increase Font Size"), String(localized: "Increase the font size by 1 point."))
        case "Decrease Font Size":
            return (String(localized: "Decrease Font Size"), String(localized: "Decrease the font size by 1 point."))
        case "Reset Font Size":
            return (String(localized: "Reset Font Size"), String(localized: "Reset the font size to the default."))
        case "Clear Screen":
            return (String(localized: "Clear Screen"), String(localized: "Clear the screen and scrollback."))
        case "Select All":
            return (String(localized: "Select All"), String(localized: "Select all text on the screen."))
        case "Scroll to Top":
            return (String(localized: "Scroll to Top"), String(localized: "Scroll to the top of the screen."))
        case "Scroll to Bottom":
            return (String(localized: "Scroll to Bottom"), String(localized: "Scroll to the bottom of the screen."))
        case "Scroll to Selection":
            return (String(localized: "Scroll to Selection"), String(localized: "Scroll to the selected text."))
        case "Scroll Page Up":
            return (String(localized: "Scroll Page Up"), String(localized: "Scroll the screen up by a page."))
        case "Scroll Page Down":
            return (String(localized: "Scroll Page Down"), String(localized: "Scroll the screen down by a page."))
        case "Copy Screen to Temporary File and Copy Path":
            return (String(localized: "Copy Screen to Temporary File and Copy Path"), String(localized: "Save the screen contents to a temporary file and copy its path."))
        case "Copy Screen to Temporary File and Paste Path":
            return (String(localized: "Copy Screen to Temporary File and Paste Path"), String(localized: "Save the screen contents to a temporary file and paste its path."))
        case "Copy Screen to Temporary File and Open":
            return (String(localized: "Copy Screen to Temporary File and Open"), String(localized: "Save the screen contents to a temporary file and open it."))
        case "Copy Selection to Temporary File and Copy Path":
            return (String(localized: "Copy Selection to Temporary File and Copy Path"), String(localized: "Save the selected text to a temporary file and copy its path."))
        case "Copy Selection to Temporary File and Paste Path":
            return (String(localized: "Copy Selection to Temporary File and Paste Path"), String(localized: "Save the selected text to a temporary file and paste its path."))
        case "Copy Selection to Temporary File and Open":
            return (String(localized: "Copy Selection to Temporary File and Open"), String(localized: "Save the selected text to a temporary file and open it."))
        case "New Window":
            return (String(localized: "New Window"), String(localized: "Open a new terminal window."))
        case "New Tab":
            return (String(localized: "New Tab"), String(localized: "Open a new terminal tab."))
        case "Move Tab Left":
            return (String(localized: "Move Tab Left"), String(localized: "Move the current tab to the left."))
        case "Move Tab Right":
            return (String(localized: "Move Tab Right"), String(localized: "Move the current tab to the right."))
        case "Move Tab to New Window":
            return (String(localized: "Move Tab to New Window"), String(localized: "Move the current tab to a new window."))
        case "Change Terminal Title…", "Change Terminal Title...":
            return (String(localized: "Change Terminal Title…"), String(localized: "Prompt for a new title for the current terminal."))
        case "Change Tab Title…", "Change Tab Title...":
            return (String(localized: "Change Tab Title…"), String(localized: "Prompt for a new title for the current tab."))
        case "Split Left":
            return (String(localized: "Split Left"), String(localized: "Split the terminal to the left."))
        case "Split Right":
            return (String(localized: "Split Right"), String(localized: "Split the terminal to the right."))
        case "Split Up":
            return (String(localized: "Split Up"), String(localized: "Split the terminal up."))
        case "Split Down":
            return (String(localized: "Split Down"), String(localized: "Split the terminal down."))
        case "Focus Split: Previous":
            return (String(localized: "Focus Split: Previous"), String(localized: "Focus the previous split."))
        case "Focus Split: Next":
            return (String(localized: "Focus Split: Next"), String(localized: "Focus the next split."))
        case "Focus Split: Left":
            return (String(localized: "Focus Split: Left"), String(localized: "Focus the split to the left."))
        case "Focus Split: Right":
            return (String(localized: "Focus Split: Right"), String(localized: "Focus the split to the right."))
        case "Focus Split: Up":
            return (String(localized: "Focus Split: Up"), String(localized: "Focus the split above."))
        case "Focus Split: Down":
            return (String(localized: "Focus Split: Down"), String(localized: "Focus the split below."))
        case "Focus Window: Previous":
            return (String(localized: "Focus Window: Previous"), String(localized: "Focus the previous window."))
        case "Focus Window: Next":
            return (String(localized: "Focus Window: Next"), String(localized: "Focus the next window."))
        case "Toggle Split Zoom":
            return (String(localized: "Toggle Split Zoom"), String(localized: "Toggle the zoom state of the current split."))
        case "Toggle Read-Only Mode":
            return (String(localized: "Toggle Read-Only Mode"), String(localized: "Toggle read-only mode for the current terminal."))
        case "Equalize Splits":
            return (String(localized: "Equalize Splits"), String(localized: "Equalize the size of all splits."))
        case "Reset Window Size":
            return (String(localized: "Reset Window Size"), String(localized: "Reset the window size to the default."))
        case "Toggle Inspector":
            return (String(localized: "Toggle Inspector"), String(localized: "Toggle the terminal inspector."))
        case "Open Config Using OS editor":
            return (String(localized: "Open Config Using OS Editor"), String(localized: "Open the config file with the default editor."))
        case "Open Config in New Terminal Window":
            return (String(localized: "Open Config in New Terminal Window"), String(localized: "Open the config file in a new terminal window using $EDITOR or $VISUAL."))
        case "Reload Config":
            return (String(localized: "Reload Config"), String(localized: "Reload the config file."))
        case "Close Terminal":
            return (String(localized: "Close Terminal"), String(localized: "Close the current terminal."))
        case "Close Tab":
            return (String(localized: "Close Tab"), String(localized: "Close the current tab."))
        case "Close Other Tabs":
            return (String(localized: "Close Other Tabs"), String(localized: "Close all tabs in this window except the current one."))
        case "Close Tabs to the Right":
            return (String(localized: "Close Tabs to the Right"), String(localized: "Close all tabs to the right of the current one."))
        case "Close Window":
            return (String(localized: "Close Window"), String(localized: "Close the current window."))
        case "Close All Windows":
            return (String(localized: "Close All Windows"), String(localized: "Close all open windows."))
        case "Toggle Maximize":
            return (String(localized: "Toggle Maximize"), String(localized: "Toggle the maximized state of the current window."))
        case "Toggle Fullscreen":
            return (String(localized: "Toggle Fullscreen"), String(localized: "Toggle fullscreen mode for the current window."))
        case "Toggle Float on Top":
            return (String(localized: "Toggle Float on Top"), String(localized: "Keep the current window floating above other windows."))
        case "Toggle Secure Input":
            return (String(localized: "Toggle Secure Input"), String(localized: "Toggle macOS secure keyboard entry."))
        case "Toggle Mouse Reporting":
            return (String(localized: "Toggle Mouse Reporting"), String(localized: "Toggle whether mouse events are reported to terminal applications."))
        case "Toggle Background Opacity":
            return (String(localized: "Toggle Background Opacity"), String(localized: "Toggle background opacity for transparent windows."))
        case "Check for Updates":
            return (String(localized: "Check for Updates"), String(localized: "Check for updates to Adeck."))
        case "Undo":
            return (String(localized: "Undo"), String(localized: "Undo the last action."))
        case "Redo":
            return (String(localized: "Redo"), String(localized: "Redo the last undone action."))
        case "Quit":
            return (String(localized: "Quit"), String(localized: "Quit Adeck."))
        default:
            return nil
        }
    }
}

/// This is done to ensure that the given view is in the responder chain.
private struct ResponderChainInjector: NSViewRepresentable {
    let responder: NSResponder

    func makeNSView(context: Context) -> NSView {
        let dummy = NSView()
        DispatchQueue.main.async {
            dummy.nextResponder = responder
        }
        return dummy
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
