import AppKit
import Foundation
import SwiftUI

/// A local code editor or IDE installed on macOS that can open a project directory.
struct WorkspaceEditorApp: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let displayName: String
    let appURL: URL
}

/// Discovers installed macOS code editors and IDEs for the "Open in Editor" menu.
enum WorkspaceEditorCatalog {
    struct Descriptor: Sendable {
        let id: String
        let displayName: String
        let bundleIdentifiers: [String]
        let applicationNames: [String]
    }

    static let allDescriptors: [Descriptor] = [
        Descriptor(
            id: "cursor",
            displayName: "Cursor",
            bundleIdentifiers: ["com.todesktop.230313mzl4w4u92"],
            applicationNames: ["Cursor"]
        ),
        Descriptor(
            id: "vscode",
            displayName: "Visual Studio Code",
            bundleIdentifiers: ["com.microsoft.VSCode"],
            applicationNames: ["Visual Studio Code"]
        ),
        Descriptor(
            id: "vscode-insiders",
            displayName: "Visual Studio Code - Insiders",
            bundleIdentifiers: ["com.microsoft.VSCodeInsiders"],
            applicationNames: ["Visual Studio Code - Insiders"]
        ),
        Descriptor(
            id: "trae",
            displayName: "Trae",
            bundleIdentifiers: ["com.trae.app", "com.bytedance.trae", "com.marscode.trae"],
            applicationNames: ["Trae", "TRAE"]
        ),
        Descriptor(
            id: "windsurf",
            displayName: "Windsurf",
            bundleIdentifiers: ["com.exafunction.windsurf"],
            applicationNames: ["Windsurf"]
        ),
        Descriptor(
            id: "zed",
            displayName: "Zed",
            bundleIdentifiers: ["dev.zed.Zed"],
            applicationNames: ["Zed"]
        ),
        Descriptor(
            id: "xcode",
            displayName: "Xcode",
            bundleIdentifiers: ["com.apple.dt.Xcode"],
            applicationNames: ["Xcode"]
        ),
        Descriptor(
            id: "android-studio",
            displayName: "Android Studio",
            bundleIdentifiers: ["com.google.android.studio"],
            applicationNames: ["Android Studio"]
        ),
        Descriptor(
            id: "antigravity",
            displayName: "Antigravity",
            bundleIdentifiers: ["com.google.antigravity"],
            applicationNames: ["Antigravity"]
        ),
        Descriptor(
            id: "sublime-text",
            displayName: "Sublime Text",
            bundleIdentifiers: ["com.sublimetext.4", "com.sublimetext.3"],
            applicationNames: ["Sublime Text"]
        ),
        Descriptor(
            id: "intellij-idea",
            displayName: "IntelliJ IDEA",
            bundleIdentifiers: ["com.jetbrains.intellij", "com.jetbrains.intellij.ce"],
            applicationNames: ["IntelliJ IDEA", "IntelliJ IDEA CE"]
        ),
        Descriptor(
            id: "pycharm",
            displayName: "PyCharm",
            bundleIdentifiers: ["com.jetbrains.pycharm", "com.jetbrains.pycharm.ce"],
            applicationNames: ["PyCharm", "PyCharm CE"]
        ),
        Descriptor(
            id: "webstorm",
            displayName: "WebStorm",
            bundleIdentifiers: ["com.jetbrains.WebStorm"],
            applicationNames: ["WebStorm"]
        ),
        Descriptor(
            id: "goland",
            displayName: "GoLand",
            bundleIdentifiers: ["com.jetbrains.goland"],
            applicationNames: ["GoLand"]
        ),
        Descriptor(
            id: "clion",
            displayName: "CLion",
            bundleIdentifiers: ["com.jetbrains.CLion"],
            applicationNames: ["CLion"]
        ),
        Descriptor(
            id: "fleet",
            displayName: "Fleet",
            bundleIdentifiers: ["Fleet.app", "com.jetbrains.fleet"],
            applicationNames: ["Fleet"]
        ),
        Descriptor(
            id: "nova",
            displayName: "Nova",
            bundleIdentifiers: ["com.panic.Nova"],
            applicationNames: ["Nova"]
        ),
    ]

    private struct CacheEntry {
        let editors: [WorkspaceEditorApp]
        let expiresAt: ContinuousClock.Instant
    }

    private static let cacheLock = NSLock()
    private static let cacheTTL: Duration = .seconds(10)
    private nonisolated(unsafe) static var cache: CacheEntry?

    /// Returns installed editors in priority order, cached briefly to keep context menus responsive.
    static func installedEditors() -> [WorkspaceEditorApp] {
        let now = ContinuousClock.now
        cacheLock.lock()
        if let entry = cache, now < entry.expiresAt {
            let editors = entry.editors
            cacheLock.unlock()
            return editors
        }
        cacheLock.unlock()

        let resolved = resolveInstalledEditors()
        let expiresAt = now.advanced(by: cacheTTL)
        cacheLock.lock()
        cache = CacheEntry(editors: resolved, expiresAt: expiresAt)
        cacheLock.unlock()
        return resolved
    }

    static func invalidateCache() {
        cacheLock.lock()
        cache = nil
        cacheLock.unlock()
    }

