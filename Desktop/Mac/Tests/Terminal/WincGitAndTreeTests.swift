import Foundation
import Testing
@testable import Adeck

@Suite
struct WincGitAndTreeTests {
    @Test
    func parsePorcelainV2ExtractsBranchStatusesAndIgnoredPaths() throws {
        let records: [String] = [
            "# branch.oid 0123456789abcdef0123456789abcdef01234567",
            "# branch.head main",
            "# branch.upstream origin/main",
            "# branch.ab +3 -1",
            "1 M. N... 100644 100644 100644 abcdef0 abcdef1 Sources/App.swift",
            "1 .M N... 100644 100644 100644 abcdef0 abcdef1 Sources/View.swift",
            "2 R. N... 100644 100644 100644 abcdef0 abcdef1 R100 Sources/New.swift",
            "Sources/Old.swift",
            "u UU N... 100644 100644 100644 100644 a b c Sources/Conflict.swift",
            "? README_DRAFT.md",
            "! .build/",
            "! DerivedData/cache.bin",
        ]
        let payload = Data((records.joined(separator: "\0") + "\0").utf8)

        let parsed = ChangesSidebarModel.parsePorcelainV2(payload, worktreeRoot: nil, limit: 100)

        #expect(parsed.branch == "main")
        #expect(parsed.upstreamName == "origin/main")
        #expect(parsed.ahead == 3)
        #expect(parsed.behind == 1)
        #expect(!parsed.isTruncated)
        #expect(parsed.files.count == 5)
        #expect(parsed.files[0].repoRelativePath == "Sources/App.swift")
        #expect(parsed.files[0].status == "M ")
        #expect(parsed.files[1].repoRelativePath == "Sources/View.swift")
        #expect(parsed.files[1].status == " M")
        #expect(parsed.files[2].repoRelativePath == "Sources/New.swift")
        #expect(parsed.files[2].status == "R ")
        #expect(parsed.files[3].repoRelativePath == "Sources/Conflict.swift")
        #expect(parsed.files[3].isConflict)
        #expect(parsed.files[4].repoRelativePath == "README_DRAFT.md")
        #expect(parsed.files[4].isUntracked)
        #expect(parsed.ignoredPaths.contains(".build"))
        #expect(parsed.ignoredPaths.contains("DerivedData/cache.bin"))
    }

    @Test
    func parsePorcelainV2TruncatesAtLimit() {
        let records = (0..<10).map { "? file_\($0).txt" }
        let payload = Data((records.joined(separator: "\0") + "\0").utf8)

        let parsed = ChangesSidebarModel.parsePorcelainV2(payload, worktreeRoot: nil, limit: 4)

        #expect(parsed.files.count == 4)
        #expect(parsed.isTruncated)
    }

    @Test
    func parsePorcelainV2ExcludesNestedGitRepositoryUntrackedFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let nestedRepo = root.appendingPathComponent("vendor/subrepo", isDirectory: true)
        try FileManager.default.createDirectory(
            at: nestedRepo.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )
        try "hello".write(to: nestedRepo.appendingPathComponent("inside.txt"), atomically: true, encoding: .utf8)
        try "world".write(to: root.appendingPathComponent("normal.txt"), atomically: true, encoding: .utf8)

        let records = [
            "? vendor/subrepo/inside.txt",
            "? normal.txt",
        ]
        let payload = Data((records.joined(separator: "\0") + "\0").utf8)

        let parsed = ChangesSidebarModel.parsePorcelainV2(payload, worktreeRoot: root.path, limit: 100)

