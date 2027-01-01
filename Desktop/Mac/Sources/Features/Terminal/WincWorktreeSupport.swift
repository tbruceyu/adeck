import AdeckCore
import AdeckHUD
import AppKit
import Foundation
import GhosttyKit
import SwiftUI

extension Notification.Name {
    /// Posted whenever Git worktrees are mutated through `adeck +ctl worktree`
    /// or Adeck UI so visible `ChangesSidebarModel` instances refresh promptly.
    static let adeckGitWorktreesDidChange = Notification.Name(
        "dev.adeck.gitWorktreesDidChange"
    )
}

// MARK: - Path Resolution & Pure Helpers

/// Pure, testable path resolution and shell-quoting helpers for Git worktrees.
enum WincWorktreePathResolver {
    struct DefaultParentResolution: Equatable, Sendable {
        let parentDirectory: String
        let leafPrefix: String
        let escapedContainer: Bool
        let containerName: String?
    }

    /// Trims trailing path separators and resolves symlinks for local paths.
    static func canonicalPath(_ rawPath: String, isRemote: Bool) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if isRemote {
            if trimmed.count > 1, trimmed.hasSuffix("/") {
                return String(trimmed.dropLast())
            }
            return trimmed
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        return WorkspaceProject.trimmedPath(for: url)
    }

    /// Returns true when `candidatePath` equals `worktreePath` or is nested inside it.
    static func path(
        _ candidatePath: String,
        isInsideWorktree worktreePath: String,
        isRemote: Bool
    ) -> Bool {
        let candidate = canonicalPath(candidatePath, isRemote: isRemote)
        let root = canonicalPath(worktreePath, isRemote: isRemote)
        guard !candidate.isEmpty, !root.isEmpty else { return false }
        if candidate == root { return true }
        let prefix = root == "/" ? "/" : root + "/"
        return candidate.hasPrefix(prefix)
    }

