import Foundation
import Testing
@testable import Adeck

@Suite("WincWorktreeSupport")
struct WincWorktreeTests {
    @Test("Default parent stays sibling for standalone top-level repository")
    func defaultParentStandaloneRepo() {
        let resolved = WincWorktreePathResolver.resolveDefaultParent(
            repoRoot: "/Users/dev/Projects/agentic-tty",
            repoName: "agentic-tty",
            workspaceRoot: "/Users/dev/Projects/agentic-tty",
            isPrimary: true,
            isRemote: false,
            homeDirectory: "/Users/dev",
            fileExists: { $0 == "/Users/dev/Projects/agentic-tty/.git" }
        )

        #expect(resolved.parentDirectory == "/Users/dev/Projects")
        #expect(resolved.leafPrefix == "agentic-tty")
        #expect(resolved.escapedContainer == false)
        #expect(resolved.containerName == nil)
    }

    @Test("Default parent escapes enclosing Git repository for nested sub-project")
    func defaultParentEscapesNestedGitRepo() {
        let existing: Set<String> = [
            "/Users/dev/Projects/agentic-tty/.git",
            "/Users/dev/Projects/agentic-tty/Private/Cloud/.git",
        ]
        let resolved = WincWorktreePathResolver.resolveDefaultParent(
            repoRoot: "/Users/dev/Projects/agentic-tty/Private/Cloud",
            repoName: "Private/Cloud",
            workspaceRoot: "/Users/dev/Projects/agentic-tty",
            isPrimary: false,
            isRemote: false,
            homeDirectory: "/Users/dev",
            fileExists: { existing.contains($0) }
        )

        #expect(resolved.parentDirectory == "/Users/dev/Projects")
        #expect(resolved.leafPrefix == "agentic-tty-Cloud")
        #expect(resolved.escapedContainer == true)
        #expect(resolved.containerName == "agentic-tty")
    }

    @Test("Default parent escapes non-Git multi-project workspace container")
    func defaultParentEscapesWorkspaceContainer() {
        let existing: Set<String> = [
            "/Users/dev/Workspaces/MySuite/backend/.git",
        ]
        let resolved = WincWorktreePathResolver.resolveDefaultParent(
            repoRoot: "/Users/dev/Workspaces/MySuite/backend",
            repoName: "backend",
            workspaceRoot: "/Users/dev/Workspaces/MySuite",
            isPrimary: false,
            isRemote: false,
            homeDirectory: "/Users/dev",
            fileExists: { existing.contains($0) }
        )

        #expect(resolved.parentDirectory == "/Users/dev/Workspaces")
        #expect(resolved.leafPrefix == "MySuite-backend")
        #expect(resolved.escapedContainer == true)
        #expect(resolved.containerName == "MySuite")
    }

    @Test("Remote path resolution preserves remote paths without local filesystem checks")
    func defaultParentRemotePreservesRemotePath() {
        let resolved = WincWorktreePathResolver.resolveDefaultParent(
            repoRoot: "/home/dev/src/adeck/",
            repoName: "adeck",
            workspaceRoot: "/home/dev/src/adeck",
            isPrimary: true,
            isRemote: true,
            homeDirectory: "/Users/dev",
            fileExists: { _ in
                Issue.record("Remote resolution must not probe local filesystem")
                return false
            }
        )

        #expect(resolved.parentDirectory == "/home/dev/src")
        #expect(resolved.leafPrefix == "adeck")
        #expect(resolved.escapedContainer == false)
    }

    @Test("Path boundary matching avoids sibling prefix false positives")
    func pathInsideWorktreeBoundaryCheck() {
        #expect(WincWorktreePathResolver.path("/tmp/repo", isInsideWorktree: "/tmp/repo", isRemote: true))
        #expect(WincWorktreePathResolver.path("/tmp/repo/src/main.rs", isInsideWorktree: "/tmp/repo", isRemote: true))
        #expect(!WincWorktreePathResolver.path("/tmp/repo-wt/src", isInsideWorktree: "/tmp/repo", isRemote: true))
        #expect(!WincWorktreePathResolver.path("/tmp/other", isInsideWorktree: "/tmp/repo", isRemote: true))
    }

