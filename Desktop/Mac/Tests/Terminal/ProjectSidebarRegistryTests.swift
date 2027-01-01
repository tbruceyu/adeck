import AdeckHUD
import Foundation
import Testing
@testable import Adeck

@Suite
struct ProjectSidebarRegistryTests {
    @MainActor
    @Test
    func sharesFileTreeAndChangesModelsForSameCanonicalDirectory() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let realDir = base.appendingPathComponent("real-project", isDirectory: true)
        let symlinkDir = base.appendingPathComponent("symlink-project", isDirectory: true)
        let otherDir = base.appendingPathComponent("other-project", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realDir)
        defer { try? FileManager.default.removeItem(at: base) }

        let registry = ProjectSidebarRegistry()

        let treeA = registry.fileTreeModel(for: .local(realDir))
        let treeB = registry.fileTreeModel(for: .local(URL(fileURLWithPath: realDir.path + "/")))
        let treeSymlink = registry.fileTreeModel(for: .local(symlinkDir))
        let treeOther = registry.fileTreeModel(for: .local(otherDir))

        #expect(treeA === treeB)
        #expect(treeA === treeSymlink)
        #expect(treeA !== treeOther)

        let changesA = registry.changesModel(for: .local(realDir))
        let changesB = registry.changesModel(for: .local(URL(fileURLWithPath: realDir.path + "/")))
        let changesSymlink = registry.changesModel(for: .local(symlinkDir))
        let changesOther = registry.changesModel(for: .local(otherDir))