    /// Returns true when a worktree path lives under AdeckDaemon's managed worktrees directory.
    static func isDaemonManagedWorktree(
        path: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> Bool {
        let normalized = canonicalPath(path, isRemote: false)
        if normalized.contains("/.adeck/adeck-daemon/worktrees/") {
            return true
        }
        let managedDir = canonicalPath(
            (homeDirectory as NSString).appendingPathComponent(".adeck/adeck-daemon/worktrees"),
            isRemote: false
        )
        guard !managedDir.isEmpty else { return false }
        return normalized.hasPrefix(managedDir + "/")
    }

    /// Resolves a safe default parent directory for a new linked worktree.
    ///
    /// When creating a worktree for a nested sub-project inside another Git
    /// repository or inside a multi-project workspace root, escapes to the
    /// outermost enclosing container's parent directory so the new worktree
    /// never pollutes the parent Git working tree or workspace directory.
    static func resolveDefaultParent(
        repoRoot: String,
        repoName: String,
        workspaceRoot: String?,
        isPrimary: Bool,
        isRemote: Bool,
        homeDirectory: String = NSHomeDirectory(),
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> DefaultParentResolution {
        let normalizedRepo = isRemote
            ? canonicalPath(repoRoot, isRemote: true)
            : WorkspaceProject.trimmedPath(
                for: URL(fileURLWithPath: (repoRoot as NSString).expandingTildeInPath, isDirectory: true)
                    .standardizedFileURL
            )
        let cleanRepoName = repoName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? URL(fileURLWithPath: normalizedRepo).lastPathComponent
            : repoName.trimmingCharacters(in: .whitespacesAndNewlines)
        let immediateParent = (normalizedRepo as NSString).deletingLastPathComponent

        if isRemote {
            return DefaultParentResolution(
                parentDirectory: immediateParent.isEmpty ? "/" : immediateParent,
                leafPrefix: cleanRepoName,
                escapedContainer: false,
                containerName: nil
            )
        }

        let normalizedHome = WorkspaceProject.trimmedPath(
            for: URL(fileURLWithPath: homeDirectory, isDirectory: true).standardizedFileURL
        )
        let normalizedWorkspace: String? = workspaceRoot.flatMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return WorkspaceProject.trimmedPath(
                for: URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
                    .standardizedFileURL
            )
        }

        // Walk ancestors above `repoRoot` to find the outermost enclosing Git
        // repository or multi-project workspace container.
        var outermostUnsafeContainer: String?
        var cursor = immediateParent
        var remainingSteps = 12
        while !cursor.isEmpty, cursor != "/", cursor != normalizedHome, remainingSteps > 0 {
            remainingSteps -= 1
            let dotGit = (cursor as NSString).appendingPathComponent(".git")
            let isEnclosingGitRepo = fileExists(dotGit)
            let isEnclosingWorkspace: Bool = {
                guard !isPrimary, let ws = normalizedWorkspace, ws != normalizedRepo else {
                    return false
                }
                if cursor == ws { return true }
                return normalizedRepo.hasPrefix(ws + "/") && cursor.hasPrefix(ws + "/")
            }()

            if isEnclosingGitRepo || isEnclosingWorkspace {
                outermostUnsafeContainer = cursor
            }

            let nextParent = (cursor as NSString).deletingLastPathComponent
            if nextParent == cursor || nextParent.isEmpty { break }
            cursor = nextParent
        }

        guard let container = outermostUnsafeContainer else {
            return DefaultParentResolution(
                parentDirectory: immediateParent.isEmpty ? normalizedHome : immediateParent,
                leafPrefix: cleanRepoName,
                escapedContainer: false,
                containerName: nil
            )
        }

        let containerName = URL(fileURLWithPath: container, isDirectory: true).lastPathComponent
        let escapedParent = (container as NSString).deletingLastPathComponent
        let targetParent: String
        if escapedParent.isEmpty || escapedParent == "/" {
            targetParent = (normalizedHome as NSString).appendingPathComponent(".adeck/worktrees")
        } else {
            targetParent = escapedParent
        }

        let sanitizedLeafPrefix: String
        let repoLeaf = URL(fileURLWithPath: normalizedRepo, isDirectory: true).lastPathComponent
        let baseLabel = cleanRepoName.contains("/") ? repoLeaf : cleanRepoName
        if !containerName.isEmpty,
           !baseLabel.localizedCaseInsensitiveContains(containerName) {
            sanitizedLeafPrefix = "\(containerName)-\(baseLabel)"
        } else {
            sanitizedLeafPrefix = baseLabel
        }

        return DefaultParentResolution(
            parentDirectory: targetParent,
            leafPrefix: sanitizedLeafPrefix,
            escapedContainer: true,
            containerName: containerName.isEmpty ? nil : containerName
        )
    }

    /// Checks whether `<repoRoot>/.adeck/worktree-setup.sh` exists on disk.
    static func setupScriptPath(
        forRepoRoot repoRoot: String,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        let trimmed = repoRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let scriptPath = ((trimmed as NSString).appendingPathComponent(".adeck") as NSString)
            .appendingPathComponent("worktree-setup.sh")
        return fileExists(scriptPath) ? scriptPath : nil
    }

    /// POSIX single-quote escaping for transparent shell commands.
    static func shellQuote(_ value: String) -> String {
        if value.isEmpty { return "''" }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Builds an optional initial shell command combining `.adeck/worktree-setup.sh`
    /// and an optional CLI agent command so failures stay visible in the terminal.
    static func buildInitialCommand(
        repoRoot: String,
        worktreePath: String,
        branchName: String?,
        agentCommand: String?,
        runSetupScript: Bool,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        let trimmedAgent = agentCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveAgent = (trimmedAgent?.isEmpty == false) ? trimmedAgent : nil

        let setupCommand: String?
        if runSetupScript, let scriptPath = setupScriptPath(forRepoRoot: repoRoot, fileExists: fileExists) {
            let branchValue = branchName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            setupCommand = "ADECK_ROOT_REPO=\(shellQuote(repoRoot)) ADECK_WORKTREE_PATH=\(shellQuote(worktreePath)) ADECK_WORKTREE_BRANCH=\(shellQuote(branchValue)) bash \(shellQuote(scriptPath))"
        } else {
            setupCommand = nil
        }

        switch (setupCommand, effectiveAgent) {
        case let (setup?, agent?):
            return "\(setup) && \(agent)"
        case let (setup?, nil):
            return setup
        case let (nil, agent?):
            return agent
        case (nil, nil):
            return nil
        }
    }

    /// Detects git's refusal to remove a worktree with modified or untracked files.
    static func isDirtyRemovalError(_ stderr: String) -> Bool {
        let lower = stderr.lowercased()
        return lower.contains("contains modified or untracked files")
            || lower.contains("use --force")
            || lower.contains("untracked files")
    }
}

// MARK: - Preferences & Models

enum WincWorktreeLaunchOption: Equatable, Sendable {
    case shell
    case agent(WorkspaceLaunchableAgent)

    var storageID: String {
        switch self {
        case .shell:
            return "shell"
        case .agent(let agent):
            return "agent:\(agent.id)"
        }
    }

    var agentCommand: String? {
        switch self {
        case .shell:
            return nil
        case .agent(let agent):
            return agent.command
        }
    }
}

enum WincWorktreePreferences {
    static let openAfterCreateKey = "wincWorktree.openAfterCreate"
    static let preferredLaunchOptionKey = "wincWorktree.preferredLaunchOption"

    static func openAfterCreate(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: openAfterCreateKey) == nil {
            return true
        }
        return defaults.bool(forKey: openAfterCreateKey)
    }

    static func setOpenAfterCreate(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: openAfterCreateKey)
    }

    static func preferredLaunchOptionID(defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: preferredLaunchOptionKey) ?? "shell"
    }

    static func setPreferredLaunchOptionID(_ value: String, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: preferredLaunchOptionKey)
    }
}

struct WincWorktreeCreateRequest: Sendable {
    let branchName: String
    let directoryPath: String
    let openAfterCreate: Bool
    let launchOption: WincWorktreeLaunchOption
    let runSetupScript: Bool
}

