import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import Adeck
import AdeckCore

private final class AlwaysVisibleTestWindow: NSWindow {
    override var occlusionState: NSWindow.OcclusionState { .visible }
}

private struct AgentHistoryObserverHostView: View {
    @ObservedObject var model: AgentHistorySidebarModel

    var body: some View {
        Text(model.isSearching ? "searching" : "idle")
            .background(
                AgentHistoryVisibilityObserver(
                    model: model,
                    historyExpanded: true,
                    filterEmptySessions: true,
                    onVisibilityChange: { _ in }
                )
            )
    }
}

private struct ChangesObserverHostView: View {
    @ObservedObject var model: ChangesSidebarModel
    @State private var hostingWindow: NSWindow?

    var body: some View {
        Text(model.isRefreshing ? "refreshing" : "idle")
            .background(
                ChangesActivityObserver(model: model, window: $hostingWindow)
            )
    }
}

private struct FileTreeObserverHostView: View {
    @ObservedObject var fileTree: FileTreeSidebarModel
    @ObservedObject var changes: ChangesSidebarModel

    var body: some View {
        Text("\(fileTree.isSearching ? 1 : 0)-\(changes.isRefreshing ? 1 : 0)")
            .background(
                FileTreeActivityObserver(model: fileTree, changesModel: changes)
            )
    }
}