        #expect(changesA === changesB)
        #expect(changesA === changesSymlink)
        #expect(changesA !== changesOther)
        #expect(registry.activeFileTreeCount == 2)
        #expect(registry.activeChangesCount == 2)
    }

    @MainActor
    @Test
    func sharesRemoteModelsAcrossSurfacesForSameHostAndPath() {
        let registry = ProjectSidebarRegistry()

        let endpointA = RemoteWorkspaceEndpoint(
            surfaceId: "surface-1",
            hostKey: "devbox.internal",
            displayHost: "devbox",
            sshTarget: "devbox.internal",
            port: 2222,
            controlSocketPath: nil,
            remotePath: "/workspace/project/"
        )
        let endpointB = RemoteWorkspaceEndpoint(
            surfaceId: "surface-2",
            hostKey: "devbox.internal",
            displayHost: "devbox",
            sshTarget: "devbox.internal",
            port: 2222,
            controlSocketPath: nil,
            remotePath: "/workspace/project"
        )
        let endpointOtherPath = RemoteWorkspaceEndpoint(
            surfaceId: "surface-3",
            hostKey: "devbox.internal",
            displayHost: "devbox",
            sshTarget: "devbox.internal",
            port: 2222,
            controlSocketPath: nil,
            remotePath: "/workspace/other"
        )

        let treeA = registry.fileTreeModel(for: .remote(endpointA))
        let treeB = registry.fileTreeModel(for: .remote(endpointB))
        let treeOther = registry.fileTreeModel(for: .remote(endpointOtherPath))

        #expect(treeA === treeB)
        #expect(treeA !== treeOther)

        let changesA = registry.changesModel(for: .remote(endpointA))
        let changesB = registry.changesModel(for: .remote(endpointB))
        let changesOther = registry.changesModel(for: .remote(endpointOtherPath))

        #expect(changesA === changesB)
        #expect(changesA !== changesOther)
    }

    @MainActor
    @Test
    func releasesSharedModelsWhenLastConsumerDrops() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let registry = ProjectSidebarRegistry()

        weak var weakTree: FileTreeSidebarModel?
        weak var weakChanges: ChangesSidebarModel?

        do {
            let tree = registry.fileTreeModel(for: .local(dir))
            let changes = registry.changesModel(for: .local(dir))
            weakTree = tree
            weakChanges = changes
            #expect(registry.activeFileTreeCount == 1)
            #expect(registry.activeChangesCount == 1)
        }

        #expect(weakTree == nil)
        #expect(weakChanges == nil)
        #expect(registry.activeFileTreeCount == 0)
        #expect(registry.activeChangesCount == 0)
    }

    @MainActor
    @Test
    func multiConsumerObserverRefCountingKeepsSharedModelsActiveUntilLastLeaves() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tree = FileTreeSidebarModel()
        tree.setRoot(dir)
        #expect(!tree.isActive)

        tree.setActive(true, owner: "tab-a")
        tree.setActive(true, owner: "tab-b")
        #expect(tree.isActive)

        // Backgrounding tab-b must not deactivate tab-a's shared file tree.
        tree.setActive(false, owner: "tab-b")
        #expect(tree.isActive)

        tree.setActive(false, owner: "tab-a")
        #expect(!tree.isActive)

        let changes = ChangesSidebarModel()
        changes.setDirectory(dir)
        #expect(!changes.isObserving)

        changes.startObserving(owner: "changes:tab-a")
        changes.startObserving(owner: "fileTree:tab-b")
        #expect(changes.isObserving)

        changes.stopObserving(owner: "fileTree:tab-b")
        #expect(changes.isObserving)

        changes.stopObserving(owner: "changes:tab-a")
        #expect(!changes.isObserving)
    }

    @Test
    func watcherIgnoresFsmonitorDaemonNoiseOnly() {
        #expect(ChangesDirectoryWatcher.shouldIgnoreEventPaths([
            "/repo/.git/fsmonitor--daemon",
            "/repo/.git/fsmonitor--daemon/cookies",
        ]))
        #expect(!ChangesDirectoryWatcher.shouldIgnoreEventPaths([
            "/repo/.git/fsmonitor--daemon",
            "/repo/Sources",
        ]))
        #expect(!ChangesDirectoryWatcher.shouldIgnoreEventPaths([]))
    }

    @Test
    func adaptiveFollowUpCooldownClampsBetweenHalfSecondAndFiveSeconds() {
        #expect(ChangesSidebarModel.adaptiveFollowUpCooldown(lastScanDuration: 0.05) == 0.5)
        #expect(ChangesSidebarModel.adaptiveFollowUpCooldown(lastScanDuration: 1.2) == 2.4)
        #expect(ChangesSidebarModel.adaptiveFollowUpCooldown(lastScanDuration: 10.0) == 5.0)
    }

    @Test
    func scanCancellationTokenTerminatesRunningSubprocess() throws {
        let token = GitScanCancellationToken()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()

        #expect(token.register(process))
        token.cancel()
        process.waitUntilExit()

        #expect(token.isCancelled)
        #expect(!process.isRunning)

        // Subsequent registrations are rejected once cancelled.
        let second = Process()
        #expect(!token.register(second))
    }

    @MainActor
    @Test
    func agentHistoryDirectorySnapshotCacheSeedsNewTabSynchronouslyAndBoundsLRU() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let dirA = base.appendingPathComponent("proj-a", isDirectory: true)
        let dirB = base.appendingPathComponent("proj-b", isDirectory: true)
        let dirC = base.appendingPathComponent("proj-c", isDirectory: true)
        for dir in [dirA, dirB, dirC] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: base) }

        let cache = AgentHistoryDirectorySnapshotCache(maxEntries: 2)
        let recordA = AgentSessionRecord(
            id: "sess-a",
            source: AgentSessionRecord.source(forSessionSource: "codex"),
            title: "Session A",
            transcriptPath: "/tmp/a.jsonl",
            lastModified: Date(timeIntervalSince1970: 1_700_000_000),
            isRunning: false
        )
        let previewA = AgentSessionRowPreview(
            userPrompt: "Fix new tab jump",
            assistantPreview: "Done"
        )
        let subProjectA = WorkspaceProject(
            id: "sub-1",
            name: "Server",
            url: dirA.appendingPathComponent("Server", isDirectory: true),
            configuredPath: "Server",
            isPrimary: false,
            exists: false
        )
        cache.store(
            .init(
                sessions: [recordA],
                rowPreviews: ["sess-a": previewA],
                rowTurnCounts: ["sess-a": 2],
                metadataLoadedMtimes: ["sess-a": 1_700_000_000],
                subProjects: [subProjectA],
                didScan: true
            ),
            for: dirA,
            filterEmptySessions: true
        )

        let defaultsSuite = "AgentHistorySnapshotCacheTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }
        defaults.set(true, forKey: AgentHistorySettings.filterEmptySessionsKey)

        let freshTabModel = AgentHistorySidebarModel(
            directorySnapshotCache: cache,
            defaults: defaults
        )
        freshTabModel.setDirectory(URL(fileURLWithPath: dirA.path + "/"))

        #expect(freshTabModel.didScan)
        #expect(freshTabModel.sessions.map(\.id) == ["sess-a"])
        #expect(freshTabModel.rowPreviews["sess-a"] == previewA)
        #expect(freshTabModel.rowTurnCounts["sess-a"] == 2)
        #expect(freshTabModel.subProjects == [subProjectA])

        // Deleting a session prunes the shared directory snapshot so future tabs do not resurrect it.
        freshTabModel.removeSessions(ids: ["sess-a"])
        let secondTabModel = AgentHistorySidebarModel(
            directorySnapshotCache: cache,
            defaults: defaults
        )
        secondTabModel.setDirectory(dirA)
        #expect(secondTabModel.didScan)
        #expect(secondTabModel.sessions.isEmpty)
        #expect(secondTabModel.rowPreviews["sess-a"] == nil)

        // LRU eviction keeps cache size bounded.
        let emptySnapshot = AgentHistoryDirectorySnapshotCache.Snapshot(
            sessions: [],
            rowPreviews: [:],
            rowTurnCounts: [:],
            metadataLoadedMtimes: [:],
            subProjects: [],
            didScan: true
        )
        cache.store(emptySnapshot, for: dirB, filterEmptySessions: true)
        cache.store(emptySnapshot, for: dirC, filterEmptySessions: true)
        #expect(cache.snapshot(for: dirA, filterEmptySessions: true) == nil)
        #expect(cache.snapshot(for: dirB, filterEmptySessions: true) != nil)
        #expect(cache.snapshot(for: dirC, filterEmptySessions: true) != nil)
    }

    @Test
    func attachedTabsSkipStandaloneInitialWindowPlacement() {
        #expect(TerminalController.shouldApplyInitialWindowPlacement(isAttachedToTabGroup: false))
        #expect(!TerminalController.shouldApplyInitialWindowPlacement(isAttachedToTabGroup: true))
    }

    @Test
    @MainActor
    func agentHistoryRetargetPreservesSessionsInSameDirectoryAndSwitchesAcrossDirectories() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-retarget-test-\(UUID().uuidString)", isDirectory: true)
        let dirA = root.appendingPathComponent("ProjectA", isDirectory: true)
        let dirB = root.appendingPathComponent("ProjectB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = AgentHistoryDirectorySnapshotCache(maxEntries: 4)
        let recordA = AgentSessionRecord(
            id: "sess-a",
            source: AgentSource(id: "claude", displayName: "Claude", colorHex: nil),
            title: "Alpha Session",
            transcriptPath: "",
            lastModified: Date(timeIntervalSince1970: 1_700_000_000),
            isRunning: false
        )
        let recordB = AgentSessionRecord(
            id: "sess-b",
            source: AgentSource(id: "codex", displayName: "Codex", colorHex: nil),
            title: "Beta Session",
            transcriptPath: "",
            lastModified: Date(timeIntervalSince1970: 1_700_000_100),
            isRunning: false
        )
        cache.store(
            .init(
                sessions: [recordA],
                rowPreviews: [:],
                rowTurnCounts: ["sess-a": 3],
                metadataLoadedMtimes: [:],
                subProjects: [],
                didScan: true
            ),
            for: dirA,
            filterEmptySessions: true
        )
        cache.store(
            .init(
                sessions: [recordB],
                rowPreviews: [:],
                rowTurnCounts: ["sess-b": 5],
                metadataLoadedMtimes: [:],
                subProjects: [],
                didScan: true
            ),
            for: dirB,
            filterEmptySessions: true
        )

        let defaultsSuite = "AgentHistoryRetargetTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }
        defaults.set(true, forKey: AgentHistorySettings.filterEmptySessionsKey)

        let model = AgentHistorySidebarModel(
            directorySnapshotCache: cache,
            defaults: defaults
        )
        model.retarget(surface: nil, target: .local(dirA))
        #expect(model.sessions.map(\.id) == ["sess-a"])
        #expect(model.rowTurnCounts["sess-a"] == 3)

        // Retargeting within the same directory keeps cached sessions & counts untouched.
        model.retarget(surface: nil, target: .local(dirA))
        #expect(model.sessions.map(\.id) == ["sess-a"])
        #expect(model.rowTurnCounts["sess-a"] == 3)

        // Switching to another directory swaps cleanly to its shared snapshot.
        model.retarget(surface: nil, target: .local(dirB))
        #expect(model.sessions.map(\.id) == ["sess-b"])
        #expect(model.rowTurnCounts["sess-b"] == 5)
    }
}