enum WincWorktreeRemoveDecision: Equatable, Sendable {
    case cancel
    case remove(closeTabs: Bool, deleteMergedBranch: Bool)
}

enum WincWorktreeOpenOutcome: Equatable, Sendable {
    case switchedToExisting(tabTitle: String)
    case openedNewTab
    case copiedRemoteFallback
    case failed(String)
}

// MARK: - Live Tab Locator & Opener

@MainActor
enum WincWorktreeTabLocator {
    struct OpenTabMatch {
        let controller: BaseTerminalController
        let surface: Ghostty.SurfaceView
        let surfaceCoreID: String?
        let tabTitle: String
        let activeAgentName: String?
        let activeAgentSessionID: String?
        let activeAgentStatus: String?
    }

    /// Finds all open terminal surfaces currently located inside `worktreePath`.
    static func openTabs(
        matching worktreePath: String,
        remoteEndpoint: RemoteWorkspaceEndpoint?
    ) -> [OpenTabMatch] {
        let isRemote = remoteEndpoint != nil
        var matches: [OpenTabMatch] = []

        for controller in BaseTerminalController.allLive {
            for surface in controller.allManagedSurfaces {
                let candidatePath: String?
                if let remoteEndpoint {
                    guard case .remote(let identity) = surface.sshConnectionState else {
                        continue
                    }
                    let sameHost = identity.host.caseInsensitiveCompare(remoteEndpoint.displayHost) == .orderedSame
                        || identity.groupLabel.caseInsensitiveCompare(remoteEndpoint.sshTarget) == .orderedSame
                        || identity.host.caseInsensitiveCompare(remoteEndpoint.hostKey) == .orderedSame
                    let samePort = remoteEndpoint.port == nil || identity.port == remoteEndpoint.port
                    guard sameHost && samePort else { continue }
                    candidatePath = surface.currentRemoteWorkingDirectory() ?? surface.effectivePwd
                } else {
                    if case .remote = surface.sshConnectionState {
                        continue
                    }
                    candidatePath = surface.effectivePwd
                }

                guard let candidatePath,
                      WincWorktreePathResolver.path(
                          candidatePath,
                          isInsideWorktree: worktreePath,
                          isRemote: isRemote
                      ) else {
                    continue
                }

                let hudMatch = AdeckHUDManager.shared.session(forSurfaceId: surface.id.uuidString)
                let coreID: String? = surface.surface.map { String(ghostty_surface_id($0)) }
                let rawTitle = surface.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let fallbackTitle = URL(fileURLWithPath: worktreePath).lastPathComponent
                let statusLabel: String? = hudMatch.map { match in
                    switch match.session.status {
                    case .idle: return "idle"
                    case .processing: return "processing"
                    case .running: return "running"
                    case .waitingApproval: return "waiting_approval"
                    case .waitingQuestion: return "waiting_question"
                    case .errored: return "errored"
                    }
                }
                matches.append(OpenTabMatch(
                    controller: controller,
                    surface: surface,
                    surfaceCoreID: coreID,
                    tabTitle: rawTitle.isEmpty ? fallbackTitle : rawTitle,
                    activeAgentName: hudMatch?.session.sourceLabel,
                    activeAgentSessionID: hudMatch?.sessionId,
                    activeAgentStatus: statusLabel
                ))
            }
        }
        return matches
    }

