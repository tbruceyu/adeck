#if os(macOS)
import AdeckCore
import CryptoKit
import Darwin
import Foundation
import OSLog

/// Manages the lifecycle of the local AdeckDaemon engine (`adeck-daemon serve`)
/// communicating over authenticated loopback TCP/IP (`127.0.0.1` via
/// `<data_dir>/http.endpoint`) with private Unix domain socket fallback under
/// `~/.adeck/daemon/` (isolated per Debug/Release bundle).
@MainActor
final class AdeckDaemonSupervisor: ObservableObject {
    static let shared = AdeckDaemonSupervisor()

    nonisolated static let binaryPathDefaultsKey = "adeckDaemon.binaryPath"
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "AdeckDaemonSupervisor"
    )

    enum Status: Equatable, Sendable {
        case unknown
        case starting
        case running(managed: Bool, pid: Int32?)
        case offline
        case binaryMissing
        case failed(String)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    struct PendingUpgradeState: Equatable, Sendable {
        let targetBinaryPath: String
        let activeWorkCount: Int
        let detectedAt: Date
    }

    enum DaemonUpgradeDecision: Equatable, Sendable {
        case keepRunning
        case restartImmediately
        case deferUntilIdle(activeWorkCount: Int)
    }

    @Published private(set) var status: Status = .unknown
    @Published private(set) var health: AdeckDaemonHealth?
    @Published private(set) var resolvedBinaryPath: String?
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var pendingUpgradeRestart: PendingUpgradeState?

    private final class BinaryHashCache: @unchecked Sendable {
        private struct Entry {
            let mtimeSeconds: TimeInterval
            let fileSize: UInt64
            let sha256: String
        }

        private let lock = NSLock()
        private var entries: [String: Entry] = [:]

        func sha256(forPath path: String) -> String? {
            let fm = FileManager.default
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  let modDate = attrs[.modificationDate] as? Date,
                  let sizeNum = attrs[.size] as? NSNumber else {
                return nil
            }
            let mtime = modDate.timeIntervalSince1970
            let size = sizeNum.uint64Value
            if let cached = lock.withLock({ entries[path] }),
               cached.mtimeSeconds == mtime,
               cached.fileSize == size {
                return cached.sha256
            }
            guard let handle = FileHandle(forReadingAtPath: path) else {
                return nil
            }
            defer { try? handle.close() }
            var hasher = SHA256()
            while true {
                let chunk = (try? handle.read(upToCount: 64 * 1024)) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            lock.withLock {
                if entries.count > 8 {
                    entries.removeAll(keepingCapacity: true)
                }
                entries[path] = Entry(mtimeSeconds: mtime, fileSize: size, sha256: digest)
            }
            return digest
        }
    }

    private nonisolated static let binaryHashCache = BinaryHashCache()

    /// Compute cached lowercase hex SHA-256 of an `adeck-daemon` executable using
    /// bounded streaming chunks so unchanged daemon binaries are never restarted
    /// solely because an app bundle repackage refreshed file mtime.
    nonisolated static func binarySHA256(atPath path: String) -> String? {
        binaryHashCache.sha256(forPath: path)
    }

    private final class PIDBox: @unchecked Sendable {
        private let lock = NSLock()
        private var pid: pid_t?

        func get() -> pid_t? {
            lock.withLock { pid }
        }

        func set(_ value: pid_t?) {
            lock.withLock { pid = value }
        }
    }

    private nonisolated static let sharedPIDBox = PIDBox()
    private let client: AdeckDaemonClient
    private let pidBox: PIDBox
    private var managedProcess: Process?
    private var inFlightEnsureTask: Task<Bool, Never>?
    private var drainWatcherTask: Task<Void, Never>?

    /// Thread-safe snapshot of the live shared AdeckDaemon daemon PID readable
    /// from any isolation domain without hopping onto `MainActor`.
    nonisolated static var currentSharedDaemonPIDSync: pid_t? {
        sharedPIDBox.get()
    }

    /// Thread-safe snapshot of the live AdeckDaemon daemon PID (managed or
    /// externally adopted) for single-source-of-truth resource accounting.
    nonisolated var currentDaemonPIDSync: pid_t? {
        pidBox.get()
    }

    var logFileURL: URL {
        URL(fileURLWithPath: SocketPath.adeckDaemonLogFilePath(), isDirectory: false)
    }

    var dataDirectoryURL: URL {
        URL(fileURLWithPath: SocketPath.adeckDaemonDataDirectoryPath(), isDirectory: true)
    }

    init(client: AdeckDaemonClient = .shared) {
        self.client = client
        self.pidBox = (client === AdeckDaemonClient.shared) ? Self.sharedPIDBox : PIDBox()
        self.resolvedBinaryPath = Self.locateBinary()
    }

    /// Resolves the `adeck-daemon` executable across explicit overrides,
    /// app bundle resources, standard user install locations, and (in Debug) local dev builds.
    nonisolated static func locateBinary(
        fileManager: FileManager = .default,
        bundle: Bundle = .main
    ) -> String? {
        var candidates: [String] = []

        if let envPath = ProcessInfo.processInfo.environment["ADECK_ADECK_DAEMON_BIN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envPath.isEmpty {
            candidates.append(envPath)
        }
        if let savedPath = UserDefaults.standard.string(forKey: binaryPathDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !savedPath.isEmpty {
            candidates.append(savedPath)
        }

        if let macOSDir = bundle.executableURL?.deletingLastPathComponent() {
            candidates.append(macOSDir.appendingPathComponent("adeck-daemon").path)
        }
        if let resourceURL = bundle.resourceURL {
            candidates.append(resourceURL.appendingPathComponent("adeck-daemon").path)
            candidates.append(resourceURL.appendingPathComponent("bin/adeck-daemon").path)
        }

        let home = fileManager.homeDirectoryForCurrentUser.path
        candidates.append("\(home)/.adeck/bin/adeck-daemon")
        candidates.append("\(home)/.local/bin/adeck-daemon")
        candidates.append("/opt/homebrew/bin/adeck-daemon")
        candidates.append("/usr/local/bin/adeck-daemon")

        #if DEBUG
        // Fallback to monorepo dev build when running from source checkout.
        // Prefer whichever of release/debug was built more recently so local
        // debug iterations never accidentally spawn a stale release binary.
        let sourceURL = URL(fileURLWithPath: #filePath)
        var ancestor = sourceURL.deletingLastPathComponent()
        for _ in 0..<8 {
            let releaseBin = ancestor.appendingPathComponent("AdeckDaemon/target/release/adeck-daemon").path
            let debugBin = ancestor.appendingPathComponent("AdeckDaemon/target/debug/adeck-daemon").path
            let releaseMtime = (try? fileManager.attributesOfItem(atPath: releaseBin))?[.modificationDate] as? Date
            let debugMtime = (try? fileManager.attributesOfItem(atPath: debugBin))?[.modificationDate] as? Date
            if let debugMtime, let releaseMtime, debugMtime > releaseMtime {
                candidates.append(debugBin)
                candidates.append(releaseBin)
            } else {
                candidates.append(releaseBin)
                candidates.append(debugBin)
            }
            let parent = ancestor.deletingLastPathComponent()
            if parent.path == ancestor.path { break }
            ancestor = parent
        }
        #endif

        var seen = Set<String>()
        for rawPath in candidates {
            let expanded = (rawPath as NSString).expandingTildeInPath
            guard seen.insert(expanded).inserted else { continue }
            if fileManager.isExecutableFile(atPath: expanded) {
                return expanded
            }
        }
        return nil
    }

    func refreshStatus() async {
        resolvedBinaryPath = Self.locateBinary()
        do {
            let liveHealth = try await client.fetchHealth()
            health = liveHealth
            lastErrorMessage = nil
            let managed = managedProcess?.isRunning == true
            let resolvedPID: Int32? = liveHealth.pid ?? (managed ? managedProcess?.processIdentifier : nil)
            pidBox.set(resolvedPID.map { pid_t($0) })
            status = .running(managed: managed, pid: resolvedPID)
        } catch {
            health = nil
            pidBox.set(nil)
            if resolvedBinaryPath == nil {
                status = .binaryMissing
            } else {
                status = .offline
            }
        }
    }

    /// Ensures the local AdeckDaemon service is healthy and reachable over UDS.
    /// Adopts an existing local instance if already running; otherwise spawns a
    /// managed instance and waits until `/v1/health` responds.
    @discardableResult
    func ensureRunning(timeout: TimeInterval = 5.0) async -> Bool {
        if let existing = inFlightEnsureTask {
            return await existing.value
        }
        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            return await self.performEnsureRunning(timeout: timeout)
        }
        inFlightEnsureTask = task
        let result = await task.value
        inFlightEnsureTask = nil
        return result
    }

    func restart() async {
        drainWatcherTask?.cancel()
        drainWatcherTask = nil
        pendingUpgradeRestart = nil
        await stopLocalDaemon()
        try? await Task.sleep(for: .milliseconds(200))
        _ = await ensureRunning(timeout: 5.0)
    }

    /// Immediately apply a deferred daemon binary upgrade (interrupting any
    /// still-running Bot tasks instead of waiting for drain completion).
    func applyPendingUpgradeNow() async {
        await restart()
    }

    /// Gracefully stops either a managed daemon or an adopted local UDS daemon
    /// without blocking the main thread.
    func stopLocalDaemon() async {
        drainWatcherTask?.cancel()
        drainWatcherTask = nil
        pendingUpgradeRestart = nil
        let managedProc = managedProcess
        let targetPID: pid_t? = if let proc = managedProc, proc.isRunning {
            pid_t(proc.processIdentifier)
        } else {
            health?.pid.map { pid_t($0) } ?? pidBox.get()
        }

        managedProcess = nil
        health = nil
        pidBox.set(nil)
        status = resolvedBinaryPath == nil ? .binaryMissing : .offline

        if let proc = managedProc, proc.isRunning {
            proc.terminate()
        }
        if let pid = targetPID, pid > 0 {
            await Self.terminateDaemonProcessAsync(pid: pid)
        }
    }

    /// Non-blocking stop for synchronous teardown paths (e.g. feature toggle off).
    /// Sends SIGTERM immediately and escalates to SIGKILL asynchronously off the main thread.
    func stopManagedDaemon() {
        drainWatcherTask?.cancel()
        drainWatcherTask = nil
        pendingUpgradeRestart = nil
        let proc = managedProcess
        let pid: pid_t? = proc?.isRunning == true ? pid_t(proc!.processIdentifier) : nil
        managedProcess = nil
        health = nil
        pidBox.set(nil)
        status = resolvedBinaryPath == nil ? .binaryMissing : .offline

        if let proc, proc.isRunning {
            proc.terminate()
        }
        if let pid, pid > 0 {
            Task.detached(priority: .utility) {
                await Self.terminateDaemonProcessAsync(pid: pid)
            }
        }
    }

    /// Evaluates whether a local `adeck-daemon` process should be terminated
    /// when the main macOS app exits normally (`Cmd+Q` / Quit).
    ///
    /// - Directly spawned child daemons (`isManaged == true`) are always stopped.
    /// - Adopted local daemons (for example carried over from an earlier upgrade
    ///   relaunch) are stopped when they serve the same channel `data_dir`,
    ///   resolve to an `adeck-daemon` executable, respect Debug/Release channel
    ///   isolation, and are not owned by an external LaunchAgent plist.
    nonisolated static func shouldTerminateDaemonOnAppExit(
        isManaged: Bool,
        runningExecutablePath: String?,
        appBundlePath: String,
        runningDataDir: String?,
        expectedDataDir: String,
        hasExternalLaunchAgentPlist: Bool
    ) -> Bool {
        if isManaged {
            return true
        }
        if hasExternalLaunchAgentPlist {
            return false
        }
        if let runningDataDir, !runningDataDir.isEmpty {
            let normalizedRunningData = URL(fileURLWithPath: runningDataDir)
                .standardizedFileURL.path
            let normalizedExpectedData = URL(fileURLWithPath: expectedDataDir)
                .standardizedFileURL.path
            guard normalizedRunningData == normalizedExpectedData else {
                return false
            }
        }
        guard let runningExecutablePath, !runningExecutablePath.isEmpty else {
            return false
        }
        let normalizedRunning = URL(fileURLWithPath: runningExecutablePath)
            .standardizedFileURL.path
        let exeName = URL(fileURLWithPath: normalizedRunning).lastPathComponent
        guard exeName == "adeck-daemon" else {
            return false
        }
        let normalizedApp = URL(fileURLWithPath: appBundlePath)
            .standardizedFileURL.path
        let runningIsInstalledRelease = normalizedRunning.hasPrefix("/Applications/Adeck.app/")
        let appIsInstalledRelease = normalizedApp == "/Applications/Adeck.app"
            || normalizedApp.hasPrefix("/Applications/Adeck.app/")
        if runningIsInstalledRelease && !appIsInstalledRelease {
            return false
        }
        return true
    }

    /// Synchronously shuts down the app's local `adeck-daemon` background
    /// process when the main app terminates normally (`applicationWillTerminate`).
    ///
    /// Sends `SIGTERM` immediately so `adeck-daemon` can cleanly shut down its
    /// channels (e.g. `lark-cli`), SSH tunnels, and socket files, waits briefly
    /// (bounded to 500 ms; typically completes in ~15 ms), and escalates to
    /// `SIGKILL` if the process is wedged so no orphan survives app exit.
    func terminateLocalDaemonForAppExit(graceTimeoutSeconds: TimeInterval = 0.5) {
        inFlightEnsureTask?.cancel()
        inFlightEnsureTask = nil
        drainWatcherTask?.cancel()
        drainWatcherTask = nil
        pendingUpgradeRestart = nil

        let proc = managedProcess
        let isManaged = proc?.isRunning == true
        let expectedDataDir = SocketPath.adeckDaemonDataDirectoryPath()
        let pidFromFile = Self.readPIDFile(inDataDir: expectedDataDir)
        let targetPID: pid_t? = if let proc, proc.isRunning {
            pid_t(proc.processIdentifier)
        } else {
            health?.pid.map { pid_t($0) } ?? pidBox.get() ?? pidFromFile
        }
        let runningDataDir = health?.dataDir

        managedProcess = nil
        health = nil
        pidBox.set(nil)
        status = resolvedBinaryPath == nil ? .binaryMissing : .offline

        guard let pid = targetPID, pid > 0, kill(pid, 0) == 0 else { return }

        let runningPath = Self.processExecutablePath(pid: pid)
        let launchAgentPlistPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/dev.adeck.adeck-daemon.plist")
            .path
        let hasExternalLaunchAgent = FileManager.default.fileExists(atPath: launchAgentPlistPath)
        guard Self.shouldTerminateDaemonOnAppExit(
            isManaged: isManaged,
            runningExecutablePath: runningPath,
            appBundlePath: Bundle.main.bundlePath,
            runningDataDir: runningDataDir,
            expectedDataDir: expectedDataDir,
            hasExternalLaunchAgentPlist: hasExternalLaunchAgent
        ) else {
            return
        }

        Self.logger.info("Stopping local AdeckDaemon pid=\(pid) on normal app exit")
        if let proc, proc.isRunning {
            proc.terminate()
        } else {
            kill(pid, SIGTERM)
        }

        let deadline = Date().addingTimeInterval(max(0.05, graceTimeoutSeconds))
        while Date() < deadline {
            if kill(pid, 0) != 0 {
                return
            }
            usleep(10_000)
        }
        if kill(pid, 0) == 0 {
            Self.logger.warning("Escalating AdeckDaemon pid=\(pid) to SIGKILL on app exit")
            kill(pid, SIGKILL)
        }
    }

    private nonisolated static func readPIDFile(inDataDir dataDir: String) -> pid_t? {
        let pidURL = URL(fileURLWithPath: dataDir, isDirectory: true)
            .appendingPathComponent("adeck-daemon.pid")
        guard let raw = try? String(contentsOf: pidURL, encoding: .utf8),
              let parsed = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              parsed > 0 else {
            return nil
        }
        return pid_t(parsed)
    }

    /// Determines whether a live local daemon should be restarted because the
    /// bundled `adeck-daemon` binary was upgraded (for example after a Sparkle
    /// update of `/Applications/Adeck.app`).
    ///
    /// When both the running daemon's `binary_sha256` (from `/v1/health`) and
    /// the bundled binary's SHA-256 are available, content identity is
    /// authoritative: identical binaries are NEVER restarted even if repackaging
    /// bumped file mtime. Older daemons without `binary_sha256` fall back to
    /// comparing `bundledModifiedAt` against `runningStartedAt`.
    ///
    /// Safety guards prevent cross-channel or cross-environment hijacking:
    /// - Never mark a daemon stale if it manages a different `data_dir`.
    /// - Never allow a non-`/Applications/Adeck.app` binary (such as a Debug
    ///   DerivedData or isolated test build) to terminate the installed
    ///   Release `/Applications/Adeck.app` daemon.
    nonisolated static func isRunningDaemonStale(
        runningExecutablePath: String?,
        runningStartedAt: Date?,
        bundledBinaryPath: String,
        bundledModifiedAt: Date?,
        runningDataDir: String? = nil,
        expectedDataDir: String? = nil,
        runningBinarySHA256: String? = nil,
        bundledBinarySHA256: String? = nil
    ) -> Bool {
        if let runningDataDir, !runningDataDir.isEmpty,
           let expectedDataDir, !expectedDataDir.isEmpty {
            let normalizedRunningData = URL(fileURLWithPath: runningDataDir)
                .standardizedFileURL.path
            let normalizedExpectedData = URL(fileURLWithPath: expectedDataDir)
                .standardizedFileURL.path
            guard normalizedRunningData == normalizedExpectedData else { return false }
        }
        let normalizedBundle = URL(fileURLWithPath: bundledBinaryPath)
            .standardizedFileURL.path
        if let runningPath = runningExecutablePath {
            let normalizedRunning = URL(fileURLWithPath: runningPath)
                .standardizedFileURL.path
            if normalizedRunning != normalizedBundle {
                let runningIsInstalledRelease = normalizedRunning.hasPrefix("/Applications/Adeck.app/")
                let bundleIsInstalledRelease = normalizedBundle.hasPrefix("/Applications/Adeck.app/")
                if runningIsInstalledRelease && !bundleIsInstalledRelease {
                    return false
                }
                guard normalizedRunning.hasSuffix(".app/Contents/MacOS/adeck-daemon")
                    && normalizedBundle.hasSuffix(".app/Contents/MacOS/adeck-daemon")
                    && (runningIsInstalledRelease == bundleIsInstalledRelease) else {
                    return false
                }
            }
        }
        if let runningHash = runningBinarySHA256?.trimmingCharacters(in: .whitespacesAndNewlines),
           !runningHash.isEmpty,
           let bundledHash = bundledBinarySHA256?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bundledHash.isEmpty {
            return runningHash.caseInsensitiveCompare(bundledHash) != .orderedSame
        }
        guard let bundledModifiedAt, let runningStartedAt else { return false }
        return bundledModifiedAt.timeIntervalSince(runningStartedAt) > 1.0
    }

    /// Decide whether a running daemon should stay alive, restart immediately,
    /// or wait for active Bot turns/dispatches to drain before restarting.
    nonisolated static func evaluateDaemonUpgrade(
        isStale: Bool,
        activeBotWorkCount: Int
    ) -> DaemonUpgradeDecision {
        guard isStale else { return .keepRunning }
        if activeBotWorkCount > 0 {
            return .deferUntilIdle(activeWorkCount: activeBotWorkCount)
        }
        return .restartImmediately
    }

    private nonisolated static func processExecutablePath(pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let len = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard len > 0 else { return nil }
        return String(cString: buffer)
    }

    private nonisolated static func processStartDate(pid: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let res = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard res == size else { return nil }
        let seconds = TimeInterval(info.pbi_start_tvsec)
            + TimeInterval(info.pbi_start_tvusec) / 1_000_000.0
        guard seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private nonisolated static func terminateDaemonProcessAsync(pid: pid_t) async {
        guard pid > 0, kill(pid, 0) == 0 else { return }
        kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if kill(pid, 0) != 0 {
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        kill(pid, SIGKILL)
        try? await Task.sleep(for: .milliseconds(100))
    }

    private func performEnsureRunning(timeout: TimeInterval) async -> Bool {
        resolvedBinaryPath = Self.locateBinary()

        if let liveHealth = try? await client.fetchHealth() {
            let managed = managedProcess?.isRunning == true
            let resolvedPID: Int32? = liveHealth.pid ?? (managed ? managedProcess?.processIdentifier : nil)
            if !managed,
               let runningPID = resolvedPID,
               let binary = resolvedBinaryPath {
                let runningPath = Self.processExecutablePath(pid: pid_t(runningPID))
                let runningStartedAt = Self.processStartDate(pid: pid_t(runningPID))
                let bundledModDate = (try? FileManager.default.attributesOfItem(atPath: binary))?[.modificationDate] as? Date
                let bundledSHA = await Task.detached(priority: .utility) {
                    Self.binarySHA256(atPath: binary)
                }.value
                let expectedDataDir = SocketPath.adeckDaemonDataDirectoryPath()
                let isStale = Self.isRunningDaemonStale(
                    runningExecutablePath: runningPath,
                    runningStartedAt: runningStartedAt,
                    bundledBinaryPath: binary,
                    bundledModifiedAt: bundledModDate,
                    runningDataDir: liveHealth.dataDir,
                    expectedDataDir: expectedDataDir,
                    runningBinarySHA256: liveHealth.binarySHA256,
                    bundledBinarySHA256: bundledSHA
                )
                switch Self.evaluateDaemonUpgrade(
                    isStale: isStale,
                    activeBotWorkCount: liveHealth.activeBotWorkCount
                ) {
                case .restartImmediately:
                    drainWatcherTask?.cancel()
                    drainWatcherTask = nil
                    pendingUpgradeRestart = nil
                    Self.logger.info(
                        "Restarting stale local AdeckDaemon daemon pid=\(runningPID) to pick up upgraded binary at \(binary, privacy: .public)"
                    )
                    await Self.terminateDaemonProcessAsync(pid: pid_t(runningPID))
                    health = nil
                    pidBox.set(nil)
                case .deferUntilIdle(let activeCount):
                    Self.logger.info(
                        "Deferring AdeckDaemon binary upgrade restart for pid=\(runningPID) while \(activeCount, privacy: .public) active Bot task(s) drain"
                    )
                    health = liveHealth
                    lastErrorMessage = nil
                    pidBox.set(pid_t(runningPID))
                    status = .running(managed: false, pid: runningPID)
                    pendingUpgradeRestart = PendingUpgradeState(
                        targetBinaryPath: binary,
                        activeWorkCount: activeCount,
                        detectedAt: pendingUpgradeRestart?.detectedAt ?? Date()
                    )
                    startUpgradeDrainWatcher(
                        runningPID: pid_t(runningPID),
                        targetBinaryPath: binary,
                        expectedSHA256: bundledSHA
                    )
                    AdeckDaemonSettings.shared.syncToDaemonIfNeeded()
                    Task.detached(priority: .utility) {
                        _ = await AgentCapabilityStore.refreshFromAdeckDaemon()
                    }
                    return true
                case .keepRunning:
                    drainWatcherTask?.cancel()
                    drainWatcherTask = nil
                    pendingUpgradeRestart = nil
                    health = liveHealth
                    lastErrorMessage = nil
                    pidBox.set(pid_t(runningPID))
                    status = .running(managed: false, pid: runningPID)
                    AdeckDaemonSettings.shared.syncToDaemonIfNeeded()
                    Task.detached(priority: .utility) {
                        _ = await AgentCapabilityStore.refreshFromAdeckDaemon()
                    }
                    return true
                }
            } else {
                health = liveHealth
                lastErrorMessage = nil
                pidBox.set(resolvedPID.map { pid_t($0) })
                status = .running(managed: managed, pid: resolvedPID)
                AdeckDaemonSettings.shared.syncToDaemonIfNeeded()
                Task.detached(priority: .utility) {
                    _ = await AgentCapabilityStore.refreshFromAdeckDaemon()
                }
                return true
            }
        }

        guard let binary = resolvedBinaryPath else {
            status = .binaryMissing
            lastErrorMessage = String(localized: "Adeck Daemon service binary not found")
            return false
        }

        let dataDirPath = SocketPath.adeckDaemonDataDirectoryPath()
        let controlSocketPath = SocketPath.adeckDaemonControlSocketPath()
        let hookSocketPath = SocketPath.adeckDaemonHookSocketPath()
        let httpBindAddress = SocketPath.adeckDaemonHTTPBindAddress()
        let logURL = URL(fileURLWithPath: SocketPath.adeckDaemonLogFilePath(), isDirectory: false)
        let logsDir = logURL.deletingLastPathComponent()

        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        let logHandle = try? FileHandle(forWritingTo: logURL)
        _ = try? logHandle?.seekToEnd()

        status = .starting
        lastErrorMessage = nil

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = ["serve"]
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extraPaths = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.adeck/bin",
            "\(home)/.cargo/bin",
        ]
        let existingPath = env["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = (extraPaths + [existingPath]).joined(separator: ":")
        env["ADECK_DAEMON_DATA_DIR"] = dataDirPath
        env["ADECK_DAEMON_CONTROL_SOCKET"] = controlSocketPath
        env["ADECK_DAEMON_HOOK_SOCKET_PATH"] = hookSocketPath
        env["ADECK_DAEMON_HTTP_BIND"] = httpBindAddress
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = logHandle ?? FileHandle.nullDevice
        proc.standardError = logHandle ?? FileHandle.nullDevice
        proc.terminationHandler = { [weak self] terminated in
            Task { @MainActor [weak self] in
                guard let self, self.managedProcess === terminated else { return }
                self.managedProcess = nil
                self.health = nil
                self.pidBox.set(nil)
                if case .running = self.status {
                    self.status = .offline
                }
            }
        }

        do {
            try proc.run()
            managedProcess = proc
            pidBox.set(pid_t(proc.processIdentifier))
            try? logHandle?.close()
            Self.logger.info("Spawned local AdeckDaemon daemon pid=\(proc.processIdentifier) socket=\(controlSocketPath, privacy: .public)")
        } catch {
            try? logHandle?.close()
            status = .failed(error.localizedDescription)
            lastErrorMessage = error.localizedDescription
            Self.logger.error("Failed to launch AdeckDaemon daemon: \(error.localizedDescription, privacy: .public)")
            return false
        }

        let deadline = Date().addingTimeInterval(max(1.0, timeout))
        while Date() < deadline {
            if let liveHealth = try? await client.fetchHealth() {
                health = liveHealth
                lastErrorMessage = nil
                let resolvedPID = liveHealth.pid ?? proc.processIdentifier
                pidBox.set(pid_t(resolvedPID))
                status = .running(managed: true, pid: resolvedPID)
                AdeckDaemonSettings.shared.syncToDaemonIfNeeded()
                Task.detached(priority: .utility) {
                    _ = await AgentCapabilityStore.refreshFromAdeckDaemon()
                }
                return true
            }
            if !proc.isRunning {
                let msg = "adeck-daemon exited with code \(proc.terminationStatus)"
                status = .failed(msg)
                lastErrorMessage = msg
                managedProcess = nil
                return false
            }
            try? await Task.sleep(for: .milliseconds(150))
        }

        let msg = "Timed out waiting for local AdeckDaemon service"
        status = .failed(msg)
        lastErrorMessage = msg
        return false
    }

    /// Watches a stale running daemon until all active Bot coordinator turns and
    /// dispatches finish, then quietly restarts into the upgraded binary.
    private func startUpgradeDrainWatcher(
        runningPID: pid_t,
        targetBinaryPath: String,
        expectedSHA256: String?
    ) {
        drainWatcherTask?.cancel()
        drainWatcherTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { return }

                guard let liveHealth = try? await self.client.fetchHealth() else {
                    self.pendingUpgradeRestart = nil
                    self.drainWatcherTask = nil
                    _ = await self.ensureRunning(timeout: 5.0)
                    return
                }
                self.health = liveHealth

                // If another path already switched to the target binary, clear pending state.
                if let expectedSHA256,
                   let liveSHA = liveHealth.binarySHA256,
                   liveSHA.caseInsensitiveCompare(expectedSHA256) == .orderedSame {
                    self.pendingUpgradeRestart = nil
                    self.drainWatcherTask = nil
                    return
                }

                let activeCount = liveHealth.activeBotWorkCount
                if activeCount == 0 {
                    Self.logger.info(
                        "All active Bot tasks drained; applying deferred AdeckDaemon binary upgrade (old pid=\(runningPID))"
                    )
                    self.pendingUpgradeRestart = nil
                    self.drainWatcherTask = nil
                    await self.restart()
                    return
                }

                self.pendingUpgradeRestart = PendingUpgradeState(
                    targetBinaryPath: targetBinaryPath,
                    activeWorkCount: activeCount,
                    detectedAt: self.pendingUpgradeRestart?.detectedAt ?? Date()
                )
            }
        }
    }
}

#endif