    static func resolveInstalledEditors(
        descriptors: [Descriptor] = allDescriptors,
        bundleURLResolver: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [WorkspaceEditorApp] {
        var seenAppPaths = Set<String>()
        var result: [WorkspaceEditorApp] = []

        let fallbackDirectories = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            homeDirectory.appendingPathComponent("Applications", isDirectory: true),
        ]

        for descriptor in descriptors {
            var resolvedURL: URL?

            for bundleID in descriptor.bundleIdentifiers {
                if let url = bundleURLResolver(bundleID) {
                    resolvedURL = url.standardizedFileURL
                    break
                }
            }

            if resolvedURL == nil {
                outer: for directory in fallbackDirectories {
                    for appName in descriptor.applicationNames {
                        let candidate = directory
                            .appendingPathComponent("\(appName).app", isDirectory: true)
                            .standardizedFileURL
                        if fileExists(candidate.path(percentEncoded: false)) {
                            resolvedURL = candidate
                            break outer
                        }
                    }
                }
            }

            guard let appURL = resolvedURL else { continue }
            let canonical = appURL.path(percentEncoded: false)
            guard seenAppPaths.insert(canonical).inserted else { continue }

            result.append(WorkspaceEditorApp(
                id: descriptor.id,
                displayName: descriptor.displayName,
                appURL: appURL
            ))
        }

        return result
    }

    @MainActor
    static func open(_ directoryURL: URL, in editor: WorkspaceEditorApp) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open(
            [directoryURL.standardizedFileURL],
            withApplicationAt: editor.appURL,
            configuration: config
        ) { _, _ in }
    }
}

/// An installed CLI coding agent that can be launched interactively in a terminal.
struct WorkspaceLaunchableAgent: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let displayName: String
    let command: String
}

/// Actions shared by parent project and sub-project context menus across all sidebars and the tab rail.
enum WorkspaceProjectActions {
    private struct AgentCacheEntry {
        let agents: [WorkspaceLaunchableAgent]
        let expiresAt: ContinuousClock.Instant
    }

    private static let agentCacheLock = NSLock()
    private static let agentCacheTTL: Duration = .seconds(10)
    private nonisolated(unsafe) static var agentCache: AgentCacheEntry?

    static func directoryExists(at url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(
            atPath: url.standardizedFileURL.path(percentEncoded: false),
            isDirectory: &isDirectory
        ) && isDirectory.boolValue
    }