    /// Activates the window, tab, and surface for an already-open worktree tab.
    static func focus(_ match: OpenTabMatch) {
        if let window = match.controller.window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.tabGroup?.selectedWindow = window
            window.makeKeyAndOrderFront(nil)
        }
        match.controller.focusedSurface = match.surface
        if !AppDelegate.isUnitTestHost() {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Closes unique tabs hosting any of the matched worktree surfaces.
    static func closeTabs(_ matches: [OpenTabMatch]) {
        var closed = Set<ObjectIdentifier>()
        for match in matches {
            let key = ObjectIdentifier(match.controller)
            guard closed.insert(key).inserted else { continue }
            if let terminalController = match.controller as? TerminalController {
                terminalController.closeTab(nil)
            } else {
                match.controller.window?.performClose(nil)
            }
        }
    }

    /// Opens a worktree in Adeck, reusing an existing tab on primary click when
    /// `forceNew == false` and no specific agent launch command is requested.
    @discardableResult
    static func openWorktree(
        path: String,
        repoRoot: String,
        branchName: String?,
        remoteEndpoint: RemoteWorkspaceEndpoint?,
        action: FileTreeTerminalAction = .newTab,
        forceNew: Bool = false,
        launchOption: WincWorktreeLaunchOption = .shell,
        runSetupScript: Bool = false,
        anchorWindow: NSWindow?
    ) -> WincWorktreeOpenOutcome {
        if !forceNew && action == .newTab && launchOption == .shell {
            let existing = openTabs(matching: path, remoteEndpoint: remoteEndpoint)
            if let first = existing.first {
                focus(first)
                return .switchedToExisting(tabTitle: first.tabTitle)
            }
        }

        let targetURL = URL(fileURLWithPath: path, isDirectory: true)
        if let remoteEndpoint {
            if let controller = resolveControllerForRemote(
                endpoint: remoteEndpoint,
                anchorWindow: anchorWindow
            ),
               let activeSurface = controller.focusedSurface ?? controller.surfaceTree.root?.leftmostLeaf(),
               case .remote = activeSurface.sshConnectionState,
               let fgPID = activeSurface.surfaceModel?.foregroundPID,
               Ghostty.Surface.sshCloneCommand(processGroupID: fgPID, remoteDirectory: path) != nil {
                controller.openFileTreeDirectory(targetURL, action: action)
                return .openedNewTab
            }

            let fallbackCommand = "cd \(WincWorktreePathResolver.shellQuote(path))"
            WorkspaceProjectActions.copyPath(fallbackCommand)
            return .copiedRemoteFallback
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return .failed(String(localized: "Worktree directory does not exist"))
        }

        let initialCommand = WincWorktreePathResolver.buildInitialCommand(
            repoRoot: repoRoot,
            worktreePath: path,
            branchName: branchName,
            agentCommand: launchOption.agentCommand,
            runSetupScript: runSetupScript
        )
        WorkspaceProjectActions.openDirectory(
            targetURL,
            action: action,
            initialCommand: initialCommand,
            anchorWindow: anchorWindow
        )
        return .openedNewTab
    }

    private static func resolveControllerForRemote(
        endpoint: RemoteWorkspaceEndpoint,
        anchorWindow: NSWindow?
    ) -> BaseTerminalController? {
        if let anchor = anchorWindow?.windowController as? BaseTerminalController {
            return anchor
        }
        for controller in BaseTerminalController.allLive {
            if controller.allManagedSurfaces.contains(where: { $0.id.uuidString == endpoint.surfaceId }) {
                return controller
            }
        }
        return TerminalController.preferredParent ?? BaseTerminalController.allLive.first
    }
}

// MARK: - Native Worktree Dialogs & Safety Guards

@MainActor
enum WincWorktreeDialogs {
    private final class CreateWorktreeAccessoryView: NSView, NSTextFieldDelegate {
        let branchField: NSTextField
        let pathField: NSTextField
        let chooseButton: NSButton?
        let openAfterCheckbox: NSButton
        let launchPopup: NSPopUpButton?

        private let repoName: String
        private let defaultLeafName: String
        private let isRemote: Bool
        private var baseParentDirectory: String
        private var didManuallyEditPath = false
        private var isProgrammaticPathUpdate = false

