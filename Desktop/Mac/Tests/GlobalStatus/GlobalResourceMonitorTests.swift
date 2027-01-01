import Foundation
import Testing
@testable import Adeck

@Suite("GlobalResourceMonitor")
struct GlobalResourceMonitorTests {
    private struct TestEdge {
        let pid: pid_t
        let ppid: pid_t
        let pgid: pid_t
        let comm: String
    }

    @Test("agent inside terminal stays in that terminal with GPU/scrollback buffers deducted from Main Process")
    func disjointPIDPartitioningAndBufferAttribution() {
        // Process tree:
        // Host Adeck (100)
        //   ├── Helper watchdog (101)
        //   ├── login (200) -> zsh (201) -> claude (202) -> node tool (203)
        //   └── login (300) -> zsh (301) -> vite dev server (302)
        var table = ProcessTreeSampler.ProcessTable()
        let edges: [TestEdge] = [
            TestEdge(pid: 100, ppid: 1, pgid: 100, comm: "adeck"),
            TestEdge(pid: 101, ppid: 100, pgid: 101, comm: "adeck-bridge"),
            TestEdge(pid: 200, ppid: 100, pgid: 200, comm: "login"),
            TestEdge(pid: 201, ppid: 200, pgid: 201, comm: "zsh"),
            TestEdge(pid: 202, ppid: 201, pgid: 202, comm: "claude"),
            TestEdge(pid: 203, ppid: 202, pgid: 202, comm: "node"),
            TestEdge(pid: 300, ppid: 100, pgid: 300, comm: "login"),
            TestEdge(pid: 301, ppid: 300, pgid: 301, comm: "zsh"),
            TestEdge(pid: 302, ppid: 301, pgid: 302, comm: "node"),
        ]
        for edge in edges {
            table.parentByPID[edge.pid] = edge.ppid
            table.childrenByPPID[edge.ppid, default: []].append(edge.pid)
            table.pidsByPGID[edge.pgid, default: []].append(edge.pid)
            table.startTimeByPID[edge.pid] = 1_700_000_000
            table.commByPID[edge.pid] = edge.comm
        }

        let paths: [pid_t: String] = [
            100: "/Applications/Adeck.app/Contents/MacOS/adeck",
            101: "/Applications/Adeck.app/Contents/MacOS/adeck-bridge",
            200: "/usr/bin/login",
            201: "/bin/zsh",
            202: "/opt/homebrew/bin/claude",
            203: "/opt/homebrew/bin/node",
            300: "/usr/bin/login",
            301: "/bin/zsh",
            302: "/opt/homebrew/bin/node",
        ]

        let agents = [
            TrackedAgentProcessInput(
                sessionID: "sess-1",
                source: "claude",
                displayName: "Claude Code",
                workspaceLabel: "agentic-tty",
                cliPid: 202,
                cliStartTime: Date(timeIntervalSince1970: 1_700_000_000),
                isRemote: false,
                surfaceID: "surf-1"
            ),
        ]
        let alTabID = UUID()
        let terminals = [
            TerminalTabProcessInput(
                id: "tab-1",
                title: "claude",
                directoryLabel: "agentic-tty",
                foregroundPIDs: [202],
                surfaceIDs: ["surf-1"],
                origin: .terminal,
                gpuMemoryBytes: 60_000_000,
                terminalMemoryBytes: 10_000_000
            ),
            TerminalTabProcessInput(
                id: "tab-2",
                title: "vite",
                directoryLabel: "web",
                foregroundPIDs: [302],
                surfaceIDs: ["surf-2"],
                origin: .agenticLauncher,
                launcherTabID: alTabID,
                gpuMemoryBytes: 20_000_000,
                terminalMemoryBytes: 5_000_000
            ),
        ]

        let partition = GlobalResourceTreeBuilder.partitionPIDs(
            hostPID: 100,
            table: table,
            executablePathProvider: { paths[$0] },
            agents: agents,
            terminals: terminals
        )

        // Tab 1 absorbs Claude Code (202, 203) together with its shell (200, 201) and source metadata.
        #expect(partition.agentPartitions.count == 1)
        let agentTerminal = partition.agentPartitions[0]
        #expect(agentTerminal.id == "terminal:tab-1")
        #expect(agentTerminal.brandSource == "claude")
        #expect(agentTerminal.agentLabel == "Claude Code")
        #expect(agentTerminal.pids == Set<pid_t>([200, 201, 202, 203]))
        #expect(agentTerminal.gpuMemoryBytes == 60_000_000)
        #expect(agentTerminal.terminalMemoryBytes == 10_000_000)

        // Tab 2 stays under Other Terminals and keeps its Agentic Launcher origin badge.
        #expect(partition.terminalPartitions.count == 1)
        let tab2 = partition.terminalPartitions[0]
        #expect(tab2.id == "terminal:tab-2")
        #expect(tab2.origin == .agenticLauncher)
        #expect(tab2.launcherTabID == alTabID)
        #expect(tab2.pids == Set<pid_t>([300, 301, 302]))

        // Adeck owns only main process + non-terminal helpers.
        #expect(partition.adeckPIDs == Set<pid_t>([100, 101]))

        // Verify totals remain strictly conserved after deducting 95 MB of surface buffers from Main Process.
        let usageByPID: [pid_t: ProcessTreeSampler.PerPIDUsage] = [
            100: .init(memoryBytes: 300_000_000, cpuNanos: 100_000_000),
            101: .init(memoryBytes: 50_000_000, cpuNanos: 10_000_000),
            200: .init(memoryBytes: 5_000_000, cpuNanos: 0),
            201: .init(memoryBytes: 15_000_000, cpuNanos: 0),
            202: .init(memoryBytes: 200_000_000, cpuNanos: 500_000_000),
            203: .init(memoryBytes: 100_000_000, cpuNanos: 200_000_000),
            300: .init(memoryBytes: 5_000_000, cpuNanos: 0),
            301: .init(memoryBytes: 15_000_000, cpuNanos: 0),
            302: .init(memoryBytes: 80_000_000, cpuNanos: 50_000_000),
        ]

        let built = GlobalResourceTreeBuilder.build(
            GlobalResourceTreeBuilder.BuildInput(
                hostPID: 100,
                table: table,
                partition: partition,
                usageByPID: usageByPID,
                executablePathByPID: paths,
                previousSample: nil,
                currentUptimeNanos: 1_000_000_000,
                currentWallTime: 1_700_000_010,
                physicalMemoryBytes: 48 * 1024 * 1024 * 1024,
                sampledAt: Date(),
                includeChildRows: true
            )
        )

        // Adeck: (300M - 95M) + 50M = 255M
        #expect(built.snapshot.adeckMemoryBytes == 255_000_000)
        // Agents (tab-1): 320M processes + 70M buffers = 390M
        #expect(built.snapshot.agentsMemoryBytes == 390_000_000)
        // Other Terminals (tab-2 AL): 100M processes + 25M buffers = 125M
        #expect(built.snapshot.otherTerminalsMemoryBytes == 125_000_000)
        // Exact OS total: 770M (strictly conserved)
        #expect(built.snapshot.totalMemoryBytes == 770_000_000)
        #expect(built.snapshot.adeckGroup.children.first?.pid == 100)
        #expect(built.snapshot.adeckGroup.children.first?.memoryBytes == 205_000_000)
        #expect(built.snapshot.terminalGroups.first?.children.contains { $0.kind == .gpuBuffer && $0.memoryBytes == 20_000_000 } == true)
        #expect(built.snapshot.terminalGroups.first?.children.contains { $0.kind == .terminalBuffer && $0.memoryBytes == 5_000_000 } == true)

        // Verify canonical snapshot lookup returns identical totals and buffer breakdowns
        // for both agent-hosting terminals and plain terminals.
        let lookedUpAgentTab = built.snapshot.group(id: "terminal:tab-1")
        #expect(lookedUpAgentTab?.memoryBytes == 390_000_000)
        #expect(lookedUpAgentTab?.gpuMemoryBytes == 60_000_000)
        #expect(lookedUpAgentTab?.terminalMemoryBytes == 10_000_000)
        #expect(lookedUpAgentTab?.processCount == 4)

        let lookedUpPlainTab = built.snapshot.group(id: "terminal:tab-2")
        #expect(lookedUpPlainTab?.memoryBytes == 125_000_000)
        #expect(lookedUpPlainTab?.gpuMemoryBytes == 20_000_000)
        #expect(lookedUpPlainTab?.terminalMemoryBytes == 5_000_000)
        #expect(lookedUpPlainTab?.processCount == 3)

        #expect(built.snapshot.group(id: "adeck")?.memoryBytes == 255_000_000)
        #expect(built.snapshot.group(id: "terminal:missing") == nil)
    }