    /// Walks up from `directoryURL` to find the nearest enclosing Git repository root.
    static func gitRepositoryRoot(
        for directoryURL: URL,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> URL? {
        guard directoryURL.isFileURL else { return nil }
        var currentPath = directoryURL.standardizedFileURL.path(percentEncoded: false)
        var remainingSteps = 256
        while !currentPath.isEmpty, remainingSteps > 0 {
            remainingSteps -= 1
            let dotGitPath = (currentPath as NSString).appendingPathComponent(".git")
            if fileExists(dotGitPath) {
                return URL(fileURLWithPath: currentPath, isDirectory: true)
            }
            if currentPath == "/" {
                return nil
            }
            let parentPath = (currentPath as NSString).deletingLastPathComponent
            if parentPath == currentPath || parentPath.isEmpty {
                return nil
            }
            currentPath = parentPath
        }
        return nil
    }

    /// Builds the active and sibling `GitLogRepository` descriptors for opening `GitLogWindow`.
    static func gitLogRepositories(
        activeURL: URL,
        activeName: String,
        additionalProjects: [WorkspaceProject] = [],
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> (active: GitLogRepository, all: [GitLogRepository])? {
        guard let activeRoot = gitRepositoryRoot(for: activeURL, fileExists: fileExists) else {
            return nil
        }

        let activeRootPath = WorkspaceProject.trimmedPath(for: activeRoot)
        let resolvedName = activeName.isEmpty ? activeRoot.lastPathComponent : activeName
        let activeRepo = GitLogRepository(
            id: activeRootPath,
            name: resolvedName,
            path: activeRootPath
        )

        var seenPaths: Set<String> = [activeRootPath]
        var allRepos: [GitLogRepository] = [activeRepo]

        for project in additionalProjects where project.exists {
            guard let repoRoot = gitRepositoryRoot(for: project.url, fileExists: fileExists) else {
                continue
            }
            let repoPath = WorkspaceProject.trimmedPath(for: repoRoot)
            guard seenPaths.insert(repoPath).inserted else { continue }
            allRepos.append(GitLogRepository(
                id: repoPath,
                name: project.name,
                path: repoPath
            ))
        }

        return (active: activeRepo, all: allRepos)
    }

    /// Returns installed CLI agents with interactive launch commands, cached briefly.
    static func installedAgents() -> [WorkspaceLaunchableAgent] {
        let now = ContinuousClock.now
        agentCacheLock.lock()
        if let entry = agentCache, now < entry.expiresAt {
            let agents = entry.agents
            agentCacheLock.unlock()
            return agents
        }
        agentCacheLock.unlock()

        let resolved = resolveLaunchableAgents()
        let expiresAt = now.advanced(by: agentCacheTTL)
        agentCacheLock.lock()
        agentCache = AgentCacheEntry(agents: resolved, expiresAt: expiresAt)
        agentCacheLock.unlock()
        return resolved
    }

    static func invalidateAgentCache() {
        agentCacheLock.lock()
        agentCache = nil
        agentCacheLock.unlock()
    }

    static func resolveLaunchableAgents(
        from catalog: [ALAgent] = ALAgentCatalog.all,
        executableResolver: (String) -> Bool = defaultExecutableExists
    ) -> [WorkspaceLaunchableAgent] {
        catalog.compactMap { agent in
            guard let command = interactiveCommand(
                for: agent,
                executableResolver: executableResolver
            ) else {
                return nil
            }
            return WorkspaceLaunchableAgent(
                id: agent.id,
                displayName: agent.displayName,
                command: command
            )
        }
    }

    static func interactiveCommand(
        for agent: ALAgent,
        executableResolver: (String) -> Bool = defaultExecutableExists
    ) -> String? {
        for name in agent.binaryNames {
            if name.contains("/") {
                if executableResolver(name) {
                    return Ghostty.Shell.quote(name)
                }
                continue
            }
            for directory in ALAgentCatalog.searchDirectories {
                let candidate = (directory as NSString).appendingPathComponent(name)
                if executableResolver(candidate) {
                    return name
                }
            }
        }
        return nil
    }

    private static func defaultExecutableExists(_ path: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: path)
    }

    @MainActor
    static func openDirectory(
        _ url: URL,
        action: FileTreeTerminalAction,
        initialCommand: String? = nil,
        anchorWindow: NSWindow? = nil
    ) {
        if let controller = resolveTerminalController(anchorWindow: anchorWindow) {
            controller.openLocalDirectory(
                url,
                action: action,
                initialCommand: initialCommand
            )
            return
        }

        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = url.path(percentEncoded: false)
        if let initialCommand, !initialCommand.isEmpty {
            config.initialInput = initialCommand.hasSuffix("\n")
                ? initialCommand
                : initialCommand + "\n"
        }
        NotificationCenter.default.post(
            name: Ghostty.Notification.ghosttyNewWindow,
            object: nil,
            userInfo: [Ghostty.Notification.NewSurfaceConfigKey: config]
        )
    }

    @MainActor
    static func launchAgent(
        _ agent: WorkspaceLaunchableAgent,
        in directoryURL: URL,
        action: FileTreeTerminalAction = .newTab,
        anchorWindow: NSWindow? = nil
    ) {
        openDirectory(
            directoryURL,
            action: action,
            initialCommand: agent.command,
            anchorWindow: anchorWindow
        )
    }

    @MainActor
    static func launchVisualAgent(
        _ agent: WorkspaceLaunchableAgent,
        in directoryURL: URL,
        anchorWindow: NSWindow? = nil
    ) {
        if let catalogAgent = VisualAgentPreferences.catalogAgent(forAnyID: agent.id),
           VisualAgentSessionLauncher.launchInNewVisualTab(
               agent: catalogAgent,
               workingDirectory: directoryURL,
               anchorWindow: anchorWindow
           ) != nil {
            return
        }
        launchAgent(agent, in: directoryURL, action: .newTab, anchorWindow: anchorWindow)
    }

    @MainActor
    static func openGitLog(
        for directoryURL: URL,
        displayName: String,
        allRepos: [GitLogRepository]? = nil,
        additionalProjects: [WorkspaceProject] = [],
        anchorWindow: NSWindow? = nil
    ) {
        if let allRepos, !allRepos.isEmpty,
           let activeRoot = gitRepositoryRoot(for: directoryURL) {
            let rootPath = WorkspaceProject.trimmedPath(for: activeRoot)
            let active = allRepos.first(where: { $0.path == rootPath })
                ?? GitLogRepository(
                    id: rootPath,
                    name: displayName.isEmpty ? activeRoot.lastPathComponent : displayName,
                    path: rootPath
                )
            let combined = allRepos.contains(where: { $0.path == active.path })
                ? allRepos
                : [active] + allRepos
            GitLogWindowController.shared.present(
                activeRepo: active,
                allRepos: combined,
                over: anchorWindow ?? NSApp.keyWindow
            )
            return
        }

        guard let resolved = gitLogRepositories(
            activeURL: directoryURL,
            activeName: displayName,
            additionalProjects: additionalProjects
        ) else {
            return
        }

        GitLogWindowController.shared.present(
            activeRepo: resolved.active,
            allRepos: resolved.all,
            over: anchorWindow ?? NSApp.keyWindow
        )
    }

    @MainActor
    static func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    @MainActor
    static func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url.standardizedFileURL])
    }

    @MainActor
    private static func resolveTerminalController(
        anchorWindow: NSWindow?
    ) -> BaseTerminalController? {
        var seen = Set<ObjectIdentifier>()
        let candidates = [
            anchorWindow,
            NSApp.currentEvent?.window,
            NSApp.keyWindow,
        ].compactMap { $0 } + NSApp.windows

        let unique = candidates.filter { seen.insert(ObjectIdentifier($0)).inserted }
        for window in unique {
            if let controller = window.windowController as? TerminalController {
                return controller
            }
        }
        for window in unique {
            if let controller = window.windowController as? BaseTerminalController {
                return controller
            }
        }
        return nil
    }
}