        init(
            initialBranch: String,
            defaultPath: String,
            leafPrefix: String,
            defaultLeafName: String,
            initialParentDirectory: String,
            isRemote: Bool,
            escapeNote: String?,
            subProjectsNote: String?,
            setupScriptNote: String?,
            installedAgents: [WorkspaceLaunchableAgent]
        ) {
            self.repoName = leafPrefix
            self.defaultLeafName = defaultLeafName
            self.isRemote = isRemote
            self.baseParentDirectory = initialParentDirectory

            let width: CGFloat = 400
            let openDefault = WincWorktreePreferences.openAfterCreate()
            let savedLaunchID = WincWorktreePreferences.preferredLaunchOptionID()

            let branchInput = NSTextField(frame: .zero)
            branchInput.placeholderString = String(localized: "feature/worktree")
            branchInput.stringValue = initialBranch
            branchInput.usesSingleLineMode = true
            branchInput.cell?.isScrollable = true
            self.branchField = branchInput

            let pathInput = NSTextField(frame: .zero)
            pathInput.placeholderString = defaultPath
            pathInput.stringValue = defaultPath
            pathInput.usesSingleLineMode = true
            pathInput.cell?.isScrollable = true
            self.pathField = pathInput

            let chooseBtn: NSButton?
            if isRemote {
                chooseBtn = nil
            } else {
                let btn = NSButton(title: String(localized: "Choose…"), target: nil, action: nil)
                btn.bezelStyle = .rounded
                btn.controlSize = .regular
                btn.keyEquivalent = ""
                btn.toolTip = String(localized: "Choose Folder…")
                btn.setAccessibilityLabel(String(localized: "Choose Folder…"))
                btn.sizeToFit()
                chooseBtn = btn
            }
            self.chooseButton = chooseBtn

            let openCheckbox = NSButton(
                checkboxWithTitle: String(localized: "Open in new tab after creating"),
                target: nil,
                action: nil
            )
            openCheckbox.state = openDefault ? .on : .off
            self.openAfterCheckbox = openCheckbox

            let popup: NSPopUpButton?
            if !isRemote && !installedAgents.isEmpty {
                let p = NSPopUpButton(frame: .zero, pullsDown: false)
                p.addItem(withTitle: String(localized: "Terminal"))
                p.lastItem?.representedObject = "shell"
                for agent in installedAgents {
                    p.addItem(withTitle: agent.displayName)
                    p.lastItem?.representedObject = "agent:\(agent.id)"
                }
                if let matchIndex = p.itemArray.firstIndex(where: { ($0.representedObject as? String) == savedLaunchID }) {
                    p.selectItem(at: matchIndex)
                }
                p.isEnabled = openDefault
                popup = p
            } else {
                popup = nil
            }
            self.launchPopup = popup

            // Measure stacked height bottom-up for crisp native alignment.
            var cursorY: CGFloat = 4
            var noteViews: [NSTextField] = []

            func makeNoteLabel(_ text: String, color: NSColor) -> NSTextField {
                let label = NSTextField(wrappingLabelWithString: text)
                label.font = .systemFont(ofSize: 11)
                label.textColor = color
                label.preferredMaxLayoutWidth = width
                let size = label.fittingSize
                label.frame = NSRect(x: 0, y: cursorY, width: width, height: ceil(size.height))
                cursorY += ceil(size.height) + 6
                return label
            }

            if let setupScriptNote {
                noteViews.append(makeNoteLabel(setupScriptNote, color: .secondaryLabelColor))
            }
            if let subProjectsNote {
                noteViews.append(makeNoteLabel(subProjectsNote, color: .secondaryLabelColor))
            }
            if let escapeNote {
                noteViews.append(makeNoteLabel(escapeNote, color: .systemGreen))
            }

            var launchLabel: NSTextField?
            if let popup {
                let lbl = NSTextField(labelWithString: String(localized: "Launch"))
                lbl.font = .systemFont(ofSize: 11.5, weight: .medium)
                lbl.sizeToFit()
                let labelWidth = max(ceil(lbl.fittingSize.width), 58)
                lbl.frame = NSRect(x: 0, y: cursorY + 4, width: labelWidth, height: 16)
                popup.frame = NSRect(x: labelWidth + 8, y: cursorY, width: width - labelWidth - 8, height: 24)
                launchLabel = lbl
                cursorY += 30
            }

            openCheckbox.frame = NSRect(x: 0, y: cursorY, width: width, height: 18)
            cursorY += 28

            if let chooseBtn {
                let btnW = max(ceil(chooseBtn.fittingSize.width), 72)
                let btnH = ceil(chooseBtn.fittingSize.height)
                pathInput.frame = NSRect(x: 0, y: cursorY, width: width - btnW - 8, height: 24)
                chooseBtn.frame = NSRect(
                    x: width - btnW,
                    y: round(pathInput.frame.midY - btnH / 2),
                    width: btnW,
                    height: btnH
                )
            } else {
                pathInput.frame = NSRect(x: 0, y: cursorY, width: width, height: 24)
            }
            cursorY += 28

            let pathLabel = NSTextField(labelWithString: String(localized: "Worktree path"))
            pathLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
            pathLabel.frame = NSRect(x: 0, y: cursorY, width: width, height: 16)
            cursorY += 24

            branchInput.frame = NSRect(x: 0, y: cursorY, width: width, height: 24)
            cursorY += 28

            let branchLabel = NSTextField(labelWithString: String(localized: "Branch name"))
            branchLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
            branchLabel.frame = NSRect(x: 0, y: cursorY, width: width, height: 16)
            cursorY += 18

            super.init(frame: NSRect(x: 0, y: 0, width: width, height: cursorY))

            addSubview(branchLabel)
            addSubview(branchInput)
            addSubview(pathLabel)
            addSubview(pathInput)
            if let chooseBtn {
                chooseBtn.target = self
                chooseBtn.action = #selector(chooseDirectory(_:))
                addSubview(chooseBtn)
            }
            openCheckbox.target = self
            openCheckbox.action = #selector(openCheckboxChanged(_:))
            addSubview(openCheckbox)
            if let launchLabel, let popup {
                addSubview(launchLabel)
                addSubview(popup)
            }
            for note in noteViews {
                addSubview(note)
            }

            branchInput.delegate = self
            pathInput.delegate = self

            if let chooseBtn {
                branchInput.nextKeyView = pathInput
                pathInput.nextKeyView = chooseBtn
                chooseBtn.nextKeyView = openCheckbox
                openCheckbox.nextKeyView = branchInput
            } else {
                branchInput.nextKeyView = pathInput
                pathInput.nextKeyView = openCheckbox
                openCheckbox.nextKeyView = branchInput
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        var selectedLaunchStorageID: String {
            (launchPopup?.selectedItem?.representedObject as? String) ?? "shell"
        }

        @objc private func openCheckboxChanged(_ sender: Any?) {
            launchPopup?.isEnabled = openAfterCheckbox.state == .on
        }

        func controlTextDidChange(_ obj: Notification) {
            if (obj.object as AnyObject?) === pathField {
                if !isProgrammaticPathUpdate {
                    didManuallyEditPath = true
                }
                return
            }
            if (obj.object as AnyObject?) === branchField, !didManuallyEditPath {
                let leaf = WincGitDialogs.worktreeLeafName(
                    repoName: repoName,
                    branchName: branchField.stringValue,
                    fallbackLeaf: defaultLeafName
                )
                let nextPath = (baseParentDirectory as NSString).appendingPathComponent(leaf)
                updatePathField(nextPath)
            }
        }

        private func updatePathField(_ newPath: String) {
            isProgrammaticPathUpdate = true
            pathField.stringValue = newPath
            isProgrammaticPathUpdate = false
        }

        @objc private func chooseDirectory(_ sender: Any?) {
            guard !isRemote else { return }
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = true
            panel.prompt = String(localized: "Choose")
            panel.message = String(localized: "Choose a folder for the new Git worktree.")
            panel.directoryURL = WincGitDialogs.initialBrowseDirectoryURL(
                for: pathField.stringValue,
                fallbackParent: baseParentDirectory
            )

            let response = panel.runModal()
            window?.makeKeyAndOrderFront(nil)
            guard response == .OK, let url = panel.url else { return }

            let isEmpty = (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.isEmpty ?? false
            let resolved = WincGitDialogs.resolvePickedWorktreePath(
                selectedDirectoryPath: url.path,
                isDirectoryEmpty: isEmpty,
                context: WincGitDialogs.WorktreeDirectoryPickContext(
                    currentPath: pathField.stringValue,
                    branchName: branchField.stringValue,
                    repoName: repoName,
                    defaultLeafName: defaultLeafName,
                    didManuallyEditPath: didManuallyEditPath
                )
            )
            if let nextParent = resolved.baseParentDirectory {
                baseParentDirectory = nextParent
            }
            didManuallyEditPath = resolved.markPathCustomized
            updatePathField(resolved.path)
            if branchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                window?.makeFirstResponder(branchField)
            } else {
                window?.makeFirstResponder(pathField)
            }
        }
    }

    /// Presents the upgraded native "New Worktree" dialog with safe nested
    /// sub-project parent resolution, auto-open checkbox, and agent launch picker.
    static func promptNewWorktree(
        repoRoot: String,
        repoName: String,
        baseRef: String?,
        initialBranch: String = "",
        workspaceRoot: String? = nil,
        isPrimaryProject: Bool = true,
        hasSubProjectsConfig: Bool = false,
        isRemote: Bool = false,
        confirmTitle: String = String(localized: "Create Worktree")
    ) -> WincWorktreeCreateRequest? {
        let parentResolution = WincWorktreePathResolver.resolveDefaultParent(
            repoRoot: repoRoot,
            repoName: repoName,
            workspaceRoot: workspaceRoot,
            isPrimary: isPrimaryProject,
            isRemote: isRemote
        )
        let defaultLeaf = "\(parentResolution.leafPrefix)-wt"
        let initialLeaf = WincGitDialogs.worktreeLeafName(
            repoName: parentResolution.leafPrefix,
            branchName: initialBranch,
            fallbackLeaf: defaultLeaf
        )
        let defaultPath = isRemote
            ? (parentResolution.parentDirectory as NSString).appendingPathComponent(initialLeaf)
            : WincGitDialogs.uniqueChildPath(
                parentDirectory: parentResolution.parentDirectory,
                preferredLeaf: initialLeaf
            )

        let escapeNote: String? = parentResolution.escapedContainer
            ? String(localized: "Placed outside the enclosing repository/workspace to avoid untracked clutter.")
            : nil
        let subProjectsNote: String? = hasSubProjectsConfig
            ? String(localized: "Isolates this repository only; configured sub-projects remain in their original directories.")
            : nil
        let hasSetupScript = !isRemote && WincWorktreePathResolver.setupScriptPath(forRepoRoot: repoRoot) != nil
        let setupScriptNote: String? = hasSetupScript
            ? String(localized: "Detected .adeck/worktree-setup.sh — will run transparently when opening the new tab.")
            : nil

        let installedAgents = isRemote ? [] : WorkspaceProjectActions.installedAgents()

        let alert = NSAlert()
        alert.messageText = String(localized: "New Worktree")
        if let baseRef, !baseRef.isEmpty {
            alert.informativeText = String(
                format: String(localized: "Repository: %@ · Base: %@"),
                repoName,
                baseRef
            )
        } else {
            alert.informativeText = String(
                format: String(localized: "Create a linked Git worktree for %@."),
                repoName
            )
        }
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: String(localized: "Cancel"))

        let accessory = CreateWorktreeAccessoryView(
            initialBranch: initialBranch,
            defaultPath: defaultPath,
            leafPrefix: parentResolution.leafPrefix,
            defaultLeafName: defaultLeaf,
            initialParentDirectory: parentResolution.parentDirectory,
            isRemote: isRemote,
            escapeNote: escapeNote,
            subProjectsNote: subProjectsNote,
            setupScriptNote: setupScriptNote,
            installedAgents: installedAgents
        )
        alert.accessoryView = accessory
        alert.window.initialFirstResponder = accessory.branchField

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let sanitizedBranch = WincBranchPickerBuilder.sanitizeBranchName(
            accessory.branchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let directoryPath = accessory.pathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitizedBranch.isEmpty, !directoryPath.isEmpty else { return nil }

        let openAfter = accessory.openAfterCheckbox.state == .on
        let launchStorageID = accessory.selectedLaunchStorageID
        WincWorktreePreferences.setOpenAfterCreate(openAfter)
        if !isRemote {
            WincWorktreePreferences.setPreferredLaunchOptionID(launchStorageID)
        }

        let launchOption: WincWorktreeLaunchOption
        if !isRemote, launchStorageID.hasPrefix("agent:") {
            let agentID = String(launchStorageID.dropFirst("agent:".count))
            if let matched = installedAgents.first(where: { $0.id == agentID }) {
                launchOption = .agent(matched)
            } else {
                launchOption = .shell
            }
        } else {
            launchOption = .shell
        }

        return WincWorktreeCreateRequest(
            branchName: sanitizedBranch,
            directoryPath: directoryPath,
            openAfterCreate: openAfter,
            launchOption: launchOption,
            runSetupScript: hasSetupScript
        )
    }

    /// Presents a friendly jump prompt when the user picks a branch already
    /// checked out in another linked worktree.
    static func confirmOccupiedBranchJump(
        branchName: String,
        worktree: GitWorktreeItem,
        openTabTitle: String?
    ) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(
            format: String(localized: "Branch \"%@\" is checked out in another worktree"),
            branchName
        )
        if let openTabTitle {
            alert.informativeText = String(
                format: String(localized: "Worktree \"%@\" is already open in tab \"%@\". Switch to that tab instead?"),
                worktree.name,
                openTabTitle
            )
            alert.addButton(withTitle: String(localized: "Switch to Open Tab"))
        } else {
            alert.informativeText = String(
                format: String(localized: "Git does not allow the same branch to be checked out twice. Open worktree \"%@\" in a new tab?"),
                worktree.name
            )
            alert.addButton(withTitle: String(localized: "Open in New Tab"))
        }
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Presents the removal guard confirmation, surfacing active tabs, running
    /// Agents, AdeckDaemon ownership, and an optional safe branch deletion toggle.
    static func confirmRemoveWorktree(
        worktree: GitWorktreeItem,
        openTabs: [WincWorktreeTabLocator.OpenTabMatch]
    ) -> WincWorktreeRemoveDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            format: String(localized: "Remove worktree \"%@\"?"),
            worktree.name
        )