    @Test("AdeckDaemon stays outside regular terminals and scales buffers safely when exceeding host footprint")
    func adeckDaemonTopLevelAndBufferClamping() {
        var table = ProcessTreeSampler.ProcessTable()
        let edges: [TestEdge] = [
            TestEdge(pid: 100, ppid: 1, pgid: 100, comm: "adeck"),
            TestEdge(pid: 400, ppid: 100, pgid: 400, comm: "claude"),
            TestEdge(pid: 401, ppid: 400, pgid: 400, comm: "node"),
            TestEdge(pid: 410, ppid: 100, pgid: 410, comm: "login"),
            TestEdge(pid: 411, ppid: 410, pgid: 411, comm: "zsh"),
            TestEdge(pid: 412, ppid: 411, pgid: 412, comm: "codex"),
        ]
        for edge in edges {
            table.parentByPID[edge.pid] = edge.ppid
            table.childrenByPPID[edge.ppid, default: []].append(edge.pid)
            table.pidsByPGID[edge.pgid, default: []].append(edge.pid)
            table.startTimeByPID[edge.pid] = 1_700_000_000
            table.commByPID[edge.pid] = edge.comm
        }

        let paths: [pid_t: String] = [
            100: "/Applications/Adeck.app/Contents/MacOS/adeck",
            400: "/opt/homebrew/bin/claude",
            401: "/opt/homebrew/bin/node",
            410: "/usr/bin/login",
            411: "/bin/zsh",
            412: "/opt/homebrew/bin/codex",
        ]

        let adeckDaemonInput = AdeckDaemonResourceInput(
            headlessPIDs: [400],
            childTabForegroundPIDs: [412],
            childTabSurfaceIDs: ["super-surf-1"],
            childTabCount: 1,
            gpuMemoryBytes: 80_000_000,
            terminalMemoryBytes: 20_000_000
        )

        let partition = GlobalResourceTreeBuilder.partitionPIDs(
            hostPID: 100,
            table: table,
            executablePathProvider: { paths[$0] },
            agents: [],
            terminals: [],
            adeckDaemon: adeckDaemonInput
        )

        #expect(partition.agentPartitions.count == 1)
        let superGroup = partition.agentPartitions[0]
        #expect(superGroup.id == "adeck-daemon")
        #expect(superGroup.origin == .adeckDaemon)
        #expect(superGroup.pids == Set<pid_t>([400, 401, 410, 411, 412]))
        #expect(partition.terminalPartitions.isEmpty)

        // Host footprint (50M) is smaller than raw reported buffers (100M) -> clamp cleanly without overflow.
        let usageByPID: [pid_t: ProcessTreeSampler.PerPIDUsage] = [
            100: .init(memoryBytes: 50_000_000, cpuNanos: 0),
            400: .init(memoryBytes: 100_000_000, cpuNanos: 0),
            401: .init(memoryBytes: 20_000_000, cpuNanos: 0),
            410: .init(memoryBytes: 2_000_000, cpuNanos: 0),
            411: .init(memoryBytes: 3_000_000, cpuNanos: 0),
            412: .init(memoryBytes: 75_000_000, cpuNanos: 0),
        ]

        let built = GlobalResourceTreeBuilder.build(
            GlobalResourceTreeBuilder.BuildInput(
                hostPID: 100,
                table: table,
                partition: partition,
                usageByPID: usageByPID,
                executablePathByPID: paths,
                previousSample: nil,
                currentUptimeNanos: 1_000_000_000,
                currentWallTime: 1_700_000_010,
                physicalMemoryBytes: 48 * 1024 * 1024 * 1024,
                sampledAt: Date(),
                includeChildRows: true
            )
        )

        #expect(built.snapshot.adeckMemoryBytes == 0)
        #expect(built.snapshot.agentsMemoryBytes == 250_000_000)
        #expect(built.snapshot.totalMemoryBytes == 250_000_000)
    }

