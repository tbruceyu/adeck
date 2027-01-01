import AppKit
import AdeckHUD
import Darwin
import Foundation

/// Live resource usage measured for a terminal tab from the unified `GlobalResourceMonitor`.
struct TabResourceUsage: Equatable, Sendable {
    /// Combined CPU usage percentage across all processes in the tab (e.g. `12.4` = 12.4%).
    /// `nil` until a second sample has elapsed so the UI avoids showing a misleading `0.0%`.
    let cpuPercent: Double?
    /// Combined physical memory footprint (`ri_phys_footprint` across processes plus
    /// reconciled per-tab GPU and terminal scrollback buffers) in bytes, matching the
    /// global Resources panel.
    let memoryBytes: UInt64
    /// Reconciled GPU buffer memory attributed to this tab (already included in `memoryBytes`).
    let gpuMemoryBytes: UInt64
    /// Reconciled terminal scrollback/page buffer memory attributed to this tab (already included in `memoryBytes`).
    let terminalMemoryBytes: UInt64
    /// Number of measurable OS processes included in the measurement.
    let processCount: Int
    /// Whether the tab's active surface is an SSH remote session (local stats only cover the client).
    let isRemoteSSH: Bool

    init(
        cpuPercent: Double?,
        memoryBytes: UInt64,
        gpuMemoryBytes: UInt64 = 0,
        terminalMemoryBytes: UInt64 = 0,
        processCount: Int,
        isRemoteSSH: Bool
    ) {
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
        self.gpuMemoryBytes = gpuMemoryBytes
        self.terminalMemoryBytes = terminalMemoryBytes
        self.processCount = processCount
        self.isRemoteSSH = isRemoteSSH
    }
}

/// Complete detail snapshot displayed in the left-rail hover card and Tab Overview cards.
struct TabDetailSnapshot: Equatable, Sendable {
    struct SplitTitle: Equatable, Sendable {
        let title: String
        let isFocused: Bool
    }

    let tabID: ObjectIdentifier
    let fullTitle: String
    let splitTitles: [SplitTitle]
    let directory: String?
    let remoteHost: String?
    let hasDeferredSurfaces: Bool
    var isHibernated: Bool = false
    var agentBrandSource: String? = nil
    var agentDisplayName: String? = nil
    var agentStatusLabel: String? = nil
    var agentCurrentTool: String? = nil
    let usage: TabResourceUsage?
}

/// Pure formatters for tab CPU and memory readouts.
enum TabResourceFormatter {
    static func formatMemory(_ bytes: UInt64) -> String {
        if bytes == 0 {
            return "0 MB"
        }
        let megabytes = Double(bytes) / (1024.0 * 1024.0)
        if megabytes < 1.0 {
            return "< 1 MB"
        }
        if megabytes < 1024.0 {
            return String(format: "%.0f MB", megabytes)
        }
        let gigabytes = megabytes / 1024.0
        if gigabytes < 10.0 {
            return String(format: "%.2f GB", gigabytes)
        }
        return String(format: "%.1f GB", gigabytes)
    }

    static func formatCPU(_ percent: Double) -> String {
        let clamped = max(0.0, percent)
        if clamped >= 100.0 {
            return String(format: "%.0f%%", clamped)
        }
        return String(format: "%.1f%%", clamped)
    }

    static func abbreviatingHomePath(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}

/// Pure, testable process-tree and CPU/memory calculation helpers backed by Darwin APIs.
enum ProcessTreeSampler {
    struct ProcessTable: Sendable {
        var parentByPID: [pid_t: pid_t] = [:]
        var childrenByPPID: [pid_t: [pid_t]] = [:]
        var pidsByPGID: [pid_t: [pid_t]] = [:]
        var startTimeByPID: [pid_t: TimeInterval] = [:]
        var commByPID: [pid_t: String] = [:]
    }

    struct PerPIDUsage: Equatable, Sendable {
        let memoryBytes: UInt64
        let cpuNanos: UInt64
    }

    struct RawTabSample: Sendable {
        let uptimeNanos: UInt64
        let wallTime: TimeInterval
        let cpuNanosByPID: [pid_t: UInt64]
        let memoryBytes: UInt64
        let processCount: Int
    }

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        if info.denom == 0 {
            info.numer = 1
            info.denom = 1
        }
        return info
    }()

