#if os(macOS)
import AppKit
import AdeckHUD
import AdeckCore
import Darwin
import Foundation

/// Column used to sort groups and child rows in the Resources view.
enum ResourceSortColumn: String, CaseIterable, Sendable {
    case name
    case cpu
    case memory
}

/// Top-level resource attribution bucket.
enum ResourceCategory: String, Sendable {
    case adeck
    case agents
    case otherTerminals
}

/// Identifies the origin of a resource group for badging and click-to-focus routing.
enum ResourceGroupOrigin: String, Equatable, Sendable {
    case app
    case terminal
    case agenticLauncher
    case quickTerminal
    case adeckDaemon
    case standaloneAgent
}

/// Distinguishes OS child processes from attributed in-host GPU/terminal buffers.
enum ResourceRowKind: String, Equatable, Sendable {
    case process
    case gpuBuffer
    case terminalBuffer
}

/// One process or attributed buffer row inside an expandable resource group.
struct ResourceProcessRow: Identifiable, Equatable, Sendable {
    let id: String
    let pid: pid_t
    let kind: ResourceRowKind
    let name: String
    let executablePath: String?
    let startTime: Double?
    let cpuPercent: Double?
    let memoryBytes: UInt64

    init(
        id: String,
        pid: pid_t,
        kind: ResourceRowKind = .process,
        name: String,
        executablePath: String? = nil,
        startTime: Double? = nil,
        cpuPercent: Double?,
        memoryBytes: UInt64
    ) {
        self.id = id
        self.pid = pid
        self.kind = kind
        self.name = name
        self.executablePath = executablePath
        self.startTime = startTime
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
    }
}

/// One expandable top-level row in the Resources tree (`Adeck`, `AdeckDaemon`,
/// a standalone Agent, or a terminal tab with its embedded Agent/buffers).
struct ResourceGroupRow: Identifiable, Equatable, Sendable {
    let id: String
    let category: ResourceCategory
    let origin: ResourceGroupOrigin
    let title: String
    let subtitle: String?
    let workingDirectory: String?
    let statusLabel: String?
    let brandSource: String?
    let agentLabel: String?
    let sessionID: String?
    let launcherTabID: UUID?
    let cpuPercent: Double?
    let memoryBytes: UInt64
    let gpuMemoryBytes: UInt64
    let terminalMemoryBytes: UInt64
    let processCount: Int
    let children: [ResourceProcessRow]

    init(
        id: String,
        category: ResourceCategory,
        origin: ResourceGroupOrigin = .terminal,
        title: String,
        subtitle: String?,
        workingDirectory: String? = nil,
        statusLabel: String? = nil,
        brandSource: String?,
        agentLabel: String? = nil,
        sessionID: String?,
        launcherTabID: UUID? = nil,
        cpuPercent: Double?,
        memoryBytes: UInt64,
        gpuMemoryBytes: UInt64 = 0,
        terminalMemoryBytes: UInt64 = 0,
        processCount: Int,
        children: [ResourceProcessRow]
    ) {
        self.id = id
        self.category = category
        self.origin = origin
        self.title = title
        self.subtitle = subtitle
        self.workingDirectory = workingDirectory
        self.statusLabel = statusLabel
        self.brandSource = brandSource
        self.agentLabel = agentLabel
        self.sessionID = sessionID
        self.launcherTabID = launcherTabID
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
        self.gpuMemoryBytes = gpuMemoryBytes
        self.terminalMemoryBytes = terminalMemoryBytes
        self.processCount = processCount
        self.children = children
    }
}

/// Complete point-in-time resource snapshot displayed by the capsule, Resources tab,
/// left-rail tab hover cards, and Tab Overview.
struct GlobalResourceSnapshot: Equatable, Sendable {
    let sampledAt: Date
    let physicalMemoryBytes: UInt64
    let logicalCPUCount: Int
    let adeckMemoryBytes: UInt64
    let agentsMemoryBytes: UInt64
    let otherTerminalsMemoryBytes: UInt64
    let totalCPUPercent: Double?
    let adeckGroup: ResourceGroupRow
    let agentGroups: [ResourceGroupRow]
    let terminalGroups: [ResourceGroupRow]

    init(
        sampledAt: Date,
        physicalMemoryBytes: UInt64,
        logicalCPUCount: Int = max(1, ProcessInfo.processInfo.activeProcessorCount),
        adeckMemoryBytes: UInt64,
        agentsMemoryBytes: UInt64,
        otherTerminalsMemoryBytes: UInt64,
        totalCPUPercent: Double?,
        adeckGroup: ResourceGroupRow,
        agentGroups: [ResourceGroupRow],
        terminalGroups: [ResourceGroupRow]
    ) {
        self.sampledAt = sampledAt
        self.physicalMemoryBytes = physicalMemoryBytes
        self.logicalCPUCount = max(1, logicalCPUCount)
        self.adeckMemoryBytes = adeckMemoryBytes
        self.agentsMemoryBytes = agentsMemoryBytes
        self.otherTerminalsMemoryBytes = otherTerminalsMemoryBytes
        self.totalCPUPercent = totalCPUPercent
        self.adeckGroup = adeckGroup
        self.agentGroups = agentGroups
        self.terminalGroups = terminalGroups
    }

    var totalMemoryBytes: UInt64 {
        adeckMemoryBytes &+ agentsMemoryBytes &+ otherTerminalsMemoryBytes
    }

    /// Total logical CPU capacity in per-core percent (e.g. 10 cores = 1000%).
    var maxCPUPercent: Double {
        Double(max(1, logicalCPUCount)) * 100.0
    }

    var adeckCPUPercent: Double? {
        adeckGroup.cpuPercent
    }

    var agentsCPUPercent: Double? {
        guard totalCPUPercent != nil else { return nil }
        return agentGroups.compactMap(\.cpuPercent).reduce(0.0, +)
    }

    var otherTerminalsCPUPercent: Double? {
        guard totalCPUPercent != nil else { return nil }
        return terminalGroups.compactMap(\.cpuPercent).reduce(0.0, +)
    }

    /// Looks up any resource group by its canonical group ID (for example,
    /// `GlobalResourceTreeBuilder.terminalGroupID(for:)`).
    func group(id: String) -> ResourceGroupRow? {
        if adeckGroup.id == id {
            return adeckGroup
        }
        if let agentMatch = agentGroups.first(where: { $0.id == id }) {
            return agentMatch
        }
        return terminalGroups.first(where: { $0.id == id })
    }

    static let empty = GlobalResourceSnapshot(
        sampledAt: .distantPast,
        physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
        adeckMemoryBytes: 0,
        agentsMemoryBytes: 0,
        otherTerminalsMemoryBytes: 0,
        totalCPUPercent: nil,
        adeckGroup: ResourceGroupRow(
            id: "adeck",
            category: .adeck,
            origin: .app,
            title: "Adeck",
            subtitle: nil,
            brandSource: nil,
            agentLabel: nil,
            sessionID: nil,
            launcherTabID: nil,
            cpuPercent: nil,
            memoryBytes: 0,
            processCount: 0,
            children: []
        ),
        agentGroups: [],
        terminalGroups: []
    )
}

/// Main-actor captured metadata for a live tracked AI agent session.
struct TrackedAgentProcessInput: Sendable {
    let sessionID: String
    let source: String
    let displayName: String
    let sessionTitle: String?
    let statusLabel: String?
    let workspaceLabel: String?
    let workingDirectory: String?
    let cliPid: pid_t?
    let cliStartTime: Date?
    let isRemote: Bool
    let surfaceID: String?

    init(
        sessionID: String,
        source: String,
        displayName: String,
        sessionTitle: String? = nil,
        statusLabel: String? = nil,
        workspaceLabel: String?,
        workingDirectory: String? = nil,
        cliPid: pid_t?,
        cliStartTime: Date?,
        isRemote: Bool,
        surfaceID: String? = nil
    ) {
        self.sessionID = sessionID
        self.source = source
        self.displayName = displayName
        self.sessionTitle = sessionTitle
        self.statusLabel = statusLabel
        self.workspaceLabel = workspaceLabel
        self.workingDirectory = workingDirectory
        self.cliPid = cliPid
        self.cliStartTime = cliStartTime
        self.isRemote = isRemote
        self.surfaceID = surfaceID
    }
}

/// Main-actor captured metadata for a live terminal tab (regular, AL, or Quick Terminal).
struct TerminalTabProcessInput: Sendable {
    let id: String
    let title: String
    let directoryLabel: String?
    let workingDirectory: String?
    let foregroundPIDs: [pid_t]
    let surfaceIDs: Set<String>
    let origin: ResourceGroupOrigin
    let launcherTabID: UUID?
    let gpuMemoryBytes: UInt64
    let terminalMemoryBytes: UInt64