    @Test("PID reuse guard rejects stale agent session whose start time drifted")
    func pidReuseGuardRejectsMismatchedStartTime() {
        var table = ProcessTreeSampler.ProcessTable()
        table.parentByPID[100] = 1
        table.parentByPID[202] = 100
        table.childrenByPPID[100] = [202]
        table.startTimeByPID[202] = 1_700_005_000 // Recycled much later

        let staleAgent = TrackedAgentProcessInput(
            sessionID: "stale",
            source: "claude",
            displayName: "Claude Code",
            workspaceLabel: nil,
            cliPid: 202,
            cliStartTime: Date(timeIntervalSince1970: 1_700_000_000),
            isRemote: false
        )

        let partition = GlobalResourceTreeBuilder.partitionPIDs(
            hostPID: 100,
            table: table,
            executablePathProvider: { pid in
                pid == 100
                    ? "/Applications/Adeck.app/Contents/MacOS/adeck"
                    : "/opt/homebrew/bin/claude"
            },
            agents: [staleAgent],
            terminals: []
        )

        #expect(partition.agentPartitions.isEmpty)
    }

    @Test("tracked agents outside this host process tree are never claimed")
    func ignoresTrackedAgentsOutsideHostProcessTree() {
        // Release Adeck (100) vs independent Debug Adeck (500) -> claude (502) -> node (503).
        var table = ProcessTreeSampler.ProcessTable()
        let edges: [TestEdge] = [
            TestEdge(pid: 100, ppid: 1, pgid: 100, comm: "adeck"),
            TestEdge(pid: 500, ppid: 1, pgid: 500, comm: "adeck"),
            TestEdge(pid: 501, ppid: 500, pgid: 501, comm: "zsh"),
            TestEdge(pid: 502, ppid: 501, pgid: 502, comm: "claude"),
            TestEdge(pid: 503, ppid: 502, pgid: 502, comm: "node"),
        ]
        for edge in edges {
            table.parentByPID[edge.pid] = edge.ppid
            table.childrenByPPID[edge.ppid, default: []].append(edge.pid)
            table.pidsByPGID[edge.pgid, default: []].append(edge.pid)
            table.startTimeByPID[edge.pid] = 1_700_000_000
            table.commByPID[edge.pid] = edge.comm
        }

        let paths: [pid_t: String] = [
            100: "/Applications/Adeck.app/Contents/MacOS/adeck",
            500: "/Users/dev/agentic-tty/out/mac/Adeck.app/Contents/MacOS/adeck",
            501: "/bin/zsh",
            502: "/opt/homebrew/bin/claude",
            503: "/opt/homebrew/bin/node",
        ]

        let leakedAgent = TrackedAgentProcessInput(
            sessionID: "debug-session",
            source: "claude",
            displayName: "Claude Code",
            workspaceLabel: "agentic-tty",
            cliPid: 502,
            cliStartTime: Date(timeIntervalSince1970: 1_700_000_000),
            isRemote: false
        )

        let partition = GlobalResourceTreeBuilder.partitionPIDs(
            hostPID: 100,
            table: table,
            executablePathProvider: { paths[$0] },
            agents: [leakedAgent],
            terminals: []
        )

        #expect(partition.agentPartitions.isEmpty)
        #expect(partition.adeckPIDs == Set<pid_t>([100]))
        #expect(!partition.allPIDs.contains(502))
        #expect(!partition.allPIDs.contains(503))
    }