/// Optional Git context passed when a caller already scanned repository metadata.
struct WorkspaceProjectGitContext {
    var isRepoOverride: Bool?
    var repos: [GitLogRepository]?
    var additionalProjects: [WorkspaceProject] = []
}

/// Metadata required to rename a configured sub-project's display alias in
/// `<workspaceRootURL>/.adeck/sub_projects.conf`.
struct WorkspaceSubProjectRenameContext {
    let project: WorkspaceProject
    let workspaceRootURL: URL
    var onRenamed: (() -> Void)?
}

/// Prompts for a sub-project display alias and rewrites `.adeck/sub_projects.conf`
/// without moving or renaming the directory on disk.
@MainActor
enum WorkspaceSubProjectRenameAlert {
    static func prompt(
        _ context: WorkspaceSubProjectRenameContext,
        anchorWindow: NSWindow? = nil
    ) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Rename Sub Project")
        alert.informativeText = String(localized: "Leave blank to restore the folder name.")
        alert.alertStyle = .informational

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = String(localized: "Sub Project Name")
        field.stringValue = context.project.name
        alert.accessoryView = field

        alert.addButton(withTitle: String(localized: "Rename"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field

        let hostWindow = anchorWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            let result = WorkspaceProjectConfig.renameSubProject(
                context.project,
                to: field.stringValue,
                in: context.workspaceRootURL
            )
            switch result {
            case .success:
                context.onRenamed?()
            case .failure(let error):
                showError(error, anchorWindow: hostWindow)
            }
        }

        if let hostWindow, hostWindow.isVisible {
            alert.beginSheetModal(for: hostWindow, completionHandler: completion)
            DispatchQueue.main.async {
                alert.window.makeFirstResponder(field)
                field.selectText(nil)
            }
        } else {
            completion(alert.runModal())
        }
    }

    private static func showError(_ error: Error, anchorWindow: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Rename failed")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: String(localized: "OK"))
        if let anchorWindow, anchorWindow.isVisible {
            alert.beginSheetModal(for: anchorWindow)
        } else {
            alert.runModal()
        }
    }
}

/// Metadata required to add one or more sub-projects to
/// `<workspaceRootURL>/.adeck/sub_projects.conf`.
struct WorkspaceSubProjectAddContext {
    let workspaceRootURL: URL
    var onAdded: (([WorkspaceProject]) -> Void)?
}

/// Metadata required to remove a configured sub-project entry from
/// `<workspaceRootURL>/.adeck/sub_projects.conf` without deleting files on disk.
struct WorkspaceSubProjectRemoveContext {
    let project: WorkspaceProject
    let workspaceRootURL: URL
    var onRemoved: (() -> Void)?
}

/// Presents a native macOS folder picker (`NSOpenPanel`) to link one or more
/// existing directories into `<workspaceRootURL>/.adeck/sub_projects.conf`.
@MainActor
enum WorkspaceSubProjectAddPanel {
    static func prompt(
        _ context: WorkspaceSubProjectAddContext,
        anchorWindow: NSWindow? = nil
    ) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = true
        panel.directoryURL = context.workspaceRootURL.standardizedFileURL
        panel.prompt = String(localized: "Add")
        panel.message = String(localized: "Choose one or more folders to add as Sub Projects.")

        let hostWindow = anchorWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, !panel.urls.isEmpty else { return }

            var added: [WorkspaceProject] = []
            var failures: [String] = []
            for url in panel.urls {
                let result = WorkspaceProjectConfig.addSubProject(
                    path: url.standardizedFileURL.path(percentEncoded: false),
                    in: context.workspaceRootURL
                )
                switch result {
                case .success(let project):
                    added.append(project)
                case .failure(let error):
                    let folderName = url.lastPathComponent.isEmpty
                        ? url.path(percentEncoded: false)
                        : url.lastPathComponent
                    failures.append("\(folderName): \(error.localizedDescription)")
                }
            }

            if !added.isEmpty {
                context.onAdded?(added)
            }
            if !failures.isEmpty {
                showError(failures.joined(separator: "\n"), anchorWindow: hostWindow)
            }
        }

        if let hostWindow, hostWindow.isVisible {
            panel.beginSheetModal(for: hostWindow, completionHandler: handleResponse)
        } else {
            handleResponse(panel.runModal())
        }
    }

    private static func showError(_ detail: String, anchorWindow: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Unable to Add Sub Project")
        alert.informativeText = detail
        alert.addButton(withTitle: String(localized: "OK"))
        if let anchorWindow, anchorWindow.isVisible {
            alert.beginSheetModal(for: anchorWindow)
        } else {
            alert.runModal()
        }
    }
}