    init(
        id: String,
        title: String,
        directoryLabel: String?,
        workingDirectory: String? = nil,
        foregroundPIDs: [pid_t],
        surfaceIDs: Set<String> = [],
        origin: ResourceGroupOrigin = .terminal,
        launcherTabID: UUID? = nil,
        gpuMemoryBytes: UInt64 = 0,
        terminalMemoryBytes: UInt64 = 0
    ) {
        self.id = id
        self.title = title
        self.directoryLabel = directoryLabel
        self.workingDirectory = workingDirectory
        self.foregroundPIDs = foregroundPIDs
        self.surfaceIDs = surfaceIDs
        self.origin = origin
        self.launcherTabID = launcherTabID
        self.gpuMemoryBytes = gpuMemoryBytes
        self.terminalMemoryBytes = terminalMemoryBytes
    }
}

/// Main-actor captured metadata for AdeckDaemon's headless driver runs and embedded child tabs.
struct AdeckDaemonResourceInput: Sendable {
    let headlessPIDs: [pid_t]
    let childTabForegroundPIDs: [pid_t]
    let childTabSurfaceIDs: Set<String>
    let childTabCount: Int
    let gpuMemoryBytes: UInt64
    let terminalMemoryBytes: UInt64

    static let empty = AdeckDaemonResourceInput(
        headlessPIDs: [],
        childTabForegroundPIDs: [],
        childTabSurfaceIDs: [],
        childTabCount: 0,
        gpuMemoryBytes: 0,
        terminalMemoryBytes: 0
    )
}

/// Pure, unit-testable process-tree partitioning and resource aggregation engine.
enum GlobalResourceTreeBuilder {
    /// Canonical `TerminalTabProcessInput.id` for a live `BaseTerminalController`.
    static func terminalInputID(forControllerID id: ObjectIdentifier) -> String {
        String(UInt(bitPattern: id))
    }

    /// Canonical `ResourceGroupRow.id` for a live `BaseTerminalController`.
    static func terminalGroupID(forControllerID id: ObjectIdentifier) -> String {
        "terminal:\(terminalInputID(forControllerID: id))"
    }

    @MainActor
    static func terminalGroupID(for controller: BaseTerminalController) -> String {
        terminalGroupID(forControllerID: ObjectIdentifier(controller))
    }

    struct RawSampleState: Sendable {
        let uptimeNanos: UInt64
        let wallTime: TimeInterval
        let cpuNanosByPID: [pid_t: UInt64]
        let lastCPUPercentByPID: [pid_t: Double]?

        init(
            uptimeNanos: UInt64,
            wallTime: TimeInterval,
            cpuNanosByPID: [pid_t: UInt64],
            lastCPUPercentByPID: [pid_t: Double]? = nil
        ) {
            self.uptimeNanos = uptimeNanos
            self.wallTime = wallTime
            self.cpuNanosByPID = cpuNanosByPID
            self.lastCPUPercentByPID = lastCPUPercentByPID
        }
    }

    struct AgentPartition: Equatable, Sendable {
        let id: String
        let origin: ResourceGroupOrigin
        let sessionID: String?
        let launcherTabID: UUID?
        let brandSource: String?
        let agentLabel: String?
        let title: String
        let subtitle: String?
        let workingDirectory: String?
        let statusLabel: String?
        let pids: Set<pid_t>
        let gpuMemoryBytes: UInt64
        let terminalMemoryBytes: UInt64

        init(
            id: String,
            origin: ResourceGroupOrigin = .standaloneAgent,
            sessionID: String?,
            launcherTabID: UUID? = nil,
            brandSource: String?,
            agentLabel: String? = nil,
            title: String,
            subtitle: String?,
            workingDirectory: String? = nil,
            statusLabel: String? = nil,
            pids: Set<pid_t>,
            gpuMemoryBytes: UInt64 = 0,
            terminalMemoryBytes: UInt64 = 0
        ) {
            self.id = id
            self.origin = origin
            self.sessionID = sessionID
            self.launcherTabID = launcherTabID
            self.brandSource = brandSource
            self.agentLabel = agentLabel
            self.title = title
            self.subtitle = subtitle
            self.workingDirectory = workingDirectory
            self.statusLabel = statusLabel
            self.pids = pids
            self.gpuMemoryBytes = gpuMemoryBytes
            self.terminalMemoryBytes = terminalMemoryBytes
        }
    }

    struct TerminalPartition: Equatable, Sendable {
        let id: String
        let origin: ResourceGroupOrigin
        let launcherTabID: UUID?
        let title: String
        let subtitle: String?
        let workingDirectory: String?
        let pids: Set<pid_t>
        let gpuMemoryBytes: UInt64
        let terminalMemoryBytes: UInt64

        init(
            id: String,
            origin: ResourceGroupOrigin = .terminal,
            launcherTabID: UUID? = nil,
            title: String,
            subtitle: String?,
            workingDirectory: String? = nil,
            pids: Set<pid_t>,
            gpuMemoryBytes: UInt64 = 0,
            terminalMemoryBytes: UInt64 = 0
        ) {
            self.id = id
            self.origin = origin
            self.launcherTabID = launcherTabID
            self.title = title
            self.subtitle = subtitle
            self.workingDirectory = workingDirectory
            self.pids = pids
            self.gpuMemoryBytes = gpuMemoryBytes
            self.terminalMemoryBytes = terminalMemoryBytes
        }
    }

    struct PartitionResult: Equatable, Sendable {
        let adeckPIDs: Set<pid_t>
        let agentPartitions: [AgentPartition]
        let terminalPartitions: [TerminalPartition]

        var allPIDs: Set<pid_t> {
            var combined = adeckPIDs
            for group in agentPartitions {
                combined.formUnion(group.pids)
            }
            for group in terminalPartitions {
                combined.formUnion(group.pids)
            }
            return combined
        }
    }

    struct BuildInput: Sendable {
        let hostPID: pid_t
        let table: ProcessTreeSampler.ProcessTable
        let partition: PartitionResult
        let usageByPID: [pid_t: ProcessTreeSampler.PerPIDUsage]
        let executablePathByPID: [pid_t: String]
        let previousSample: RawSampleState?
        let currentUptimeNanos: UInt64
        let currentWallTime: TimeInterval
        let physicalMemoryBytes: UInt64
        let logicalCPUCount: Int
        let sampledAt: Date
        let includeChildRows: Bool

        init(
            hostPID: pid_t,
            table: ProcessTreeSampler.ProcessTable,
            partition: PartitionResult,
            usageByPID: [pid_t: ProcessTreeSampler.PerPIDUsage],
            executablePathByPID: [pid_t: String],
            previousSample: RawSampleState?,
            currentUptimeNanos: UInt64,
            currentWallTime: TimeInterval,
            physicalMemoryBytes: UInt64,
            logicalCPUCount: Int = max(1, ProcessInfo.processInfo.activeProcessorCount),
            sampledAt: Date,
            includeChildRows: Bool
        ) {
            self.hostPID = hostPID
            self.table = table
            self.partition = partition
            self.usageByPID = usageByPID
            self.executablePathByPID = executablePathByPID
            self.previousSample = previousSample
            self.currentUptimeNanos = currentUptimeNanos
            self.currentWallTime = currentWallTime
            self.physicalMemoryBytes = physicalMemoryBytes
            self.logicalCPUCount = max(1, logicalCPUCount)
            self.sampledAt = sampledAt
            self.includeChildRows = includeChildRows
        }
    }