    @Test("nested foreign Adeck bundle is excluded while same-bundle helpers stay attributed")
    func excludesNestedForeignAdeckInstanceWhileKeepingSameBundleHelpers() {
        // Release Adeck (100)
        //   ├── Same-bundle preview helper (101)
        //   └── login (200) -> zsh (201) -> Debug Adeck (500)
        //                                     ├── Debug preview helper (505)
        //                                     └── login (501) -> zsh (502) -> claude (503) -> node (504)
        var table = ProcessTreeSampler.ProcessTable()
        let edges: [TestEdge] = [
            TestEdge(pid: 100, ppid: 1, pgid: 100, comm: "adeck"),
            TestEdge(pid: 101, ppid: 100, pgid: 101, comm: "adeck"),
            TestEdge(pid: 200, ppid: 100, pgid: 200, comm: "login"),
            TestEdge(pid: 201, ppid: 200, pgid: 201, comm: "zsh"),
            TestEdge(pid: 500, ppid: 201, pgid: 500, comm: "adeck"),
            TestEdge(pid: 505, ppid: 500, pgid: 505, comm: "adeck"),
            TestEdge(pid: 501, ppid: 500, pgid: 501, comm: "login"),
            TestEdge(pid: 502, ppid: 501, pgid: 502, comm: "zsh"),
            TestEdge(pid: 503, ppid: 502, pgid: 503, comm: "claude"),
            TestEdge(pid: 504, ppid: 503, pgid: 503, comm: "node"),
        ]
        for edge in edges {
            table.parentByPID[edge.pid] = edge.ppid
            table.childrenByPPID[edge.ppid, default: []].append(edge.pid)
            table.pidsByPGID[edge.pgid, default: []].append(edge.pid)
            table.startTimeByPID[edge.pid] = 1_700_000_000
            table.commByPID[edge.pid] = edge.comm
        }

        let releaseBinary = "/Applications/Adeck.app/Contents/MacOS/adeck"
        let debugBinary = "/Users/dev/agentic-tty/out/mac/Adeck.app/Contents/MacOS/adeck"
        let paths: [pid_t: String] = [
            100: releaseBinary,
            101: releaseBinary,
            200: "/usr/bin/login",
            201: "/bin/zsh",
            500: debugBinary,
            505: debugBinary,
            501: "/usr/bin/login",
            502: "/bin/zsh",
            503: "/opt/homebrew/bin/claude",
            504: "/opt/homebrew/bin/node",
        ]

        let debugTrackedAgent = TrackedAgentProcessInput(
            sessionID: "debug-nested",
            source: "claude",
            displayName: "Claude Code",
            workspaceLabel: "agentic-tty",
            cliPid: 503,
            cliStartTime: Date(timeIntervalSince1970: 1_700_000_000),
            isRemote: false
        )
        let releaseTab = TerminalTabProcessInput(
            id: "release-tab",
            title: "adeck",
            directoryLabel: "agentic-tty",
            foregroundPIDs: [500]
        )

        let partition = GlobalResourceTreeBuilder.partitionPIDs(
            hostPID: 100,
            table: table,
            executablePathProvider: { paths[$0] },
            agents: [debugTrackedAgent],
            terminals: [releaseTab]
        )

        #expect(partition.adeckPIDs == Set<pid_t>([100, 101]))
        #expect(partition.agentPartitions.isEmpty)
        #expect(partition.terminalPartitions.count == 1)
        #expect(partition.terminalPartitions[0].pids == Set<pid_t>([200, 201]))
        #expect(partition.allPIDs.isDisjoint(with: Set<pid_t>([500, 501, 502, 503, 504, 505])))
    }