    /// Captures all running processes in one `sysctl(KERN_PROC_ALL)` call.
    /// Unlike `proc_pidinfo(PROC_PIDTBSDINFO)`, `sysctl` includes setuid-root
    /// `/usr/bin/login` wrappers so we can walk cleanly from any shell/child
    /// process up to the app's own PID.
    static func readProcessTable() -> ProcessTable {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var byteCount = 0
        guard sysctl(&mib, 3, nil, &byteCount, nil, 0) == 0, byteCount > 0 else {
            return ProcessTable()
        }

        let estimated = byteCount / MemoryLayout<kinfo_proc>.stride
        var buffer = [kinfo_proc](repeating: kinfo_proc(), count: estimated + 64)
        var actualBytes = buffer.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 3, &buffer, &actualBytes, nil, 0) == 0 else {
            return ProcessTable()
        }

        let count = actualBytes / MemoryLayout<kinfo_proc>.stride
        var table = ProcessTable()
        table.parentByPID.reserveCapacity(count)
        table.startTimeByPID.reserveCapacity(count)
        table.commByPID.reserveCapacity(count)

        for index in 0..<count {
            var proc = buffer[index]
            let pid = proc.kp_proc.p_pid
            guard pid > 0 else { continue }
            let ppid = proc.kp_eproc.e_ppid
            let pgid = proc.kp_eproc.e_pgid
            table.parentByPID[pid] = ppid
            table.childrenByPPID[ppid, default: []].append(pid)
            if pgid > 0 {
                table.pidsByPGID[pgid, default: []].append(pid)
            }
            let start = proc.kp_proc.p_starttime
            table.startTimeByPID[pid] = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000.0
            let comm = withUnsafeBytes(of: &proc.kp_proc.p_comm) { raw -> String in
                let bytes = raw.prefix { $0 != 0 }
                return String(decoding: bytes, as: UTF8.self)
            }
            if !comm.isEmpty {
                table.commByPID[pid] = comm
            }
        }
        return table
    }

    static func resolveExecutablePath(pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    /// Returns `true` when `pid` is the main executable of a different Adeck
    /// app bundle than `hostExecutablePath` (for example, a Debug `Adeck.app`
    /// launched directly from a Release terminal, or vice versa). Same-bundle
    /// sibling helpers such as `FilePreviewProcess` share `hostExecutablePath`
    /// and return `false`.
    static func isForeignAdeckHost(
        pid: pid_t,
        hostPID: pid_t,
        hostExecutablePath: String?,
        executablePathProvider: (pid_t) -> String?
    ) -> Bool {
        guard pid > 0, pid != hostPID,
              let hostPath = normalizedExecutablePath(hostExecutablePath),
              let candidatePath = normalizedExecutablePath(executablePathProvider(pid)),
              candidatePath != hostPath else {
            return false
        }
        return isAdeckAppHostExecutable(candidatePath)
    }

    /// Resolves every PID belonging to a tab's terminal surfaces (including
    /// shell wrappers, foreground jobs, background jobs, and split panes),
    /// stopping at any nested foreign Adeck app bundle so Debug and Release
    /// instances never double-count each other.
    static func collectTabPIDs(
        foregroundPIDs: [pid_t],
        hostPID: pid_t,
        table: ProcessTable,
        hostExecutablePath: String? = nil,
        executablePathProvider: (pid_t) -> String? = { _ in nil }
    ) -> Set<pid_t> {
        func isForeignHost(_ pid: pid_t) -> Bool {
            guard hostExecutablePath != nil else { return false }
            return isForeignAdeckHost(
                pid: pid,
                hostPID: hostPID,
                hostExecutablePath: hostExecutablePath,
                executablePathProvider: executablePathProvider
            )
        }

        var roots = Set<pid_t>()

        for fgPID in foregroundPIDs where fgPID > 0 {
            var seeds = table.pidsByPGID[fgPID] ?? []
            if table.parentByPID[fgPID] != nil {
                seeds.append(fgPID)
            }
            for seed in seeds {
                if let root = rootChildUnderHost(pid: seed, hostPID: hostPID, parentByPID: table.parentByPID) {
                    if !isForeignHost(root) {
                        roots.insert(root)
                    }
                } else if !hasForeignAdeckAncestorOrSelf(
                    pid: seed,
                    parentByPID: table.parentByPID,
                    isForeignHost: isForeignHost
                ) {
                    roots.insert(seed)
                }
            }
        }

        var collected = Set<pid_t>()
        var queue = Array(roots)
        var cursor = 0
        while cursor < queue.count {
            let pid = queue[cursor]
            cursor += 1
            guard !isForeignHost(pid) else { continue }
            guard collected.insert(pid).inserted else { continue }
            if let children = table.childrenByPPID[pid] {
                queue.append(contentsOf: children)
            }
        }
        return collected
    }

    private static func hasForeignAdeckAncestorOrSelf(
        pid: pid_t,
        parentByPID: [pid_t: pid_t],
        isForeignHost: (pid_t) -> Bool
    ) -> Bool {
        var current = pid
        var visited = Set<pid_t>()
        for _ in 0..<64 {
            guard current > 1, visited.insert(current).inserted else {
                return false
            }
            if isForeignHost(current) {
                return true
            }
            guard let parent = parentByPID[current] else {
                return false
            }
            current = parent
        }
        return false
    }

    private static func normalizedExecutablePath(_ rawPath: String?) -> String? {
        guard let rawPath, !rawPath.isEmpty else { return nil }
        return URL(fileURLWithPath: rawPath)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }

    private static func isAdeckAppHostExecutable(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        guard url.lastPathComponent.lowercased() == "adeck" else { return false }
        let macOSDir = url.deletingLastPathComponent()
        guard macOSDir.lastPathComponent.lowercased() == "macos" else { return false }
        let contentsDir = macOSDir.deletingLastPathComponent()
        guard contentsDir.lastPathComponent.lowercased() == "contents" else { return false }
        let appBundle = contentsDir.deletingLastPathComponent()
        return appBundle.pathExtension.lowercased() == "app"
    }

    private static func rootChildUnderHost(
        pid: pid_t,
        hostPID: pid_t,
        parentByPID: [pid_t: pid_t]
    ) -> pid_t? {
        var current = pid
        var visited = Set<pid_t>()
        for _ in 0..<64 {
            guard current > 1, visited.insert(current).inserted,
                  let parent = parentByPID[current] else {
                return nil
            }
            if parent == hostPID {
                return current
            }
            current = parent
        }
        return nil
    }

    static func samplePerPIDUsage(for pids: Set<pid_t>) -> [pid_t: PerPIDUsage] {
        var usageByPID: [pid_t: PerPIDUsage] = [:]
        usageByPID.reserveCapacity(pids.count)

        for pid in pids {
            var rusage = rusage_info_v4()
            let result = withUnsafeMutablePointer(to: &rusage) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, rebound)
                }
            }
            guard result == 0 else { continue }
            let ticks = rusage.ri_user_time &+ rusage.ri_system_time
            usageByPID[pid] = PerPIDUsage(
                memoryBytes: rusage.ri_phys_footprint,
                cpuNanos: machTicksToNanos(ticks))
        }

        return usageByPID
    }

    static func sampleUsage(for pids: Set<pid_t>) -> RawTabSample {
        let perPID = samplePerPIDUsage(for: pids)
        var cpuNanosByPID: [pid_t: UInt64] = [:]
        cpuNanosByPID.reserveCapacity(perPID.count)
        var totalMemory: UInt64 = 0

        for (pid, usage) in perPID {
            totalMemory &+= usage.memoryBytes
            cpuNanosByPID[pid] = usage.cpuNanos
        }

        return RawTabSample(
            uptimeNanos: DispatchTime.now().uptimeNanoseconds,
            wallTime: Date().timeIntervalSince1970,
            cpuNanosByPID: cpuNanosByPID,
            memoryBytes: totalMemory,
            processCount: perPID.count)
    }

    static func computeCPUPercent(
        previous: RawTabSample,
        current: RawTabSample,
        startTimes: [pid_t: TimeInterval]
    ) -> Double? {
        guard current.uptimeNanos > previous.uptimeNanos else { return nil }
        let dtNanos = current.uptimeNanos - previous.uptimeNanos
        // Require at least 100ms elapsed to avoid jittery instantaneous spikes.
        guard dtNanos >= 100_000_000 else { return nil }

        var deltaCPUNanos: UInt64 = 0
        for (pid, currCPU) in current.cpuNanosByPID {
            if let prevCPU = previous.cpuNanosByPID[pid] {
                if currCPU >= prevCPU {
                    deltaCPUNanos &+= (currCPU - prevCPU)
                }
            } else if let startTime = startTimes[pid],
                      startTime >= previous.wallTime - 0.05 {
                // Include CPU time accrued by short-lived child processes that
                // spawned inside this sampling window.
                deltaCPUNanos &+= currCPU
            }
        }

        return max(0.0, Double(deltaCPUNanos) / Double(dtNanos) * 100.0)
    }

    private static func machTicksToNanos(_ ticks: UInt64) -> UInt64 {
        let numer = UInt64(timebase.numer)
        let denom = UInt64(timebase.denom)
        return (ticks / denom) &* numer &+ ((ticks % denom) &* numer) / denom
    }
}