        #expect(parsed.files.map(\.repoRelativePath) == ["normal.txt"])
    }

    @Test
    func detectGitOperationRecognizesMarkers() throws {
        let gitDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: gitDir) }

        #expect(ChangesSidebarModel.detectGitOperation(gitDirectory: gitDir.path) == nil)

        let mergeHead = gitDir.appendingPathComponent("MERGE_HEAD")
        try "deadbeef\n".write(to: mergeHead, atomically: true, encoding: .utf8)
        #expect(ChangesSidebarModel.detectGitOperation(gitDirectory: gitDir.path) == .merge)
        try FileManager.default.removeItem(at: mergeHead)

        let rebaseMerge = gitDir.appendingPathComponent("rebase-merge", isDirectory: true)
        try FileManager.default.createDirectory(at: rebaseMerge, withIntermediateDirectories: true)
        try "2\n".write(to: rebaseMerge.appendingPathComponent("msgnum"), atomically: true, encoding: .utf8)
        try "5\n".write(to: rebaseMerge.appendingPathComponent("end"), atomically: true, encoding: .utf8)
        #expect(ChangesSidebarModel.detectGitOperation(gitDirectory: gitDir.path) == .rebase(current: 2, total: 5))
        try FileManager.default.removeItem(at: rebaseMerge)

        let cherryHead = gitDir.appendingPathComponent("CHERRY_PICK_HEAD")
        try "deadbeef\n".write(to: cherryHead, atomically: true, encoding: .utf8)
        #expect(ChangesSidebarModel.detectGitOperation(gitDirectory: gitDir.path) == .cherryPick)
        try FileManager.default.removeItem(at: cherryHead)

        let revertHead = gitDir.appendingPathComponent("REVERT_HEAD")
        try "deadbeef\n".write(to: revertHead, atomically: true, encoding: .utf8)
        #expect(ChangesSidebarModel.detectGitOperation(gitDirectory: gitDir.path) == .revert)
    }

    @Test
    func buildFileTreeGitStateMarksFilesParentDirectoriesAndIgnoredPaths() {
        let root = "/tmp/winc-test-repo"
        let modified = GitChangedFile(path: "src/core/engine.swift", status: " M")
        let scan = ProjectChangesScan(
            project: WorkspaceProject(
                id: root,
                name: "winc-test-repo",
                url: URL(fileURLWithPath: root),
                configuredPath: nil,
                isPrimary: true,
                exists: true
            ),
            relativeDisplayPath: ".",
            isRepo: true,
            branch: "main",
            files: [modified],
            worktreeRoot: root,
            gitDirectory: "\(root)/.git",
            ignoredPaths: ["build"]
        )

        let state = ChangesSidebarModel.buildFileTreeGitState(from: [scan])

        #expect(state.statusByAbsolutePath["\(root)/src/core/engine.swift"] == modified)
        #expect(state.dirtyDirectoryAbsolutePaths.contains("\(root)/src/core"))
        #expect(state.dirtyDirectoryAbsolutePaths.contains("\(root)/src"))
        #expect(state.dirtyDirectoryAbsolutePaths.contains(root))
        #expect(state.ignoredAbsolutePaths.contains("\(root)/build"))
    }

    @Test
    func wincFileTreeBuilderFlattensAndCompactsSingleChildDirectories() {
        let items: [(id: String, path: String, payload: String)] = [
            (id: "1", path: "Sources/Features/Winc/Editor.swift", payload: "Editor.swift"),
            (id: "2", path: "Sources/Features/Winc/Preview.swift", payload: "Preview.swift"),
            (id: "3", path: "README.md", payload: "README.md"),
        ]

        let expanded = WincFileTreeBuilder.flatten(
            items: items,
            keyPrefix: "unstaged:",
            collapsedKeys: []
        )

        // Expect compact folder row "Sources/Features/Winc", its 2 children, and root "README.md".
        #expect(expanded.count == 4)
        if case let .folder(_, _, name, _, depth, _, descendants) = expanded[0] {
            #expect(name == "Sources/Features/Winc")
            #expect(depth == 0)
            #expect(descendants.count == 2)
        } else {
            Issue.record("Expected compacted folder as first row")
        }

        let collapsed = WincFileTreeBuilder.flatten(
            items: items,
            keyPrefix: "unstaged:",
            collapsedKeys: ["unstaged:Sources/Features/Winc"]
        )

        // Collapsing the folder hides its 2 children, leaving folder + root README.md.
        #expect(collapsed.count == 2)
    }

    @Test
    @MainActor
    func worktreeDialogSanitizesBranchNameIntoFolderLeaf() {
        #expect(
            WincGitDialogs.worktreeLeafName(
                repoName: "agentic-tty",
                branchName: "",
                fallbackLeaf: "agentic-tty-wt"
            ) == "agentic-tty-wt"
        )
        #expect(
            WincGitDialogs.worktreeLeafName(
                repoName: "agentic-tty",
                branchName: "feature/worktree picker",
                fallbackLeaf: "agentic-tty-wt"
            ) == "agentic-tty-feature-worktree-picker"
        )
        #expect(
            WincGitDialogs.worktreeLeafName(
                repoName: "agentic-tty",
                branchName: "///...",
                fallbackLeaf: "agentic-tty-wt"
            ) == "agentic-tty-wt"
        )
    }

    @Test
    @MainActor
    func worktreeDialogResolvesPickedDirectoryForEmptyAndNonEmptyTargets() {
        let emptyTarget = WincGitDialogs.resolvePickedWorktreePath(
            selectedDirectoryPath: "/tmp/worktrees/my-empty-wt",
            isDirectoryEmpty: true,
            context: .init(
                currentPath: "/tmp/projects/agentic-tty-wt",
                branchName: "feature/ui",
                repoName: "agentic-tty",
                defaultLeafName: "agentic-tty-wt",
                didManuallyEditPath: false
            )
        )
        #expect(
            emptyTarget == WincGitDialogs.ResolvedPickedWorktreePath(
                path: "/tmp/worktrees/my-empty-wt",
                baseParentDirectory: nil,
                markPathCustomized: true
            )
        )

        let existing = Set(["/tmp/worktrees/agentic-tty-feature-ui"])
        let nonEmptyParent = WincGitDialogs.resolvePickedWorktreePath(
            selectedDirectoryPath: "/tmp/worktrees/",
            isDirectoryEmpty: false,
            context: .init(
                currentPath: "/tmp/projects/agentic-tty-wt",
                branchName: "feature/ui",
                repoName: "agentic-tty",
                defaultLeafName: "agentic-tty-wt",
                didManuallyEditPath: false
            ),
            fileExists: { existing.contains($0) }
        )
        #expect(
            nonEmptyParent == WincGitDialogs.ResolvedPickedWorktreePath(
                path: "/tmp/worktrees/agentic-tty-feature-ui-2",
                baseParentDirectory: "/tmp/worktrees",
                markPathCustomized: false
            )
        )

        let manualLeafParent = WincGitDialogs.resolvePickedWorktreePath(
            selectedDirectoryPath: "/tmp/other-root",
            isDirectoryEmpty: false,
            context: .init(
                currentPath: "/tmp/projects/custom-sandbox",
                branchName: "feature/ui",
                repoName: "agentic-tty",
                defaultLeafName: "agentic-tty-wt",
                didManuallyEditPath: true
            ),
            fileExists: { _ in false }
        )
        #expect(
            manualLeafParent == WincGitDialogs.ResolvedPickedWorktreePath(
                path: "/tmp/other-root/custom-sandbox",
                baseParentDirectory: "/tmp/other-root",
                markPathCustomized: true
            )
        )
    }

    @Test
    @MainActor
    func worktreeDialogInitialBrowseDirectoryWalksUpToNearestExistingFolder() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let nonExistentChild = root.appendingPathComponent("nested/agentic-tty-wt").path
        let resolved = WincGitDialogs.initialBrowseDirectoryURL(
            for: nonExistentChild,
            fallbackParent: root.path
        )
        #expect(resolved.standardizedFileURL.path == root.standardizedFileURL.path)
    }
}