    @Test("CPU delta computation and group sorting work accurately")
    func cpuDeltaAndSorting() {
        var table = ProcessTreeSampler.ProcessTable()
        table.parentByPID[100] = 1
        table.startTimeByPID[100] = 1_700_000_000

        let partition = GlobalResourceTreeBuilder.PartitionResult(
            adeckPIDs: [100],
            agentPartitions: [],
            terminalPartitions: []
        )

        let prev = GlobalResourceTreeBuilder.RawSampleState(
            uptimeNanos: 1_000_000_000,
            wallTime: 1_700_000_010,
            cpuNanosByPID: [100: 500_000_000]
        )

        // 250ms CPU over 1000ms elapsed = 25% CPU
        let built = GlobalResourceTreeBuilder.build(
            GlobalResourceTreeBuilder.BuildInput(
                hostPID: 100,
                table: table,
                partition: partition,
                usageByPID: [100: .init(memoryBytes: 100_000_000, cpuNanos: 750_000_000)],
                executablePathByPID: [:],
                previousSample: prev,
                currentUptimeNanos: 2_000_000_000,
                currentWallTime: 1_700_000_011,
                physicalMemoryBytes: 16 * 1024 * 1024 * 1024,
                sampledAt: Date(),
                includeChildRows: false
            )
        )

        let cpu = built.snapshot.adeckGroup.cpuPercent ?? -1
        #expect(abs(cpu - 25.0) < 0.1)

        let g1 = ResourceGroupRow(
            id: "1", category: .agents, title: "A", subtitle: nil,
            brandSource: "claude", sessionID: nil, cpuPercent: 5,
            memoryBytes: 400, processCount: 1, children: []
        )
        let g2 = ResourceGroupRow(
            id: "2", category: .agents, title: "B", subtitle: nil,
            brandSource: "codex", sessionID: nil, cpuPercent: 40,
            memoryBytes: 100, processCount: 1, children: []
        )
        #expect(GlobalResourceTreeBuilder.sortGroups([g1, g2], by: .memory, ascending: false).map(\.id) == ["1", "2"])
        #expect(GlobalResourceTreeBuilder.sortGroups([g1, g2], by: .cpu, ascending: false).map(\.id) == ["2", "1"])
        #expect(GlobalResourceTreeBuilder.formatTitlebarMemory(1_288_490_188) == "1.2G")
        #expect(GlobalResourceTreeBuilder.formatTitlebarCPU(0.0) == "0%")
        #expect(GlobalResourceTreeBuilder.formatTitlebarCPU(0.4) == "<1%")
        #expect(GlobalResourceTreeBuilder.formatTitlebarCPU(9.3) == "9.3%")
        #expect(GlobalResourceTreeBuilder.formatTitlebarCPU(12.4) == "12%")
        #expect(GlobalResourceTreeBuilder.formatTitlebarCPU(145.6) == "146%")
        #expect(GlobalResourceTreeBuilder.formatCompactCPU(0.4) == "<1%")
        #expect(TitlebarResourceMetric.memory.toggled() == .cpu)
        #expect(TitlebarResourceMetric.cpu.toggled() == .memory)
    }