    /// Partitions processes into strictly disjoint groups:
    /// 1. `AdeckDaemon` (top-level group outside regular terminals, combining headless runs and embedded child tabs)
    /// 2. Live Terminal Tabs (normal, AL, Quick Terminal) — absorbing any Agent running inside that tab together with its GPU/terminal buffers
    /// 3. Standalone / headless Agents not belonging to any live terminal tab
    /// 4. `Adeck` (`hostPID` + remaining non-terminal, non-agent descendants)
    static func partitionPIDs(
        hostPID: pid_t,
        table: ProcessTreeSampler.ProcessTable,
        executablePathProvider: (pid_t) -> String?,
        agents: [TrackedAgentProcessInput],
        terminals: [TerminalTabProcessInput],
        adeckDaemon: AdeckDaemonResourceInput = .empty
    ) -> PartitionResult {
        let hostExecutablePath = executablePathProvider(hostPID)
        func isForeignHost(_ pid: pid_t) -> Bool {
            ProcessTreeSampler.isForeignAdeckHost(
                pid: pid,
                hostPID: hostPID,
                hostExecutablePath: hostExecutablePath,
                executablePathProvider: executablePathProvider
            )
        }

        let hostDescendants = collectDescendants(
            roots: [hostPID],
            childrenByPPID: table.childrenByPPID,
            excluding: isForeignHost
        )
        var claimedPIDs = Set<pid_t>()
        var agentPartitions: [AgentPartition] = []
        var terminalPartitions: [TerminalPartition] = []

        // Pre-validate tracked local AI agent sessions belonging to this Adeck instance.
        struct ValidTrackedAgent {
            let input: TrackedAgentProcessInput
            let cliPID: pid_t
            let subtree: Set<pid_t>
        }
        var validTrackedAgents: [ValidTrackedAgent] = []
        for agent in agents {
            guard !agent.isRemote,
                  let cliPid = agent.cliPid,
                  cliPid > 0,
                  cliPid != hostPID,
                  hostDescendants.contains(cliPid),
                  table.parentByPID[cliPid] != nil else {
                continue
            }

            // Guard against OS PID reuse by matching recorded process start time.
            if let recordedStart = agent.cliStartTime,
               let actualStart = table.startTimeByPID[cliPid],
               abs(actualStart - recordedStart.timeIntervalSince1970) > 2.0 {
                continue
            }

            if let path = executablePathProvider(cliPid),
               isShellOrLogin(path: path, comm: table.commByPID[cliPid]) {
                continue
            }

            var subtree = collectDescendants(
                roots: [cliPid],
                childrenByPPID: table.childrenByPPID,
                excluding: isForeignHost
            )
            subtree.remove(hostPID)
            guard !subtree.isEmpty else { continue }
            validTrackedAgents.append(ValidTrackedAgent(input: agent, cliPID: cliPid, subtree: subtree))
        }

        var matchedTrackedSessionIDs = Set<String>()

        // Priority 1: AdeckDaemon (placed outside regular terminals at the top level).
        // Include both Adeck-spawned and externally adopted headless Rust `adeck-daemon`
        // daemon PIDs plus their entire worker/tunnel descendant process subtrees.
        var adeckDaemonPIDs = Set<pid_t>()
        for pid in adeckDaemon.headlessPIDs {
            let existsInProcessTable = table.commByPID[pid] != nil || hostDescendants.contains(pid)
            guard pid > 0, pid != hostPID, existsInProcessTable, !isForeignHost(pid) else {
                continue
            }
            let subtree = collectDescendants(
                roots: [pid],
                childrenByPPID: table.childrenByPPID,
                excluding: isForeignHost
            )
            adeckDaemonPIDs.formUnion(subtree)
        }
        if !adeckDaemon.childTabForegroundPIDs.isEmpty {
            let childTabPIDs = ProcessTreeSampler.collectTabPIDs(
                foregroundPIDs: adeckDaemon.childTabForegroundPIDs,
                hostPID: hostPID,
                table: table,
                hostExecutablePath: hostExecutablePath,
                executablePathProvider: executablePathProvider
            )
            adeckDaemonPIDs.formUnion(childTabPIDs)
        }
        for tracked in validTrackedAgents {
            let matchesSurface = tracked.input.surfaceID.map { adeckDaemon.childTabSurfaceIDs.contains($0) } ?? false
            let matchesPID = adeckDaemonPIDs.contains(tracked.cliPID)
            if matchesSurface || matchesPID {
                adeckDaemonPIDs.formUnion(tracked.subtree)
                matchedTrackedSessionIDs.insert(tracked.input.sessionID)
            }
        }
        adeckDaemonPIDs.remove(hostPID)

        if !adeckDaemonPIDs.isEmpty || adeckDaemon.gpuMemoryBytes > 0 || adeckDaemon.terminalMemoryBytes > 0 {
            claimedPIDs.formUnion(adeckDaemonPIDs)
            let subtitle: String?
            if adeckDaemon.childTabCount > 0 {
                subtitle = String(
                    format: String(localized: "%lld sub-tabs"),
                    Int64(adeckDaemon.childTabCount)
                )
            } else if let daemonPID = adeckDaemon.headlessPIDs.first, daemonPID > 0 {
                subtitle = String(localized: "Service · PID \(daemonPID)")
            } else {
                subtitle = nil
            }
            agentPartitions.append(AgentPartition(
                id: "adeck-daemon",
                origin: .adeckDaemon,
                sessionID: nil,
                launcherTabID: nil,
                brandSource: nil,
                agentLabel: nil,
                title: String(localized: "Bots"),
                subtitle: subtitle,
                pids: adeckDaemonPIDs,
                gpuMemoryBytes: adeckDaemon.gpuMemoryBytes,
                terminalMemoryBytes: adeckDaemon.terminalMemoryBytes
            ))
        }

        // Priority 2: Live terminal tabs (normal, AL embedded, and Quick Terminal).
        // Any Agent running inside a terminal tab stays inside that terminal's group
        // together with the terminal's own GPU and scrollback buffers.
        for terminal in terminals {
            var tabPIDs = Set<pid_t>()
            if !terminal.foregroundPIDs.isEmpty {
                tabPIDs = ProcessTreeSampler.collectTabPIDs(
                    foregroundPIDs: terminal.foregroundPIDs,
                    hostPID: hostPID,
                    table: table,
                    hostExecutablePath: hostExecutablePath,
                    executablePathProvider: executablePathProvider
                )
            }

            // Match tracked agents hosted in this terminal tab by surface ID or PID overlap.
            var matchedTracked: [ValidTrackedAgent] = []
            for tracked in validTrackedAgents where !matchedTrackedSessionIDs.contains(tracked.input.sessionID) {
                let matchesSurface = tracked.input.surfaceID.map { terminal.surfaceIDs.contains($0) } ?? false
                let matchesPID = tabPIDs.contains(tracked.cliPID) || !tabPIDs.isDisjoint(with: tracked.subtree)
                if matchesSurface || matchesPID {
                    matchedTracked.append(tracked)
                    matchedTrackedSessionIDs.insert(tracked.input.sessionID)
                    tabPIDs.formUnion(tracked.subtree)
                }
            }

            tabPIDs.subtract(claimedPIDs)
            tabPIDs.remove(hostPID)

            let hasSurfaceBuffers = terminal.gpuMemoryBytes > 0 || terminal.terminalMemoryBytes > 0
            guard !tabPIDs.isEmpty || hasSurfaceBuffers else { continue }
            claimedPIDs.formUnion(tabPIDs)

            // Also detect untracked CLI agents running inside this terminal tab so the
            // terminal displays its Agent source badge and counts under Agents.
            var inferredBrand: (source: String, displayName: String)?
            if matchedTracked.isEmpty {
                for pid in tabPIDs.sorted() {
                    guard let path = executablePathProvider(pid),
                          !path.isEmpty,
                          !isShellOrLogin(path: path, comm: table.commByPID[pid]),
                          let inferredSource = CLIProcessResolver.inferSource(
                              ancestry: [(pid: pid, executablePath: path)]
                          ),
                          !isCodexBackgroundAppServer(
                              source: inferredSource,
                              path: path,
                              comm: table.commByPID[pid]
                          ) else {
                        continue
                    }
                    let canonical = AgentSessionRecord.source(forSessionSource: inferredSource)
                    inferredBrand = (source: canonical.id, displayName: canonical.displayName)
                    break
                }
            }

            if let primaryAgent = matchedTracked.first {
                let uniqueNames = matchedTracked.reduce(into: [String]()) { result, item in
                    if !result.contains(item.input.displayName) {
                        result.append(item.input.displayName)
                    }
                }
                let subtitle = terminal.directoryLabel ?? primaryAgent.input.workspaceLabel
                let resolvedTitle = primaryAgent.input.sessionTitle ?? terminal.title
                agentPartitions.append(AgentPartition(
                    id: "terminal:\(terminal.id)",
                    origin: terminal.origin,
                    sessionID: primaryAgent.input.sessionID,
                    launcherTabID: terminal.launcherTabID,
                    brandSource: primaryAgent.input.source,
                    agentLabel: uniqueNames.joined(separator: " · "),
                    title: resolvedTitle,
                    subtitle: subtitle,
                    workingDirectory: terminal.workingDirectory ?? primaryAgent.input.workingDirectory,
                    statusLabel: primaryAgent.input.statusLabel,
                    pids: tabPIDs,
                    gpuMemoryBytes: terminal.gpuMemoryBytes,
                    terminalMemoryBytes: terminal.terminalMemoryBytes
                ))
            } else if let inferredBrand {
                agentPartitions.append(AgentPartition(
                    id: "terminal:\(terminal.id)",
                    origin: terminal.origin,
                    sessionID: nil,
                    launcherTabID: terminal.launcherTabID,
                    brandSource: inferredBrand.source,
                    agentLabel: inferredBrand.displayName,
                    title: terminal.title,
                    subtitle: terminal.directoryLabel,
                    workingDirectory: terminal.workingDirectory,
                    statusLabel: nil,
                    pids: tabPIDs,
                    gpuMemoryBytes: terminal.gpuMemoryBytes,
                    terminalMemoryBytes: terminal.terminalMemoryBytes
                ))
            } else {
                terminalPartitions.append(TerminalPartition(
                    id: "terminal:\(terminal.id)",
                    origin: terminal.origin,
                    launcherTabID: terminal.launcherTabID,
                    title: terminal.title,
                    subtitle: terminal.directoryLabel,
                    workingDirectory: terminal.workingDirectory,
                    pids: tabPIDs,
                    gpuMemoryBytes: terminal.gpuMemoryBytes,
                    terminalMemoryBytes: terminal.terminalMemoryBytes
                ))
            }
        }

        // Priority 3A: Remaining tracked local agents not hosted in any live terminal tab.
        for tracked in validTrackedAgents where !matchedTrackedSessionIDs.contains(tracked.input.sessionID) {
            var subtree = tracked.subtree
            subtree.subtract(claimedPIDs)
            subtree.remove(hostPID)
            guard !subtree.isEmpty else { continue }
            claimedPIDs.formUnion(subtree)
            let title = tracked.input.sessionTitle ?? tracked.input.displayName
            let label = tracked.input.sessionTitle != nil ? tracked.input.displayName : nil
            agentPartitions.append(AgentPartition(
                id: "agent:\(tracked.input.sessionID)",
                origin: .standaloneAgent,
                sessionID: tracked.input.sessionID,
                launcherTabID: nil,
                brandSource: tracked.input.source,
                agentLabel: label,
                title: title,
                subtitle: tracked.input.workspaceLabel,
                workingDirectory: tracked.input.workingDirectory,
                statusLabel: tracked.input.statusLabel,
                pids: subtree
            ))
        }

        // Priority 3B: Untracked standalone/headless CLI agents running under Adeck
        // (for example, headless Ask AI runs or CLIs launched without hooks).
        var queue = table.childrenByPPID[hostPID] ?? []
        var cursor = 0
        var visited = Set<pid_t>([hostPID])
        while cursor < queue.count {
            let pid = queue[cursor]
            cursor += 1
            guard visited.insert(pid).inserted else { continue }
            guard !isForeignHost(pid) else { continue }
            guard !claimedPIDs.contains(pid) else { continue }

            if let path = executablePathProvider(pid),
               !path.isEmpty,
               !isShellOrLogin(path: path, comm: table.commByPID[pid]),
               let inferredSource = CLIProcessResolver.inferSource(ancestry: [(pid: pid, executablePath: path)]),
               !isCodexBackgroundAppServer(source: inferredSource, path: path, comm: table.commByPID[pid]) {
                var subtree = collectDescendants(
                    roots: [pid],
                    childrenByPPID: table.childrenByPPID,
                    excluding: isForeignHost
                )
                subtree.subtract(claimedPIDs)
                subtree.remove(hostPID)
                if !subtree.isEmpty {
                    claimedPIDs.formUnion(subtree)
                    let canonical = AgentSessionRecord.source(forSessionSource: inferredSource)
                    agentPartitions.append(AgentPartition(
                        id: "agent-pid:\(pid)",
                        origin: .standaloneAgent,
                        sessionID: nil,
                        launcherTabID: nil,
                        brandSource: canonical.id,
                        agentLabel: nil,
                        title: canonical.displayName,
                        subtitle: "PID \(pid)",
                        pids: subtree
                    ))
                    continue
                }
            }

            if let children = table.childrenByPPID[pid] {
                queue.append(contentsOf: children)
            }
        }

        // Priority 4: Adeck itself (`hostPID` + remaining non-terminal helper descendants).
        var adeckPIDs = hostDescendants
        adeckPIDs.subtract(claimedPIDs)
        adeckPIDs.insert(hostPID)

        return PartitionResult(
            adeckPIDs: adeckPIDs,
            agentPartitions: agentPartitions,
            terminalPartitions: terminalPartitions
        )
    }

