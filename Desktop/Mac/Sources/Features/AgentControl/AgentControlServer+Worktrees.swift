#if os(macOS)
import AdeckCore
import AdeckHUD
import AppKit
import Foundation

// MARK: - Git Worktree Control (`adeck +ctl worktree`)

extension AgentControlServer {
    private struct ResolvedWorktreeRepo: Sendable {
        let workspaceRoot: String
        let repoRoot: String
        let repoName: String
        let isPrimary: Bool
    }

    @MainActor
    private static func resolveWorktreeRepoContext(
        _ params: [String: Any]
    ) -> Result<(workspaceURL: URL, targetURL: URL, displayName: String, isPrimary: Bool), AgentControlError> {
        let workspaceURL: URL
        switch resolveSubProjectWorkspaceURL(params) {
        case .failure(let error):
            return .failure(error)
        case .success(let url):
            workspaceURL = url
        }

        let workspacePath = WorkspaceProject.trimmedPath(for: workspaceURL)
        guard let rawRepo = nonEmpty(params["repo"] as? String) else {
            return .success((
                workspaceURL: workspaceURL,
                targetURL: workspaceURL,
                displayName: workspaceURL.lastPathComponent,
                isPrimary: true
            ))
        }

        // First match by configured sub-project alias/name/relative path in `.adeck/sub_projects.conf`.
        let config = WorkspaceProjectConfig.load(for: workspaceURL)
        if let matched = config.allProjects.first(where: { project in
            project.name.caseInsensitiveCompare(rawRepo) == .orderedSame
                || project.relativeDisplayPath(from: workspaceURL).caseInsensitiveCompare(rawRepo) == .orderedSame
                || (project.configuredPath?.caseInsensitiveCompare(rawRepo) == .orderedSame)
                || project.path == rawRepo
        }) {
            return .success((
                workspaceURL: workspaceURL,
                targetURL: matched.url,
                displayName: matched.name,
                isPrimary: matched.isPrimary
            ))
        }

        let expanded: String
        if rawRepo == "~" || rawRepo.hasPrefix("~/") {
            expanded = (rawRepo as NSString).expandingTildeInPath
        } else if rawRepo.hasPrefix("/") {
            expanded = rawRepo
        } else {
            expanded = workspaceURL
                .appendingPathComponent(rawRepo, isDirectory: true)
                .standardizedFileURL
                .path(percentEncoded: false)
        }
        let targetURL = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: targetURL.path(percentEncoded: false), isDirectory: &isDir),
              isDir.boolValue else {
            return .failure(AgentControlError("repository directory does not exist: \(WorkspaceProject.trimmedPath(for: targetURL))"))
        }