@Suite
struct ChangesSidebarTests {
    @Test
    func scanReturnsWatchRootsAndChangedFiles() throws {
        let repository = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repository) }

        try runGit(["init", "--quiet"], in: repository)
        try "changed".write(
            to: repository.appendingPathComponent("new.txt"),
            atomically: true,
            encoding: .utf8)

        let scan = ChangesSidebarModel.scan(cwd: repository.path)

        #expect(scan.isRepo)
        #expect(scan.worktreeRoot == repository.standardizedFileURL.path)
        #expect(scan.gitDirectory == repository.appendingPathComponent(".git").standardizedFileURL.path)
        #expect(scan.files == [GitChangedFile(path: "new.txt", status: "??")])
    }

    @Test
    func scanRejectsNonRepository() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let scan = ChangesSidebarModel.scan(cwd: directory.path)

        #expect(!scan.isRepo)
        #expect(scan.worktreeRoot == nil)
        #expect(scan.gitDirectory == nil)
        #expect(scan.files.isEmpty)
    }

    @MainActor
    @Test
    func tearDownResetsIsRefreshingWhenScanIsCancelled() throws {
        let dirA = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-changes-a-\(UUID().uuidString)", isDirectory: true)
        let dirB = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-changes-b-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        let model = ChangesSidebarModel()
        model.setDirectory(dirA)
        model.startObserving(owner: "changes")
        model.refresh()
        #expect(model.isRefreshing)

        // Switching directories or hiding the sidebar cancels the in-flight scan
        // and must immediately clear `isRefreshing` instead of leaving the spinner stuck.
        model.stopObserving(owner: "changes")
        #expect(!model.isRefreshing)

        model.startObserving(owner: "changes")
        model.refresh()
        #expect(model.isRefreshing)
        model.setDirectory(dirB)
        #expect(!model.isRefreshing)
        model.stopObserving(owner: "changes")
    }

    @Test
    func headerIconSpinAngleWrapsSmoothlyAcrossCycle() {
        #expect(WincHeaderIconButton.spinAngleDegrees(elapsed: -1.0) == 0.0)
        #expect(WincHeaderIconButton.spinAngleDegrees(elapsed: 0.0) == 0.0)
        #expect(abs(WincHeaderIconButton.spinAngleDegrees(elapsed: 0.2) - 90.0) < 0.001)
        #expect(abs(WincHeaderIconButton.spinAngleDegrees(elapsed: 0.4) - 180.0) < 0.001)
        #expect(abs(WincHeaderIconButton.spinAngleDegrees(elapsed: 0.8) - 0.0) < 0.001)
        #expect(abs(WincHeaderIconButton.spinAngleDegrees(elapsed: 1.0) - 90.0) < 0.001)
    }

    @MainActor
    @Test
    func hostingViewDeinitDoesNotCrashAgentHistoryVisibilityObserver() async throws {
        let model = AgentHistorySidebarModel()
        model.beginSelection(selecting: "sess-1")
        #expect(model.selection.isActive)

        let window = AlwaysVisibleTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false

        autoreleasepool {
            let hosting = NSHostingView(rootView: AgentHistoryObserverHostView(model: model))
            hosting.frame = NSRect(x: 0, y: 0, width: 320, height: 240)
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
        }

        try await waitUntilMainActor { model.isSummaryVisible && model.isVisible }

        // Detaching and deallocating NSHostingView triggers GraphHost.invalidate() ->
        // AgentHistoryVisibilityObserver.dismantleNSView. Deferring model teardown must
        // avoid Swift exclusivity aborts while still clearing scanning & selection state.
        autoreleasepool {
            window.contentView = nil
        }

        try await waitUntilMainActor { !model.isSummaryVisible && !model.isVisible }
        #expect(!model.isSearching)
        #expect(!model.selection.isActive)
    }

    @MainActor
    @Test
    func hostingViewDeinitDoesNotCrashChangesAndFileTreeObservers() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-observer-teardown-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let changesModel = ChangesSidebarModel()
        changesModel.setDirectory(dir)
        let fileTreeModel = FileTreeSidebarModel()
        fileTreeModel.setTarget(.local(dir))

        let window = AlwaysVisibleTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false

        // 1. ChangesActivityObserver teardown while isRefreshing == true.
        autoreleasepool {
            let hosting = NSHostingView(rootView: ChangesObserverHostView(model: changesModel))
            hosting.frame = NSRect(x: 0, y: 0, width: 320, height: 240)
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
        }
        try await waitUntilMainActor { changesModel.isVisible }
        changesModel.refresh()
        #expect(changesModel.isRefreshing)

        autoreleasepool {
            window.contentView = nil
        }
        try await waitUntilMainActor { !changesModel.isVisible && !changesModel.isRefreshing }

        // 2. FileTreeActivityObserver teardown while changesModel.isRefreshing == true.
        autoreleasepool {
            let hosting = NSHostingView(
                rootView: FileTreeObserverHostView(fileTree: fileTreeModel, changes: changesModel)
            )
            hosting.frame = NSRect(x: 0, y: 0, width: 320, height: 240)
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
        }
        try await waitUntilMainActor { fileTreeModel.isActive && changesModel.isVisible }
        changesModel.refresh()
        #expect(changesModel.isRefreshing)

        autoreleasepool {
            window.contentView = nil
        }
        try await waitUntilMainActor { !fileTreeModel.isActive && !changesModel.isVisible && !changesModel.isRefreshing }
    }

    @MainActor
    @Test
    func agentHistoryOwnerTokensPreventStaleStopFromCancellingNewObserver() {
        let model = AgentHistorySidebarModel()
        model.startSummaryUpdates(owner: "observer-1")
        model.startScanning(owner: "observer-1")
        #expect(model.isSummaryVisible)
        #expect(model.isVisible)

        model.startSummaryUpdates(owner: "observer-2")
        model.startScanning(owner: "observer-2")

        // Stale deferred stop from observer-1 must not tear down observer-2.
        model.stopScanning(owner: "observer-1")
        model.stopSummaryUpdates(owner: "observer-1")
        #expect(model.isSummaryVisible)
        #expect(model.isVisible)

        model.stopScanning(owner: "observer-2")
        model.stopSummaryUpdates(owner: "observer-2")
        #expect(!model.isSummaryVisible)
        #expect(!model.isVisible)
    }

    @MainActor
    @Test
    func agentHistorySearchPreservesResultsAndSkipsLiveOnlyScans() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() {
                lock.lock()
                value += 1
                lock.unlock()
            }
            var current: Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }

        let searchCalls = Counter()
        let model = AgentHistorySidebarModel(
            searchRunner: { query, options, records, cached in
                searchCalls.increment()
                guard let pattern = try? AgentSessionSearchPattern(query: query, options: options) else {
                    return nil
                }
                let matched = Set(records.filter { pattern.matches($0.title) }.map(\.id))
                return AgentHistorySearch.Result(documents: cached, matchingSessionIDs: matched)
            },
            searchDebounceNanoseconds: 20_000_000,
            searchSpinnerDelayNanoseconds: 200_000_000
        )

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let source = AgentSessionRecord.source(forSessionSource: "agy")
        let liveInitial = AgentSessionRecord(
            id: "live-1",
            source: source,
            title: "Running Agent",
            transcriptPath: "/tmp/live-1.jsonl",
            lastModified: t0.addingTimeInterval(100),
            isRunning: true
        )
        let hist1 = AgentSessionRecord(
            id: "hist-1",
            source: source,
            title: "状态排查",
            transcriptPath: "/tmp/hist-1.jsonl",
            lastModified: t0.addingTimeInterval(50),
            isRunning: false
        )
        let hist2 = AgentSessionRecord(
            id: "hist-2",
            source: source,
            title: "Build iOS app",
            transcriptPath: "/tmp/hist-2.jsonl",
            lastModified: t0.addingTimeInterval(40),
            isRunning: false
        )

        model.applyScannedSessions([liveInitial, hist1, hist2], liveIDs: ["live-1"])
        #expect(model.historySessions.map(\.id) == ["hist-1", "hist-2"])

        // Typing the first query must keep the current list mounted while debouncing.
        model.searchQuery = "状态"
        #expect(model.filteredSessions.map(\.id) == ["hist-1", "hist-2"])
        #expect(!model.showsSearchSpinner)

        try await waitUntilMainActor { model.hasResolvedSearchResults && !model.isSearching }
        #expect(searchCalls.current == 1)
        #expect(model.matchingSessionIDs == ["hist-1"])
        #expect(model.filteredSessions.map(\.id) == ["hist-1"])
        #expect(!model.showsSearchSpinner)

        // Track objectWillChange on the history sidebar model while live agent ticks arrive.
        var modelChangeCount = 0
        let cancellable = model.objectWillChange.sink { _ in
            modelChangeCount += 1
        }
        defer { cancellable.cancel() }

        // Repeated scans where only the running session's mtime advances and live
        // tool/status summaries tick must produce zero history model invalidations
        // and zero redundant searches.
        for step in 1...5 {
            let liveTick = AgentSessionRecord(
                id: "live-1",
                source: source,
                title: "Running Agent",
                transcriptPath: "/tmp/live-1.jsonl",
                lastModified: t0.addingTimeInterval(100 + Double(step)),
                isRunning: true
            )
            model.applyLiveSessionIDs(["live-1"])
            model.applyScannedSessions([liveTick, hist1, hist2], liveIDs: ["live-1"])
            model.currentSessionState.currentAgentLiveSummary = AgentLiveSessionSummary(
                status: .running,
                currentTool: "Tool\(step)",
                toolDescription: "Step \(step)"
            )
        }

        try await Task.sleep(for: .milliseconds(80))
        #expect(modelChangeCount == 0)
        #expect(searchCalls.current == 1)
        #expect(model.matchingSessionIDs == ["hist-1"])
        #expect(!model.isSearching)
        #expect(!model.showsSearchSpinner)

        // When a new historical session genuinely arrives, background search
        // refreshes silently without clearing existing matches or showing a spinner.
        let hist3 = AgentSessionRecord(
            id: "hist-3",
            source: source,
            title: "新状态总结",
            transcriptPath: "/tmp/hist-3.jsonl",
            lastModified: t0.addingTimeInterval(60),
            isRunning: false
        )
        model.applyScannedSessions([liveInitial, hist3, hist1, hist2], liveIDs: ["live-1"])
        #expect(model.matchingSessionIDs == ["hist-1"])
        #expect(!model.isSearching)
        #expect(!model.showsSearchSpinner)

        try await waitUntilMainActor { model.matchingSessionIDs == ["hist-1", "hist-3"] }
        #expect(searchCalls.current == 2)
        #expect(model.filteredSessions.map(\.id) == ["hist-3", "hist-1"])
        #expect(!model.showsSearchSpinner)
    }

    @MainActor
    @Test
    func agentHistorySearchPreservesPreviousMatchesAcrossQueryEditsAndOptionToggles() async throws {
        let model = AgentHistorySidebarModel(
            searchRunner: { query, options, records, cached in
                guard let pattern = try? AgentSessionSearchPattern(query: query, options: options) else {
                    return nil
                }
                let matched = Set(records.filter { pattern.matches($0.title) }.map(\.id))
                return AgentHistorySearch.Result(documents: cached, matchingSessionIDs: matched)
            },
            searchDebounceNanoseconds: 40_000_000,
            searchSpinnerDelayNanoseconds: 250_000_000
        )

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let source = AgentSessionRecord.source(forSessionSource: "claude")
        let hist1 = AgentSessionRecord(
            id: "hist-1",
            source: source,
            title: "状态 Alpha",
            transcriptPath: "/tmp/h1.jsonl",
            lastModified: t0.addingTimeInterval(50),
            isRunning: false
        )
        let hist2 = AgentSessionRecord(
            id: "hist-2",
            source: source,
            title: "状态 beta",
            transcriptPath: "/tmp/h2.jsonl",
            lastModified: t0.addingTimeInterval(40),
            isRunning: false
        )
        model.applyScannedSessions([hist1, hist2], liveIDs: [])

        model.searchQuery = "状态"
        try await waitUntilMainActor { model.hasResolvedSearchResults && !model.isSearching }
        #expect(model.matchingSessionIDs == ["hist-1", "hist-2"])

        // Editing the query must retain previous matchingSessionIDs during debounce
        // instead of flashing an empty list or spinner state.
        model.searchQuery = "状态 alpha"
        #expect(model.matchingSessionIDs == ["hist-1", "hist-2"])
        #expect(model.filteredSessions.map(\.id) == ["hist-1", "hist-2"])

        try await waitUntilMainActor { !model.isSearching && model.matchingSessionIDs == ["hist-1"] }
        #expect(model.filteredSessions.map(\.id) == ["hist-1"])

        // Toggling Match Case preserves previous results while updating cleanly.
        model.searchOptions.matchCase = true
        #expect(model.matchingSessionIDs == ["hist-1"])

        try await waitUntilMainActor { !model.isSearching && model.matchingSessionIDs.isEmpty }
        #expect(model.filteredSessions.isEmpty)

        // Clearing search immediately restores the full history list.
        model.searchQuery = ""
        #expect(!model.hasResolvedSearchResults)
        #expect(!model.isSearching)
        #expect(!model.showsSearchSpinner)
        #expect(model.filteredSessions.map(\.id) == ["hist-1", "hist-2"])
    }

    @MainActor
    private func waitUntilMainActor(
        timeout: Duration = .seconds(2),
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                Issue.record("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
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
}
