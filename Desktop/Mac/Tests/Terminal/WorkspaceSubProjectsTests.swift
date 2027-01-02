import AppKit
import Foundation
import SQLite3
import Testing
@testable import Adeck

@Suite
struct WorkspaceSubProjectsTests {
    @Test
    func loadReturnsSingleProjectWhenConfigIsAbsent() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let config = WorkspaceProjectConfig.load(for: root)

        #expect(!config.hasConfigFile)
        #expect(!config.isMultiProject)
        #expect(config.subProjects.isEmpty)
        #expect(config.allProjects.count == 1)
        #expect(config.primaryProject.isPrimary)
        #expect(config.primaryProject.exists)
    }

    @Test
    func parseSupportsRelativeAbsoluteTildeAliasesCommentsAndDeduplication() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let workspace = base.appendingPathComponent("workspace", isDirectory: true)
        let nested = workspace.appendingPathComponent("services/api", isDirectory: true)
        let sibling = base.appendingPathComponent("shared lib", isDirectory: true)
        let fakeHome = base.appendingPathComponent("home", isDirectory: true)
        let homeProject = fakeHome.appendingPathComponent("Projects/mobile", isDirectory: true)

        for dir in [workspace, nested, sibling, homeProject] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let conf = """
        # Comment line
        // Another comment

        .
        ./services/api
        API Dup = services/api
        "../shared lib"
        Mobile App = ~/Projects/mobile
        path = \(nested.path)
        missing_dir
        """

        let projects = WorkspaceProjectConfig.parse(
            conf,
            relativeTo: workspace,
            homeDirectory: fakeHome
        )

        #expect(projects.count == 4)

        #expect(projects[0].name == "api")
        #expect(projects[0].url == nested.standardizedFileURL)
        #expect(projects[0].exists)
        #expect(projects[0].relativeDisplayPath(from: workspace) == "services/api")

        #expect(projects[1].name == "shared lib")
        #expect(projects[1].url == sibling.standardizedFileURL)
        #expect(projects[1].exists)

        #expect(projects[2].name == "Mobile App")
        #expect(projects[2].url == homeProject.standardizedFileURL)
        #expect(projects[2].exists)

        #expect(projects[3].name == "missing_dir")
        #expect(!projects[3].exists)
    }

    @Test
    func scanWorkspaceGroupsChangesAcrossSeparateGitRepositories() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let workspace = base.appendingPathComponent("workspace", isDirectory: true)
        let repoA = workspace.appendingPathComponent("repo-a", isDirectory: true)
        let repoB = base.appendingPathComponent("repo-b", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)

        try runGit(["init", "--quiet"], in: repoA)
        try runGit(["init", "--quiet"], in: repoB)
        try "hello from A\n".write(
            to: repoA.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        try "hello from B\n".write(
            to: repoB.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )

        try writeSubProjectsConfig(
            in: workspace,
            contents: """
            repo-a
            ../repo-b
            """
        )

        let scan = ChangesSidebarModel.scanWorkspace(cwd: workspace.path)
        #expect(scan.isMultiProject)
        #expect(scan.projects.count == 3)
        #expect(scan.totalChangedFiles == 2)

        // Primary workspace directory is not a git repo.
        #expect(scan.projects[0].project.isPrimary)
        #expect(!scan.projects[0].isRepo)
        #expect(scan.projects[0].files.isEmpty)

        // Sub-projects each have their own independent repo scan.
        #expect(scan.projects[1].project.name == "repo-a")
        #expect(scan.projects[1].isRepo)
        #expect(scan.projects[1].files == [GitChangedFile(path: "README.md", status: "??")])

        #expect(scan.projects[2].project.name == "repo-b")
        #expect(scan.projects[2].isRepo)
        #expect(scan.projects[2].files == [GitChangedFile(path: "README.md", status: "??")])

        // DiffReview entries preserve distinct IDs & per-project diff roots even for same filenames.
        let entries = ChangesSidebarModel.diffReviewEntries(from: scan.projects)
        #expect(entries.count == 2)
        #expect(entries[0].id != entries[1].id)
        #expect(entries[0].group?.title == "repo-a")
        #expect(entries[1].group?.title == "repo-b")

        let sections = try #require(DiffReviewEntryGrouping.sections(from: entries))
        #expect(sections.count == 2)
        #expect(sections[0].title == "repo-a")
        #expect(sections[1].title == "repo-b")

        let patchA = ChangesSidebarModel.diff(
            cwd: try #require(entries[0].sourceLocation?.diffRoot),
            path: try #require(entries[0].sourceLocation?.repoRelativePath),
            status: entries[0].status
        )
        let patchB = ChangesSidebarModel.diff(
            cwd: try #require(entries[1].sourceLocation?.diffRoot),
            path: try #require(entries[1].sourceLocation?.repoRelativePath),
            status: entries[1].status
        )
        #expect(patchA.contains("hello from A"))
        #expect(patchB.contains("hello from B"))
    }

    @Test
    func scanWorkspacePartitionsMonorepoSubProjectsWithoutDuplication() throws {
        let workspace = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let appDir = workspace.appendingPathComponent("App", isDirectory: true)
        let serverDir = workspace.appendingPathComponent("Server", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: serverDir, withIntermediateDirectories: true)

        try runGit(["init", "--quiet"], in: workspace)
        try "root change\n".write(
            to: workspace.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        try "app change\n".write(
            to: appDir.appendingPathComponent("Main.swift"),
            atomically: true,
            encoding: .utf8
        )
        try "server change\n".write(
            to: serverDir.appendingPathComponent("app.py"),
            atomically: true,
            encoding: .utf8
        )

        try writeSubProjectsConfig(
            in: workspace,
            contents: """
            App
            Server
            """
        )

        let scan = ChangesSidebarModel.scanWorkspace(cwd: workspace.path)
        #expect(scan.isMultiProject)
        #expect(scan.projects.count == 3)

        // Primary owns root-level files (and .adeck/sub_projects.conf) without duplicating App/ or Server/.
        #expect(scan.projects[0].files.contains { $0.repoRelativePath == "README.md" })
        #expect(!scan.projects[0].files.contains { $0.repoRelativePath.hasPrefix("App/") })
        #expect(!scan.projects[0].files.contains { $0.repoRelativePath.hasPrefix("Server/") })

        // App sub-project gets display path stripped of `App/` while preserving `repoRelativePath`.
        #expect(scan.projects[1].files == [
            GitChangedFile(path: "Main.swift", status: "??", repoRelativePath: "App/Main.swift")
        ])

        // Server sub-project gets display path stripped of `Server/`.
        #expect(scan.projects[2].files == [
            GitChangedFile(path: "app.py", status: "??", repoRelativePath: "Server/app.py")
        ])

        let entries = ChangesSidebarModel.diffReviewEntries(from: scan.projects)
        let appEntry = try #require(entries.first { $0.group?.title == "App" })
        let patch = ChangesSidebarModel.diff(
            cwd: try #require(appEntry.sourceLocation?.diffRoot),
            path: try #require(appEntry.sourceLocation?.repoRelativePath),
            status: appEntry.status
        )
        #expect(patch.contains("app change"))
    }

    @MainActor
    @Test
    func fileTreeLoadsGroupsAndSearchesAcrossSubProjects() async throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let workspace = base.appendingPathComponent("workspace", isDirectory: true)
        let nested = workspace.appendingPathComponent("sub-nested", isDirectory: true)
        let sibling = base.appendingPathComponent("sub-sibling", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)

        try "root".write(
            to: workspace.appendingPathComponent("root-target.txt"),
            atomically: true,
            encoding: .utf8
        )
        try "nested".write(
            to: nested.appendingPathComponent("nested-target.txt"),
            atomically: true,
            encoding: .utf8
        )
        try "sibling".write(
            to: sibling.appendingPathComponent("sibling-target.txt"),
            atomically: true,
            encoding: .utf8
        )

        try writeSubProjectsConfig(
            in: workspace,
            contents: """
            sub-nested
            ../sub-sibling
            """
        )

        let model = FileTreeSidebarModel()
        model.setRoot(workspace)
        model.setActive(true)
        defer { model.setActive(false) }

        try await waitUntil {
            model.isMultiProject
                && model.projectGroups.count == 3
                && model.projectGroups.allSatisfy { !$0.isLoading && !$0.children.isEmpty }
        }

        #expect(model.projectGroups[0].project.isPrimary)
        #expect(model.projectGroups[1].project.name == "sub-nested")
        #expect(model.projectGroups[2].project.name == "sub-sibling")
        #expect(model.projectGroups[2].children.contains { $0.name == "sibling-target.txt" })

        // Scoped node IDs keep primary and nested sub-project selections independent.
        let primaryFile = try #require(model.projectGroups[0].children.first { $0.name == "root-target.txt" })
        let siblingFile = try #require(model.projectGroups[2].children.first { $0.name == "sibling-target.txt" })
        #expect(primaryFile.id.hasPrefix("primary::"))
        #expect(siblingFile.id.hasPrefix("sub:"))

        // Relative path calculation respects the sub-project's root.
        #expect(
            model.relativePath(for: siblingFile.url, relativeTo: model.projectGroups[2].project.url)
                == "sibling-target.txt"
        )
    }

    @MainActor
    @Test
    func agentHistoryModelLoadsSubProjectsForCurrentDirectory() async throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let workspace = base.appendingPathComponent("workspace", isDirectory: true)
        let subA = base.appendingPathComponent("alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subA, withIntermediateDirectories: true)
        try writeSubProjectsConfig(in: workspace, contents: "../alpha\n")

        let model = AgentHistorySidebarModel()
        model.setDirectory(workspace)

        try await waitUntil { model.subProjects.count == 1 }
        #expect(model.subProjects[0].name == "alpha")
        #expect(model.subProjects[0].url == subA.standardizedFileURL)
        #expect(model.subProjects[0].exists)
    }

    @Test
    func leftRailGroupingFoldsNestedAndSiblingSubProjectsIntoParentGroup() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let workspace = base.appendingPathComponent("workspace", isDirectory: true)
        let appSub = workspace.appendingPathComponent("App", isDirectory: true)
        let appNested = appSub.appendingPathComponent("macos", isDirectory: true)
        let unlistedChild = workspace.appendingPathComponent("Docs", isDirectory: true)
        let siblingSub = base.appendingPathComponent("shared-lib", isDirectory: true)
        let unrelated = base.appendingPathComponent("other", isDirectory: true)

        for dir in [workspace, appNested, unlistedChild, siblingSub, unrelated] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        try writeSubProjectsConfig(
            in: workspace,
            contents: """
            App
            Shared = ../shared-lib
            """
        )

        let paths = [
            siblingSub.path,
            unrelated.path,
            workspace.path,
            appNested.path,
            unlistedChild.path,
        ]
        let assignments = WorkspaceSubProjectGrouping.resolveAssignments(
            for: paths,
            configLoader: { WorkspaceProjectConfig.load(for: $0) }
        )

        let expectedParent = WorkspaceProject.trimmedPath(for: workspace)
        #expect(assignments[0].groupPath == expectedParent)
        #expect(assignments[0].subProject?.name == "Shared")

        #expect(assignments[1].groupPath == WorkspaceProject.trimmedPath(for: unrelated))
        #expect(assignments[1].subProject == nil)

        #expect(assignments[2].groupPath == expectedParent)
        #expect(assignments[2].subProject == nil)

        #expect(assignments[3].groupPath == expectedParent)
        #expect(assignments[3].subProject?.name == "App")

        #expect(assignments[4].groupPath == WorkspaceProject.trimmedPath(for: unlistedChild))
        #expect(assignments[4].subProject == nil)
    }

    @MainActor
    @Test
    func visualOrderGroupsSubProjectTabsWithParentGroup() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let workspace = base.appendingPathComponent("workspace", isDirectory: true)
        let appSub = workspace.appendingPathComponent("App", isDirectory: true)
        let serverSub = workspace.appendingPathComponent("Server", isDirectory: true)
        let unrelated = base.appendingPathComponent("other", isDirectory: true)
        for dir in [workspace, appSub, serverSub, unrelated] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try writeSubProjectsConfig(
            in: workspace,
            contents: """
            App
            Server
            """
        )
        WorkspaceProjectConfigCache.shared.invalidateAll()

        let parentTab1 = makeRailTab(path: workspace.path)
        let appTab1 = makeRailTab(path: appSub.path)
        let otherTab = makeRailTab(path: unrelated.path)
        let serverTab = makeRailTab(path: serverSub.path)
        let parentTab2 = makeRailTab(path: workspace.path)
        let appTab2 = makeRailTab(path: appSub.path)

        let visual = WindowTabsModel.visualOrder(
            for: [parentTab1, appTab1, otherTab, serverTab, parentTab2, appTab2],
            autoGroup: true
        )
        #expect(
            visual.map(\.id) == [
                parentTab1.id,
                parentTab2.id,
                appTab1.id,
                appTab2.id,
                serverTab.id,
                otherTab.id,
            ]
        )

        // Collapsing only the App sub-project hides App's tabs while keeping
        // the parent workspace's direct tabs and sibling Server sub-project.
        let parentPath = WorkspaceProject.trimmedPath(for: workspace)
        let appSubPath = WorkspaceProject.trimmedPath(for: appSub)
        let appSubID = VerticalTabRail.subGroupID(host: nil, parentPath: parentPath, subPath: appSubPath)
        let parentGroupID = VerticalTabRail.groupID(host: nil, path: parentPath)
        let allTabs = [parentTab1, appTab1, otherTab, serverTab, parentTab2, appTab2]

        let withoutAppSub = WindowTabsModel.visualOrder(
            for: allTabs,
            autoGroup: true,
            excludingCollapsedGroupIDs: [appSubID]
        )
        #expect(withoutAppSub.map(\.id) == [parentTab1.id, parentTab2.id, serverTab.id, otherTab.id])
        #expect(WindowTabsModel.shortcutIndex(for: appTab1, in: allTabs, autoGroup: true, excludingCollapsedGroupIDs: [appSubID]) == nil)
        #expect(WindowTabsModel.shortcutIndex(for: serverTab, in: allTabs, autoGroup: true, excludingCollapsedGroupIDs: [appSubID]) == 3)
        #expect(WindowTabsModel.shortcutIndex(for: otherTab, in: allTabs, autoGroup: true, excludingCollapsedGroupIDs: [appSubID]) == 4)

        // Collapsing the parent workspace hides BOTH its direct tabs AND all
        // nested sub-projects even when the sub-projects are not individually collapsed.
        let withoutParent = WindowTabsModel.visualOrder(
            for: allTabs,
            autoGroup: true,
            excludingCollapsedGroupIDs: [parentGroupID]
        )
        #expect(withoutParent.map(\.id) == [otherTab.id])
        #expect(WindowTabsModel.shortcutIndex(for: otherTab, in: allTabs, autoGroup: true, excludingCollapsedGroupIDs: [parentGroupID]) == 1)
    }

    @MainActor
    private func makeRailTab(path: String) -> WindowTabsModel.Tab {
        let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return WindowTabsModel.Tab(
            id: ObjectIdentifier(window),
            title: "Terminal",
            surfaceTitles: [],
            isSelected: false,
            hasBell: false,
            hasAgentAttention: false,
            tabColor: .none,
            window: window,
            pwd: path
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-subprojects-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeSubProjectsConfig(in workspace: URL, contents: String) throws {
        let configDir = workspace.appendingPathComponent(".adeck", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try contents.write(
            to: configDir.appendingPathComponent("sub_projects.conf"),
            atomically: true,
            encoding: .utf8
        )
    }

    private func runGit(_ arguments: [String], in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @MainActor
    private func waitUntil(
        sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(condition(), sourceLocation: sourceLocation)
    }

    @Test
    func agentHistorySelectionStateSupportsRangeSelectAllInvertGroupAndPrune() {
        let ordered = ["s1", "s2", "s3", "s4", "s5"]
        var state = AgentHistorySelectionState()

        state.beginSelection(selecting: "s2")
        #expect(state.isActive)
        #expect(state.selectedIDs == ["s2"])

        // Shift-click forward range select.
        state.toggle("s4", orderedIDs: ordered, extendRange: true)
        #expect(state.selectedIDs == ["s2", "s3", "s4"])

        // Single toggle deselects an item and updates anchor.
        state.toggle("s3", orderedIDs: ordered, extendRange: false)
        #expect(state.selectedIDs == ["s2", "s4"])

        // Invert selection flips visible items.
        state.invertSelection(visibleIDs: ordered)
        #expect(state.selectedIDs == ["s1", "s3", "s5"])

        // Select All selects every visible item; calling again clears them.
        state.toggleSelectAll(visibleIDs: ordered)
        #expect(state.allSelected(in: ordered))
        #expect(state.selectedCount(in: ordered) == 5)
        state.toggleSelectAll(visibleIDs: ordered)
        #expect(state.selectedIDs.isEmpty)

        // Day-group toggle selects then deselects a subset.
        state.toggleGroup(groupIDs: ["s1", "s2"])
        #expect(state.selectedIDs == ["s1", "s2"])
        state.toggleGroup(groupIDs: ["s1", "s2"])
        #expect(state.selectedIDs.isEmpty)

        // Prune drops removed sessions.
        state.beginSelection(selecting: "s1")
        state.toggle("s5", orderedIDs: ordered, extendRange: false)
        state.prune(keeping: ["s1", "s2"])
        #expect(state.selectedIDs == ["s1"])

        state.exit()
        #expect(!state.isActive)
        #expect(state.selectedIDs.isEmpty)
        #expect(state.anchorID == nil)
    }

    @Test
    func agentHistoryBatchBarLayoutAdaptsWidthAndOverflowsIntoMoreMenu() {
        let allActions = AgentHistoryBatchAction.allCases

        // Ultra-narrow sidebar (~200pt outer -> 184pt inner): compact icon buttons, no clipping.
        let ultraNarrow = AgentHistoryBatchBarLayout.resolve(availableWidth: 184)
        #expect(!ultraNarrow.showsSelectAllTitle)
        #expect(ultraNarrow.usesCompactIconButtons)
        #expect(ultraNarrow.inlineActions == [.delete])
        #expect(ultraNarrow.inlineActions + ultraNarrow.overflowActions == allActions)

        // Default 280pt sidebar (264pt inner): Select All title + Delete inline, rest in "..."
        let defaultSidebar = AgentHistoryBatchBarLayout.resolve(availableWidth: 264)
        #expect(defaultSidebar.showsSelectAllTitle)
        #expect(!defaultSidebar.usesCompactIconButtons)
        #expect(defaultSidebar.inlineActions == [.delete])
        #expect(defaultSidebar.overflowActions.contains(.exportMarkdown))
        #expect(defaultSidebar.overflowActions.contains(.copySessionIDs))
        #expect(defaultSidebar.inlineActions + defaultSidebar.overflowActions == allActions)

        // Medium sidebar promotes Export inline while keeping remaining in "...".
        let mediumSidebar = AgentHistoryBatchBarLayout.resolve(availableWidth: 340)
        #expect(mediumSidebar.inlineActions.contains(.delete))
        #expect(mediumSidebar.inlineActions.contains(.exportMarkdown))
        #expect(mediumSidebar.inlineActions.count > defaultSidebar.inlineActions.count)
        #expect(mediumSidebar.inlineActions + mediumSidebar.overflowActions == allActions)

        // Wide window fits all actions inline with no overflow menu needed.
        let wideWindow = AgentHistoryBatchBarLayout.resolve(availableWidth: 760)
        #expect(wideWindow.inlineActions == allActions)
        #expect(wideWindow.overflowActions.isEmpty)
    }

    @Test
    func agentHistoryBatchOperationsProtectSharedDBAndFormatMarkdown() {
        let regular = AgentSessionRecord(
            id: "sess-1",
            source: AgentSessionRecord.source(forSessionSource: "claude"),
            title: "Fix build issue",
            transcriptPath: "/tmp/sess-1.jsonl",
            lastModified: Date(timeIntervalSince1970: 1_700_000_000),
            isRunning: false
        )
        let opencodeSynthetic = AgentSessionRecord(
            id: "sess-2",
            source: AgentSessionRecord.source(forSessionSource: "opencode"),
            title: "OpenCode thread",
            transcriptPath: "/tmp/opencode.db#sess-2",
            lastModified: Date(timeIntervalSince1970: 1_700_000_100),
            isRunning: false
        )
        let emptyPath = AgentSessionRecord(
            id: "sess-3",
            source: AgentSessionRecord.source(forSessionSource: "cursor"),
            title: "No path",
            transcriptPath: "",
            lastModified: Date(timeIntervalSince1970: 1_700_000_200),
            isRunning: false
        )

        #expect(
            AgentHistoryBatchOperations.deletablePaths(for: [regular, opencodeSynthetic, emptyPath])
                == ["/tmp/sess-1.jsonl"]
        )

        let exportDate = Date(timeIntervalSince1970: 1_700_000_500)
        // Single-session export uses a clean single-document Markdown header and sanitized filename.
        let singleMarkdown = AgentHistoryBatchOperations.formatMarkdown(
            for: [regular],
            conversations: [
                "sess-1": [
                    ConversationMessage(isUser: true, text: "Why is CI failing?"),
                    ConversationMessage(isUser: false, text: "Missing dependency in lockfile."),
                ]
            ],
            exportedAt: exportDate
        )
        #expect(singleMarkdown.hasPrefix("# Fix build issue\n"))
        #expect(!singleMarkdown.contains("# Agent Sessions Export"))
        #expect(singleMarkdown.contains("`sess-1`"))
        #expect(singleMarkdown.contains("### User"))
        #expect(singleMarkdown.contains("Why is CI failing?"))
        #expect(singleMarkdown.contains("### Assistant"))
        #expect(singleMarkdown.contains("Missing dependency in lockfile."))

        let slashTitleRecord = AgentSessionRecord(
            id: "sess-slash",
            source: AgentSessionRecord.source(forSessionSource: "claude"),
            title: "Fix: a/b\\c? *build*",
            transcriptPath: "/tmp/sess-slash.jsonl",
            lastModified: exportDate,
            isRunning: false
        )
        let singleFilename = AgentHistoryBatchOperations.suggestedExportFilename(
            for: [slashTitleRecord],
            exportedAt: exportDate
        )
        #expect(singleFilename.hasPrefix("Fix a b c build-"))
        #expect(singleFilename.hasSuffix(".md"))
        #expect(!singleFilename.contains("/"))
        #expect(!singleFilename.contains(":"))

        // Multi-session export uses the batch wrapper and aggregate filename.
        let batchMarkdown = AgentHistoryBatchOperations.formatMarkdown(
            for: [regular, opencodeSynthetic],
            conversations: [
                "sess-1": [
                    ConversationMessage(isUser: true, text: "Why is CI failing?"),
                ],
                "sess-2": [
                    ConversationMessage(isUser: false, text: "All green."),
                ],
            ],
            exportedAt: exportDate
        )
        #expect(batchMarkdown.contains("# Agent Sessions Export"))
        #expect(batchMarkdown.contains("## 1. Fix build issue"))
        #expect(batchMarkdown.contains("## 2. OpenCode thread"))

        let batchFilename = AgentHistoryBatchOperations.suggestedExportFilename(
            for: [regular, opencodeSynthetic],
            exportedAt: exportDate
        )
        #expect(batchFilename.hasPrefix("agent-sessions-"))
        #expect(batchFilename.hasSuffix(".md"))
    }

    @Test
    @MainActor
    func agentHistoryBatchResumableItemsExcludeActiveAndSyntheticSessions() {
        let inactive = AgentSessionRecord(
            id: "sess-inactive",
            source: AgentSessionRecord.source(forSessionSource: "claude"),
            title: "Old session",
            transcriptPath: "/tmp/old.jsonl",
            lastModified: Date(),
            isRunning: false
        )
        let active = AgentSessionRecord(
            id: "sess-active",
            source: AgentSessionRecord.source(forSessionSource: "claude"),
            title: "Live session",
            transcriptPath: "/tmp/live.jsonl",
            lastModified: Date(),
            isRunning: true
        )
        let synthetic = AgentSessionRecord.pendingLiveSurface(
            source: AgentSessionRecord.source(forSessionSource: "claude"),
            surfaceID: "surf-1"
        )

        let filtered = AgentHistoryBatchOperations.resumableItems(
            [
                (record: inactive, workingDirectory: "/tmp"),
                (record: active, workingDirectory: "/tmp"),
                (record: synthetic, workingDirectory: "/tmp"),
            ],
            excludingActive: true,
            isActive: { $0.id == "sess-active" }
        )
        #expect(filtered.map(\.record.id) == ["sess-inactive"])
    }

    @Test
    func editorCatalogResolvesBundleIDsFallbacksAndDeduplicates() {
        let fakeHome = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        let cursorURL = URL(fileURLWithPath: "/Applications/Cursor.app", isDirectory: true)
        let vscodeURL = URL(fileURLWithPath: "/Applications/Visual Studio Code.app", isDirectory: true)
        let userZedURL = URL(fileURLWithPath: "/Users/tester/Applications/Zed.app", isDirectory: true)

        let descriptors = [
            WorkspaceEditorCatalog.Descriptor(
                id: "cursor",
                displayName: "Cursor",
                bundleIdentifiers: ["com.todesktop.230313mzl4w4u92"],
                applicationNames: ["Cursor"]
            ),
            WorkspaceEditorCatalog.Descriptor(
                id: "cursor-dup",
                displayName: "Cursor Duplicate",
                bundleIdentifiers: ["com.todesktop.230313mzl4w4u92"],
                applicationNames: ["Cursor"]
            ),
            WorkspaceEditorCatalog.Descriptor(
                id: "vscode",
                displayName: "Visual Studio Code",
                bundleIdentifiers: ["com.microsoft.VSCode"],
                applicationNames: ["Visual Studio Code"]
            ),
            WorkspaceEditorCatalog.Descriptor(
                id: "zed",
                displayName: "Zed",
                bundleIdentifiers: ["dev.zed.Zed"],
                applicationNames: ["Zed"]
            ),
            WorkspaceEditorCatalog.Descriptor(
                id: "missing",
                displayName: "Missing Editor",
                bundleIdentifiers: ["com.example.missing"],
                applicationNames: ["Missing Editor"]
            ),
        ]

        let existingPaths: Set<String> = [
            vscodeURL.path,
            userZedURL.path,
        ]

        let resolved = WorkspaceEditorCatalog.resolveInstalledEditors(
            descriptors: descriptors,
            bundleURLResolver: { bundleID in
                bundleID == "com.todesktop.230313mzl4w4u92" ? cursorURL : nil
            },
            fileExists: { existingPaths.contains($0) },
            homeDirectory: fakeHome
        )

        #expect(resolved.map(\.id) == ["cursor", "vscode", "zed"])
        #expect(resolved[0].appURL == cursorURL)
        #expect(resolved[1].appURL == vscodeURL)
        #expect(resolved[2].appURL == userZedURL)
    }

    @Test
    func launchableAgentsSelectFirstInstalledBinaryName() {
        let installedPaths: Set<String> = [
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/traecli",
        ]

        let agents = WorkspaceProjectActions.resolveLaunchableAgents(
            from: [ALAgentCatalog.claude, ALAgentCatalog.codex, ALAgentCatalog.traeCli],
            executableResolver: { installedPaths.contains($0) }
        )

        #expect(agents.count == 2)
        #expect(agents[0].id == ALAgentCatalog.claude.id)
        #expect(agents[0].command == "claude")
        #expect(agents[1].id == ALAgentCatalog.traeCli.id)
        #expect(agents[1].command == "traecli")
    }

    @Test
    func gitRepositoryRootAndGitLogRepositoriesHandleNestedAndMultiRepoWorkspaces() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let parent = base.appendingPathComponent("monorepo", isDirectory: true)
        let nestedSub = parent.appendingPathComponent("packages/web", isDirectory: true)
        let independentSub = base.appendingPathComponent("mobile", isDirectory: true)
        let plainDir = base.appendingPathComponent("plain", isDirectory: true)

        for dir in [nestedSub, independentSub, plainDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(
            at: parent.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )
        // Simulate a worktree/submodule `.git` pointer file.
        try "gitdir: ../.git/worktrees/mobile\n".write(
            to: independentSub.appendingPathComponent(".git"),
            atomically: true,
            encoding: .utf8
        )

        #expect(WorkspaceProjectActions.gitRepositoryRoot(for: nestedSub) == parent.standardizedFileURL)
        #expect(WorkspaceProjectActions.gitRepositoryRoot(for: independentSub) == independentSub.standardizedFileURL)
        #expect(WorkspaceProjectActions.gitRepositoryRoot(for: plainDir) == nil)

        let parentProject = WorkspaceProject(
            id: "primary",
            name: "monorepo",
            url: parent.standardizedFileURL,
            configuredPath: nil,
            isPrimary: true,
            exists: true
        )
        let nestedProject = WorkspaceProject(
            id: "sub:web",
            name: "web",
            url: nestedSub.standardizedFileURL,
            configuredPath: "packages/web",
            isPrimary: false,
            exists: true
        )
        let mobileProject = WorkspaceProject(
            id: "sub:mobile",
            name: "mobile",
            url: independentSub.standardizedFileURL,
            configuredPath: "../mobile",
            isPrimary: false,
            exists: true
        )

        let resolved = WorkspaceProjectActions.gitLogRepositories(
            activeURL: nestedSub,
            activeName: "web",
            additionalProjects: [parentProject, nestedProject, mobileProject]
        )

        #expect(resolved != nil)
        #expect(resolved?.active.path == WorkspaceProject.trimmedPath(for: parent))
        #expect(resolved?.all.map(\.path) == [
            WorkspaceProject.trimmedPath(for: parent),
            WorkspaceProject.trimmedPath(for: independentSub),
        ])
    }

    @Test
    func renameSubProjectRewritesAliasPreservesCommentsAndRestoresFolderName() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let workspace = base.appendingPathComponent("workspace", isDirectory: true)
        let apiDir = workspace.appendingPathComponent("services/api", isDirectory: true)
        let spacedDir = base.appendingPathComponent("shared lib", isDirectory: true)
        let iosDir = base.appendingPathComponent("ios_client", isDirectory: true)

        for dir in [workspace, apiDir, spacedDir, iosDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let initial = """
        # Workspace sub-projects
        ./services/api
        API Dup = services/api
        "../shared lib"
        iOS = ../ios_client
        """
        try writeSubProjectsConfig(in: workspace, contents: initial)
        WorkspaceProjectConfigCache.shared.invalidateAll()

        let loaded = WorkspaceProjectConfig.load(for: workspace)
        #expect(loaded.subProjects.map(\.name) == ["api", "shared lib", "iOS"])

        // Rename bare path entry -> adds explicit alias without touching duplicate or comments.
        let apiProject = loaded.subProjects[0]
        try WorkspaceProjectConfig.renameSubProject(
            apiProject,
            to: "Backend API",
            in: workspace
        ).get()

        let afterAPI = WorkspaceProjectConfig.load(for: workspace)
        #expect(afterAPI.subProjects.map(\.name) == ["Backend API", "shared lib", "iOS"])
        #expect(FileManager.default.fileExists(atPath: apiDir.path))

        // Rename spaced quoted path entry -> quotes preserved, spaces intact.
        let spacedProject = afterAPI.subProjects[1]
        try WorkspaceProjectConfig.renameSubProject(
            spacedProject,
            to: "Shared Library",
            in: workspace
        ).get()

        let afterSpaced = WorkspaceProjectConfig.load(for: workspace)
        #expect(afterSpaced.subProjects.map(\.name) == ["Backend API", "Shared Library", "iOS"])

        // Clear explicit alias with blank string -> restores directory name.
        let iosProject = afterSpaced.subProjects[2]
        try WorkspaceProjectConfig.renameSubProject(
            iosProject,
            to: "   ",
            in: workspace
        ).get()

        let afterClear = WorkspaceProjectConfig.load(for: workspace)
        #expect(afterClear.subProjects.map(\.name) == ["Backend API", "Shared Library", "ios_client"])

        // Verify comments and unrelated duplicate line were preserved intact.
        let finalContents = try String(
            contentsOf: WorkspaceProjectConfig.configFileURL(for: workspace),
            encoding: .utf8
        )
        #expect(finalContents.contains("# Workspace sub-projects"))
        #expect(finalContents.contains("Backend API = ./services/api"))
        #expect(finalContents.contains("API Dup = services/api"))
        #expect(finalContents.contains("Shared Library = \"../shared lib\""))
        #expect(finalContents.contains("\n../ios_client"))
    }

    @Test
    func renameSubProjectValidationRejectsInvalidCharactersAndReservedKeys() {
        #expect(WorkspaceProjectConfig.validateSubProjectAlias("") == .success(nil))
        #expect(WorkspaceProjectConfig.validateSubProjectAlias("  \n\t ") == .success(nil))
        #expect(WorkspaceProjectConfig.validateSubProjectAlias("  Android\nApp  ") == .success("Android App"))
        #expect(WorkspaceProjectConfig.validateSubProjectAlias("foo/bar") == .failure(.containsSlash))
        #expect(WorkspaceProjectConfig.validateSubProjectAlias("a=b") == .failure(.containsEquals))
        #expect(WorkspaceProjectConfig.validateSubProjectAlias("#comment") == .failure(.invalidPrefix))
        #expect(WorkspaceProjectConfig.validateSubProjectAlias("//comment") == .failure(.invalidPrefix))
        #expect(WorkspaceProjectConfig.validateSubProjectAlias("\"quoted\"") == .failure(.invalidPrefix))
        #expect(WorkspaceProjectConfig.validateSubProjectAlias("path") == .failure(.reservedName))
        #expect(WorkspaceProjectConfig.validateSubProjectAlias("Project") == .failure(.reservedName))
    }

    @Test
    @MainActor
    func appKitProjectMenuIncludesRenameOnlyForSubProjects() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let subDir = base.appendingPathComponent("android", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let renameTitle = String(localized: "Rename...")
        let addTitle = String(localized: "Add Sub Project...")
        let removeTitle = String(localized: "Remove Sub Project")

        let primaryMenu = NSMenu()
        WorkspaceProjectAppKitMenuBuilder.appendProjectItems(
            to: primaryMenu,
            target: WorkspaceProjectMenuTarget(
                url: base,
                displayName: "workspace",
                subProjectAdd: WorkspaceSubProjectAddContext(workspaceRootURL: base)
            )
        )
        #expect(primaryMenu.items.contains { $0.title == addTitle })
        #expect(!primaryMenu.items.contains { $0.title == renameTitle })
        #expect(!primaryMenu.items.contains { $0.title == removeTitle })

        let subProject = WorkspaceProject(
            id: "sub:\(subDir.path)",
            name: "Android",
            url: subDir,
            configuredPath: "android",
            isPrimary: false,
            exists: true
        )
        let subMenu = NSMenu()
        WorkspaceProjectAppKitMenuBuilder.appendProjectItems(
            to: subMenu,
            target: WorkspaceProjectMenuTarget(
                project: subProject,
                subProjectRename: WorkspaceSubProjectRenameContext(
                    project: subProject,
                    workspaceRootURL: base
                ),
                subProjectRemove: WorkspaceSubProjectRemoveContext(
                    project: subProject,
                    workspaceRootURL: base
                )
            )
        )
        #expect(!subMenu.items.contains { $0.title == addTitle })
        #expect(subMenu.items.contains { $0.title == renameTitle })
        #expect(subMenu.items.contains { $0.title == removeTitle })
    }

    @Test
    func addAndRemoveSubProjectManageConfigFileSafelyWithoutDeletingDiskFolders() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let workspace = base.appendingPathComponent("workspace", isDirectory: true)
        let nestedIOS = workspace.appendingPathComponent("repos/iOS", isDirectory: true)
        let fakeHome = base.appendingPathComponent("home", isDirectory: true)
        let homeAndroid = fakeHome.appendingPathComponent("Projects/Android App", isDirectory: true)
        let siblingDir = base.appendingPathComponent("shared", isDirectory: true)

        for dir in [workspace, nestedIOS, homeAndroid, siblingDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // 1. Adding a nested absolute path creates `.adeck/sub_projects.conf` with a clean relative entry.
        let addedIOS = try WorkspaceProjectConfig.addSubProject(
            path: nestedIOS.path,
            alias: "iOS Client",
            in: workspace,
            homeDirectory: fakeHome,
            requireDirectoryExists: true
        ).get()
        #expect(addedIOS.name == "iOS Client")
        #expect(addedIOS.configuredPath == "repos/iOS")
        #expect(addedIOS.url == nestedIOS.standardizedFileURL)

        // 2. Adding a folder under home stores `~/...` and quotes spaces cleanly.
        let addedAndroid = try WorkspaceProjectConfig.addSubProject(
            path: homeAndroid.path,
            in: workspace,
            homeDirectory: fakeHome,
            requireDirectoryExists: true
        ).get()
        #expect(addedAndroid.name == "Android App")
        #expect(addedAndroid.configuredPath == "~/Projects/Android App")

        // 3. Adding an explicit relative path preserves it verbatim.
        let addedShared = try WorkspaceProjectConfig.addSubProject(
            path: "../shared",
            in: workspace,
            homeDirectory: fakeHome,
            requireDirectoryExists: true
        ).get()
        #expect(addedShared.configuredPath == "../shared")

        // 4. Rejects workspace root, duplicates, missing directories, and invalid aliases.
        #expect(
            WorkspaceProjectConfig.addSubProject(path: workspace.path, in: workspace, homeDirectory: fakeHome)
                == .failure(.primaryRootNotAllowed)
        )
        #expect(
            WorkspaceProjectConfig.addSubProject(path: "repos/iOS", in: workspace, homeDirectory: fakeHome)
                == .failure(.alreadyExists)
        )
        if case .failure(.directoryNotFound) = WorkspaceProjectConfig.addSubProject(
            path: "does-not-exist",
            in: workspace,
            homeDirectory: fakeHome,
            requireDirectoryExists: true
        ) {
            // Expected.
        } else {
            Issue.record("Expected directoryNotFound for missing path when requireDirectoryExists is true")
        }
        #expect(
            WorkspaceProjectConfig.addSubProject(
                path: "missing-ok",
                alias: "bad/alias",
                in: workspace,
                homeDirectory: fakeHome
            ) == .failure(.containsSlash)
        )

        // 5. Removing an entry unlinks it from `sub_projects.conf` while keeping comments,
        //    remaining entries, and the folder on disk untouched.
        let removed = try WorkspaceProjectConfig.removeSubProject(
            addedAndroid,
            in: workspace,
            homeDirectory: fakeHome
        ).get()
        #expect(removed.id == addedAndroid.id)
        #expect(FileManager.default.fileExists(atPath: homeAndroid.path))

        let reloaded = WorkspaceProjectConfig.load(for: workspace, homeDirectory: fakeHome)
        #expect(reloaded.subProjects.map(\.name) == ["iOS Client", "shared"])
        let rawConfig = try String(
            contentsOf: WorkspaceProjectConfig.configFileURL(for: workspace),
            encoding: .utf8
        )
        #expect(rawConfig.contains("# Adeck Sub Projects"))
        #expect(!rawConfig.contains("Android App"))

        // Removing again returns `.entryNotFound`.
        #expect(
            WorkspaceProjectConfig.removeSubProject(addedAndroid, in: workspace, homeDirectory: fakeHome)
                == .failure(.entryNotFound)
        )
    }

    @Test
    func resolveSubProjectMatchesByPathConfiguredPathNameAndFlagsAmbiguity() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let workspace = base.appendingPathComponent("ws", isDirectory: true)
        let appA = workspace.appendingPathComponent("team-a/app", isDirectory: true)
        let appB = workspace.appendingPathComponent("team-b/app", isDirectory: true)
        let ios = workspace.appendingPathComponent("ios", isDirectory: true)
        for dir in [workspace, appA, appB, ios] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        try writeSubProjectsConfig(
            in: workspace,
            contents: """
            team-a/app
            team-b/app
            iOS Client = ios
            """
        )
        let config = WorkspaceProjectConfig.load(for: workspace)

        #expect(try WorkspaceProjectConfig.resolveSubProject(matching: "ios client", in: config).get().url == ios.standardizedFileURL)
        #expect(try WorkspaceProjectConfig.resolveSubProject(matching: "team-a/app", in: config).get().url == appA.standardizedFileURL)
        #expect(try WorkspaceProjectConfig.resolveSubProject(matching: appB.path, in: config).get().url == appB.standardizedFileURL)
        #expect(WorkspaceProjectConfig.resolveSubProject(matching: "app", in: config) == .failure(.ambiguousTarget("app")))
        #expect(WorkspaceProjectConfig.resolveSubProject(matching: "unknown", in: config) == .failure(.entryNotFound))
    }

    @Test
    @MainActor
    func agentControlServerSubProjectCapabilitiesSupportFullCRUDLifecycle() async throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let workspace = base.appendingPathComponent("workspace", isDirectory: true)
        let iosDir = workspace.appendingPathComponent("repos/iOS", isDirectory: true)
        try FileManager.default.createDirectory(at: iosDir, withIntermediateDirectories: true)

        // 1. Initial list returns empty.
        let initialList = try await AgentControlServer.dispatch(
            name: "subproject_list",
            params: ["workspace": workspace.path]
        ).get()
        #expect(initialList["count"] as? Int == 0)
        #expect(initialList["has_config_file"] as? Bool == false)

        // 2. Add sub-project via IPC.
        let addedPayload = try await AgentControlServer.dispatch(
            name: "subproject_add",
            params: [
                "workspace": workspace.path,
                "path": "repos/iOS",
                "name": "iOS App",
            ]
        ).get()
        #expect(addedPayload["count"] as? Int == 1)
        let addedObj = try #require(addedPayload["added"] as? [String: Any])
        #expect(addedObj["name"] as? String == "iOS App")
        #expect(addedObj["configured_path"] as? String == "repos/iOS")
        #expect(addedObj["exists"] as? Bool == true)

        // 3. Rename sub-project via IPC by current alias.
        let renamedPayload = try await AgentControlServer.dispatch(
            name: "subproject_rename",
            params: [
                "workspace": workspace.path,
                "target": "iOS App",
                "name": "Mobile iOS",
            ]
        ).get()
        let renamedObj = try #require(renamedPayload["renamed"] as? [String: Any])
        #expect(renamedObj["name"] as? String == "Mobile iOS")

        // 4. Clear alias back to folder name.
        let clearedPayload = try await AgentControlServer.dispatch(
            name: "subproject_rename",
            params: [
                "workspace": workspace.path,
                "target": "Mobile iOS",
                "name": "",
            ]
        ).get()
        let clearedObj = try #require(clearedPayload["renamed"] as? [String: Any])
        #expect(clearedObj["name"] as? String == "iOS")

        // 5. Remove sub-project via IPC without deleting directory on disk.
        let removedPayload = try await AgentControlServer.dispatch(
            name: "subproject_remove",
            params: [
                "workspace": workspace.path,
                "target": "iOS",
            ]
        ).get()
        #expect(removedPayload["count"] as? Int == 0)
        let removedObj = try #require(removedPayload["removed"] as? [String: Any])
        #expect(removedObj["name"] as? String == "iOS")
        #expect(FileManager.default.fileExists(atPath: iosDir.path))
    }

    @Test
    @MainActor
    func agentSessionCustomTitleStorePersistsNormalizesAndRestoresDefaults() throws {
        let suiteName = "dev.adeck.tests.customTitles.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let claudeRecord = AgentSessionRecord(
            id: "66551751-aaaa-bbbb-cccc-000000000001",
            source: AgentSessionRecord.source(forSessionSource: "claude"),
            title: "66551751",
            transcriptPath: "/tmp/66551751.jsonl",
            lastModified: Date(timeIntervalSince1970: 1_700_000_000),
            isRunning: false,
            titleIsSummary: false
        )
        let cursorRecord = AgentSessionRecord(
            id: "66551751-aaaa-bbbb-cccc-000000000001",
            source: AgentSessionRecord.source(forSessionSource: "cursor"),
            title: "修复下：https://issues.example.com/1234",
            transcriptPath: "/tmp/cursor.jsonl",
            lastModified: Date(timeIntervalSince1970: 1_700_000_000),
            isRunning: false,
            titleIsSummary: false
        )
        let remoteEndpoint = RemoteWorkspaceEndpoint(
            surfaceId: "surf-1",
            hostKey: "devbox.example",
            displayHost: "devbox",
            sshTarget: "devbox.example",
            port: nil,
            controlSocketPath: nil,
            remotePath: "/workspace"
        )
        let remoteRecord = AgentSessionRecord(
            id: claudeRecord.id,
            source: claudeRecord.source,
            title: "Remote Prompt",
            transcriptPath: "/home/dev/.claude/projects/ws/sess.jsonl",
            lastModified: Date(timeIntervalSince1970: 1_700_000_000),
            isRunning: false,
            titleIsSummary: false,
            isRemote: true,
            remoteEndpoint: remoteEndpoint
        )

        let store = AgentSessionCustomTitleStore(defaults: defaults)
        store.setTitle("  终端滚动区\n排查  ", for: claudeRecord)
        store.setTitle("Issue 链接修复", for: cursorRecord)
        store.setTitle("远端排查会话", for: remoteRecord)

        // Separate keys across providers and local/remote hosts.
        #expect(store.title(for: claudeRecord) == "终端滚动区 排查")
        #expect(store.title(for: cursorRecord) == "Issue 链接修复")
        #expect(store.title(for: remoteRecord) == "远端排查会话")

        // Reloading from UserDefaults preserves all custom titles.
        let reloaded = AgentSessionCustomTitleStore(defaults: defaults)
        let appliedClaude = reloaded.applyingCustomTitle(to: claudeRecord)
        #expect(appliedClaude.title == "终端滚动区 排查")
        #expect(appliedClaude.titleIsSummary)
        #expect(appliedClaude.defaultTitle == "66551751")
        #expect(appliedClaude.defaultTitleIsSummary == false)

        // Re-renaming preserves the original default title metadata.
        reloaded.setTitle("终端滚动区重构", for: appliedClaude)
        let renamedAgain = reloaded.applyingCustomTitle(to: appliedClaude)
        #expect(renamedAgain.title == "终端滚动区重构")
        #expect(renamedAgain.defaultTitle == "66551751")
        #expect(renamedAgain.defaultTitleIsSummary == false)

        // Clearing with blank input restores original title and titleIsSummary flag.
        reloaded.setTitle("   ", for: renamedAgain)
        let restored = reloaded.applyingCustomTitle(to: renamedAgain)
        #expect(restored.title == "66551751")
        #expect(!restored.titleIsSummary)
        #expect(restored.defaultTitle == nil)
        #expect(restored.defaultTitleIsSummary == nil)

        // AgentSessionRunning.withResolvedRunning applies custom titles and preserves remote metadata.
        let resolvedRemote = AgentSessionRunning.withResolvedRunning(
            remoteRecord,
            customTitleStore: reloaded
        )
        #expect(resolvedRemote.title == "远端排查会话")
        #expect(resolvedRemote.titleIsSummary)
        #expect(resolvedRemote.isRemote)
        #expect(resolvedRemote.remoteEndpoint == remoteEndpoint)
    }

    @Test
    @MainActor
    func currentAgentResolverKeepsOriginalTitleWhenRecordedSessionHasCustomOverride() throws {
        let suiteName = "dev.adeck.tests.currentAgentRename.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AgentSessionCustomTitleStore(defaults: defaults)
        let source = AgentSessionRecord.source(forSessionSource: "claude")
        let baseRecorded = AgentSessionRecord(
            id: "sess-live-1",
            source: source,
            title: "Original summary",
            transcriptPath: "/tmp/sess-live-1.jsonl",
            lastModified: Date(timeIntervalSince1970: 1_700_000_000),
            isRunning: false,
            titleIsSummary: true
        )
        store.setTitle("Custom Live Title", for: baseRecorded)
        let renamedRecorded = store.applyingCustomTitle(to: baseRecorded)

        let live = AgentSessionRecord(
            id: "sess-live-1",
            source: source,
            title: "Latest prompt",
            transcriptPath: "/tmp/sess-live-1.jsonl",
            lastModified: Date(timeIntervalSince1970: 1_700_000_100),
            isRunning: true,
            titleIsSummary: false
        )

        let merged = try #require(CurrentAgentResolver.displayRecord(live: live, recorded: renamedRecorded))
        let projected = store.applyingCustomTitle(to: merged)
        #expect(projected.title == "Custom Live Title")
        #expect(projected.defaultTitle == "Original summary")

        store.setTitle("", for: projected)
        let restored = store.applyingCustomTitle(to: projected)
        #expect(restored.title == "Original summary")
        #expect(restored.titleIsSummary)
    }

    @Test
    @MainActor
    func stateDatabasePersistsSessionTitlesPreservesFutureMetadataAndMigratesUserDefaults() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("state.sqlite", isDirectory: false)

        let suiteName = "dev.adeck.tests.stateDB.titles.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let legacyPayload = try JSONEncoder().encode(["claude:legacy-1": "Legacy Title"])
        defaults.set(legacyPayload, forKey: AgentSessionCustomTitleStore.defaultsKey)

        let db = AdeckStateDatabase(url: dbURL)
        let store = AgentSessionCustomTitleStore(database: db, legacyDefaults: defaults)

        // Legacy entry migrated and old UserDefaults key removed to slim down the plist.
        #expect(store.title(forKey: "claude:legacy-1") == "Legacy Title")
        #expect(defaults.object(forKey: AgentSessionCustomTitleStore.defaultsKey) == nil)
        #expect(db.queryInt64ForTesting("PRAGMA auto_vacuum;") == 2)

        // Persist new rename + attach future metadata columns (pinned, note) on that row.
        store.setTitle("Pinned Session", forKey: "cursor:sess-pin")
        store.setTitle("Transient Rename", forKey: "cursor:sess-clear")
        #expect(db.executeForTesting(
            "UPDATE session_meta SET pinned = 1, note = 'keep-me' WHERE session_key = 'cursor:sess-pin';"
        ))

        // Clearing custom title preserves rows that still carry pinned/note metadata,
        // while pruning rows with no remaining metadata.
        store.setTitle("", forKey: "cursor:sess-pin")
        store.setTitle("", forKey: "cursor:sess-clear")
        #expect(store.title(forKey: "cursor:sess-pin") == nil)
        #expect(db.queryInt64ForTesting(
            "SELECT pinned FROM session_meta WHERE session_key = 'cursor:sess-pin';"
        ) == 1)
        #expect(db.queryInt64ForTesting(
            "SELECT COUNT(*) FROM session_meta WHERE session_key = 'cursor:sess-clear';"
        ) == 0)

        // Reopen from disk to confirm durability.
        let reopenedDB = AdeckStateDatabase(url: dbURL)
        let reopenedStore = AgentSessionCustomTitleStore(database: reopenedDB, legacyDefaults: nil)
        #expect(reopenedStore.title(forKey: "claude:legacy-1") == "Legacy Title")
        #expect(reopenedStore.title(forKey: "cursor:sess-pin") == nil)
    }

    @Test
    @MainActor
    func stateDatabasePersistsSessionLaunchProfilesWithoutClobberingTitles() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("state.sqlite", isDirectory: false)

        let db = AdeckStateDatabase(url: dbURL)
        #expect(db.queryInt64ForTesting("PRAGMA user_version;") == 2)

        let titleStore = AgentSessionCustomTitleStore(database: db, legacyDefaults: nil)
        let profileStore = AgentSessionLaunchProfileStore(database: db)

        let record = AgentSessionRecord(
            id: "sess-perm-1",
            source: AgentSessionRecord.source(forSessionSource: "claude"),
            title: "Original",
            transcriptPath: "/tmp/sess-perm-1.jsonl",
            lastModified: Date(),
            isRunning: false
        )

        titleStore.setTitle("Custom Name", for: record)
        profileStore.save(
            agentID: "claude",
            sessionID: "sess-perm-1",
            permissionMode: "bypassPermissions",
            launchArguments: ["--dangerously-skip-permissions", "--model", "opus"],
            executableOverride: "claude"
        )

        // Clearing custom title must preserve the persisted launch profile row.
        titleStore.setTitle("", for: record)
        #expect(titleStore.title(for: record) == nil)
        #expect(profileStore.profile(for: record)?.permissionMode == "bypassPermissions")

        // Merging a permission update keeps existing launchArguments and executableOverride.
        profileStore.save(
            agentID: "claude",
            sessionID: "sess-perm-1",
            permissionMode: "plan",
            launchArguments: [],
            executableOverride: nil,
            mergeWithExisting: true
        )

        // Reopen from disk and verify durability.
        let reopenedDB = AdeckStateDatabase(url: dbURL)
        let reopenedProfiles = AgentSessionLaunchProfileStore(database: reopenedDB)
        let loaded = try #require(reopenedProfiles.profile(for: record))
        #expect(loaded.permissionMode == "plan")
        #expect(loaded.launchArguments == ["--dangerously-skip-permissions", "--model", "opus"])
        #expect(loaded.executableOverride == "claude")

        // Removing the profile prunes the row once no other metadata remains.
        reopenedProfiles.removeProfile(for: record)
        #expect(reopenedProfiles.profile(for: record) == nil)
        #expect(reopenedDB.queryInt64ForTesting(
            "SELECT COUNT(*) FROM session_meta WHERE session_key = 'claude:sess-perm-1';"
        ) == 0)
    }

    @Test
    @MainActor
    func stateDatabasePersistsWorkspaceGroupPrefsAndMigratesUserDefaults() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("state.sqlite", isDirectory: false)

        let suiteName = "dev.adeck.tests.stateDB.groups.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let legacy = ["/Users/dev/work": TabGroupCustomization(name: "Work", color: .blue)]
        defaults.set(try JSONEncoder().encode(legacy), forKey: TabGroupCustomizationStore.defaultsKey)

        let db = AdeckStateDatabase(url: dbURL)
        let store = TabGroupCustomizationStore(database: db, legacyDefaults: defaults)

        #expect(store.name(for: "/Users/dev/work") == "Work")
        #expect(store.color(for: "/Users/dev/work") == .blue)
        #expect(defaults.object(forKey: TabGroupCustomizationStore.defaultsKey) == nil)

        store.setName("Mobile", for: "/Users/dev/mobile")
        store.setColor(.green, for: "/Users/dev/mobile")
        store.setName("", for: "/Users/dev/work")
        store.setColor(.none, for: "/Users/dev/work")

        let reopenedDB = AdeckStateDatabase(url: dbURL)
        let reopenedStore = TabGroupCustomizationStore(database: reopenedDB, legacyDefaults: nil)
        #expect(reopenedStore.name(for: "/Users/dev/mobile") == "Mobile")
        #expect(reopenedStore.color(for: "/Users/dev/mobile") == .green)
        #expect(reopenedStore.customization(for: "/Users/dev/work") == nil)
    }

    @Test
    @MainActor
    func indexDatabasePersistsCachesMigratesLegacyStoresSupportsFTS5AndSelfHeals() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("index.sqlite", isDirectory: false)

        // 1. Corruption self-healing: garbage file is recreated cleanly.
        try Data("not a valid sqlite database".utf8).write(to: dbURL)
        let indexDB = AdeckIndexDatabase(url: dbURL)
        #expect(indexDB.queryInt64ForTesting("PRAGMA auto_vacuum;") == 2)
        #expect(indexDB.hasFTS5)

        // 2. Session index L2 persistence & mtime invalidation (cwd preserved).
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_120)
        let transcriptPath = "/tmp/test-transcript.jsonl"
        indexDB.setSessionCwd("/Users/dev/repo", forPath: transcriptPath)
        indexDB.setSessionTitle(.summary("Initial Title"), forPath: transcriptPath, modified: t1)
        indexDB.setSessionPreview(
            AgentSessionRowPreview(userPrompt: "Hello", assistantPreview: "World"),
            forPath: transcriptPath,
            mtime: t1.timeIntervalSince1970,
            size: 1024
        )
        indexDB.setSessionHasConversation(true, forPath: transcriptPath, modified: t1)
        indexDB.flushSessionIndex()

        let reopened = AdeckIndexDatabase(url: dbURL)
        #expect(reopened.sessionCwd(forPath: transcriptPath) == "/Users/dev/repo")
        #expect(reopened.sessionTitle(forPath: transcriptPath, modified: t1)?.text == "Initial Title")
        #expect(reopened.sessionPreview(forPath: transcriptPath, mtime: t1.timeIntervalSince1970, size: 1024)?.userPrompt == "Hello")
        #expect(reopened.sessionHasConversation(forPath: transcriptPath, modified: t1) == true)

        // Newer mtime invalidates preview/hasConversation while preserving immutable cwd.
        reopened.setSessionTitle(.summary("Updated Title"), forPath: transcriptPath, modified: t2)
        reopened.flushSessionIndex()
        #expect(reopened.sessionCwd(forPath: transcriptPath) == "/Users/dev/repo")
        #expect(reopened.sessionTitle(forPath: transcriptPath, modified: t2)?.text == "Updated Title")
        #expect(reopened.sessionPreview(forPath: transcriptPath, mtime: t1.timeIntervalSince1970, size: 1024) == nil)

        // 3. Terminal titles migration out of UserDefaults.
        let suiteName = "dev.adeck.tests.indexDB.ptyTitles.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(
            [["session": "s-1", "title": "PTY Summary"]],
            forKey: AgentSessionTitleStore.defaultsKey
        )
        let titleStore = AgentSessionTitleStore(indexDatabase: reopened, legacyDefaults: defaults)
        #expect(titleStore.title(forSessionID: "s-1") == "PTY Summary")
        #expect(defaults.object(forKey: AgentSessionTitleStore.defaultsKey) == nil)

        // 4. TokenUsageTurnCache legacy JSON migration + incremental persistence.
        let legacyTokenURL = dir.appendingPathComponent("token-usage-turns-v1.json")
        let legacyJSON = """
        {"version":1,"entries":{"claude\\n/tmp/tok.jsonl":{"mtimeInterval":1700000000,"turns":[{"timestamp":"2023-11-14T22:13:20Z","model":"claude-sonnet-4","inputTokens":120,"outputTokens":45,"cacheReadTokens":30,"cacheWriteTokens":0,"callCount":1,"reportsCache":true}]}}}
        """
        try Data(legacyJSON.utf8).write(to: legacyTokenURL)
        let tokenCache = TokenUsageTurnCache(indexDatabase: reopened, legacyJSONURL: legacyTokenURL)
        let tokRecord = AgentSessionRecord(
            id: "tok-1",
            source: AgentSessionRecord.source(forSessionSource: "claude"),
            title: "Token Session",
            transcriptPath: "/tmp/tok.jsonl",
            lastModified: t1,
            isRunning: false
        )
        let turns = tokenCache.turns(for: tokRecord)
        #expect(turns.count == 1)
        #expect(turns[0].inputTokens == 120)
        #expect(!FileManager.default.fileExists(atPath: legacyTokenURL.path))

        // 5. FTS5 trigram search + regex fallback via AgentHistorySearch.
        let r1 = AgentSessionRecord(
            id: "search-1",
            source: AgentSessionRecord.source(forSessionSource: "claude"),
            title: "Android 礼物轨道",
            transcriptPath: "/tmp/nonexistent-1.jsonl",
            lastModified: t1,
            isRunning: false
        )
        let r2 = AgentSessionRecord(
            id: "search-2",
            source: AgentSessionRecord.source(forSessionSource: "cursor"),
            title: "Fix build",
            transcriptPath: "/tmp/nonexistent-2.jsonl",
            lastModified: t1,
            isRunning: false
        )
        reopened.upsertSearchDocs([
            AdeckIndexDatabase.SearchDocRow(
                docKey: AgentHistorySearch.docKey(for: r1),
                mtime: t1.timeIntervalSince1970,
                bodyText: "排查 Android 礼物轨道层级和动画卡顿问题"
            ),
            AdeckIndexDatabase.SearchDocRow(
                docKey: AgentHistorySearch.docKey(for: r2),
                mtime: t1.timeIntervalSince1970,
                bodyText: "Resolved Xcode \"build issue\" in SwiftPM"
            ),
        ])

        // FTS5 CJK substring search with empty L1 cache (answers directly from index.sqlite).
        let cjkResult = try #require(AgentHistorySearch.search(
            query: "动画卡顿",
            options: AgentSessionSearchOptions(),
            records: [r1, r2],
            cachedDocuments: [:],
            indexDatabase: reopened
        ))
        #expect(cjkResult.matchingSessionIDs == ["search-1"])

        // FTS5 case-insensitive ASCII + quotes.
        let quoteResult = try #require(AgentHistorySearch.search(
            query: "\"BUILD ISSUE\"",
            options: AgentSessionSearchOptions(),
            records: [r1, r2],
            cachedDocuments: [:],
            indexDatabase: reopened
        ))
        #expect(quoteResult.matchingSessionIDs == ["search-2"])

        // Short (<3 chars) query and regex mode fall back to persisted session_search_docs.
        let shortResult = try #require(AgentHistorySearch.search(
            query: "卡顿",
            options: AgentSessionSearchOptions(),
            records: [r1, r2],
            cachedDocuments: [:],
            indexDatabase: reopened
        ))
        #expect(shortResult.matchingSessionIDs == ["search-1"])

        let regexResult = try #require(AgentHistorySearch.search(
            query: "Swift[A-Z]{2}",
            options: AgentSessionSearchOptions(matchCase: true, useRegularExpression: true),
            records: [r1, r2],
            cachedDocuments: [:],
            indexDatabase: reopened
        ))
        #expect(regexResult.matchingSessionIDs == ["search-2"])
    }

    @Test
    func storageDatabasesStrictlyIsolateDebugAndReleaseBundles() {
        let appSupport = URL(fileURLWithPath: "/tmp/app-support", isDirectory: true)
        let caches = URL(fileURLWithPath: "/tmp/caches", isDirectory: true)

        let releaseState = AdeckStateDatabase.defaultURL(
            bundleIdentifier: "dev.adeck.mac",
            appSupportDirectory: appSupport
        )
        let debugState = AdeckStateDatabase.defaultURL(
            bundleIdentifier: "dev.adeck.mac.debug",
            appSupportDirectory: appSupport
        )
        #expect(releaseState.path == "/tmp/app-support/dev.adeck.mac/state.sqlite")
        #expect(debugState.path == "/tmp/app-support/dev.adeck.mac.debug/state.sqlite")
        #expect(releaseState != debugState)

        let releaseIndex = AdeckIndexDatabase.defaultURL(
            bundleIdentifier: "dev.adeck.mac",
            cachesDirectory: caches
        )
        let debugIndex = AdeckIndexDatabase.defaultURL(
            bundleIdentifier: "dev.adeck.mac.debug",
            cachesDirectory: caches
        )
        #expect(releaseIndex.path == "/tmp/caches/dev.adeck.mac/index.sqlite")
        #expect(debugIndex.path == "/tmp/caches/dev.adeck.mac.debug/index.sqlite")
        #expect(releaseIndex != debugIndex)

        // Debug must never read or delete Release's legacy shared token cache.
        #expect(TokenUsageTurnCache.defaultLegacyCacheURL(bundleIdentifier: "dev.adeck.mac") != nil)
        #expect(TokenUsageTurnCache.defaultLegacyCacheURL(bundleIdentifier: "dev.adeck.mac.debug") == nil)
    }

    @Test
    func agyProviderReadsCleanlyClosedWALDatabaseWithoutShmAndEnforcesQueryOnly() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("conversation_summaries.db", isDirectory: false)
        var rawDB: OpaquePointer?
        #expect(
            sqlite3_open_v2(
                dbURL.path,
                &rawDB,
                SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
                nil
            ) == SQLITE_OK
        )
        let db = try #require(rawDB)
        let setupSQL = """
            PRAGMA journal_mode = WAL;
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT,
                preview TEXT,
                last_modified_time TEXT,
                workspace_uris TEXT,
                status TEXT,
                agent_name TEXT,
                parent_conversation_id TEXT,
                nesting_depth INTEGER
            );
            INSERT INTO conversation_summaries VALUES (
                'parent-1',
                'Fix WAL Session Listing',
                'Investigating missing history',
                '2026-12-11T08:00:00Z',
                '["file:///Users/dev/demo-repo"]',
                'CASCADE_RUN_STATUS_IDLE',
                'antigravity',
                '',
                0
            );
            INSERT INTO conversation_summaries VALUES (
                'child-1',
                'Subagent Research',
                '',
                '2026-12-11T08:00:05Z',
                '["file:///Users/dev/demo-repo"]',
                'CASCADE_RUN_STATUS_IDLE',
                'research',
                'parent-1',
                1
            );
            INSERT INTO conversation_summaries VALUES (
                'child-2',
                'Subagent Verify',
                '',
                '2026-12-11T08:00:10Z',
                '["file:///Users/dev/demo-repo"]',
                'CASCADE_RUN_STATUS_IDLE',
                'research',
                'parent-1',
                1
            );
            """
        #expect(sqlite3_exec(db, setupSQL, nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_close_v2(db) == SQLITE_OK)

        // Simulate a clean external writer exit (e.g. Go/Rust/Python SQLite)
        // that deletes -shm and -wal; AdeckDaemon's query_only reader handles this cleanly.
        try? FileManager.default.removeItem(atPath: dbURL.path + "-shm")
        try? FileManager.default.removeItem(atPath: dbURL.path + "-wal")
        #expect(!FileManager.default.fileExists(atPath: dbURL.path + "-shm"))

        let source = AgentSessionRecord.source(forSessionSource: "agy")
        let provider = AgySessionProvider(source: source, baseDirectory: dir.path)
        let scanned = try #require(provider.scanSessions(cwd: "/Users/dev/demo-repo", limit: 20))
        #expect(scanned.count == 1)
        #expect(scanned[0].id == "parent-1")
        #expect(scanned[0].title == "Fix WAL Session Listing")
    }

    @Test
    func sessionCatalogIsDBFirstPreservesSessionsOnTransientProviderFailureAndAvoidsHeavyListReads() throws {
        struct StubProvider: SessionProvider {
            let source: AgentSource
            let result: [AgentSessionRecord]?
            let historyResult: [AgentSessionHistoryRecord]?

            func sessions(cwd: String, limit: Int) -> [AgentSessionRecord] {
                result ?? []
            }

            func sessionHistory() -> [AgentSessionHistoryRecord] {
                historyResult ?? []
            }

            func conversation(path: String) -> [ConversationMessage] {
                []
            }

            func scanSessions(cwd: String, limit: Int) -> [AgentSessionRecord]? {
                result
            }

            func scanSessionHistory() -> [AgentSessionHistoryRecord]? {
                historyResult
            }
        }

        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("index.sqlite", isDirectory: false)
        let indexDB = AdeckIndexDatabase(url: dbURL)

        let cwd = "/Users/dev/project-alpha"
        let agySource = AgentSessionRecord.source(forSessionSource: "agy")
        let claudeSource = AgentSessionRecord.source(forSessionSource: "claude")
        let t1 = Date(timeIntervalSince1970: 1_700_001_000)
        let t2 = Date(timeIntervalSince1970: 1_700_002_000)

        let agyRec = AgentSessionRecord(
            id: "agy-1",
            source: agySource,
            title: "Antigravity Investigation",
            transcriptPath: "/tmp/nonexistent-agy-1.jsonl",
            lastModified: t2,
            isRunning: false,
            titleIsSummary: true
        )
        let claudeRec1 = AgentSessionRecord(
            id: "claude-1",
            source: claudeSource,
            title: "Claude Session One",
            transcriptPath: "/tmp/nonexistent-claude-1.jsonl",
            lastModified: t1,
            isRunning: false,
            titleIsSummary: true
        )
        let claudeRec2 = AgentSessionRecord(
            id: "claude-2",
            source: claudeSource,
            title: "Claude Session Two",
            transcriptPath: "/tmp/nonexistent-claude-2.jsonl",
            lastModified: t1.addingTimeInterval(-60),
            isRunning: false,
            titleIsSummary: true
        )

        // 1. Initial sync populates Adeck's own session_catalog.
        let initial = AgentSessionScanner.allSessions(
            cwd: cwd,
            limit: 50,
            filterEmptySessions: true,
            providers: [
                StubProvider(source: agySource, result: [agyRec], historyResult: nil),
                StubProvider(source: claudeSource, result: [claudeRec1, claudeRec2], historyResult: nil),
            ],
            indexDatabase: indexDB
        )
        #expect(initial.map(\.id) == ["agy-1", "claude-1", "claude-2"])

        // 2. DB-first cached read answers immediately without calling any external provider.
        let cached = AgentSessionScanner.cachedSessions(
            cwd: cwd,
            limit: 50,
            filterEmptySessions: true,
            indexDatabase: indexDB
        )
        #expect(cached.map(\.id) == ["agy-1", "claude-1", "claude-2"])
        #expect(AgentSessionScanner.cachedSession(
            source: agySource,
            sessionID: "agy-1",
            indexDatabase: indexDB
        )?.transcriptPath == "/tmp/nonexistent-agy-1.jsonl")

        // 3. Cached subagent count is served directly from index.sqlite without touching disk/external DB.
        indexDB.updateCatalogMetadata(
            sourceID: agySource.id,
            sessionID: agyRec.id,
            lastModified: agyRec.lastModified.timeIntervalSince1970,
            subagentCount: 3
        )
        #expect(AgentSubagentScanner.quickCount(for: agyRec, indexDatabase: indexDB) == 3)

        // 4. Transient provider failure (returns nil) preserves cached Agy sessions while
        //    a succeeding provider (Claude) prunes genuinely deleted sessions.
        let afterFailure = AgentSessionScanner.allSessions(
            cwd: cwd,
            limit: 50,
            filterEmptySessions: true,
            providers: [
                StubProvider(source: agySource, result: nil, historyResult: nil),
                StubProvider(source: claudeSource, result: [claudeRec1], historyResult: nil),
            ],
            indexDatabase: indexDB
        )
        #expect(afterFailure.map(\.id) == ["agy-1", "claude-1"])

        // 5. Explicit user deletion removes the session immediately from session_catalog.
        indexDB.deleteCatalogSessions(
            [(sourceID: agySource.id, sessionID: agyRec.id)],
            transcriptPaths: [agyRec.transcriptPath]
        )
        let afterDelete = AgentSessionScanner.cachedSessions(
            cwd: cwd,
            limit: 50,
            filterEmptySessions: true,
            indexDatabase: indexDB
        )
        #expect(afterDelete.map(\.id) == ["claude-1"])
    }
}