    @Test("consumer registration coordinates polling interval and child-row demand")
    @MainActor
    func consumerPollingCadenceAndChildRowDemand() {
        let monitor = GlobalResourceMonitor()
        #expect(monitor.activePollingInterval == GlobalResourceMonitor.closedInterval)
        #expect(!monitor.wantsChildRows)

        // Resources panel alone -> detailed cadence + child rows.
        monitor.setDetailedMode(true)
        #expect(monitor.activePollingInterval == GlobalResourceMonitor.detailedInterval)
        #expect(monitor.wantsChildRows)

        // Adding a tab hover consumer keeps child rows enabled and uses the faster live interval.
        monitor.setConsumer("tabHoverDetail", mode: .liveSummary)
        #expect(monitor.activePollingInterval == GlobalResourceMonitor.liveSummaryInterval)
        #expect(monitor.wantsChildRows)

        // Closing the Resources panel while hover remains active drops child rows but keeps fast polling.
        monitor.setDetailedMode(false)
        #expect(monitor.activePollingInterval == GlobalResourceMonitor.liveSummaryInterval)
        #expect(!monitor.wantsChildRows)

        // Detaching the final consumer returns cleanly to the idle cadence.
        monitor.setConsumer("tabHoverDetail", mode: nil)
        #expect(monitor.activePollingInterval == GlobalResourceMonitor.closedInterval)
        #expect(!monitor.wantsChildRows)
    }