        var lines: [String] = [worktree.path]
        if worktree.isDaemonManaged {
            lines.append(String(localized: "This worktree is managed by AdeckDaemon. Confirm no background task is using it."))
        }
        if !openTabs.isEmpty {
            let uniqueControllers = Set(openTabs.map { ObjectIdentifier($0.controller) }).count
            let activeAgents = Array(Set(openTabs.compactMap(\.activeAgentName))).sorted()
            if !activeAgents.isEmpty {
                lines.append(String(
                    format: String(localized: "%lld open tab(s) are using this worktree (active Agent: %@)."),
                    Int64(uniqueControllers),
                    activeAgents.joined(separator: ", ")
                ))
            } else {
                lines.append(String(
                    format: String(localized: "%lld open tab(s) are currently inside this worktree."),
                    Int64(uniqueControllers)
                ))
            }
        }
        alert.informativeText = lines.joined(separator: "\n\n")

        var deleteBranchCheckbox: NSButton?
        if let branch = worktree.branch, !branch.isEmpty, !worktree.isDaemonManaged {
            let checkbox = NSButton(
                checkboxWithTitle: String(
                    format: String(localized: "Also delete merged local branch \"%@\""),
                    branch
                ),
                target: nil,
                action: nil
            )
            checkbox.state = .off
            checkbox.sizeToFit()
            alert.accessoryView = checkbox
            deleteBranchCheckbox = checkbox
        }