    /// Builds a complete `GlobalResourceSnapshot` and next `RawSampleState` from
    /// single-pass per-PID measurements.
    static func build(_ input: BuildInput) -> (snapshot: GlobalResourceSnapshot, nextSample: RawSampleState) {
        var cpuNanosByPID: [pid_t: UInt64] = [:]
        cpuNanosByPID.reserveCapacity(input.usageByPID.count)
        for (pid, usage) in input.usageByPID {
            cpuNanosByPID[pid] = usage.cpuNanos
        }

        let currentSample = RawSampleState(
            uptimeNanos: input.currentUptimeNanos,
            wallTime: input.currentWallTime,
            cpuNanosByPID: cpuNanosByPID
        )

        let cpuMeasurement = computePerPIDCPU(
            previous: input.previousSample,
            current: currentSample,
            startTimes: input.table.startTimeByPID
        )
        let cpuPercentByPID = cpuMeasurement.cpuPercentByPID
        let nextSample: RawSampleState
        if cpuMeasurement.preservedPreviousBaseline, let previous = input.previousSample {
            nextSample = previous
        } else {
            nextSample = RawSampleState(
                uptimeNanos: currentSample.uptimeNanos,
                wallTime: currentSample.wallTime,
                cpuNanosByPID: currentSample.cpuNanosByPID,
                lastCPUPercentByPID: cpuPercentByPID
            )
        }

        // Reconcile per-surface GPU & terminal buffers against host main-process memory
        // so attributed buffers are deducted from Adeck Main Process without ever
        // double-counting or making the main process negative.
        let hostRawMemory = input.usageByPID[input.hostPID]?.memoryBytes ?? 0
        var rawBuffersByGroupID: [String: (gpu: UInt64, terminal: UInt64)] = [:]
        for part in input.partition.agentPartitions {
            if part.gpuMemoryBytes > 0 || part.terminalMemoryBytes > 0 {
                rawBuffersByGroupID[part.id] = (part.gpuMemoryBytes, part.terminalMemoryBytes)
            }
        }
        for part in input.partition.terminalPartitions {
            if part.gpuMemoryBytes > 0 || part.terminalMemoryBytes > 0 {
                rawBuffersByGroupID[part.id] = (part.gpuMemoryBytes, part.terminalMemoryBytes)
            }
        }
        let (attributedBuffersByGroupID, deductedHostBytes) = reconcileAttributedBuffers(
            hostMainMemory: hostRawMemory,
            rawByGroupID: rawBuffersByGroupID
        )

        let adeckGroup = buildAdeckGroup(
            hostPID: input.hostPID,
            pids: input.partition.adeckPIDs,
            deductedHostMemoryBytes: deductedHostBytes,
            input: input,
            cpuPercentByPID: cpuPercentByPID
        )

        let agentGroups = input.partition.agentPartitions.map { part in
            let buffers = attributedBuffersByGroupID[part.id] ?? (0, 0)
            return buildGroup(
                id: part.id,
                category: .agents,
                origin: part.origin,
                title: part.title,
                subtitle: part.subtitle,
                workingDirectory: part.workingDirectory,
                statusLabel: part.statusLabel,
                brandSource: part.brandSource,
                agentLabel: part.agentLabel,
                sessionID: part.sessionID,
                launcherTabID: part.launcherTabID,
                pids: part.pids,
                gpuMemoryBytes: buffers.gpu,
                terminalMemoryBytes: buffers.terminal,
                input: input,
                cpuPercentByPID: cpuPercentByPID
            )
        }

        let terminalGroups = input.partition.terminalPartitions.map { part in
            let buffers = attributedBuffersByGroupID[part.id] ?? (0, 0)
            return buildGroup(
                id: part.id,
                category: .otherTerminals,
                origin: part.origin,
                title: part.title,
                subtitle: part.subtitle,
                workingDirectory: part.workingDirectory,
                statusLabel: nil,
                brandSource: nil,
                agentLabel: nil,
                sessionID: nil,
                launcherTabID: part.launcherTabID,
                pids: part.pids,
                gpuMemoryBytes: buffers.gpu,
                terminalMemoryBytes: buffers.terminal,
                input: input,
                cpuPercentByPID: cpuPercentByPID
            )
        }

        let agentsMemory = agentGroups.reduce(UInt64(0)) { $0 &+ $1.memoryBytes }
        let terminalsMemory = terminalGroups.reduce(UInt64(0)) { $0 &+ $1.memoryBytes }

        let totalCPU: Double?
        if cpuPercentByPID != nil {
            totalCPU = (adeckGroup.cpuPercent ?? 0.0)
                + agentGroups.compactMap(\.cpuPercent).reduce(0.0, +)
                + terminalGroups.compactMap(\.cpuPercent).reduce(0.0, +)
        } else {
            totalCPU = nil
        }

        let snapshot = GlobalResourceSnapshot(
            sampledAt: input.sampledAt,
            physicalMemoryBytes: input.physicalMemoryBytes,
            logicalCPUCount: input.logicalCPUCount,
            adeckMemoryBytes: adeckGroup.memoryBytes,
            agentsMemoryBytes: agentsMemory,
            otherTerminalsMemoryBytes: terminalsMemory,
            totalCPUPercent: totalCPU,
            adeckGroup: adeckGroup,
            agentGroups: agentGroups,
            terminalGroups: terminalGroups
        )

        return (snapshot, nextSample)
    }

