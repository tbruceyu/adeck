import AppKit
import Foundation
import Testing
@testable import Adeck

@Suite
struct TabResourceMonitorTests {
    @Test
    func formatMemoryScalesUnitsCleanly() {
        #expect(TabResourceFormatter.formatMemory(0) == "0 MB")
        #expect(TabResourceFormatter.formatMemory(512 * 1024) == "< 1 MB")
        #expect(TabResourceFormatter.formatMemory(428 * 1024 * 1024) == "428 MB")
        #expect(TabResourceFormatter.formatMemory(UInt64(1.42 * 1024 * 1024 * 1024)) == "1.42 GB")
        #expect(TabResourceFormatter.formatMemory(UInt64(12.3 * 1024 * 1024 * 1024)) == "12.3 GB")
    }

    @Test
    func formatCPUClampsAndRounds() {
        #expect(TabResourceFormatter.formatCPU(-1.5) == "0.0%")
        #expect(TabResourceFormatter.formatCPU(0.0) == "0.0%")
        #expect(TabResourceFormatter.formatCPU(12.44) == "12.4%")
        #expect(TabResourceFormatter.formatCPU(145.6) == "146%")
    }

    @Test
    func collectTabPIDsWalksUpThroughLoginAndCapturesBackgroundJobs() {
        // Host (100) -> login (200) -> zsh (201) -> foreground claude (202) -> node (203)
        //                                       \-> background vite (204)
        // Unrelated sibling tab: Host (100) -> login (300) -> zsh (301)
        var table = ProcessTreeSampler.ProcessTable()
        let edges: [(pid: pid_t, ppid: pid_t, pgid: pid_t)] = [
            (200, 100, 200),
            (201, 200, 201),
            (202, 201, 202),
            (203, 202, 202),
            (204, 201, 204),
            (300, 100, 300),
            (301, 300, 301),
        ]
        for edge in edges {
            table.parentByPID[edge.pid] = edge.ppid
            table.childrenByPPID[edge.ppid, default: []].append(edge.pid)
            table.pidsByPGID[edge.pgid, default: []].append(edge.pid)
        }

        let collected = ProcessTreeSampler.collectTabPIDs(
            foregroundPIDs: [202],
            hostPID: 100,
            table: table)

        #expect(collected == Set<pid_t>([200, 201, 202, 203, 204]))
    }

    @Test
    func collectTabPIDsMergesSplitPanesWithoutDuplicating() {
        var table = ProcessTreeSampler.ProcessTable()
        let edges: [(pid: pid_t, ppid: pid_t, pgid: pid_t)] = [
            (200, 100, 200),
            (201, 200, 201),
            (300, 100, 300),
            (301, 300, 301),
        ]
        for edge in edges {
            table.parentByPID[edge.pid] = edge.ppid
            table.childrenByPPID[edge.ppid, default: []].append(edge.pid)
            table.pidsByPGID[edge.pgid, default: []].append(edge.pid)
        }

        let collected = ProcessTreeSampler.collectTabPIDs(
            foregroundPIDs: [201, 301],
            hostPID: 100,
            table: table)

        #expect(collected == Set<pid_t>([200, 201, 300, 301]))
    }

    @Test
    func collectTabPIDsStopsAtForeignAdeckBundle() {
        // Release (100) -> login (200) -> zsh (201) -> Debug Adeck (500) -> zsh (501) -> node (502)
        var table = ProcessTreeSampler.ProcessTable()
        let edges: [(pid: pid_t, ppid: pid_t, pgid: pid_t)] = [
            (200, 100, 200),
            (201, 200, 201),
            (500, 201, 500),
            (501, 500, 501),
            (502, 501, 502),
        ]
        for edge in edges {
            table.parentByPID[edge.pid] = edge.ppid
            table.childrenByPPID[edge.ppid, default: []].append(edge.pid)
            table.pidsByPGID[edge.pgid, default: []].append(edge.pid)
        }

        let releaseBinary = "/Applications/Adeck.app/Contents/MacOS/adeck"
        let paths: [pid_t: String] = [
            100: releaseBinary,
            200: "/usr/bin/login",
            201: "/bin/zsh",
            500: "/Users/dev/agentic-tty/out/mac/Adeck.app/Contents/MacOS/adeck",
            501: "/bin/zsh",
            502: "/opt/homebrew/bin/node",
        ]

        let collected = ProcessTreeSampler.collectTabPIDs(
            foregroundPIDs: [500],
            hostPID: 100,
            table: table,
            hostExecutablePath: releaseBinary,
            executablePathProvider: { paths[$0] }
        )

        #expect(collected == Set<pid_t>([200, 201]))
    }