        if !openTabs.isEmpty {
            alert.addButton(withTitle: String(localized: "Close Tabs & Remove"))
            alert.addButton(withTitle: String(localized: "Remove Only"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            let response = alert.runModal()
            let deleteBranch = deleteBranchCheckbox?.state == .on
            switch response {
            case .alertFirstButtonReturn:
                return .remove(closeTabs: true, deleteMergedBranch: deleteBranch)
            case .alertSecondButtonReturn:
                return .remove(closeTabs: false, deleteMergedBranch: deleteBranch)
            default:
                return .cancel
            }
        }

        alert.addButton(withTitle: String(localized: "Remove"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return .cancel }
        return .remove(closeTabs: false, deleteMergedBranch: deleteBranchCheckbox?.state == .on)
    }

    /// Explicit secondary confirmation when `git worktree remove` refuses a dirty directory.
    static func confirmForceRemoveDirtyWorktree(
        worktree: GitWorktreeItem,
        stderr: String
    ) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(
            format: String(localized: "\"%@\" has uncommitted changes"),
            worktree.name
        )
        let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        alert.informativeText = detail.isEmpty
            ? String(localized: "Force removing this worktree will permanently discard uncommitted and untracked files.")
            : detail
        alert.addButton(withTitle: String(localized: "Force Remove"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}

// MARK: - Worktree List Row View

struct WincWorktreeRowView: View {
    let worktree: GitWorktreeItem
    let repoBadgeName: String?
    let isOpenElsewhere: Bool
    let isRemote: Bool
    let palette: WincGitPalette
    let onPrimaryTap: () -> Void
    let onSwitchToTab: (() -> Void)?
    let onOpenInAction: (FileTreeTerminalAction) -> Void
    let onLaunchAgent: ((WorkspaceLaunchableAgent) -> Void)?
    let onReveal: (() -> Void)?
    let onCopyPath: () -> Void
    let onRemove: (() -> Void)?

    @State private var isHovered = false

    private var iconName: String {
        if worktree.isCurrent { return "checkmark.circle.fill" }
        if worktree.isMain { return "house" }
        return "folder"
    }

    var body: some View {
        HStack(spacing: 6) {
            if !worktree.isCurrent && !worktree.isMain {
                WincWorktreeIcon()
                    .foregroundStyle(isOpenElsewhere ? palette.accent : palette.textMuted)
                    .frame(width: 14)
            } else {
                Image(systemName: iconName)
                    .font(.system(size: 10.5))
                    .foregroundStyle(worktree.isCurrent ? palette.accent : palette.textMuted)
                    .frame(width: 14)
            }

            Text(worktree.name)
                .font(.system(size: 12, weight: worktree.isCurrent ? .medium : .regular))
                .foregroundStyle(worktree.isMissing ? palette.gitDeleted : palette.text)
                .lineLimit(1)
                .truncationMode(.middle)

            if let branch = worktree.branch {
                Text(branch)
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.textDim)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            if isHovered && !worktree.isMissing {
                HStack(spacing: 2) {
                    if !worktree.isCurrent {
                        WincRowMiniActionButton(
                            systemName: isOpenElsewhere
                                ? "arrow.up.forward.square"
                                : "plus.rectangle.on.rectangle",
                            help: isOpenElsewhere
                                ? String(localized: "Switch to Open Tab")
                                : String(localized: "Open in New Tab"),
                            palette: palette,
                            action: onPrimaryTap
                        )
                    }
                    if let onReveal {
                        WincRowMiniActionButton(
                            systemName: "folder",
                            help: String(localized: "Reveal in Finder"),
                            palette: palette,
                            action: onReveal
                        )
                    }
                    if let onRemove {
                        WincRowMiniActionButton(
                            systemName: "trash",
                            help: String(localized: "Remove Worktree..."),
                            palette: palette,
                            action: onRemove
                        )
                    }
                }
                .fixedSize()
            } else {
                trailingBadges
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 25)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered ? palette.hoverBg : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            guard !worktree.isMissing else { return }
            onPrimaryTap()
        }
        .onHover { isHovered = $0 }
        .help(worktree.path)
        .contextMenu {
            if !worktree.isMissing {
                if let onSwitchToTab {
                    Button(String(localized: "Switch to Open Tab")) {
                        onSwitchToTab()
                    }
                }
                Button(String(localized: "Open in New Tab")) {
                    onOpenInAction(.newTab)
                }
                Button(String(localized: "Open in New Window")) {
                    onOpenInAction(.newWindow)
                }
                Menu(String(localized: "Split Terminal")) {
                    Button(String(localized: "Split Right")) { onOpenInAction(.splitRight) }
                    Button(String(localized: "Split Down")) { onOpenInAction(.splitDown) }
                    Button(String(localized: "Split Left")) { onOpenInAction(.splitLeft) }
                    Button(String(localized: "Split Up")) { onOpenInAction(.splitUp) }
                }
                if let onLaunchAgent {
                    let agents = WorkspaceProjectActions.installedAgents()
                    if !agents.isEmpty {
                        Menu(String(localized: "Launch Agent Here")) {
                            ForEach(agents) { agent in
                                Button(agent.displayName) {
                                    onLaunchAgent(agent)
                                }
                            }
                        }
                    }
                }
                Divider()
            }
            if let onReveal {
                Button(String(localized: "Reveal in Finder")) { onReveal() }
            }
            Button(String(localized: "Copy Path")) { onCopyPath() }
            if let onRemove {
                Divider()
                Button(String(localized: "Remove Worktree..."), role: .destructive) {
                    onRemove()
                }
            }
        }
    }

    @ViewBuilder
    private var trailingBadges: some View {
        HStack(spacing: 4) {
            if let repoBadgeName, !repoBadgeName.isEmpty {
                Text(repoBadgeName)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(palette.hoverBg)
                    )
                    .lineLimit(1)
            }
            if worktree.isMissing {
                Text(String(localized: "Missing"))
                    .font(.system(size: 10))
                    .foregroundStyle(palette.gitDeleted)
            } else if worktree.isDaemonManaged {
                Text(String(localized: "Daemon"))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(palette.hoverBg)
                    )
            } else if isOpenElsewhere {
                Text(String(localized: "Open"))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(palette.accent)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(palette.selectedBg)
                    )
            }
        }
        .fixedSize()
    }
}