/// Resolves display metadata and unified resource usage for any terminal tab window.
@MainActor
enum TabDetailMetadataBuilder {
    /// Projects a terminal tab's resource usage directly from the global resource snapshot
    /// so left-rail hover cards, Tab Overview overlays, and the top-right Resources panel
    /// share a single data source and identical calculation methodology.
    static func tabUsage(
        for window: NSWindow,
        from snapshot: GlobalResourceSnapshot
    ) -> TabResourceUsage? {
        guard let controller = window.windowController as? BaseTerminalController else {
            return nil
        }
        if let terminalController = controller as? TerminalController,
           terminalController.hasDeferredSurfaces || terminalController.isHibernated {
            return nil
        }

        let groupID = GlobalResourceTreeBuilder.terminalGroupID(for: controller)
        guard let group = snapshot.group(id: groupID) else {
            return nil
        }

        let activeSurface = controller.focusedSurface ?? controller.allManagedSurfaces.first
        let isRemote: Bool
        if case .remote = activeSurface?.sshConnectionState ?? .unknown {
            isRemote = true
        } else {
            isRemote = false
        }

        return TabResourceUsage(
            cpuPercent: group.cpuPercent,
            memoryBytes: group.memoryBytes,
            gpuMemoryBytes: group.gpuMemoryBytes,
            terminalMemoryBytes: group.terminalMemoryBytes,
            processCount: group.processCount,
            isRemoteSSH: isRemote)
    }