    @Test("CPU overview totals conserve across buckets and survive sub-100ms resamples")
    func cpuOverviewConservationAndRapidResamplePreservation() {
        var table = ProcessTreeSampler.ProcessTable()
        let edges: [TestEdge] = [
            TestEdge(pid: 100, ppid: 1, pgid: 100, comm: "adeck"),
            TestEdge(pid: 200, ppid: 100, pgid: 200, comm: "claude"),
            TestEdge(pid: 300, ppid: 100, pgid: 300, comm: "zsh"),
        ]
        for edge in edges {
            table.parentByPID[edge.pid] = edge.ppid
            table.childrenByPPID[edge.ppid, default: []].append(edge.pid)
            table.pidsByPGID[edge.pgid, default: []].append(edge.pid)
            table.startTimeByPID[edge.pid] = 1_700_000_000
            table.commByPID[edge.pid] = edge.comm
        }

        let partition = GlobalResourceTreeBuilder.PartitionResult(
            adeckPIDs: [100],
            agentPartitions: [
                .init(
                    id: "terminal:tab-1",
                    origin: .terminal,
                    sessionID: "sess-1",
                    brandSource: "claude",
                    agentLabel: "Claude Code",
                    title: "claude",
                    subtitle: "repo",
                    pids: [200]
                ),
            ],
            terminalPartitions: [
                .init(
                    id: "terminal:tab-2",
                    origin: .terminal,
                    title: "zsh",
                    subtitle: "repo",
                    pids: [300]
                ),
            ]
        )

        let baseline = GlobalResourceTreeBuilder.RawSampleState(
            uptimeNanos: 1_000_000_000,
            wallTime: 1_700_000_010,
            cpuNanosByPID: [
                100: 100_000_000,
                200: 200_000_000,
                300: 50_000_000,
            ]
        )

        // Over 1s: pid 100 +100ms (10%), pid 200 +500ms (50%), pid 300 +50ms (5%) => total 65%.
        let firstMeasured = GlobalResourceTreeBuilder.build(
            GlobalResourceTreeBuilder.BuildInput(
                hostPID: 100,
                table: table,
                partition: partition,
                usageByPID: [
                    100: .init(memoryBytes: 100_000_000, cpuNanos: 200_000_000),
                    200: .init(memoryBytes: 200_000_000, cpuNanos: 700_000_000),
                    300: .init(memoryBytes: 50_000_000, cpuNanos: 100_000_000),
                ],
                executablePathByPID: [:],
                previousSample: baseline,
                currentUptimeNanos: 2_000_000_000,
                currentWallTime: 1_700_000_011,
                physicalMemoryBytes: 16 * 1024 * 1024 * 1024,
                logicalCPUCount: 10,
                sampledAt: Date(),
                includeChildRows: false
            )
        )

        let snap1 = firstMeasured.snapshot
        #expect(snap1.logicalCPUCount == 10)
        #expect(snap1.maxCPUPercent == 1_000.0)
        #expect(abs((snap1.adeckCPUPercent ?? -1) - 10.0) < 0.1)
        #expect(abs((snap1.agentsCPUPercent ?? -1) - 50.0) < 0.1)
        #expect(abs((snap1.otherTerminalsCPUPercent ?? -1) - 5.0) < 0.1)
        #expect(abs((snap1.totalCPUPercent ?? -1) - 65.0) < 0.1)

        // A rapid resample 40ms later (< 100ms threshold) must preserve the previous valid
        // CPU readings instead of flashing `nil` and must keep the earlier baseline intact.
        let rapidResample = GlobalResourceTreeBuilder.build(
            GlobalResourceTreeBuilder.BuildInput(
                hostPID: 100,
                table: table,
                partition: partition,
                usageByPID: [
                    100: .init(memoryBytes: 100_000_000, cpuNanos: 204_000_000),
                    200: .init(memoryBytes: 200_000_000, cpuNanos: 720_000_000),
                    300: .init(memoryBytes: 50_000_000, cpuNanos: 102_000_000),
                ],
                executablePathByPID: [:],
                previousSample: firstMeasured.nextSample,
                currentUptimeNanos: 2_040_000_000,
                currentWallTime: 1_700_000_011.04,
                physicalMemoryBytes: 16 * 1024 * 1024 * 1024,
                logicalCPUCount: 10,
                sampledAt: Date(),
                includeChildRows: false
            )
        )

        #expect(abs((rapidResample.snapshot.totalCPUPercent ?? -1) - 65.0) < 0.1)
        #expect(rapidResample.nextSample.uptimeNanos == firstMeasured.nextSample.uptimeNanos)
    }
}