    static func sortGroups(
        _ groups: [ResourceGroupRow],
        by column: ResourceSortColumn,
        ascending: Bool
    ) -> [ResourceGroupRow] {
        groups.sorted { lhs, rhs in
            let comparison: Int
            switch column {
            case .name:
                let order = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
                comparison = order == .orderedSame ? 0 : (order == .orderedAscending ? -1 : 1)
            case .memory:
                if lhs.memoryBytes == rhs.memoryBytes {
                    comparison = 0
                } else {
                    comparison = lhs.memoryBytes < rhs.memoryBytes ? -1 : 1
                }
            case .cpu:
                let lhsCPU = lhs.cpuPercent ?? -1
                let rhsCPU = rhs.cpuPercent ?? -1
                if abs(lhsCPU - rhsCPU) < 0.05 {
                    comparison = 0
                } else {
                    comparison = lhsCPU < rhsCPU ? -1 : 1
                }
            }
            if comparison != 0 {
                return ascending ? comparison < 0 : comparison > 0
            }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    static func sortProcessRows(
        _ rows: [ResourceProcessRow],
        by column: ResourceSortColumn,
        ascending: Bool
    ) -> [ResourceProcessRow] {
        rows.sorted { lhs, rhs in
            let comparison: Int
            switch column {
            case .name:
                let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                comparison = order == .orderedSame ? 0 : (order == .orderedAscending ? -1 : 1)
            case .memory:
                if lhs.memoryBytes == rhs.memoryBytes {
                    comparison = 0
                } else {
                    comparison = lhs.memoryBytes < rhs.memoryBytes ? -1 : 1
                }
            case .cpu:
                let lhsCPU = lhs.cpuPercent ?? -1
                let rhsCPU = rhs.cpuPercent ?? -1
                if abs(lhsCPU - rhsCPU) < 0.05 {
                    comparison = 0
                } else {
                    comparison = lhsCPU < rhsCPU ? -1 : 1
                }
            }
            if comparison != 0 {
                return ascending ? comparison < 0 : comparison > 0
            }
            return lhs.pid < rhs.pid
        }
    }

    /// Formats a compact CPU string for table columns (`<1%`, `1%`, `12%`).
    static func formatCompactCPU(_ percent: Double?) -> String {
        guard let percent else { return "—" }
        let clamped = max(0, percent)
        if clamped > 0 && clamped < 1.0 {
            return "<1%"
        }
        return "\(Int(clamped.rounded()))%"
    }

    /// Formats ultra-compact memory for the top-right titlebar capsule (`1.2G`, `420M`).
    static func formatTitlebarMemory(_ bytes: UInt64) -> String {
        guard bytes > 0 else { return "0M" }
        let megabytes = Double(bytes) / (1024.0 * 1024.0)
        if megabytes < 1024.0 {
            return String(format: "%.0fM", max(1, megabytes))
        }
        let gigabytes = megabytes / 1024.0
        if gigabytes < 10.0 {
            return String(format: "%.1fG", gigabytes)
        }
        return String(format: "%.0fG", gigabytes)
    }

    /// Formats ultra-compact CPU percentage for the top-right titlebar capsule (`0%`, `<1%`, `9.3%`, `12%`, `145%`).
    static func formatTitlebarCPU(_ percent: Double) -> String {
        let clamped = max(0.0, percent)
        if clamped == 0.0 {
            return "0%"
        }
        if clamped < 1.0 {
            return "<1%"
        }
        if clamped < 10.0 {
            return String(format: "%.1f%%", clamped)
        }
        return String(format: "%.0f%%", clamped)
    }

    // MARK: Internal Helpers

    private static func reconcileAttributedBuffers(
        hostMainMemory: UInt64,
        rawByGroupID: [String: (gpu: UInt64, terminal: UInt64)]
    ) -> ([String: (gpu: UInt64, terminal: UInt64)], UInt64) {
        guard hostMainMemory > 0, !rawByGroupID.isEmpty else {
            return ([:], 0)
        }
        var rawSum: UInt64 = 0
        for item in rawByGroupID.values {
            rawSum &+= item.gpu &+ item.terminal
        }
        guard rawSum > 0 else {
            return ([:], 0)
        }
        if rawSum <= hostMainMemory {
            return (rawByGroupID, rawSum)
        }
        let scale = Double(hostMainMemory) / Double(rawSum)
        var scaled: [String: (gpu: UInt64, terminal: UInt64)] = [:]
        scaled.reserveCapacity(rawByGroupID.count)
        var totalDeducted: UInt64 = 0
        for (id, item) in rawByGroupID {
            let gpu = UInt64(floor(Double(item.gpu) * scale))
            let terminal = UInt64(floor(Double(item.terminal) * scale))
            scaled[id] = (gpu, terminal)
            totalDeducted &+= gpu &+ terminal
        }
        return (scaled, min(totalDeducted, hostMainMemory))
    }

    private static func buildAdeckGroup(
        hostPID: pid_t,
        pids: Set<pid_t>,
        deductedHostMemoryBytes: UInt64,
        input: BuildInput,
        cpuPercentByPID: [pid_t: Double]?
    ) -> ResourceGroupRow {
        var totalMemory: UInt64 = 0
        var totalCPU: Double = 0
        var measurableCount = 0
        var children: [ResourceProcessRow] = []

        for pid in pids {
            guard let usage = input.usageByPID[pid] else { continue }
            let adjustedMemory: UInt64 = pid == hostPID
                ? (usage.memoryBytes >= deductedHostMemoryBytes ? usage.memoryBytes - deductedHostMemoryBytes : 0)
                : usage.memoryBytes
            totalMemory &+= adjustedMemory
            measurableCount += 1
            let cpu = cpuPercentByPID?[pid]
            if let cpu { totalCPU += cpu }

            if input.includeChildRows {
                let displayName: String
                if pid == hostPID {
                    displayName = String(localized: "Main Process")
                } else {
                    displayName = cleanProcessName(
                        pid: pid,
                        executablePath: input.executablePathByPID[pid],
                        comm: input.table.commByPID[pid]
                    )
                }
                children.append(ResourceProcessRow(
                    id: "pid:\(pid)",
                    pid: pid,
                    kind: .process,
                    name: displayName,
                    executablePath: input.executablePathByPID[pid],
                    startTime: input.table.startTimeByPID[pid],
                    cpuPercent: cpu,
                    memoryBytes: adjustedMemory
                ))
            }
        }

        // Keep Main Process first, followed by helper processes sorted by memory desc.
        if input.includeChildRows {
            children.sort { lhs, rhs in
                if lhs.pid == hostPID { return true }
                if rhs.pid == hostPID { return false }
                if lhs.memoryBytes != rhs.memoryBytes {
                    return lhs.memoryBytes > rhs.memoryBytes
                }
                return lhs.pid < rhs.pid
            }
        }

        return ResourceGroupRow(
            id: "adeck",
            category: .adeck,
            origin: .app,
            title: "Adeck",
            subtitle: nil,
            brandSource: nil,
            agentLabel: nil,
            sessionID: nil,
            launcherTabID: nil,
            cpuPercent: cpuPercentByPID != nil ? totalCPU : nil,
            memoryBytes: totalMemory,
            processCount: measurableCount,
            children: children
        )
    }

    // swiftlint:disable:next function_parameter_count
    private static func buildGroup(
        id: String,
        category: ResourceCategory,
        origin: ResourceGroupOrigin,
        title: String,
        subtitle: String?,
        workingDirectory: String?,
        statusLabel: String?,
        brandSource: String?,
        agentLabel: String?,
        sessionID: String?,
        launcherTabID: UUID?,
        pids: Set<pid_t>,
        gpuMemoryBytes: UInt64,
        terminalMemoryBytes: UInt64,
        input: BuildInput,
        cpuPercentByPID: [pid_t: Double]?
    ) -> ResourceGroupRow {
        var totalMemory: UInt64 = gpuMemoryBytes &+ terminalMemoryBytes
        var totalCPU: Double = 0
        var measurableCount = 0
        var children: [ResourceProcessRow] = []

        for pid in pids {
            guard let usage = input.usageByPID[pid] else { continue }
            totalMemory &+= usage.memoryBytes
            measurableCount += 1
            let cpu = cpuPercentByPID?[pid]
            if let cpu { totalCPU += cpu }

            if input.includeChildRows {
                let name = cleanProcessName(
                    pid: pid,
                    executablePath: input.executablePathByPID[pid],
                    comm: input.table.commByPID[pid]
                )
                children.append(ResourceProcessRow(
                    id: "pid:\(pid)",
                    pid: pid,
                    kind: .process,
                    name: name,
                    executablePath: input.executablePathByPID[pid],
                    startTime: input.table.startTimeByPID[pid],
                    cpuPercent: cpu,
                    memoryBytes: usage.memoryBytes
                ))
            }
        }

        if input.includeChildRows {
            if gpuMemoryBytes > 0 {
                children.append(ResourceProcessRow(
                    id: "\(id):gpu",
                    pid: 0,
                    kind: .gpuBuffer,
                    name: String(localized: "Graphics Buffers"),
                    cpuPercent: nil,
                    memoryBytes: gpuMemoryBytes
                ))
            }
            if terminalMemoryBytes > 0 {
                children.append(ResourceProcessRow(
                    id: "\(id):terminal",
                    pid: 0,
                    kind: .terminalBuffer,
                    name: String(localized: "Terminal Buffers"),
                    cpuPercent: nil,
                    memoryBytes: terminalMemoryBytes
                ))
            }
            children.sort { $0.memoryBytes > $1.memoryBytes }
        }

        return ResourceGroupRow(
            id: id,
            category: category,
            origin: origin,
            title: title,
            subtitle: subtitle,
            workingDirectory: workingDirectory,
            statusLabel: statusLabel,
            brandSource: brandSource,
            agentLabel: agentLabel,
            sessionID: sessionID,
            launcherTabID: launcherTabID,
            cpuPercent: cpuPercentByPID != nil ? totalCPU : nil,
            memoryBytes: totalMemory,
            gpuMemoryBytes: gpuMemoryBytes,
            terminalMemoryBytes: terminalMemoryBytes,
            processCount: measurableCount,
            children: children
        )
    }

    private struct CPUMeasurement {
        let cpuPercentByPID: [pid_t: Double]?
        /// True when the sample arrived too soon (<100ms) after the previous baseline,
        /// so we reuse the previous CPU readings and keep the earlier baseline intact.
        let preservedPreviousBaseline: Bool
    }

    private static func computePerPIDCPU(
        previous: RawSampleState?,
        current: RawSampleState,
        startTimes: [pid_t: TimeInterval]
    ) -> CPUMeasurement {
        guard let previous else {
            return CPUMeasurement(cpuPercentByPID: nil, preservedPreviousBaseline: false)
        }
        guard current.uptimeNanos > previous.uptimeNanos else {
            return CPUMeasurement(
                cpuPercentByPID: previous.lastCPUPercentByPID,
                preservedPreviousBaseline: true
            )
        }
        let dtNanos = current.uptimeNanos - previous.uptimeNanos
        guard dtNanos >= 100_000_000 else {
            return CPUMeasurement(
                cpuPercentByPID: previous.lastCPUPercentByPID,
                preservedPreviousBaseline: true
            )
        }

        var result: [pid_t: Double] = [:]
        result.reserveCapacity(current.cpuNanosByPID.count)

        for (pid, currCPU) in current.cpuNanosByPID {
            let deltaNanos: UInt64
            if let prevCPU = previous.cpuNanosByPID[pid] {
                deltaNanos = currCPU >= prevCPU ? (currCPU - prevCPU) : 0
            } else if let startTime = startTimes[pid],
                      startTime >= previous.wallTime - 0.05 {
                deltaNanos = currCPU
            } else {
                deltaNanos = 0
            }
            result[pid] = max(0.0, Double(deltaNanos) / Double(dtNanos) * 100.0)
        }
        return CPUMeasurement(cpuPercentByPID: result, preservedPreviousBaseline: false)
    }

    private static func collectDescendants(
        roots: [pid_t],
        childrenByPPID: [pid_t: [pid_t]],
        excluding shouldExclude: (pid_t) -> Bool = { _ in false }
    ) -> Set<pid_t> {
        var collected = Set<pid_t>()
        var queue = roots
        var cursor = 0
        while cursor < queue.count {
            let pid = queue[cursor]
            cursor += 1
            guard !shouldExclude(pid) else { continue }
            guard collected.insert(pid).inserted else { continue }
            if let children = childrenByPPID[pid] {
                queue.append(contentsOf: children)
            }
        }
        return collected
    }

    private static func isShellOrLogin(path: String, comm: String?) -> Bool {
        if CLIProcessResolver.isInteractiveShell(path) {
            return true
        }
        let basename = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        if basename == "login" {
            return true
        }
        if let comm = comm?.lowercased(), comm == "login" {
            return true
        }
        return false
    }

    private static func isCodexBackgroundAppServer(
        source: String,
        path: String,
        comm: String?
    ) -> Bool {
        guard source == "codex" else { return false }
        let lower = path.lowercased()
        if lower.contains("/app-server-daemon/") {
            return true
        }
        if let comm = comm?.lowercased(), comm.contains("app-server") {
            return true
        }
        return false
    }

    private static func cleanProcessName(
        pid: pid_t,
        executablePath: String?,
        comm: String?
    ) -> String {
        if let executablePath, !executablePath.isEmpty {
            let leaf = URL(fileURLWithPath: executablePath).lastPathComponent
            if !leaf.isEmpty {
                return leaf
            }
        }
        if let comm, !comm.isEmpty {
            return comm
        }
        return "PID \(pid)"
    }
}

/// Live polling demand registered by UI consumers of `GlobalResourceMonitor`.
enum ResourceMonitorConsumerMode: Equatable, Sendable {
    /// Fast group-level refresh (no per-process child rows needed), used by tab hover cards and Tab Overview.
    case liveSummary
    /// Fast refresh with full per-process child rows, used by the Global Status Resources tree.
    case detailed
}

/// Samples system & Adeck process-tree resources off the main thread with
/// adaptive polling (lightweight while idle, live while any resource UI is visible).
/// Serves as the single source of truth for the titlebar capsule, Resources panel,
/// left-rail tab hover detail cards, and Tab Overview overlays.
@MainActor
final class GlobalResourceMonitor: ObservableObject {
    @Published private(set) var snapshot: GlobalResourceSnapshot = .empty
    @Published private(set) var isRefreshing: Bool = false
    @Published var sortColumn: ResourceSortColumn = .memory
    @Published var sortAscending: Bool = false

    static let closedInterval: TimeInterval = 10.0
    static let liveSummaryInterval: TimeInterval = 2.0
    static let detailedInterval: TimeInterval = 2.5

    private static let resourcesPanelConsumerID = "globalStatus.resources"
    private static let liveAttachStaleThreshold: TimeInterval = 0.8
    private static let cpuBootstrapDelay: TimeInterval = 0.6

    private final class SamplerWorkerState: @unchecked Sendable {
        private let lock = NSLock()
        private var previousSample: GlobalResourceTreeBuilder.RawSampleState?
        private var pathCache: [String: String] = [:]
        private var isSampling = false
        private var pendingResample = false
        private var pendingIncludeChildRows = false

        func beginSampling(includeChildRows: Bool, coalesceIfBusy: Bool) -> Bool {
            lock.withLock {
                if isSampling {
                    if coalesceIfBusy {
                        pendingResample = true
                        if includeChildRows {
                            pendingIncludeChildRows = true
                        }
                    }
                    return false
                }
                isSampling = true
                return true
            }
        }

        func finishSamplingAndConsumePending() -> Bool? {
            lock.withLock {
                isSampling = false
                guard pendingResample else { return nil }
                let childRows = pendingIncludeChildRows
                pendingResample = false
                pendingIncludeChildRows = false
                return childRows
            }
        }

        func clearPending() {
            lock.withLock {
                pendingResample = false
                pendingIncludeChildRows = false
            }
        }

        func cachedPath(for key: String) -> String? {
            lock.withLock { pathCache[key] }
        }

        func storePath(_ path: String, for key: String) {
            lock.withLock {
                if pathCache.count > 1_024 {
                    pathCache.removeAll(keepingCapacity: true)
                }
                pathCache[key] = path
            }
        }

        func currentPreviousSample() -> GlobalResourceTreeBuilder.RawSampleState? {
            lock.withLock { previousSample }
        }

        func setPreviousSample(_ sample: GlobalResourceTreeBuilder.RawSampleState) {
            lock.withLock { previousSample = sample }
        }
    }

    private let samplerQueue = DispatchQueue(
        label: "dev.adeck.global-resource-monitor",
        qos: .utility
    )
    private let workerState = SamplerWorkerState()

    private var timer: Timer?
    private var cpuBootstrapWorkItem: DispatchWorkItem?
    private var sleepObservers: [NSObjectProtocol] = []
    private var consumers: [String: ResourceMonitorConsumerMode] = [:]
    private var isSystemSleeping = false
    private var started = false

    var wantsChildRows: Bool {
        consumers.values.contains(.detailed)
    }

    var activePollingInterval: TimeInterval {
        if consumers.values.contains(.liveSummary) {
            return Self.liveSummaryInterval
        }
        if consumers.values.contains(.detailed) {
            return Self.detailedInterval
        }
        return Self.closedInterval
    }

    func start() {
        guard !started else { return }
        started = true
        installSleepObservers()
        rescheduleTimer()
        sampleNow(includeChildRows: wantsChildRows, coalesceIfBusy: true)
        scheduleCPUBootstrapIfNeeded()
    }

    func shutdown() {
        started = false
        timer?.invalidate()
        timer = nil
        cancelCPUBootstrap()
        workerState.clearPending()
        let center = NSWorkspace.shared.notificationCenter
        for observer in sleepObservers {
            center.removeObserver(observer)
        }
        sleepObservers.removeAll()
    }

    func setDetailedMode(_ enabled: Bool) {
        setConsumer(Self.resourcesPanelConsumerID, mode: enabled ? .detailed : nil)
    }

    /// Registers or removes a live UI consumer. Polling automatically speeds up while
    /// any consumer is attached and drops back to the idle cadence once all detach.
    func setConsumer(_ id: String, mode: ResourceMonitorConsumerMode?) {
        let previousMode = consumers[id]
        guard previousMode != mode else { return }

        let previousInterval = activePollingInterval
        let hadChildRows = wantsChildRows

        if let mode {
            consumers[id] = mode
        } else {
            consumers.removeValue(forKey: id)
        }

        guard started else { return }

        if activePollingInterval != previousInterval {
            rescheduleTimer()
        }

        guard let mode else { return }

        let needsChildRowsUpgrade = mode == .detailed && !hadChildRows
        let isStale = Date().timeIntervalSince(snapshot.sampledAt) >= Self.liveAttachStaleThreshold
        if needsChildRowsUpgrade || isStale {
            sampleNow(includeChildRows: wantsChildRows, coalesceIfBusy: true)
        }
        if snapshot.totalCPUPercent == nil {
            scheduleCPUBootstrapIfNeeded()
        }
    }

    private func scheduleCPUBootstrapIfNeeded() {
        guard started, !isSystemSleeping, snapshot.totalCPUPercent == nil else {
            return
        }
        guard cpuBootstrapWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cpuBootstrapWorkItem = nil
                guard self.started, !self.isSystemSleeping else { return }
                guard self.snapshot.totalCPUPercent == nil else { return }
                self.sampleNow(includeChildRows: self.wantsChildRows, coalesceIfBusy: true)
            }
        }
        cpuBootstrapWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.cpuBootstrapDelay, execute: work)
    }

    private func cancelCPUBootstrap() {
        cpuBootstrapWorkItem?.cancel()
        cpuBootstrapWorkItem = nil
    }

    func toggleSort(column: ResourceSortColumn) {
        if sortColumn == column {
            sortAscending.toggle()
        } else {
            sortColumn = column
            sortAscending = (column == .name)
        }
    }

    func refreshNow() {
        isRefreshing = true
        sampleNow(includeChildRows: wantsChildRows, coalesceIfBusy: true)
    }

    /// Finds the live terminal controller corresponding to a resource group row, if any.
    func controller(for group: ResourceGroupRow) -> BaseTerminalController? {
        guard group.id.hasPrefix("terminal:") else { return nil }
        for controller in BaseTerminalController.allLive {
            if GlobalResourceTreeBuilder.terminalGroupID(for: controller) == group.id {
                return controller
            }
        }
        return nil
    }

    /// Navigates directly to the window/tab/panel backing a resource group row.
    @discardableResult
    func focusResourceGroup(_ group: ResourceGroupRow) -> Bool {
        if group.origin == .adeckDaemon {
            if let existing = AdeckDaemonWindowController.existingShared {
                existing.showWindow(nil)
                existing.window?.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                return true
            }
            if let appDelegate = NSApp.delegate as? AppDelegate {
                let controller = AdeckDaemonWindowController.shared(appDelegate.ghostty)
                controller.showWindow(nil)
                controller.window?.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                return true
            }
            return false
        }
        if let sessionID = group.sessionID {
            AdeckHUDManager.shared.focusSessionTerminal(sessionId: sessionID)
            return true
        }
        if let launcherTabID = group.launcherTabID {
            ALManager.shared.focusLauncherTab(id: launcherTabID)
            return true
        }
        if let ctrl = controller(for: group), let window = ctrl.window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return true
        }
        return false
    }

    /// Safely delivers a POSIX signal to a child OS process after verifying its
    /// start time to prevent PID-reuse races and refusing to signal the host process.
    @discardableResult
    func signalProcess(pid: pid_t, expectedStartTime: Double?, signal: Int32) -> Bool {
        let hostPID = getpid()
        guard pid > 1, pid != hostPID else { return false }

        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard read == size else { return false }

        if let expectedStartTime {
            let actualStart = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000.0
            guard abs(actualStart - expectedStartTime) <= 2.5 else { return false }
        }

        return kill(pid, signal) == 0
    }

    /// Safely terminates a child OS process after verifying its start time to
    /// prevent PID-reuse races and refusing to signal the host process itself.
    @discardableResult
    func terminateProcess(pid: pid_t, expectedStartTime: Double?, force: Bool) -> Bool {
        if signalProcess(pid: pid, expectedStartTime: expectedStartTime, signal: force ? SIGKILL : SIGTERM) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.refreshNow()
            }
            return true
        }
        return false
    }

    /// Resolves the live OS child process rows for a canonical resource group using
    /// the exact same `ProcessTreeSampler` + `GlobalResourceTreeBuilder` pipeline.
    func resolveProcessRows(forGroupID groupID: String) async -> (group: ResourceGroupRow?, processes: [ResourceProcessRow]) {
        let agents = captureTrackedAgents()
        let terminals = captureTerminalTabs()
        let adeckDaemon = captureAdeckDaemon()
        let hostPID = getpid()
        let physicalRAM = ProcessInfo.processInfo.physicalMemory
        let logicalCPUs = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let worker = workerState

        return await withCheckedContinuation { continuation in
            samplerQueue.async {
                let table = ProcessTreeSampler.readProcessTable()
                var resolvedPaths: [pid_t: String] = [:]
                let pathProvider: (pid_t) -> String? = { pid in
                    if let existing = resolvedPaths[pid] {
                        return existing.isEmpty ? nil : existing
                    }
                    let startBucket = Int((table.startTimeByPID[pid] ?? 0).rounded())
                    let cacheKey = "\(pid):\(startBucket)"
                    if let cached = worker.cachedPath(for: cacheKey) {
                        resolvedPaths[pid] = cached
                        return cached.isEmpty ? nil : cached
                    }
                    let resolved = Self.resolveExecutablePath(pid: pid) ?? ""
                    resolvedPaths[pid] = resolved
                    worker.storePath(resolved, for: cacheKey)
                    return resolved.isEmpty ? nil : resolved
                }

                let partition = GlobalResourceTreeBuilder.partitionPIDs(
                    hostPID: hostPID,
                    table: table,
                    executablePathProvider: pathProvider,
                    agents: agents,
                    terminals: terminals,
                    adeckDaemon: adeckDaemon
                )

                for pid in partition.allPIDs {
                    _ = pathProvider(pid)
                }

                let usageByPID = ProcessTreeSampler.samplePerPIDUsage(for: partition.allPIDs)
                let built = GlobalResourceTreeBuilder.build(
                    GlobalResourceTreeBuilder.BuildInput(
                        hostPID: hostPID,
                        table: table,
                        partition: partition,
                        usageByPID: usageByPID,
                        executablePathByPID: resolvedPaths,
                        previousSample: worker.currentPreviousSample(),
                        currentUptimeNanos: DispatchTime.now().uptimeNanoseconds,
                        currentWallTime: Date().timeIntervalSince1970,
                        physicalMemoryBytes: physicalRAM,
                        logicalCPUCount: logicalCPUs,
                        sampledAt: Date(),
                        includeChildRows: true
                    )
                )

                let matchedGroup = built.snapshot.group(id: groupID)
                let processes = (matchedGroup?.children ?? []).filter { $0.kind == .process && $0.pid > 1 }
                continuation.resume(returning: (matchedGroup, processes))
            }
        }
    }

    /// Triggers a refresh only when the latest snapshot is older than `maxAge`.
    func refreshIfStale(maxAge: TimeInterval) {
        guard Date().timeIntervalSince(snapshot.sampledAt) >= maxAge else { return }
        refreshNow()
    }

    /// Returns the unified `TabResourceUsage` for a terminal tab window from the latest
    /// global snapshot so hover cards, Tab Overview, and the Resources panel always match.
    func tabUsage(for window: NSWindow) -> TabResourceUsage? {
        TabDetailMetadataBuilder.tabUsage(for: window, from: snapshot)
    }

    private func installSleepObservers() {
        let center = NSWorkspace.shared.notificationCenter
        sleepObservers.append(center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isSystemSleeping = true
                self?.timer?.invalidate()
                self?.timer = nil
                self?.cancelCPUBootstrap()
            }
        })

        sleepObservers.append(center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.started else { return }
                self.isSystemSleeping = false
                self.rescheduleTimer()
                self.sampleNow(includeChildRows: self.wantsChildRows, coalesceIfBusy: true)
            }
        })
    }

    private func rescheduleTimer() {
        timer?.invalidate()
        timer = nil
        guard started, !isSystemSleeping else { return }

        let interval = activePollingInterval
        let newTimer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.started, !self.isSystemSleeping else { return }
                self.sampleNow(includeChildRows: self.wantsChildRows, coalesceIfBusy: false)
            }
        }
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    private func sampleNow(includeChildRows: Bool, coalesceIfBusy: Bool) {
        guard workerState.beginSampling(
            includeChildRows: includeChildRows,
            coalesceIfBusy: coalesceIfBusy
        ) else { return }

        let agents = captureTrackedAgents()
        let terminals = captureTerminalTabs()
        let adeckDaemon = captureAdeckDaemon()
        let hostPID = getpid()
        let physicalRAM = ProcessInfo.processInfo.physicalMemory
        let logicalCPUs = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let worker = workerState

        samplerQueue.async { [weak self] in
            let table = ProcessTreeSampler.readProcessTable()
            var resolvedPaths: [pid_t: String] = [:]

            let pathProvider: (pid_t) -> String? = { pid in
                if let existing = resolvedPaths[pid] {
                    return existing.isEmpty ? nil : existing
                }
                let startBucket = Int((table.startTimeByPID[pid] ?? 0).rounded())
                let cacheKey = "\(pid):\(startBucket)"
                if let cached = worker.cachedPath(for: cacheKey) {
                    resolvedPaths[pid] = cached
                    return cached.isEmpty ? nil : cached
                }
                let resolved = Self.resolveExecutablePath(pid: pid) ?? ""
                resolvedPaths[pid] = resolved
                worker.storePath(resolved, for: cacheKey)
                return resolved.isEmpty ? nil : resolved
            }

            let partition = GlobalResourceTreeBuilder.partitionPIDs(
                hostPID: hostPID,
                table: table,
                executablePathProvider: pathProvider,
                agents: agents,
                terminals: terminals,
                adeckDaemon: adeckDaemon
            )

            let allPIDs = partition.allPIDs
            if includeChildRows {
                for pid in allPIDs {
                    _ = pathProvider(pid)
                }
            }

            let usageByPID = ProcessTreeSampler.samplePerPIDUsage(for: allPIDs)
            let uptimeNanos = DispatchTime.now().uptimeNanoseconds
            let wallTime = Date().timeIntervalSince1970
            let previous = worker.currentPreviousSample()

            let built = GlobalResourceTreeBuilder.build(
                GlobalResourceTreeBuilder.BuildInput(
                    hostPID: hostPID,
                    table: table,
                    partition: partition,
                    usageByPID: usageByPID,
                    executablePathByPID: resolvedPaths,
                    previousSample: previous,
                    currentUptimeNanos: uptimeNanos,
                    currentWallTime: wallTime,
                    physicalMemoryBytes: physicalRAM,
                    logicalCPUCount: logicalCPUs,
                    sampledAt: Date(),
                    includeChildRows: includeChildRows
                )
            )

            worker.setPreviousSample(built.nextSample)
            let pendingChildRows = worker.finishSamplingAndConsumePending()

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.snapshot = built.snapshot
                self.isRefreshing = false
                if built.snapshot.totalCPUPercent != nil {
                    self.cancelCPUBootstrap()
                } else {
                    self.scheduleCPUBootstrapIfNeeded()
                }
                if let pendingChildRows, self.started, !self.isSystemSleeping {
                    self.sampleNow(
                        includeChildRows: pendingChildRows || self.wantsChildRows,
                        coalesceIfBusy: false
                    )
                }
            }
        }
    }

    private func captureTrackedAgents() -> [TrackedAgentProcessInput] {
        let sessions = AdeckHUDManager.shared.trackedSessionsSnapshot()
        return sessions.map { sessionID, session in
            let source = AgentSessionRecord.source(forSessionSource: session.source)
            let resolvedID = session.displaySessionId(sessionId: sessionID)
            let sessionTitle = AgentTargetLabelFormatter.resolvedSessionTitle(
                sourceID: source.id,
                sessionID: resolvedID,
                session: session
            )
            let workspaceLabel = AgentTargetLabelFormatter.workspaceLabel(
                cwd: session.cwd,
                remoteHost: session.remoteHostName
            )
            let statusLabel: String? = session.status == .idle
                ? nil
                : AgentTargetLabelFormatter.shortStatusLabel(for: session.status)
            return TrackedAgentProcessInput(
                sessionID: sessionID,
                source: source.id,
                displayName: source.displayName,
                sessionTitle: sessionTitle,
                statusLabel: statusLabel,
                workspaceLabel: workspaceLabel,
                workingDirectory: session.cwd,
                cliPid: session.cliPid,
                cliStartTime: session.cliStartTime,
                isRemote: session.isRemote,
                surfaceID: session.adeckSurfaceId
            )
        }
    }

    private func captureAdeckDaemon() -> AdeckDaemonResourceInput {
        let headlessPIDs = Array(AdeckDaemonRuntime.shared.activeProcessPIDsSync)
        let childTabs = AdeckDaemonWindowController.existingShared?.childTabs ?? []

        var childTabForegroundPIDs: [pid_t] = []
        var childTabSurfaceIDs = Set<String>()
        var gpuBytes: UInt64 = 0
        var terminalBytes: UInt64 = 0

        for tab in childTabs {
            let surfaces = Array(tab.surfaceTree)
            let stats = Self.sumSurfaceMemory(surfaces)
            gpuBytes &+= stats.gpuBytes
            terminalBytes &+= stats.terminalBytes
            for surface in surfaces {
                childTabSurfaceIDs.insert(surface.id.uuidString)
                if !surface.processExited,
                   let fg = surface.surfaceModel?.foregroundPID,
                   fg > 0 {
                    childTabForegroundPIDs.append(pid_t(fg))
                }
            }
        }

        return AdeckDaemonResourceInput(
            headlessPIDs: headlessPIDs,
            childTabForegroundPIDs: childTabForegroundPIDs,
            childTabSurfaceIDs: childTabSurfaceIDs,
            childTabCount: childTabs.count,
            gpuMemoryBytes: gpuBytes,
            terminalMemoryBytes: terminalBytes
        )
    }

    private func captureTerminalTabs() -> [TerminalTabProcessInput] {
        let customizations = TabGroupCustomizationStore.shared
        var inputs: [TerminalTabProcessInput] = []
        var seenIDs = Set<ObjectIdentifier>()

        // 1. Standard Terminal windows and Quick Terminal windows.
        // ALController and AdeckDaemonWindowController are captured explicitly below.
        for controller in BaseTerminalController.allLive {
            if controller is ALController || controller is AdeckDaemonWindowController {
                continue
            }
            let id = ObjectIdentifier(controller)
            guard seenIDs.insert(id).inserted else { continue }

            let surfaces = controller.allManagedSurfaces
            let pids: [pid_t] = surfaces.compactMap { surface in
                guard !surface.processExited,
                      let fg = surface.surfaceModel?.foregroundPID,
                      fg > 0 else {
                    return nil
                }
                return pid_t(fg)
            }
            let surfaceStats = Self.sumSurfaceMemory(surfaces)
            guard !pids.isEmpty || surfaceStats.gpuBytes > 0 || surfaceStats.terminalBytes > 0 else {
                continue
            }

            let activeSurface = controller.focusedSurface ?? surfaces.first
            let rawTitle = (controller.window?.title ?? activeSurface?.title ?? "")
                .strippingNotificationBellPrefix
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.isEmpty ? String(localized: "Terminal") : rawTitle

            let directoryLabel = Self.directoryLabel(
                for: activeSurface?.effectivePwd,
                customizations: customizations
            )
            let origin: ResourceGroupOrigin = (controller is QuickTerminalController)
                ? .quickTerminal
                : .terminal

            inputs.append(TerminalTabProcessInput(
                id: GlobalResourceTreeBuilder.terminalInputID(forControllerID: id),
                title: title,
                directoryLabel: directoryLabel,
                workingDirectory: activeSurface?.effectivePwd,
                foregroundPIDs: pids,
                surfaceIDs: Set(surfaces.map { $0.id.uuidString }),
                origin: origin,
                launcherTabID: nil,
                gpuMemoryBytes: surfaceStats.gpuBytes,
                terminalMemoryBytes: surfaceStats.terminalBytes
            ))
        }

        // 2. Embedded Agentic Launcher (AL) terminal tabs (both visible and hidden).
        for launcherTab in ALManager.shared.launcherTabResourceSnapshots() {
            let surfaces = launcherTab.surfaces
            let pids: [pid_t] = surfaces.compactMap { surface in
                guard !surface.processExited,
                      let fg = surface.surfaceModel?.foregroundPID,
                      fg > 0 else {
                    return nil
                }
                return pid_t(fg)
            }
            let surfaceStats = Self.sumSurfaceMemory(surfaces)
            guard !pids.isEmpty || surfaceStats.gpuBytes > 0 || surfaceStats.terminalBytes > 0 else {
                continue
            }

            let activeSurface = launcherTab.focusedSurface ?? surfaces.first
            let rawTitle = launcherTab.title
                .strippingNotificationBellPrefix
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.isEmpty ? String(localized: "Terminal") : rawTitle
            let directoryLabel = Self.directoryLabel(
                for: activeSurface?.effectivePwd,
                customizations: customizations
            )

            inputs.append(TerminalTabProcessInput(
                id: "al-\(launcherTab.id.uuidString)",
                title: title,
                directoryLabel: directoryLabel,
                workingDirectory: activeSurface?.effectivePwd,
                foregroundPIDs: pids,
                surfaceIDs: Set(surfaces.map { $0.id.uuidString }),
                origin: .agenticLauncher,
                launcherTabID: launcherTab.id,
                gpuMemoryBytes: surfaceStats.gpuBytes,
                terminalMemoryBytes: surfaceStats.terminalBytes
            ))
        }

        return inputs
    }

    private static func sumSurfaceMemory(
        _ surfaces: [Ghostty.SurfaceView]
    ) -> (gpuBytes: UInt64, terminalBytes: UInt64) {
        var gpuBytes: UInt64 = 0
        var terminalBytes: UInt64 = 0
        for surface in surfaces {
            guard let stats = surface.surfaceModel?.memoryStats else { continue }
            gpuBytes &+= stats.gpuBytes
            terminalBytes &+= stats.terminalBytes
        }
        return (gpuBytes, terminalBytes)
    }

    private static func directoryLabel(
        for pwd: String?,
        customizations: TabGroupCustomizationStore
    ) -> String? {
        guard let pwd, !pwd.isEmpty else { return nil }
        let key = TabGroupCustomizationStore.key(path: pwd, host: nil)
        if let custom = customizations.name(for: key), !custom.isEmpty {
            return custom
        }
        return URL(fileURLWithPath: pwd).lastPathComponent
    }

    private nonisolated static func resolveExecutablePath(pid: pid_t) -> String? {
        ProcessTreeSampler.resolveExecutablePath(pid: pid)
    }
}
#endif