        let targetPath = WorkspaceProject.trimmedPath(for: targetURL)
        let isPrimary = canonicalPath(targetPath) == canonicalPath(workspacePath)
        return .success((
            workspaceURL: workspaceURL,
            targetURL: targetURL,
            displayName: targetURL.lastPathComponent,
            isPrimary: isPrimary
        ))
    }

    private nonisolated static func resolveGitTopLevel(at directoryPath: String) -> String? {
        guard let output = ChangesSidebarModel.run(
            ["rev-parse", "--show-toplevel"],
            cwd: directoryPath
        ) else { return nil }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @MainActor
    private static func serializeWorktree(
        _ item: GitWorktreeItem,
        repoName: String,
        repoRoot: String
    ) -> [String: Any] {
        let openMatches = WincWorktreeTabLocator.openTabs(matching: item.path, remoteEndpoint: nil)
        let openTabs: [[String: Any]] = openMatches.map { match in
            var entry: [String: Any] = [
                "tab_title": match.tabTitle,
                "surface_uuid": match.surface.id.uuidString,
            ]
            if let coreID = match.surfaceCoreID {
                entry["surface_id"] = coreID
            }
            if let agentName = match.activeAgentName {
                entry["agent_name"] = agentName
            }
            if let sessionID = match.activeAgentSessionID {
                entry["agent_session_id"] = sessionID
            }
            if let status = match.activeAgentStatus {
                entry["agent_status"] = status
            }
            return entry
        }

        return [
            "path": item.path,
            "name": item.name,
            "branch": item.branch ?? "",
            "head": item.headOid ?? "",
            "repo_name": repoName,
            "repo_root": repoRoot,
            "is_main": item.isMain,
            "is_current": item.isCurrent,
            "is_locked": item.isLocked,
            "is_missing": item.isMissing,
            "is_bare": item.isBare,
            "is_daemon_managed": item.isDaemonManaged,
            "open_tab_count": openTabs.count,
            "open_tabs": openTabs,
        ]
    }

    private nonisolated static func matchWorktree(
        target rawTarget: String,
        in items: [GitWorktreeItem]
    ) -> GitWorktreeItem? {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let targetCanonical = WincWorktreePathResolver.canonicalPath(trimmed, isRemote: false)

        if let exactPath = items.first(where: {
            WincWorktreePathResolver.canonicalPath($0.path, isRemote: false) == targetCanonical
        }) {
            return exactPath
        }
        if let exactBranch = items.first(where: { $0.branch == trimmed }) {
            return exactBranch
        }
        if let exactName = items.first(where: { $0.name == trimmed }) {
            return exactName
        }
        if let ciBranch = items.first(where: { $0.branch?.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return ciBranch
        }
        return items.first(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame })
    }

    @MainActor
    static func listWorktrees(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        let resolved: (workspaceURL: URL, targetURL: URL, displayName: String, isPrimary: Bool)
        switch resolveWorktreeRepoContext(params) {
        case .failure(let error):
            return .failure(error)
        case .success(let value):
            resolved = value
        }

        let explicitRepo = nonEmpty(params["repo"] as? String) != nil
        let targetPath = WorkspaceProject.trimmedPath(for: resolved.targetURL)
        let workspaceConfig = WorkspaceProjectConfig.load(for: resolved.workspaceURL)

        let reposToScan: [(name: String, path: String)] = await Task.detached(priority: .userInitiated) {
            if let root = resolveGitTopLevel(at: targetPath) {
                if !explicitRepo && workspaceConfig.isMultiProject {
                    var seen = Set<String>()
                    var list: [(String, String)] = []
                    for project in workspaceConfig.allProjects where project.exists {
                        if let subRoot = resolveGitTopLevel(at: project.path) {
                            let canonical = WincWorktreePathResolver.canonicalPath(subRoot, isRemote: false)
                            if seen.insert(canonical).inserted {
                                list.append((project.name, subRoot))
                            }
                        }
                    }
                    if !list.isEmpty { return list }
                }
                return [(resolved.displayName, root)]
            }
            if !explicitRepo && workspaceConfig.isMultiProject {
                var seen = Set<String>()
                var list: [(String, String)] = []
                for project in workspaceConfig.subProjects where project.exists {
                    if let subRoot = resolveGitTopLevel(at: project.path) {
                        let canonical = WincWorktreePathResolver.canonicalPath(subRoot, isRemote: false)
                        if seen.insert(canonical).inserted {
                            list.append((project.name, subRoot))
                        }
                    }
                }
                return list
            }
            return []
        }.value

        guard !reposToScan.isEmpty else {
            return .failure(AgentControlError("directory is not a Git repository: \(targetPath)"))
        }

        let scanned: [(name: String, root: String, items: [GitWorktreeItem])] = await Task.detached(priority: .userInitiated) {
            reposToScan.map { entry in
                let canonicalRoot = WincWorktreePathResolver.canonicalPath(entry.path, isRemote: false)
                let items = ChangesSidebarModel.probeWorktrees(
                    cwd: entry.path,
                    currentCanonicalRoot: canonicalRoot
                )
                return (entry.name, entry.path, items)
            }
        }.value

        var allWorktrees: [[String: Any]] = []
        var repositories: [[String: Any]] = []
        for repo in scanned {
            let serialized = repo.items.map {
                serializeWorktree($0, repoName: repo.name, repoRoot: repo.root)
            }
            allWorktrees.append(contentsOf: serialized)
            repositories.append([
                "name": repo.name,
                "root": repo.root,
                "has_setup_script": WincWorktreePathResolver.setupScriptPath(forRepoRoot: repo.root) != nil,
                "count": serialized.count,
            ])
        }

        return .success([
            "workspace": WorkspaceProject.trimmedPath(for: resolved.workspaceURL),
            "repositories": repositories,
            "count": allWorktrees.count,
            "worktrees": allWorktrees,
        ])
    }

    @MainActor
    static func createWorktree(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let rawBranch = nonEmpty(params["branch"] as? String) else {
            return .failure(AgentControlError("missing required parameter 'branch'"))
        }
        let sanitizedBranch = WincBranchPickerBuilder.sanitizeBranchName(rawBranch)
        guard !sanitizedBranch.isEmpty else {
            return .failure(AgentControlError("invalid branch name: \(rawBranch)"))
        }

        let resolved: (workspaceURL: URL, targetURL: URL, displayName: String, isPrimary: Bool)
        switch resolveWorktreeRepoContext(params) {
        case .failure(let error):
            return .failure(error)
        case .success(let value):
            resolved = value
        }

        let targetPath = WorkspaceProject.trimmedPath(for: resolved.targetURL)
        guard let repoRoot = await Task.detached(priority: .userInitiated, operation: {
            resolveGitTopLevel(at: targetPath)
        }).value else {
            return .failure(AgentControlError("directory is not a Git repository: \(targetPath)"))
        }

        let workspaceRoot = WorkspaceProject.trimmedPath(for: resolved.workspaceURL)
        let parentResolution = WincWorktreePathResolver.resolveDefaultParent(
            repoRoot: repoRoot,
            repoName: resolved.displayName,
            workspaceRoot: workspaceRoot,
            isPrimary: resolved.isPrimary,
            isRemote: false
        )

        let destinationPath: String
        if let customPath = nonEmpty(params["path"] as? String) {
            if customPath == "~" || customPath.hasPrefix("~/") {
                destinationPath = (customPath as NSString).expandingTildeInPath
            } else if customPath.hasPrefix("/") {
                destinationPath = customPath
            } else {
                destinationPath = URL(fileURLWithPath: workspaceRoot, isDirectory: true)
                    .appendingPathComponent(customPath, isDirectory: true)
                    .standardizedFileURL
                    .path(percentEncoded: false)
            }
        } else {
            let leaf = WincGitDialogs.worktreeLeafName(
                repoName: parentResolution.leafPrefix,
                branchName: sanitizedBranch,
                fallbackLeaf: "\(parentResolution.leafPrefix)-wt"
            )
            destinationPath = WincGitDialogs.uniqueChildPath(
                parentDirectory: parentResolution.parentDirectory,
                preferredLeaf: leaf
            )
        }

        let baseRef = nonEmpty(params["base"] as? String)
        let createResult = await Task.detached(priority: .userInitiated) { () -> (status: Int32, stdout: String, stderr: String) in
            let parentDir = (destinationPath as NSString).deletingLastPathComponent
            if !parentDir.isEmpty {
                try? FileManager.default.createDirectory(
                    atPath: parentDir,
                    withIntermediateDirectories: true
                )
            }
            let existsLocal = ChangesSidebarModel.run(
                ["show-ref", "--verify", "--quiet", "refs/heads/\(sanitizedBranch)"],
                cwd: repoRoot
            ) != nil
            if existsLocal {
                return ChangesSidebarModel.runWithStderr(
                    ["worktree", "add", destinationPath, sanitizedBranch],
                    cwd: repoRoot
                )
            }
            var args = ["worktree", "add", "-b", sanitizedBranch, destinationPath]
            if let baseRef {
                args.append(baseRef)
            }
            return ChangesSidebarModel.runWithStderr(args, cwd: repoRoot)
        }.value

        guard createResult.status == 0 else {
            let message = createResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(AgentControlError(message.isEmpty ? "git worktree add failed" : message))
        }

        NotificationCenter.default.post(name: .adeckGitWorktreesDidChange, object: nil)

        let hasSetupScript = WincWorktreePathResolver.setupScriptPath(forRepoRoot: repoRoot) != nil
        let runSetup = (params["run_setup"] as? Bool) == true
        let agentID = nonEmpty(params["agent_id"] as? String)
        let shouldOpen = ((params["open"] as? Bool) == true) || agentID != nil

        var setupRan = false
        var setupError: String?
        if runSetup && hasSetupScript && agentID != nil {
            let setupOutcome = await Task.detached(priority: .userInitiated) { () -> (Int32, String) in
                guard let scriptPath = WincWorktreePathResolver.setupScriptPath(forRepoRoot: repoRoot) else {
                    return (0, "")
                }
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/bash")
                proc.arguments = [scriptPath]
                proc.currentDirectoryURL = URL(fileURLWithPath: destinationPath, isDirectory: true)
                var env = ProcessInfo.processInfo.environment
                env["ADECK_ROOT_REPO"] = repoRoot
                env["ADECK_WORKTREE_PATH"] = destinationPath
                env["ADECK_WORKTREE_BRANCH"] = sanitizedBranch
                proc.environment = env
                let errPipe = Pipe()
                proc.standardOutput = Pipe()
                proc.standardError = errPipe
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    let errText = String(data: errData, encoding: .utf8) ?? ""
                    return (proc.terminationStatus, errText.trimmingCharacters(in: .whitespacesAndNewlines))
                } catch {
                    return (-1, error.localizedDescription)
                }
            }.value
            setupRan = true
            if setupOutcome.0 != 0 {
                setupError = setupOutcome.1.isEmpty ? "worktree-setup.sh exited with status \(setupOutcome.0)" : setupOutcome.1
            }
        }

        var response: [String: Any] = [
            "path": destinationPath,
            "name": URL(fileURLWithPath: destinationPath).lastPathComponent,
            "branch": sanitizedBranch,
            "repo_name": resolved.displayName,
            "repo_root": repoRoot,
            "escaped_enclosing_container": parentResolution.escapedContainer,
            "has_setup_script": hasSetupScript,
            "setup_script_ran": setupRan,
        ]
        if let setupError {
            response["setup_error"] = setupError
        }

        if let agentID {
            var launchParams: [String: Any] = [
                "agent_id": agentID,
                "cwd": destinationPath,
            ]
            if let modelID = nonEmpty(params["model_id"] as? String) {
                launchParams["model_id"] = modelID
            }
            if let mode = nonEmpty(params["mode"] as? String) {
                launchParams["mode"] = mode
            }
            if let effort = nonEmpty(params["reasoning_effort"] as? String) {
                launchParams["reasoning_effort"] = effort
            }
            if let task = nonEmpty(params["task"] as? String) {
                launchParams["task"] = task
            }
            switch launchLiveAgent(launchParams) {
            case .success(let launched):
                response["opened"] = true
                response["agent"] = launched
            case .failure(let error):
                response["opened"] = false
                response["agent_error"] = error.message
            }
        } else if shouldOpen {
            let outcome = WincWorktreeTabLocator.openWorktree(
                path: destinationPath,
                repoRoot: repoRoot,
                branchName: sanitizedBranch,
                remoteEndpoint: nil,
                action: .newTab,
                forceNew: true,
                launchOption: .shell,
                runSetupScript: runSetup && hasSetupScript,
                anchorWindow: TerminalController.preferredParent?.window
            )
            response["opened"] = (outcome == .openedNewTab)
        } else {
            response["opened"] = false
        }

        return .success(response)
    }

    @MainActor
    static func openWorktree(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let target = nonEmpty(params["target"] as? String) else {
            return .failure(AgentControlError("missing required parameter 'target'"))
        }

        let resolved: (workspaceURL: URL, targetURL: URL, displayName: String, isPrimary: Bool)
        switch resolveWorktreeRepoContext(params) {
        case .failure(let error):
            return .failure(error)
        case .success(let value):
            resolved = value
        }

        let targetPath = WorkspaceProject.trimmedPath(for: resolved.targetURL)
        guard let repoRoot = await Task.detached(priority: .userInitiated, operation: {
            resolveGitTopLevel(at: targetPath)
        }).value else {
            return .failure(AgentControlError("directory is not a Git repository: \(targetPath)"))
        }

        let worktrees = await Task.detached(priority: .userInitiated) {
            let canonicalRoot = WincWorktreePathResolver.canonicalPath(repoRoot, isRemote: false)
            return ChangesSidebarModel.probeWorktrees(cwd: repoRoot, currentCanonicalRoot: canonicalRoot)
        }.value

        guard let matched = matchWorktree(target: target, in: worktrees) else {
            return .failure(AgentControlError("no worktree matches '\(target)' in \(resolved.displayName)"))
        }
        guard !matched.isMissing else {
            return .failure(AgentControlError("worktree directory is missing on disk: \(matched.path)"))
        }

        if let agentID = nonEmpty(params["agent_id"] as? String) {
            var launchParams: [String: Any] = [
                "agent_id": agentID,
                "cwd": matched.path,
            ]
            if let modelID = nonEmpty(params["model_id"] as? String) {
                launchParams["model_id"] = modelID
            }
            if let mode = nonEmpty(params["mode"] as? String) {
                launchParams["mode"] = mode
            }
            if let effort = nonEmpty(params["reasoning_effort"] as? String) {
                launchParams["reasoning_effort"] = effort
            }
            if let task = nonEmpty(params["task"] as? String) {
                launchParams["task"] = task
            }
            switch launchLiveAgent(launchParams) {
            case .success(let launched):
                return .success([
                    "path": matched.path,
                    "name": matched.name,
                    "branch": matched.branch ?? "",
                    "action": "launched_agent",
                    "agent": launched,
                ])
            case .failure(let error):
                return .failure(error)
            }
        }

        let forceNew = (params["new_tab"] as? Bool) == true
        let runSetup = (params["run_setup"] as? Bool) == true
        let outcome = WincWorktreeTabLocator.openWorktree(
            path: matched.path,
            repoRoot: repoRoot,
            branchName: matched.branch,
            remoteEndpoint: nil,
            action: .newTab,
            forceNew: forceNew,
            launchOption: .shell,
            runSetupScript: runSetup,
            anchorWindow: TerminalController.preferredParent?.window
        )

        switch outcome {
        case .switchedToExisting(let title):
            return .success([
                "path": matched.path,
                "name": matched.name,
                "branch": matched.branch ?? "",
                "action": "switched_to_existing",
                "tab_title": title,
            ])
        case .openedNewTab:
            return .success([
                "path": matched.path,
                "name": matched.name,
                "branch": matched.branch ?? "",
                "action": "opened_new_tab",
            ])
        case .copiedRemoteFallback:
            return .success([
                "path": matched.path,
                "name": matched.name,
                "branch": matched.branch ?? "",
                "action": "copied_remote_fallback",
            ])
        case .failed(let message):
            return .failure(AgentControlError(message))
        }
    }

    @MainActor
    static func removeWorktree(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let target = nonEmpty(params["target"] as? String) else {
            return .failure(AgentControlError("missing required parameter 'target'"))
        }

        let resolved: (workspaceURL: URL, targetURL: URL, displayName: String, isPrimary: Bool)
        switch resolveWorktreeRepoContext(params) {
        case .failure(let error):
            return .failure(error)
        case .success(let value):
            resolved = value
        }

        let targetPath = WorkspaceProject.trimmedPath(for: resolved.targetURL)
        guard let repoRoot = await Task.detached(priority: .userInitiated, operation: {
            resolveGitTopLevel(at: targetPath)
        }).value else {
            return .failure(AgentControlError("directory is not a Git repository: \(targetPath)"))
        }

        let worktrees = await Task.detached(priority: .userInitiated) {
            let canonicalRoot = WincWorktreePathResolver.canonicalPath(repoRoot, isRemote: false)
            return ChangesSidebarModel.probeWorktrees(cwd: repoRoot, currentCanonicalRoot: canonicalRoot)
        }.value

        guard let matched = matchWorktree(target: target, in: worktrees) else {
            return .failure(AgentControlError("no worktree matches '\(target)' in \(resolved.displayName)"))
        }
        guard !matched.isMain else {
            return .failure(AgentControlError("cannot remove the main repository worktree: \(matched.path)"))
        }

        let force = (params["force"] as? Bool) == true
        let closeTabs = (params["close_tabs"] as? Bool) == true
        let deleteBranch = (params["delete_branch"] as? Bool) == true

        let openTabs = WincWorktreeTabLocator.openTabs(matching: matched.path, remoteEndpoint: nil)
        if !openTabs.isEmpty && !closeTabs && !force {
            let summaries = openTabs.map { match in
                if let agent = match.activeAgentName {
                    return "\(match.tabTitle) [\(agent)]"
                }
                return match.tabTitle
            }.joined(separator: ", ")
            return .failure(AgentControlError(
                "worktree '\(matched.name)' has \(openTabs.count) open tab(s) (\(summaries)); pass --close-tabs to close them before removal"
            ))
        }

        var closedTabCount = 0
        if closeTabs && !openTabs.isEmpty {
            closedTabCount = Set(openTabs.map { ObjectIdentifier($0.controller) }).count
            WincWorktreeTabLocator.closeTabs(openTabs)
        }

        let removeRes = await Task.detached(priority: .userInitiated) {
            var args = ["worktree", "remove"]
            if force { args.append("--force") }
            args.append(matched.path)
            return ChangesSidebarModel.runWithStderr(args, cwd: repoRoot)
        }.value

        guard removeRes.status == 0 else {
            let msg = removeRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(AgentControlError(msg.isEmpty ? "git worktree remove failed" : msg))
        }

        var branchDeleted = false
        var branchNote: String?
        if deleteBranch, let branch = matched.branch, !branch.isEmpty {
            let flag = force ? "-D" : "-d"
            let branchRes = await Task.detached(priority: .userInitiated) {
                ChangesSidebarModel.runWithStderr(["branch", flag, branch], cwd: repoRoot)
            }.value
            if branchRes.status == 0 {
                branchDeleted = true
            } else {
                branchNote = branchRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        NotificationCenter.default.post(name: .adeckGitWorktreesDidChange, object: nil)

        var payload: [String: Any] = [
            "removed_path": matched.path,
            "removed_name": matched.name,
            "branch": matched.branch ?? "",
            "closed_tabs": closedTabCount,
            "branch_deleted": branchDeleted,
        ]
        if let branchNote, !branchNote.isEmpty {
            payload["branch_note"] = branchNote
        }
        return .success(payload)
    }

    @MainActor
    static func pruneWorktrees(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        let resolved: (workspaceURL: URL, targetURL: URL, displayName: String, isPrimary: Bool)
        switch resolveWorktreeRepoContext(params) {
        case .failure(let error):
            return .failure(error)
        case .success(let value):
            resolved = value
        }

        let targetPath = WorkspaceProject.trimmedPath(for: resolved.targetURL)
        guard let repoRoot = await Task.detached(priority: .userInitiated, operation: {
            resolveGitTopLevel(at: targetPath)
        }).value else {
            return .failure(AgentControlError("directory is not a Git repository: \(targetPath)"))
        }

        let res = await Task.detached(priority: .userInitiated) {
            ChangesSidebarModel.runWithStderr(["worktree", "prune"], cwd: repoRoot)
        }.value

        guard res.status == 0 else {
            let msg = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(AgentControlError(msg.isEmpty ? "git worktree prune failed" : msg))
        }

        NotificationCenter.default.post(name: .adeckGitWorktreesDidChange, object: nil)
        return .success([
            "repo_name": resolved.displayName,
            "repo_root": repoRoot,
            "pruned": true,
        ])
    }
}
#endif