/// Confirms removal of a sub-project entry from `.adeck/sub_projects.conf`
/// while explicitly reassuring the user that the folder on disk is untouched.
@MainActor
enum WorkspaceSubProjectRemoveAlert {
    static func prompt(
        _ context: WorkspaceSubProjectRemoveContext,
        anchorWindow: NSWindow? = nil
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            format: String(localized: "Remove \"%@\" from Sub Projects?"),
            context.project.name
        )
        alert.informativeText = String(
            localized: "This only removes the entry from .adeck/sub_projects.conf. The folder on disk will not be deleted."
        )

        let cancelButton = alert.addButton(withTitle: String(localized: "Cancel"))
        cancelButton.keyEquivalent = "\u{1b}"
        let removeButton = alert.addButton(withTitle: String(localized: "Remove"))
        removeButton.hasDestructiveAction = true
        removeButton.keyEquivalent = ""

        let hostWindow = anchorWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertSecondButtonReturn else { return }
            let result = WorkspaceProjectConfig.removeSubProject(
                context.project,
                in: context.workspaceRootURL
            )
            switch result {
            case .success:
                context.onRemoved?()
            case .failure(let error):
                showError(error, anchorWindow: hostWindow)
            }
        }

        if let hostWindow, hostWindow.isVisible {
            alert.beginSheetModal(for: hostWindow, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }

    private static func showError(_ error: Error, anchorWindow: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Remove failed")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: String(localized: "OK"))
        if let anchorWindow, anchorWindow.isVisible {
            alert.beginSheetModal(for: anchorWindow)
        } else {
            alert.runModal()
        }
    }
}

/// Target descriptor for building a unified parent/sub-project context menu.
struct WorkspaceProjectMenuTarget {
    let url: URL
    let displayName: String
    let exists: Bool
    var gitContext: WorkspaceProjectGitContext
    var anchorWindow: NSWindow?
    var openDirectoryOverride: ((URL, FileTreeTerminalAction) -> Void)?
    var subProjectAdd: WorkspaceSubProjectAddContext?
    var subProjectRename: WorkspaceSubProjectRenameContext?
    var subProjectRemove: WorkspaceSubProjectRemoveContext?

    var trimmedPath: String {
        WorkspaceProject.trimmedPath(for: url)
    }

    var isGitRepository: Bool {
        guard exists else { return false }
        if let override = gitContext.isRepoOverride { return override }
        return WorkspaceProjectActions.gitRepositoryRoot(for: url) != nil
    }

    init(
        url: URL,
        displayName: String,
        exists: Bool? = nil,
        gitContext: WorkspaceProjectGitContext = .init(),
        anchorWindow: NSWindow? = nil,
        openDirectoryOverride: ((URL, FileTreeTerminalAction) -> Void)? = nil,
        subProjectAdd: WorkspaceSubProjectAddContext? = nil,
        subProjectRename: WorkspaceSubProjectRenameContext? = nil,
        subProjectRemove: WorkspaceSubProjectRemoveContext? = nil
    ) {
        self.url = url.standardizedFileURL
        self.displayName = displayName
        self.exists = exists ?? WorkspaceProjectActions.directoryExists(at: url)
        self.gitContext = gitContext
        self.anchorWindow = anchorWindow
        self.openDirectoryOverride = openDirectoryOverride
        self.subProjectAdd = subProjectAdd
        self.subProjectRename = subProjectRename
        self.subProjectRemove = subProjectRemove
    }

    init(
        project: WorkspaceProject,
        gitContext: WorkspaceProjectGitContext = .init(),
        anchorWindow: NSWindow? = nil,
        openDirectoryOverride: ((URL, FileTreeTerminalAction) -> Void)? = nil,
        subProjectAdd: WorkspaceSubProjectAddContext? = nil,
        subProjectRename: WorkspaceSubProjectRenameContext? = nil,
        subProjectRemove: WorkspaceSubProjectRemoveContext? = nil
    ) {
        self.init(
            url: project.url,
            displayName: project.name,
            exists: project.exists,
            gitContext: gitContext,
            anchorWindow: anchorWindow,
            openDirectoryOverride: openDirectoryOverride,
            subProjectAdd: subProjectAdd,
            subProjectRename: subProjectRename,
            subProjectRemove: subProjectRemove
        )
    }
}

/// Reusable SwiftUI context menu content for both parent workspaces and sub-projects.
struct WorkspaceProjectContextMenuContent<ExtraMiddle: View, ExtraBottom: View>: View {
    let target: WorkspaceProjectMenuTarget
    private let extraMiddle: () -> ExtraMiddle
    private let extraBottom: () -> ExtraBottom

    init(
        target: WorkspaceProjectMenuTarget,
        @ViewBuilder extraMiddle: @escaping () -> ExtraMiddle,
        @ViewBuilder extraBottom: @escaping () -> ExtraBottom
    ) {
        self.target = target
        self.extraMiddle = extraMiddle
        self.extraBottom = extraBottom
    }

    private func openTerminal(_ action: FileTreeTerminalAction) {
        if let openDirectoryOverride = target.openDirectoryOverride {
            openDirectoryOverride(target.url, action)
        } else {
            WorkspaceProjectActions.openDirectory(
                target.url,
                action: action,
                anchorWindow: target.anchorWindow
            )
        }
    }

