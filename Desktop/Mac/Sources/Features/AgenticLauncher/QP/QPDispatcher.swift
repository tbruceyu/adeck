import AppKit
import AdeckHUD

/// Runs isolated QuickPalette actions. Adeck-specific AI / terminal / skill
/// flows stay in `ALViewModel`.
@MainActor
enum QPDispatcher {
    static func runCatalog(_ id: QPCommandID, vm: ALViewModel) -> ALActionResult {
        switch id {
        case .newAgentSession:
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                let anchor = NSApp.keyWindow ?? NSApp.mainWindow ?? TerminalController.all.first?.window
                _ = VisualAgentSessionLauncher.openCreationCanvas(anchorWindow: anchor)
            }
            return .executed
        case .clipboardHistory:
            vm.openPage(.clipboard)
            return .inserted
        case .screenshot:
            openSystemScreenshot()
            return .executed
        case .calculatorHistory:
            vm.openCalculatorHistory()
            return .inserted
        case .searchFiles:
            vm.openPage(.fileSearch)
            return .inserted
        case .showNotes:
            QPNotes.showLastOrCreate()
            return .executed
        case .createNote:
            QPNotes.open(QPNotes.create().path)
            return .executed
        case .searchNotes:
            vm.openPage(.notes)
            return .inserted
        case .searchSnippets:
            vm.openPage(.snippets)
            return .inserted
        case .createSnippet:
            vm.beginSnippetCreation()
            return .inserted
        case .searchQuicklinks:
            vm.openPage(.quicklinks)
            return .inserted
        case .createQuicklink:
            promptNewQuicklink()
            return .inserted
        case .switchWindow:
            vm.openPage(.windowSwitcher)
            return .inserted
        case .uninstallApp:
            vm.openPage(.uninstall)
            return .inserted
        case .exportSettings:
            QPBackup.exportSettings()
            return .executed
        case .importSettings:
            QPBackup.importSettings()
            return .executed
        case .fixGrammar, .rewrite, .translate, .summarize:
            return runQuickAI(id, vm: vm)
        case .checkForUpdates:
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                guard let appDelegate = NSApp.delegate as? AppDelegate else { return }
                let updateVM = appDelegate.updateController.viewModel
                switch updateVM.state {
                case .updateAvailable:
                    UpdateDialogWindowController.shared.present(model: updateVM)
                case .readyToInstall:
                    updateVM.state.confirm()
                default:
                    appDelegate.checkForUpdates(nil)
                }
            }
            return .executed
        case .settings:
            AdeckHUDManager.shared.showSettings()
            return .executed
        case .about:
            AboutController.shared.show()
            return .executed
        case .quitAdeck:
            NSApp.terminate(nil)
            return .executed
        }
    }

    static func systemScreenshotAppURL() -> URL {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.screenshot.launcher")
            ?? URL(fileURLWithPath: "/System/Applications/Utilities/Screenshot.app")
    }

    private static func openSystemScreenshot() {
        let appURL = systemScreenshotAppURL()
        // Wait briefly so the launcher panel finishes dismissing before the
        // macOS Screenshot & Screen Recording overlay appears.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
                guard error != nil else { return }
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                process.arguments = ["-i", "-U"]
                try? process.run()
            }
        }
    }

    static func googleSearchURL(for query: String) -> URL? {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        var components = URLComponents(string: "https://www.google.com/search")
        components?.queryItems = [URLQueryItem(name: "q", value: query)]
        return components?.url
    }

    static func runGoogleSearch(_ query: String) -> ALActionResult {
        guard let url = googleSearchURL(for: query) else { return .none }
        NSWorkspace.shared.open(url)
        return .executed
    }

    static func runQuicklink(_ link: QPQuicklink, argument: String) -> ALActionResult {
        if link.needsArgument, argument.trimmingCharacters(in: .whitespaces).isEmpty {
            return .none
        }
        guard let url = QPQuicklinks.resolvedURL(link, argument: argument) else { return .none }
        NSWorkspace.shared.open(url)
        return .executed
    }

    static func runCustomCommand(_ command: QPCustomCommand, cwd: String) -> ALActionResult {
        let normalized = ALCommandText.normalized(command.command)
        guard !normalized.isEmpty else { return .none }
        AL.commandRecord(normalized)
        ALDirectoryHistory.record(cwd)
        NotificationCenter.default.post(
            name: .agenticLauncherRunCommand,
            object: nil,
            userInfo: ["text": normalized, "cwd": cwd]
        )
        // Keep the launcher visible so its PTY surface can be used immediately.
        return .inserted
    }

    private static func runQuickAI(_ id: QPCommandID, vm: ALViewModel) -> ALActionResult {
        let selection = vm.ambientContext?.selectedText ?? ""
        let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let typed = vm.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let source: String
        if typed.count > 3 && !QPSearch.matches(typed, id.title) && !id.aliases.contains(where: { QPSearch.matches(typed, $0) }) {
            source = typed
        } else if !selection.isEmpty {
            source = selection
        } else {
            source = clip
        }
        guard !source.isEmpty else {
            vm.showToast(
                message: String(localized: "Select or copy text first"),
                systemImage: "doc.on.clipboard"
            )
            return .inserted
        }
        let prompt: String
        switch id {
        case .fixGrammar:
            prompt = String(localized: "Fix the grammar and spelling of the following text. Return only the corrected text:\n\n") + source
        case .rewrite:
            prompt = String(localized: "Rewrite the following text so it is clearer. Return only the rewritten text:\n\n") + source
        case .translate:
            prompt = String(localized: "Translate the following text. Detect the language and translate to the other of English or Simplified Chinese. Return only the translation:\n\n") + source
        case .summarize:
            prompt = String(localized: "Summarize the following text concisely:\n\n") + source
        default:
            return .none
        }
        return vm.startAdeckDaemonPrompt(prompt)
    }

    static func promptNewQuicklink(editing existing: QPQuicklink? = nil) {
        guard let values = promptFields(
            title: existing == nil ? String(localized: "Create Quicklink") : String(localized: "Edit Quicklink"),
            fields: [
                (String(localized: "Name"), existing?.name ?? ""),
                (String(localized: "URL (use {query} for arguments)"), existing?.destination ?? ""),
                (String(localized: "Keyword"), existing?.keyword ?? ""),
            ]
        ) else { return }
        let name = values[0]
        let destination = values[1]
        guard !name.isEmpty, !destination.isEmpty else { return }
        let link = QPQuicklink(
            id: existing?.id ?? UUID().uuidString,
            name: name,
            destination: destination,
            keyword: values[2]
        )
        QPQuicklinks.upsert(link)
    }

    static func promptEditCustomCommand(_ existing: QPCustomCommand) {
        guard let values = promptFields(
            title: String(localized: "Edit Custom Command"),
            fields: [
                (String(localized: "Name"), existing.name),
                (String(localized: "Command"), existing.command),
                (String(localized: "Keyword"), existing.keyword),
            ]
        ) else { return }
        let name = values[0]
        let command = values[1]
        guard !name.isEmpty, !command.isEmpty else { return }
        QPCustomCommands.upsert(QPCustomCommand(
            id: existing.id,
            name: name,
            command: command,
            keyword: values[2]
        ))
    }

    private static func promptFields(title: String, fields: [(placeholder: String, initial: String)]) -> [String]? {
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        var inputs: [NSTextField] = []
        for spec in fields {
            let field = NSTextField(string: spec.initial)
            field.placeholderString = spec.placeholder
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
            stack.addArrangedSubview(field)
            inputs.append(field)
        }
        alert.accessoryView = stack
        if let first = inputs.first {
            alert.window.initialFirstResponder = first
        }
        alert.window.level = .modalPanel
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let values = inputs.map { $0.stringValue.trimmingCharacters(in: .whitespaces) }
        guard values.contains(where: { !$0.isEmpty }) else { return nil }
        return values
    }
}