    static func snapshot(
        for window: NSWindow,
        usage: TabResourceUsage?
    ) -> TabDetailSnapshot {
        let controller = window.windowController as? BaseTerminalController
        let terminalController = controller as? TerminalController
        let trimmedOverride = controller?.titleOverride?.trimmingCharacters(in: .whitespacesAndNewlines)

        if case .creating(let draft) = controller?.visualAgentPresentation {
            let fullTitle = (trimmedOverride?.isEmpty == false ? trimmedOverride : nil)
                ?? String(localized: "New Agent Session")
            return TabDetailSnapshot(
                tabID: ObjectIdentifier(window),
                fullTitle: fullTitle,
                splitTitles: [],
                directory: TabResourceFormatter.abbreviatingHomePath(draft.normalizedWorkingDirectory),
                remoteHost: nil,
                hasDeferredSurfaces: terminalController?.hasDeferredSurfaces ?? false,
                isHibernated: terminalController?.isHibernated ?? false,
                agentBrandSource: nil,
                agentDisplayName: nil,
                agentStatusLabel: nil,
                agentCurrentTool: nil,
                usage: usage)
        }
        if case .streamingSession(let binding) = controller?.visualAgentPresentation {
            let fullTitle = (trimmedOverride?.isEmpty == false ? trimmedOverride : nil)
                ?? binding.title
                ?? binding.displayName
            return TabDetailSnapshot(
                tabID: ObjectIdentifier(window),
                fullTitle: fullTitle,
                splitTitles: [],
                directory: TabResourceFormatter.abbreviatingHomePath(binding.workingDirectory),
                remoteHost: nil,
                hasDeferredSurfaces: false,
                isHibernated: false,
                agentBrandSource: binding.sourceID,
                agentDisplayName: binding.displayName,
                agentStatusLabel: binding.isRunning
                    ? String(localized: "Streaming")
                    : String(localized: "Idle"),
                agentCurrentTool: nil,
                usage: usage)
        }

        let rawTitle = window.title.strippingNotificationBellPrefix
        let fallbackTitle = rawTitle.isEmpty ? String(localized: "Terminal") : rawTitle

        let focusedID = controller?.focusedSurface?.id
        let liveSurfaces = controller?.surfaceTree.map { $0 } ?? []
        let splitTitles: [TabDetailSnapshot.SplitTitle]
        if !liveSurfaces.isEmpty {
            splitTitles = liveSurfaces.map { surface in
                let cleaned = surface.title.strippingNotificationBellPrefix
                return TabDetailSnapshot.SplitTitle(
                    title: cleaned.isEmpty ? String(localized: "Terminal") : cleaned,
                    isFocused: surface.id == focusedID)
            }
        } else if let deferred = terminalController?.deferredSurfaceMetadata, !deferred.isEmpty {
            splitTitles = deferred.map { surface in
                let cleaned = (surface.title ?? "").strippingNotificationBellPrefix
                return TabDetailSnapshot.SplitTitle(
                    title: cleaned.isEmpty ? String(localized: "Terminal") : cleaned,
                    isFocused: surface.isFocused)
            }
        } else {
            splitTitles = []
        }

        let activeSurface = controller?.focusedSurface ?? liveSurfaces.first

        // Resolve live Agent metadata (in-memory only, zero I/O).
        var agentBrandSource: String?
        var agentDisplayName: String?
        var agentStatusLabel: String?
        var agentCurrentTool: String?
        var agentSessionTitle: String?
        if let surface = activeSurface,
           let match = AdeckHUDManager.shared.session(forSurfaceId: surface.id.uuidString) {
            let source = AgentSessionRecord.source(forSessionSource: match.session.source)
            let sessionID = match.session.displaySessionId(sessionId: match.sessionId)
            agentBrandSource = source.id
            agentDisplayName = source.displayName
            agentStatusLabel = AgentTargetLabelFormatter.shortStatusLabel(for: match.session.status)
            agentCurrentTool = match.session.currentTool
            agentSessionTitle = AgentTargetLabelFormatter.resolvedSessionTitle(
                sourceID: source.id,
                sessionID: sessionID,
                session: match.session,
                controllerTitleOverride: controller?.titleOverride,
                surfaceTitle: surface.title
            )
        }

        let fullTitle: String
        if let overrideTitle = trimmedOverride, !overrideTitle.isEmpty {
            fullTitle = overrideTitle
        } else if splitTitles.count > 1 {
            fullTitle = splitTitles.map(\.title).joined(separator: " | ")
        } else if let agentSessionTitle, !agentSessionTitle.isEmpty {
            fullTitle = agentSessionTitle
        } else if let only = splitTitles.first, !only.title.isEmpty {
            fullTitle = only.title
        } else {
            fullTitle = fallbackTitle
        }

        let sshState = activeSurface?.sshConnectionState ?? .unknown
        let remoteHost: String?
        let directory: String?
        if case .remote(let endpoint) = sshState {
            remoteHost = endpoint.groupLabel
            let localHostnames = VerticalTabRail.localHostnames
            let titlePath = VerticalTabRail.remoteTitlePath(
                from: [fullTitle, rawTitle],
                sshState: sshState,
                localHostnames: localHostnames)
            directory = titlePath
                ?? activeSurface?.remotePromptDirectory(
                    for: endpoint,
                    localHostnames: localHostnames,
                    ttl: 1.5)
        } else {
            remoteHost = nil
            let rawPwd = activeSurface?.effectivePwd
                ?? liveSurfaces.first?.effectivePwd
                ?? terminalController?.deferredWorkingDirectory
            directory = TabResourceFormatter.abbreviatingHomePath(rawPwd)
        }

        return TabDetailSnapshot(
            tabID: ObjectIdentifier(window),
            fullTitle: fullTitle,
            splitTitles: splitTitles,
            directory: directory,
            remoteHost: remoteHost,
            hasDeferredSurfaces: terminalController?.hasDeferredSurfaces ?? false,
            isHibernated: terminalController?.isHibernated ?? false,
            agentBrandSource: agentBrandSource,
            agentDisplayName: agentDisplayName,
            agentStatusLabel: agentStatusLabel,
            agentCurrentTool: agentCurrentTool,
            usage: usage)
    }

    static func plainToolTip(for snapshot: TabDetailSnapshot) -> String {
        var lines: [String] = [snapshot.fullTitle]
        if let directory = snapshot.directory, !directory.isEmpty {
            if let host = snapshot.remoteHost {
                lines.append("\(host):\(directory)")
            } else {
                lines.append(directory)
            }
        }
        if snapshot.isHibernated {
            lines.append(String(localized: "Idle Agent sleeping (resources reclaimed)"))
        } else if snapshot.hasDeferredSurfaces {
            lines.append(String(localized: "Restored tab (not loaded yet)"))
        } else if let usage = snapshot.usage {
            let cpuText = usage.cpuPercent.map(TabResourceFormatter.formatCPU) ?? "—"
            let memText = TabResourceFormatter.formatMemory(usage.memoryBytes)
            let cpuLabel = String(localized: "CPU")
            let memLabel = String(localized: "Memory")
            lines.append("\(cpuLabel): \(cpuText)  ·  \(memLabel): \(memText)")
        }
        return lines.joined(separator: "\n")
    }
}