    var body: some View {
        if target.exists {
            Button("Open in New Tab") {
                openTerminal(.newTab)
            }
            Button("Open in New Window") {
                openTerminal(.newWindow)
            }

            Divider()

            Button("Split Right") {
                openTerminal(.splitRight)
            }
            Button("Split Left") {
                openTerminal(.splitLeft)
            }
            Button("Split Down") {
                openTerminal(.splitDown)
            }
            Button("Split Up") {
                openTerminal(.splitUp)
            }

            Divider()

            startNewAgentMenu
            openInEditorMenu

            if target.isGitRepository {
                Button("Open Git Log") {
                    WorkspaceProjectActions.openGitLog(
                        for: target.url,
                        displayName: target.displayName,
                        allRepos: target.gitContext.repos,
                        additionalProjects: target.gitContext.additionalProjects,
                        anchorWindow: target.anchorWindow
                    )
                }
            }

            extraMiddle()

            Divider()
        }

        if let addContext = target.subProjectAdd {
            Button("Add Sub Project...") {
                WorkspaceSubProjectAddPanel.prompt(
                    addContext,
                    anchorWindow: target.anchorWindow
                )
            }
        }

        if let renameContext = target.subProjectRename {
            Button("Rename...") {
                WorkspaceSubProjectRenameAlert.prompt(
                    renameContext,
                    anchorWindow: target.anchorWindow
                )
            }
        }

        Button("Copy Path") {
            WorkspaceProjectActions.copyPath(target.trimmedPath)
        }

        if target.exists {
            Button("Reveal in Finder") {
                WorkspaceProjectActions.revealInFinder(target.url)
            }
        }

        if let removeContext = target.subProjectRemove {
            Divider()
            Button("Remove Sub Project", role: .destructive) {
                WorkspaceSubProjectRemoveAlert.prompt(
                    removeContext,
                    anchorWindow: target.anchorWindow
                )
            }
        }

        extraBottom()
    }

    @ViewBuilder
    private var startNewAgentMenu: some View {
        let agents = WorkspaceProjectActions.installedAgents()
        Menu("Start New Agent") {
            if agents.isEmpty {
                Button("No CLI Agents Installed") {}
                    .disabled(true)
            } else {
                Button(String(localized: "New Agent Session…")) {
                    _ = VisualAgentSessionLauncher.openCreationCanvas(
                        in: target.url,
                        anchorWindow: target.anchorWindow
                    )
                }

                Divider()

                ForEach(agents) { agent in
                    Button(agent.displayName) {
                        WorkspaceProjectActions.launchVisualAgent(
                            agent,
                            in: target.url,
                            anchorWindow: target.anchorWindow
                        )
                    }
                }

                Divider()

                agentSplitMenu(title: "Start in Terminal", agents: agents, action: .newTab)
                agentSplitMenu(title: "In Split Right", agents: agents, action: .splitRight)
                agentSplitMenu(title: "In Split Left", agents: agents, action: .splitLeft)
                agentSplitMenu(title: "In Split Down", agents: agents, action: .splitDown)
                agentSplitMenu(title: "In Split Up", agents: agents, action: .splitUp)
            }
        }
    }