    @Test
    func computeCPUPercentCalculatesDeltaAndNewlySpawnedChildren() {
        let previous = ProcessTreeSampler.RawTabSample(
            uptimeNanos: 1_000_000_000,
            wallTime: 1000.0,
            cpuNanosByPID: [201: 100_000_000],
            memoryBytes: 50_000_000,
            processCount: 1)

        // 1 second later: pid 201 used 250ms CPU, newly spawned pid 202 used 500ms CPU,
        // while pre-existing pid 203 (started before wallTime) should not create a fake spike.
        let current = ProcessTreeSampler.RawTabSample(
            uptimeNanos: 2_000_000_000,
            wallTime: 1001.0,
            cpuNanosByPID: [
                201: 350_000_000,
                202: 500_000_000,
                203: 9_000_000_000,
            ],
            memoryBytes: 120_000_000,
            processCount: 3)

        let startTimes: [pid_t: TimeInterval] = [
            201: 900.0,
            202: 1000.2,
            203: 800.0,
        ]

        let cpu = ProcessTreeSampler.computeCPUPercent(
            previous: previous,
            current: current,
            startTimes: startTimes)

        #expect(cpu != nil)
        #expect(abs((cpu ?? 0) - 75.0) < 0.01)
    }

    @Test
    func computeCPUPercentRequiresMinimumElapsedWindow() {
        let previous = ProcessTreeSampler.RawTabSample(
            uptimeNanos: 1_000_000_000,
            wallTime: 1000.0,
            cpuNanosByPID: [201: 100_000_000],
            memoryBytes: 0,
            processCount: 1)
        let tooSoon = ProcessTreeSampler.RawTabSample(
            uptimeNanos: 1_050_000_000,
            wallTime: 1000.05,
            cpuNanosByPID: [201: 120_000_000],
            memoryBytes: 0,
            processCount: 1)

        #expect(ProcessTreeSampler.computeCPUPercent(
            previous: previous,
            current: tooSoon,
            startTimes: [:]) == nil)
    }

    @Test
    @MainActor
    func overviewSelectionTileClassNamesMatchThumbnailAndNewTabTiles() {
        #expect(TabOverviewMetricsCoordinator.isOverviewSelectionTileClassName("NSVisualTabPickerThumbnailView"))
        #expect(TabOverviewMetricsCoordinator.isOverviewSelectionTileClassName("NSVisualTabPickerNewTabView"))
        #expect(!TabOverviewMetricsCoordinator.isOverviewSelectionTileClassName("NSVisualTabPickerGridView"))
        #expect(!TabOverviewMetricsCoordinator.isOverviewSelectionTileClassName("NSVisualTabPickerSearchField"))
    }

    @Test
    @MainActor
    func overviewTileTargetSelectsTileBodyAndTitleButIgnoresVisibleCloseButton() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let tile = NSView(frame: NSRect(x: 50, y: 50, width: 200, height: 150))
        let snapshotView = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        let titleLabel = NSTextField(labelWithString: "Terminal Tab Prompt")
        titleLabel.frame = NSRect(x: 24, y: 125, width: 150, height: 20)
        let closeButton = NSButton(frame: NSRect(x: 4, y: 126, width: 18, height: 18))
        let closeIcon = NSView(frame: NSRect(x: 2, y: 2, width: 14, height: 14))
        closeButton.addSubview(closeIcon)

        tile.addSubview(snapshotView)
        tile.addSubview(titleLabel)
        tile.addSubview(closeButton)
        root.addSubview(tile)

        let isTile: (NSView) -> Bool = { $0 === tile }

        // Clicking tile body or non-editable title selects the tile (should hide overlay early).
        #expect(TabOverviewMetricsCoordinator.overviewTileTarget(
            forHitView: snapshotView,
            windowPoint: NSPoint(x: 150, y: 100),
            isSelectionTile: isTile) === tile)
        #expect(TabOverviewMetricsCoordinator.overviewTileTarget(
            forHitView: titleLabel,
            windowPoint: NSPoint(x: 150, y: 185),
            isSelectionTile: isTile) === tile)

        // Clicking visible close button (or a subview inside it) must not dismiss overlays.
        #expect(TabOverviewMetricsCoordinator.overviewTileTarget(
            forHitView: closeButton,
            windowPoint: NSPoint(x: 60, y: 184),
            isSelectionTile: isTile) == nil)
        #expect(TabOverviewMetricsCoordinator.overviewTileTarget(
            forHitView: closeIcon,
            windowPoint: NSPoint(x: 60, y: 184),
            isSelectionTile: isTile) == nil)
        // Even if hit-testing returned the tile itself, a point inside a visible button is ignored.
        #expect(TabOverviewMetricsCoordinator.overviewTileTarget(
            forHitView: tile,
            windowPoint: NSPoint(x: 60, y: 184),
            isSelectionTile: isTile) == nil)

        // Once the close button is hidden, clicking that corner selects the tile.
        closeButton.isHidden = true
        #expect(TabOverviewMetricsCoordinator.overviewTileTarget(
            forHitView: tile,
            windowPoint: NSPoint(x: 60, y: 184),
            isSelectionTile: isTile) === tile)

        // Clicking outside any tile does not dismiss overlays.
        #expect(TabOverviewMetricsCoordinator.overviewTileTarget(
            forHitView: root,
            windowPoint: NSPoint(x: 10, y: 10),
            isSelectionTile: isTile) == nil)
    }

    @Test
    @MainActor
    func plainToolTipDistinguishesHibernatedAndRestoredDeferredTabs() {
        let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let deferred = TabDetailSnapshot(
            tabID: ObjectIdentifier(window),
            fullTitle: "Agent Task",
            splitTitles: [],
            directory: "~/project",
            remoteHost: nil,
            hasDeferredSurfaces: true,
            isHibernated: false,
            usage: nil)
        let hibernated = TabDetailSnapshot(
            tabID: ObjectIdentifier(window),
            fullTitle: "Agent Task",
            splitTitles: [],
            directory: "~/project",
            remoteHost: nil,
            hasDeferredSurfaces: true,
            isHibernated: true,
            usage: nil)

        let deferredTip = TabDetailMetadataBuilder.plainToolTip(for: deferred)
        let hibernatedTip = TabDetailMetadataBuilder.plainToolTip(for: hibernated)

        #expect(deferredTip != hibernatedTip)
        #expect(deferredTip.contains(String(localized: "Restored tab (not loaded yet)")))
        #expect(hibernatedTip.contains(String(localized: "Idle Agent sleeping (resources reclaimed)")))
    }

    @Test
    @MainActor
    func tabUsageProjectsUnifiedMemoryIncludingAttributedBuffers() {
        let dummyController = NSObject()
        let controllerID = ObjectIdentifier(dummyController)
        let inputID = GlobalResourceTreeBuilder.terminalInputID(forControllerID: controllerID)
        let groupID = GlobalResourceTreeBuilder.terminalGroupID(forControllerID: controllerID)
        #expect(groupID == "terminal:\(inputID)")

        // A plain window without a BaseTerminalController resolves to nil safely.
        let bareWindow = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        bareWindow.isReleasedWhenClosed = false
        #expect(TabDetailMetadataBuilder.tabUsage(for: bareWindow, from: .empty) == nil)

        // Build a global snapshot where an idle shell tab owns 4 MB process memory + 36 MB
        // GPU/scrollback buffers = 40 MB total, matching the top-right Resources panel.
        var table = ProcessTreeSampler.ProcessTable()
        table.parentByPID[100] = 1
        table.parentByPID[201] = 100
        table.childrenByPPID[100] = [201]
        table.pidsByPGID[201] = [201]
        table.startTimeByPID[100] = 1_700_000_000
        table.startTimeByPID[201] = 1_700_000_000
        table.commByPID[100] = "adeck"
        table.commByPID[201] = "zsh"

        let paths: [pid_t: String] = [
            100: "/Applications/Adeck.app/Contents/MacOS/adeck",
            201: "/bin/zsh",
        ]
        let partition = GlobalResourceTreeBuilder.partitionPIDs(
            hostPID: 100,
            table: table,
            executablePathProvider: { paths[$0] },
            agents: [],
            terminals: [
                TerminalTabProcessInput(
                    id: inputID,
                    title: "picture_books",
                    directoryLabel: "picture_books",
                    foregroundPIDs: [201],
                    gpuMemoryBytes: 30 * 1024 * 1024,
                    terminalMemoryBytes: 6 * 1024 * 1024
                ),
            ]
        )

        let built = GlobalResourceTreeBuilder.build(
            GlobalResourceTreeBuilder.BuildInput(
                hostPID: 100,
                table: table,
                partition: partition,
                usageByPID: [
                    100: .init(memoryBytes: 200 * 1024 * 1024, cpuNanos: 0),
                    201: .init(memoryBytes: 4 * 1024 * 1024, cpuNanos: 0),
                ],
                executablePathByPID: paths,
                previousSample: nil,
                currentUptimeNanos: 1_000_000_000,
                currentWallTime: 1_700_000_010,
                physicalMemoryBytes: 32 * 1024 * 1024 * 1024,
                sampledAt: Date(),
                includeChildRows: false
            )
        )

        let group = built.snapshot.group(id: groupID)
        #expect(group != nil)
        #expect(group?.memoryBytes == 40 * 1024 * 1024)
        #expect(group?.gpuMemoryBytes == 30 * 1024 * 1024)
        #expect(group?.terminalMemoryBytes == 6 * 1024 * 1024)
        #expect(group?.processCount == 1)
        #expect(TabResourceFormatter.formatMemory(group?.memoryBytes ?? 0) == "40 MB")
    }
}