    @Test("Daemon managed worktree detection identifies adeck-daemon paths only")
    func daemonManagedWorktreeDetection() {
        #expect(WincWorktreePathResolver.isDaemonManagedWorktree(
            path: "/Users/dev/.adeck/adeck-daemon/worktrees/wt-9a3f",
            homeDirectory: "/Users/dev"
        ))
        #expect(!WincWorktreePathResolver.isDaemonManagedWorktree(
            path: "/Users/dev/Projects/agentic-tty-hotfix",
            homeDirectory: "/Users/dev"
        ))
        #expect(!WincWorktreePathResolver.isDaemonManagedWorktree(
            path: "/Users/dev/.adeck/worktrees/agentic-tty/feat-a",
            homeDirectory: "/Users/dev"
        ))
    }

    @Test("Initial command safely quotes setup script and chains optional agent command")
    func buildInitialCommandQuotesAndChains() {
        let scriptPath = "/tmp/my repo/.adeck/worktree-setup.sh"
        let cmd = WincWorktreePathResolver.buildInitialCommand(
            repoRoot: "/tmp/my repo",
            worktreePath: "/tmp/my repo-wt",
            branchName: "feat/it's-ready",
            agentCommand: "claude",
            runSetupScript: true,
            fileExists: { $0 == scriptPath }
        )

        #expect(cmd == "ADECK_ROOT_REPO='/tmp/my repo' ADECK_WORKTREE_PATH='/tmp/my repo-wt' ADECK_WORKTREE_BRANCH='feat/it'\\''s-ready' bash '/tmp/my repo/.adeck/worktree-setup.sh' && claude")

        let agentOnly = WincWorktreePathResolver.buildInitialCommand(
            repoRoot: "/tmp/my repo",
            worktreePath: "/tmp/my repo-wt",
            branchName: "main",
            agentCommand: "codex",
            runSetupScript: false,
            fileExists: { _ in true }
        )
        #expect(agentOnly == "codex")
    }

    @Test("Porcelain parser marks main, current, daemon-managed, locked, and missing worktrees")
    func porcelainWorktreeParsing() {
        let output = """
        worktree /tmp/repo
        HEAD 1111111
        branch refs/heads/main

        worktree /tmp/repo-feat
        HEAD 2222222
        branch refs/heads/feat/ui
        locked

        worktree /Users/dev/.adeck/adeck-daemon/worktrees/wt-1234
        HEAD 3333333
        detached
        """
        let existing: Set<String> = [
            "/tmp/repo",
            "/Users/dev/.adeck/adeck-daemon/worktrees/wt-1234",
        ]
        let items = ChangesSidebarModel.parseWorktreesPorcelain(
            output,
            currentCanonicalRoot: "/tmp/repo",
            isRemoteContext: false,
            homeDirectory: "/Users/dev",
            fileExists: { existing.contains($0) }
        )

        #expect(items.count == 3)
        #expect(items[0].isMain == true)
        #expect(items[0].isCurrent == true)
        #expect(items[0].isDaemonManaged == false)
        #expect(items[0].branch == "main")

        #expect(items[1].isMain == false)
        #expect(items[1].isLocked == true)
        #expect(items[1].isMissing == true)
        #expect(items[1].branch == "feat/ui")

        #expect(items[2].isMain == false)
        #expect(items[2].isDaemonManaged == true)
        #expect(items[2].branch == nil)
    }

    @Test("AgentControlServer dispatches worktree_list, create, remove, and prune end-to-end")
    @MainActor
    func agentControlWorktreeLifecycle() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-wt-ctl-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let repoURL = sandbox.appendingPathComponent("demo-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
        let repoPath = repoURL.path

        #expect(ChangesSidebarModel.runWithStderr(["init", "-b", "main"], cwd: repoPath).status == 0)
        #expect(ChangesSidebarModel.runWithStderr(["config", "user.email", "test@example.com"], cwd: repoPath).status == 0)
        #expect(ChangesSidebarModel.runWithStderr(["config", "user.name", "Test User"], cwd: repoPath).status == 0)
        try "hello\n".write(to: repoURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        #expect(ChangesSidebarModel.runWithStderr(["add", "README.md"], cwd: repoPath).status == 0)
        #expect(ChangesSidebarModel.runWithStderr(["commit", "-m", "initial"], cwd: repoPath).status == 0)

        // 1. Create worktree via AgentControlServer without opening UI tabs.
        let createPayload = try await AgentControlServer.dispatch(
            name: "worktree_create",
            params: [
                "workspace": repoPath,
                "branch": "feat/agent-a",
                "base": "main",
            ]
        ).get()
        let createdPath = try #require(createPayload["path"] as? String)
        #expect(FileManager.default.fileExists(atPath: createdPath))
        #expect(createPayload["branch"] as? String == "feat/agent-a")
        #expect(createPayload["opened"] as? Bool == false)

        // 2. List worktrees and confirm main + newly created worktree.
        let listPayload = try await AgentControlServer.dispatch(
            name: "worktree_list",
            params: ["workspace": repoPath]
        ).get()
        let worktrees = try #require(listPayload["worktrees"] as? [[String: Any]])
        #expect(worktrees.count == 2)
        #expect(worktrees.contains(where: { ($0["is_main"] as? Bool) == true }))
        #expect(worktrees.contains(where: { ($0["branch"] as? String) == "feat/agent-a" }))

        // 3. Refusing to remove main worktree.
        let removeMainResult = await AgentControlServer.dispatch(
            name: "worktree_remove",
            params: ["workspace": repoPath, "target": "main"]
        )
        if case .success = removeMainResult {
            Issue.record("Removing the main worktree must be rejected")
        }

        // 4. Dirty worktree removal refused without force, then succeeds cleanly after removing untracked file.
        let dirtyFile = URL(fileURLWithPath: createdPath).appendingPathComponent("untracked.txt")
        try "dirty\n".write(to: dirtyFile, atomically: true, encoding: .utf8)
        let dirtyRemoveResult = await AgentControlServer.dispatch(
            name: "worktree_remove",
            params: ["workspace": repoPath, "target": "feat/agent-a"]
        )
        if case .success = dirtyRemoveResult {
            Issue.record("Removing a dirty worktree without force must fail")
        }
        try FileManager.default.removeItem(at: dirtyFile)

        // 5. Clean removal with --delete-branch removes directory and merged branch.
        let removePayload = try await AgentControlServer.dispatch(
            name: "worktree_remove",
            params: [
                "workspace": repoPath,
                "target": "feat/agent-a",
                "delete_branch": true,
            ]
        ).get()
        #expect(removePayload["branch_deleted"] as? Bool == true)
        #expect(!FileManager.default.fileExists(atPath: createdPath))

        // 6. Prune succeeds cleanly.
        let prunePayload = try await AgentControlServer.dispatch(
            name: "worktree_prune",
            params: ["workspace": repoPath]
        ).get()
        #expect(prunePayload["pruned"] as? Bool == true)
    }
}