    private func agentSplitMenu(
        title: LocalizedStringKey,
        agents: [WorkspaceLaunchableAgent],
        action: FileTreeTerminalAction
    ) -> some View {
        Menu(title) {
            ForEach(agents) { agent in
                Button(agent.displayName) {
                    WorkspaceProjectActions.launchAgent(
                        agent,
                        in: target.url,
                        action: action,
                        anchorWindow: target.anchorWindow
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var openInEditorMenu: some View {
        let editors = WorkspaceEditorCatalog.installedEditors()
        Menu("Open in Editor") {
            if editors.isEmpty {
                Button("No Supported Editors Found") {}
                    .disabled(true)
            } else {
                ForEach(editors) { editor in
                    Button(editor.displayName) {
                        WorkspaceEditorCatalog.open(target.url, in: editor)
                    }
                }
            }
        }
    }
}

extension WorkspaceProjectContextMenuContent where ExtraMiddle == EmptyView, ExtraBottom == EmptyView {
    init(target: WorkspaceProjectMenuTarget) {
        self.init(
            target: target,
            extraMiddle: { EmptyView() },
            extraBottom: { EmptyView() }
        )
    }
}

/// AppKit menu builder matching `WorkspaceProjectContextMenuContent` for AppKit-hosted menus
/// such as the vertical tab rail's directory and sub-project group headers.
@MainActor
enum WorkspaceProjectAppKitMenuBuilder {
    private final class ClosureMenuTarget: NSObject {
        private let handler: () -> Void

        init(_ handler: @escaping () -> Void) {
            self.handler = handler
            super.init()
        }

        @objc func invoke(_ sender: Any?) {
            handler()
        }
    }

    static func appendProjectItems(
        to menu: NSMenu,
        target: WorkspaceProjectMenuTarget,
        extraMiddle: ((NSMenu) -> Void)? = nil,
        extraBottom: ((NSMenu) -> Void)? = nil
    ) {
        if target.exists {
            menu.addItem(makeActionItem(
                title: String(localized: "Open in New Tab"),
                symbol: "terminal"
            ) {
                if let override = target.openDirectoryOverride {
                    override(target.url, .newTab)
                } else {
                    WorkspaceProjectActions.openDirectory(
                        target.url,
                        action: .newTab,
                        anchorWindow: target.anchorWindow
                    )
                }
            })
            menu.addItem(makeActionItem(
                title: String(localized: "Open in New Window"),
                symbol: "macwindow.badge.plus"
            ) {
                if let override = target.openDirectoryOverride {
                    override(target.url, .newWindow)
                } else {
                    WorkspaceProjectActions.openDirectory(
                        target.url,
                        action: .newWindow,
                        anchorWindow: target.anchorWindow
                    )
                }
            })

            menu.addItem(makeSplitSubmenuItem(target: target))
            menu.addItem(.separator())
            menu.addItem(makeStartAgentSubmenuItem(target: target))
            menu.addItem(makeOpenInEditorSubmenuItem(target: target))

            if target.isGitRepository {
                menu.addItem(makeActionItem(
                    title: String(localized: "Open Git Log"),
                    symbol: "clock.arrow.circlepath"
                ) {
                    WorkspaceProjectActions.openGitLog(
                        for: target.url,
                        displayName: target.displayName,
                        allRepos: target.gitContext.repos,
                        additionalProjects: target.gitContext.additionalProjects,
                        anchorWindow: target.anchorWindow
                    )
                })
            }

            extraMiddle?(menu)

            menu.addItem(.separator())
        }

        if let addContext = target.subProjectAdd {
            menu.addItem(makeActionItem(
                title: String(localized: "Add Sub Project..."),
                symbol: "folder.badge.plus"
            ) {
                WorkspaceSubProjectAddPanel.prompt(
                    addContext,
                    anchorWindow: target.anchorWindow
                )
            })
        }

        if let renameContext = target.subProjectRename {
            menu.addItem(makeActionItem(
                title: String(localized: "Rename..."),
                symbol: "pencil"
            ) {
                WorkspaceSubProjectRenameAlert.prompt(
                    renameContext,
                    anchorWindow: target.anchorWindow
                )
            })
        }

        menu.addItem(makeActionItem(
            title: String(localized: "Copy Path"),
            symbol: "doc.on.doc"
        ) {
            WorkspaceProjectActions.copyPath(target.trimmedPath)
        })

        if target.exists {
            menu.addItem(makeActionItem(
                title: String(localized: "Reveal in Finder"),
                symbol: "folder"
            ) {
                WorkspaceProjectActions.revealInFinder(target.url)
            })
        }

        if let removeContext = target.subProjectRemove {
            menu.addItem(.separator())
            menu.addItem(makeActionItem(
                title: String(localized: "Remove Sub Project"),
                symbol: "minus.circle"
            ) {
                WorkspaceSubProjectRemoveAlert.prompt(
                    removeContext,
                    anchorWindow: target.anchorWindow
                )
            })
        }

        extraBottom?(menu)
    }

    static func makeProjectMenu(
        target: WorkspaceProjectMenuTarget,
        extraMiddle: ((NSMenu) -> Void)? = nil,
        extraBottom: ((NSMenu) -> Void)? = nil
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        appendProjectItems(
            to: menu,
            target: target,
            extraMiddle: extraMiddle,
            extraBottom: extraBottom
        )
        return menu
    }

    private static func makeSplitSubmenuItem(
        target: WorkspaceProjectMenuTarget
    ) -> NSMenuItem {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let directions: [(String, String, FileTreeTerminalAction)] = [
            (String(localized: "Split Right"), "rectangle.righthalf.inset.filled", .splitRight),
            (String(localized: "Split Left"), "rectangle.lefthalf.inset.filled", .splitLeft),
            (String(localized: "Split Down"), "rectangle.bottomhalf.inset.filled", .splitDown),
            (String(localized: "Split Up"), "rectangle.tophalf.inset.filled", .splitUp),
        ]
        for (title, symbol, action) in directions {
            submenu.addItem(makeActionItem(title: title, symbol: symbol) {
                if let override = target.openDirectoryOverride {
                    override(target.url, action)
                } else {
                    WorkspaceProjectActions.openDirectory(
                        target.url,
                        action: action,
                        anchorWindow: target.anchorWindow
                    )
                }
            })
        }
        return makeSubmenuItem(
            title: String(localized: "Split Terminal"),
            symbol: "rectangle.split.2x1",
            submenu: submenu
        )
    }

    private static func makeStartAgentSubmenuItem(
        target: WorkspaceProjectMenuTarget
    ) -> NSMenuItem {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let agents = WorkspaceProjectActions.installedAgents()

        if agents.isEmpty {
            let empty = NSMenuItem(
                title: String(localized: "No CLI Agents Installed"),
                action: nil,
                keyEquivalent: ""
            )
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            submenu.addItem(makeActionItem(
                title: String(localized: "New Agent Session…"),
                symbol: "sparkles"
            ) {
                _ = VisualAgentSessionLauncher.openCreationCanvas(
                    in: target.url,
                    anchorWindow: target.anchorWindow
                )
            })
            submenu.addItem(.separator())

            for agent in agents {
                submenu.addItem(makeActionItem(title: agent.displayName, symbol: nil) {
                    WorkspaceProjectActions.launchVisualAgent(
                        agent,
                        in: target.url,
                        anchorWindow: target.anchorWindow
                    )
                })
            }

            submenu.addItem(.separator())

            let terminalSubmenu = NSMenu()
            terminalSubmenu.autoenablesItems = false
            for agent in agents {
                terminalSubmenu.addItem(makeActionItem(title: agent.displayName, symbol: nil) {
                    WorkspaceProjectActions.launchAgent(
                        agent,
                        in: target.url,
                        action: .newTab,
                        anchorWindow: target.anchorWindow
                    )
                })
            }
            submenu.addItem(makeSubmenuItem(
                title: String(localized: "Start in Terminal"),
                symbol: "terminal",
                submenu: terminalSubmenu
            ))

            let splitMenus: [(String, FileTreeTerminalAction)] = [
                (String(localized: "In Split Right"), .splitRight),
                (String(localized: "In Split Left"), .splitLeft),
                (String(localized: "In Split Down"), .splitDown),
                (String(localized: "In Split Up"), .splitUp),
            ]
            for (title, action) in splitMenus {
                let splitSubmenu = NSMenu()
                splitSubmenu.autoenablesItems = false
                for agent in agents {
                    splitSubmenu.addItem(makeActionItem(title: agent.displayName, symbol: nil) {
                        WorkspaceProjectActions.launchAgent(
                            agent,
                            in: target.url,
                            action: action,
                            anchorWindow: target.anchorWindow
                        )
                    })
                }
                submenu.addItem(makeSubmenuItem(title: title, symbol: nil, submenu: splitSubmenu))
            }
        }

        return makeSubmenuItem(
            title: String(localized: "Start New Agent"),
            symbol: "sparkles",
            submenu: submenu
        )
    }

    private static func makeOpenInEditorSubmenuItem(
        target: WorkspaceProjectMenuTarget
    ) -> NSMenuItem {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let editors = WorkspaceEditorCatalog.installedEditors()

        if editors.isEmpty {
            let empty = NSMenuItem(
                title: String(localized: "No Supported Editors Found"),
                action: nil,
                keyEquivalent: ""
            )
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            for editor in editors {
                let item = makeActionItem(title: editor.displayName, symbol: nil) {
                    WorkspaceEditorCatalog.open(target.url, in: editor)
                }
                let icon = NSWorkspace.shared.icon(forFile: editor.appURL.path(percentEncoded: false))
                icon.size = NSSize(width: 16, height: 16)
                item.image = icon
                submenu.addItem(item)
            }
        }

        return makeSubmenuItem(
            title: String(localized: "Open in Editor"),
            symbol: "chevron.left.forwardslash.chevron.right",
            submenu: submenu
        )
    }

    static func makeActionItem(
        title: String,
        symbol: String? = nil,
        handler: @escaping () -> Void
    ) -> NSMenuItem {
        let closureTarget = ClosureMenuTarget(handler)
        let item = NSMenuItem(
            title: title,
            action: #selector(ClosureMenuTarget.invoke(_:)),
            keyEquivalent: ""
        )
        item.target = closureTarget
        // Retain `closureTarget` for the lifetime of the menu item.
        item.representedObject = closureTarget
        if let symbol {
            item.setImageIfDesired(systemSymbolName: symbol)
        }
        return item
    }

    static func makeSubmenuItem(
        title: String,
        symbol: String? = nil,
        submenu: NSMenu
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        if let symbol {
            item.setImageIfDesired(systemSymbolName: symbol)
        }
        return item
    }
}

/// Lightweight AppKit overlay that builds its `NSMenu` lazily only when the user
/// right-clicks or Control-clicks, avoiding SwiftUI's eager `.contextMenu`
/// re-evaluation on every view body update.
struct LazyAppKitContextMenuHost: NSViewRepresentable {
    let makeMenu: @MainActor () -> NSMenu?

    func makeNSView(context: Context) -> NSView {
        let view = HostView()
        view.makeMenu = makeMenu
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? HostView)?.makeMenu = makeMenu
    }

    final class HostView: NSView {
        var makeMenu: (@MainActor () -> NSMenu?)?

        override func menu(for event: NSEvent) -> NSMenu? {
            makeMenu?()
        }

        // Only claim context-click events; stay transparent to left-clicks,
        // hover, tooltips, and scrolling so underlying SwiftUI controls behave
        // identically.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            switch event.type {
            case .rightMouseDown, .rightMouseUp:
                return self
            case .leftMouseDown, .leftMouseUp, .leftMouseDragged:
                return event.modifierFlags.contains(.control) ? self : nil
            default:
                return nil
            }
        }
    }
}

extension View {
    /// Attaches an AppKit context menu constructed strictly on demand when
    /// right-clicked, eliminating eager SwiftUI `.contextMenu` body evaluation
    /// on frequently refreshed rows and headers.
    func lazyAppKitContextMenu(_ makeMenu: @escaping @MainActor () -> NSMenu?) -> some View {
        overlay(LazyAppKitContextMenuHost(makeMenu: makeMenu))
    }
}
