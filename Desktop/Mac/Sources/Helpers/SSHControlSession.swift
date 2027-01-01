import AppKit
import Darwin
import Foundation
import Network

/// Session metadata written by `adeck +ssh` (`App/src/cli/ssh_marks.zig`) into
/// `${TMPDIR}/adeck-ssh-<surfaceId>.meta` with mode `0600`.
struct SSHSessionMetadata: Codable, Equatable, Sendable {
    let version: Int
    let alias: String
    let user: String
    let hostname: String
    let port: Int
    let hostKey: String
    let controlPath: String?
    let controlOwned: Bool
    let surfaceId: String?
    let remoteSocket: String?
    let rpcChannel: Bool?
    let localPid: Int

    enum CodingKeys: String, CodingKey {
        case version
        case alias
        case user
        case hostname
        case port
        case hostKey = "host_key"
        case controlPath = "control_path"
        case controlOwned = "control_owned"
        case surfaceId = "surface_id"
        case remoteSocket = "remote_socket"
        case rpcChannel = "rpc_channel"
        case localPid = "local_pid"
    }

    var hasDistinctAlias: Bool {
        !alias.isEmpty && alias.caseInsensitiveCompare(hostname) != .orderedSame
    }

    var displayHost: String {
        if hasDistinctAlias { return alias }
        if !user.isEmpty && !hostname.isEmpty {
            return port == 22 ? "\(user)@\(hostname)" : "\(user)@\(hostname):\(port)"
        }
        if !alias.isEmpty { return alias }
        return hostKey
    }

    var sshTarget: String {
        if hasDistinctAlias { return alias }
        let host = hostname.isEmpty ? alias : hostname
        if !user.isEmpty && !host.isEmpty { return "\(user)@\(host)" }
        return host
    }
}

/// Discovers the live `SSHControlSession` for a surface from the metadata file
/// written by `adeck +ssh`, verifying owner permissions and Unix socket liveness.
enum SSHControlSessionStore {
    static func metadataURL(forSurfaceId surfaceId: String, tmpdir: String? = nil) -> URL {
        let base = (tmpdir ?? NSTemporaryDirectory()).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let root = base.isEmpty ? "/tmp" : "/\(base)"
        return URL(fileURLWithPath: root)
            .appendingPathComponent("adeck-ssh-\(surfaceId).meta")
    }

    static func load(forSurfaceId surfaceId: String, tmpdir: String? = nil) -> SSHSessionMetadata? {
        guard !surfaceId.isEmpty else { return nil }
        var candidates: [URL] = [metadataURL(forSurfaceId: surfaceId, tmpdir: tmpdir)]
        // Fallback to `/tmp` when the shell overrode `TMPDIR=/tmp` while the app uses `NSTemporaryDirectory()`.
        if tmpdir == nil {
            let fallback = metadataURL(forSurfaceId: surfaceId, tmpdir: "/tmp")
            if fallback.path != candidates[0].path {
                candidates.append(fallback)
            }
        }
        for url in candidates {
            guard isOwnedRegularFile(atPath: url.path),
                  let data = try? Data(contentsOf: url),
                  let meta = try? JSONDecoder().decode(SSHSessionMetadata.self, from: data) else {
                continue
            }
            return meta
        }
        return nil
    }

    static func hasLiveControlSocket(_ path: String?) -> Bool {
        guard let path, !path.isEmpty else { return false }
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFSOCK && st.st_uid == getuid()
    }

    /// Best-effort teardown of Adeck-owned ControlMaster sockets
    /// (`/tmp/adeck-ssh-<uid>/<hash>` and legacy `/tmp/adeck-ssh-<hex>/s`)
    /// when the app terminates so no background `ssh [mux]` daemons linger
    /// after Cmd+Q. Never touches user-configured `~/.ssh/config` ControlPaths
    /// (`controlOwned == false`).
    static func cleanupOwnedControlSockets(
        forSurfaceIds surfaceIds: [String],
        tmpdir: String? = nil
    ) {
        var cleanedSockets: Set<String> = []
        var parentDirs: Set<String> = []
        for surfaceId in surfaceIds where !surfaceId.isEmpty {
            guard let meta = load(forSurfaceId: surfaceId, tmpdir: tmpdir),
                  meta.controlOwned,
                  let controlPath = meta.controlPath,
                  controlPath.hasPrefix("/tmp/adeck-ssh-") else {
                continue
            }
            if cleanedSockets.insert(controlPath).inserted {
                if hasLiveControlSocket(controlPath) {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                    var args = [
                        "-o", "BatchMode=yes",
                        "-o", "ControlPath=\(controlPath)",
                        "-O", "exit",
                    ]
                    if (1...65535).contains(meta.port), meta.port != 22 {
                        args += ["-p", String(meta.port)]
                    }
                    args += ["--", meta.sshTarget]
                    proc.arguments = args
                    proc.standardInput = FileHandle.nullDevice
                    proc.standardOutput = FileHandle.nullDevice
                    proc.standardError = FileHandle.nullDevice
                    try? proc.run()
                    let deadline = Date().addingTimeInterval(0.75)
                    while proc.isRunning && Date() < deadline {
                        Thread.sleep(forTimeInterval: 0.02)
                    }
                    if proc.isRunning {
                        proc.terminate()
                    }
                }
                _ = Darwin.unlink(controlPath)
                let parentDir = (controlPath as NSString).deletingLastPathComponent
                if parentDir.hasPrefix("/tmp/adeck-ssh-") {
                    parentDirs.insert(parentDir)
                }
            }
            let metaURL = metadataURL(forSurfaceId: surfaceId, tmpdir: tmpdir)
            _ = Darwin.unlink(metaURL.path)
            if tmpdir == nil {
                let fallbackURL = metadataURL(forSurfaceId: surfaceId, tmpdir: "/tmp")
                if fallbackURL.path != metaURL.path {
                    _ = Darwin.unlink(fallbackURL.path)
                }
            }
        }
        for dir in parentDirs {
            _ = Darwin.rmdir(dir)
        }
    }

    private static func isOwnedRegularFile(atPath path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return false }
        guard st.st_uid == getuid() else { return false }
        // Refuse group/other-writable metadata files.
        return (st.st_mode & (S_IWGRP | S_IWOTH)) == 0
    }
}

/// Watches macOS network path transitions (VPN `utun` toggles, interface/route
/// changes, and sleep/wake) so background SSH polling pauses during transient
/// routing churn instead of blasting packets that trigger TCP RST/Broken Pipe.
final class RemoteSSHNetworkGuard: @unchecked Sendable {
    static let shared = RemoteSSHNetworkGuard(autoStart: true)
    static let networkDidStabilizeNotification = Notification.Name(
        "dev.adeck.remoteSSHNetworkDidStabilize"
    )

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "dev.adeck.remote-ssh-network-guard", qos: .utility)
    private let cooldownSeconds: TimeInterval
    private var monitor: NWPathMonitor?
    private var wakeObserver: NSObjectProtocol?
    private var stabilizeWorkItem: DispatchWorkItem?
    private var hasReceivedInitialSnapshot = false
    private var lastPathSignature: String?
    private var isSatisfied = true
    private var cooldownUntil: Date = .distantPast

    init(cooldownSeconds: TimeInterval = 6.0, autoStart: Bool = false) {
        self.cooldownSeconds = cooldownSeconds
        if autoStart {
            start()
        }
    }

    deinit {
        stop()
    }

    func start() {
        lock.lock()
        let alreadyStarted = (monitor != nil)
        lock.unlock()
        guard !alreadyStarted else { return }

        let mon = NWPathMonitor()
        mon.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let satisfied = (path.status == .satisfied)
            let ifaceSignature = path.availableInterfaces
                .map { "\($0.name):\($0.type)" }
                .sorted()
                .joined(separator: ",")
            let signature = "\(satisfied)|\(path.isExpensive)|\(path.isConstrained)|\(ifaceSignature)"
            self.handleNetworkPathUpdate(satisfied: satisfied, signature: signature, now: Date())
        }
        lock.lock()
        monitor = mon
        lock.unlock()
        mon.start(queue: queue)

        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.recordTransientDisruption(now: Date())
        }
        lock.lock()
        wakeObserver = observer
        lock.unlock()
    }

    func stop() {
        lock.lock()
        let mon = monitor
        monitor = nil
        let obs = wakeObserver
        wakeObserver = nil
        stabilizeWorkItem?.cancel()
        stabilizeWorkItem = nil
        lock.unlock()
        mon?.cancel()
        if let obs {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    var shouldPauseRemotePolling: Bool {
        shouldPauseRemotePolling(at: Date())
    }

    func shouldPauseRemotePolling(at now: Date) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isSatisfied || now < cooldownUntil
    }

    func handleNetworkPathUpdate(satisfied: Bool, signature: String, now: Date) {
        lock.lock()
        let first = !hasReceivedInitialSnapshot
        hasReceivedInitialSnapshot = true
        let changed = (lastPathSignature != signature)
        lastPathSignature = signature
        isSatisfied = satisfied
        if first {
            // Initial snapshot reflects steady state at launch; only pause if offline.
            lock.unlock()
            return
        }
        guard changed || !satisfied else {
            lock.unlock()
            return
        }
        cooldownUntil = now.addingTimeInterval(cooldownSeconds)
        lock.unlock()
        scheduleStabilizeNotificationIfSatisfied()
    }

    func recordTransientDisruption(now: Date) {
        lock.lock()
        cooldownUntil = now.addingTimeInterval(cooldownSeconds)
        lock.unlock()
        scheduleStabilizeNotificationIfSatisfied()
    }

    private func scheduleStabilizeNotificationIfSatisfied() {
        lock.lock()
        stabilizeWorkItem?.cancel()
        guard isSatisfied else {
            stabilizeWorkItem = nil
            lock.unlock()
            return
        }
        let delay = max(0.1, cooldownUntil.timeIntervalSinceNow + 0.05)
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.shouldPauseRemotePolling else { return }
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: RemoteSSHNetworkGuard.networkDidStabilizeNotification,
                    object: nil
                )
            }
        }
        stabilizeWorkItem = work
        lock.unlock()
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

/// Result of a multiplexed SSH command executed over a ControlMaster socket.
struct RemoteSSHExecResult: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: Data

    var ok: Bool { status == 0 }

    var stdoutString: String {
        String(data: stdout, encoding: .utf8) ?? ""
    }

    var stderrString: String {
        String(data: stderr, encoding: .utf8) ?? ""
    }
}

/// Executes non-interactive commands over an already-authenticated SSH ControlMaster
/// socket (`BatchMode=yes -o ControlMaster=no -o ControlPath=<sock>`).
///
/// Never prompts for passwords, 2FA, or SSH-agent touch, and caps concurrent
/// sessions per socket to stay well below OpenSSH's default `MaxSessions 10`.
enum RemoteSSHExecutor {
    private final class SocketGateStore: @unchecked Sendable {
        private let lock = NSLock()
        private var semaphores: [String: DispatchSemaphore] = [:]

        func semaphore(for socketPath: String) -> DispatchSemaphore {
            lock.lock()
            defer { lock.unlock() }
            if let existing = semaphores[socketPath] {
                return existing
            }
            let created = DispatchSemaphore(value: 4)
            semaphores[socketPath] = created
            return created
        }
    }

    private static let gateStore = SocketGateStore()

    /// Strictly single-quote a string for POSIX `sh`.
    static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    static func buildSSHArguments(
        controlSocketPath: String,
        target: String,
        port: Int?,
        remoteCommand: String
    ) -> [String] {
        var args: [String] = [
            "-o", "BatchMode=yes",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=\(controlSocketPath)",
            "-o", "ConnectTimeout=5",
            "-o", "LogLevel=ERROR",
        ]
        if let port, (1...65535).contains(port), port != 22 {
            args += ["-p", String(port)]
        }
        args += ["--", target, remoteCommand]
        return args
    }

    static func runSync(
        controlSocketPath: String,
        target: String,
        port: Int? = nil,
        remoteCommand: String,
        stdinData: Data? = nil,
        maxStdoutBytes: Int? = nil,
        timeout: TimeInterval = 15
    ) -> RemoteSSHExecResult {
        guard SSHControlSessionStore.hasLiveControlSocket(controlSocketPath) else {
            return RemoteSSHExecResult(
                status: -1,
                stdout: Data(),
                stderr: Data("SSH ControlMaster socket is not live".utf8)
            )
        }

        let gate = gateStore.semaphore(for: controlSocketPath)
        gate.wait()
        defer { gate.signal() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = buildSSHArguments(
            controlSocketPath: controlSocketPath,
            target: target,
            port: port,
            remoteCommand: remoteCommand
        )
        process.environment = ProcessInfo.processInfo.environment

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        var inPipe: Pipe?
        if stdinData != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            inPipe = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
        }

        do {
            try process.run()
        } catch {
            return RemoteSSHExecResult(
                status: -1,
                stdout: Data(),
                stderr: Data(error.localizedDescription.utf8)
            )
        }

        if let stdinData, let inPipe {
            DispatchQueue.global(qos: .userInitiated).async {
                if !stdinData.isEmpty {
                    try? inPipe.fileHandleForWriting.write(contentsOf: stdinData)
                }
                try? inPipe.fileHandleForWriting.close()
            }
        }

        var outData = Data()
        var errData = Data()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            let handle = outPipe.fileHandleForReading
            if let limit = maxStdoutBytes {
                while true {
                    let chunk = handle.readData(ofLength: 65_536)
                    if chunk.isEmpty { break }
                    if outData.count + chunk.count > limit {
                        let remaining = max(0, limit - outData.count)
                        if remaining > 0 { outData.append(chunk.prefix(remaining)) }
                        process.terminate()
                        break
                    }
                    outData.append(chunk)
                }
            } else {
                outData = handle.readDataToEndOfFile()
            }
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        }

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler {
            if process.isRunning {
                process.terminate()
            }
        }
        timer.resume()

        process.waitUntilExit()
        timer.cancel()
        group.wait()

        return RemoteSSHExecResult(
            status: process.terminationStatus,
            stdout: outData,
            stderr: errData
        )
    }

    static func run(
        controlSocketPath: String,
        target: String,
        port: Int? = nil,
        remoteCommand: String,
        stdinData: Data? = nil,
        maxStdoutBytes: Int? = nil,
        timeout: TimeInterval = 15
    ) async -> RemoteSSHExecResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = runSync(
                    controlSocketPath: controlSocketPath,
                    target: target,
                    port: port,
                    remoteCommand: remoteCommand,
                    stdinData: stdinData,
                    maxStdoutBytes: maxStdoutBytes,
                    timeout: timeout
                )
                continuation.resume(returning: result)
            }
        }
    }
}

// MARK: - Rust AdeckDeskCore Reverse-SSH RPC Channel FFI Bridge

typealias RemoteSSHPeerSurfaceResolver = @Sendable (
    _ peerPID: pid_t,
    _ executablePath: String?
) -> String?

enum RemoteSSHChannelProtocol {
    static var maxSingleImageBytes: Int { Int(adeck_desk_max_single_image_bytes()) }
    static var maxBatchImageBytes: Int { Int(adeck_desk_max_batch_image_bytes()) }
    static var clipboardAutoCompressThresholdBytes: Int {
        Int(adeck_desk_clipboard_auto_compress_threshold_bytes())
    }

    static func shellQuotePOSIX(_ value: String) -> String {
        takeOwnedCString(value.withCString { adeck_desk_shell_quote_posix($0) }) ?? "''"
    }

    static func formatPathForTerminalPaste(_ path: String) -> String {
        takeOwnedCString(path.withCString { adeck_desk_format_path_for_paste($0) }) ?? path
    }

    static func makeSafeRemoteImageFilename(
        preferredExtension: String,
        randomToken: String? = nil
    ) -> String {
        let ptr: UnsafeMutablePointer<CChar>? = preferredExtension.withCString { extPtr in
            if let randomToken {
                return randomToken.withCString { tokPtr in
                    adeck_desk_make_safe_image_filename(extPtr, tokPtr)
                }
            }
            return adeck_desk_make_safe_image_filename(extPtr, nil)
        }
        return takeOwnedCString(ptr) ?? "pasted.png"
    }

    static func detectImageExtension(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        return data.withUnsafeBytes { rawBuf -> String? in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            return takeOwnedCString(adeck_desk_detect_image_ext(base, rawBuf.count))
        }
    }

    static func helperScriptPython() -> String {
        takeOwnedCString(adeck_desk_helper_script_py()) ?? ""
    }
}

enum RemoteSSHChannelError: Error, LocalizedError, Equatable, Sendable {
    case channelUnavailable(String)
    case payloadTooLarge(bytes: Int, limit: Int)
    case batchTooLarge(bytes: Int, limit: Int)
    case invalidImageData
    case cancelled
    case timeout
    case disconnected
    case remoteError(String)
    case other(String)

    var errorDescription: String? {
        switch self {
        case .channelUnavailable(let detail):
            return detail
        case .payloadTooLarge(let bytes, let limit):
            let mb = String(format: "%.1f", Double(bytes) / 1_048_576.0)
            let limitMB = limit / 1_048_576
            return "Image is too large (\(mb) MB, limit \(limitMB) MB)"
        case .batchTooLarge(let bytes, let limit):
            let mb = String(format: "%.1f", Double(bytes) / 1_048_576.0)
            let limitMB = limit / 1_048_576
            return "Selected images exceed total limit (\(mb) MB, limit \(limitMB) MB)"
        case .invalidImageData:
            return "Unsupported or corrupted image data"
        case .cancelled:
            return "Upload cancelled"
        case .timeout:
            return "Remote operation timed out"
        case .disconnected:
            return "Remote SSH channel disconnected"
        case .remoteError(let msg), .other(let msg):
            return msg
        }
    }
}

struct RemoteSSHPreparedImage: Equatable, Sendable {
    let localURL: URL
    let data: Data
    let fileExtension: String
}

struct RemoteSSHUploadImageResult: Equatable, Sendable {
    let remotePath: String
    let byteCount: Int
}

struct RemoteSSHStatResult: Equatable, Sendable {
    let exists: Bool
    let isDirectory: Bool
    let size: Int64
    let mtime: Double
}

struct RemoteSSHDirEntry: Equatable, Hashable, Sendable {
    let name: String
    let fullPath: String
    let isDirectory: Bool
    let isSymlink: Bool
    let size: Int64
    let mtime: Double
}

enum RemoteSSHWriteFileResult: Equatable, Sendable {
    case saved(newMtime: Double)
    case conflict(remoteMtime: Double)
    case failed(String)
}

struct RemoteSSHGitResult: Equatable, Sendable {
    let status: Int32
    let stdout: Data
    let stderr: Data
}

struct RemoteSSHGitOperation: Equatable, Sendable {
    let kind: String
    let current: Int?
    let total: Int?
}

enum RemoteSSHPeerInspector {
    static func isSSHClientExecutable(_ path: String?) -> Bool {
        guard let path else { return false }
        return path.withCString { adeck_desk_peer_is_ssh_client($0) }
    }

    static func executablePath(for pid: pid_t) -> String? {
        takeOwnedCString(adeck_desk_peer_executable_path(pid))
    }

    static func parentPID(of pid: pid_t) -> pid_t? {
        let ppid = adeck_desk_peer_parent_pid(pid)
        return ppid > 0 ? ppid : nil
    }

    static func ancestorPIDChain(startingAt pid: pid_t, maxDepth: Int = 16) -> [pid_t] {
        var chain: [pid_t] = []
        var cur = pid
        var seen = Set<pid_t>()
        for _ in 0..<maxDepth {
            guard cur > 1, seen.insert(cur).inserted else { break }
            chain.append(cur)
            guard let ppid = parentPID(of: cur), ppid != cur else { break }
            cur = ppid
        }
        return chain
    }

    static func hasAncestor(pid: pid_t, ancestorPID: pid_t, maxDepth: Int = 16) -> Bool {
        adeck_desk_peer_has_ancestor(pid, ancestorPID, maxDepth)
    }
}

private func takeOwnedCString(_ ptr: UnsafeMutablePointer<CChar>?) -> String? {
    guard let ptr else { return nil }
    defer { adeck_desk_string_free(ptr) }
    return String(cString: ptr)
}

private func takeOwnedBytes(_ ptr: UnsafeMutablePointer<UInt8>?, count: Int) -> Data {
    guard let ptr, count > 0 else { return Data() }
    defer { adeck_desk_bytes_free(ptr, count) }
    return Data(bytes: ptr, count: count)
}

/// Thin Swift handle onto a live surface channel owned by Rust `AdeckDeskCore`.
final class RemoteSSHChannel: @unchecked Sendable {
    private let broker: RemoteSSHChannelBroker
    let surfaceId: String
    private let ioQueue: DispatchQueue

    init(broker: RemoteSSHChannelBroker, surfaceId: String) {
        self.broker = broker
        self.surfaceId = surfaceId
        self.ioQueue = DispatchQueue(
            label: "dev.adeck.desk-core.channel.\(surfaceId.prefix(8))",
            qos: .userInitiated
        )
    }

    func uploadImage(
        data: Data,
        preferredExtension: String,
        timeoutPerChunk: TimeInterval = 30,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> RemoteSSHUploadImageResult {
        final class ProgressBox: @unchecked Sendable {
            let callback: (@Sendable (Double) -> Void)?
            init(_ callback: (@Sendable (Double) -> Void)?) { self.callback = callback }
        }
        final class CancelHandle: @unchecked Sendable {
            let ptr: OpaquePointer?
            init() { self.ptr = adeck_desk_cancel_token_new() }
            func cancel() {
                if let ptr { adeck_desk_cancel_token_cancel(ptr) }
            }
            deinit {
                if let ptr { adeck_desk_cancel_token_free(ptr) }
            }
        }

        let cancelHandle = CancelHandle()
        let brokerRef = self.broker
        let sid = self.surfaceId
        let timeoutMs = UInt64(max(1.0, timeoutPerChunk) * 1000.0)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                ioQueue.async {
                    let progressBox = ProgressBox(onProgress)
                    let progressCtx = Unmanaged.passRetained(progressBox).toOpaque()
                    defer { Unmanaged<ProgressBox>.fromOpaque(progressCtx).release() }

                    var outPath: UnsafeMutablePointer<CChar>?
                    var outBytes: Int = 0
                    var outError: UnsafeMutablePointer<CChar>?

                    let status: Int32 = brokerRef.withRawBroker { rawBroker in
                        guard let rawBroker else { return Int32(ADECK_DESK_ERR_UNAVAILABLE.rawValue) }
                        return sid.withCString { sidPtr in
                            preferredExtension.withCString { extPtr in
                                data.withUnsafeBytes { rawBuf in
                                    let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                                    let progressTrampoline: adeck_desk_progress_cb_fn = { p, ctx in
                                        guard let ctx else { return }
                                        let box = Unmanaged<ProgressBox>.fromOpaque(ctx).takeUnretainedValue()
                                        box.callback?(p)
                                    }
                                    return adeck_desk_broker_upload_image(
                                        rawBroker,
                                        sidPtr,
                                        ptr,
                                        rawBuf.count,
                                        extPtr,
                                        timeoutMs,
                                        cancelHandle.ptr,
                                        progressTrampoline,
                                        progressCtx,
                                        &outPath,
                                        &outBytes,
                                        &outError
                                    )
                                }
                            }
                        }
                    }

                    let remotePath = takeOwnedCString(outPath)
                    let errMessage = takeOwnedCString(outError) ?? "Remote upload failed"

                    if status == Int32(ADECK_DESK_OK.rawValue), let remotePath, !remotePath.isEmpty {
                        continuation.resume(returning: RemoteSSHUploadImageResult(
                            remotePath: remotePath,
                            byteCount: outBytes
                        ))
                    } else {
                        continuation.resume(throwing: Self.mapStatusError(
                            status: status,
                            message: errMessage,
                            dataCount: data.count
                        ))
                    }
                }
            }
        } onCancel: {
            cancelHandle.cancel()
        }
    }

    private func requestJSONSync(
        op: String,
        fields: [String: Any] = [:],
        payload: Data = Data(),
        timeout: TimeInterval = 15
    ) -> Result<(header: [String: Any], payload: Data), RemoteSSHChannelError> {
        let fieldsJSON: String
        if fields.isEmpty {
            fieldsJSON = "{}"
        } else if let encoded = try? JSONSerialization.data(withJSONObject: fields),
                  let str = String(data: encoded, encoding: .utf8) {
            fieldsJSON = str
        } else {
            return .failure(.other("Failed to serialize RPC request fields"))
        }

        let timeoutMs = UInt64(max(1.0, timeout) * 1000.0)
        var outHeader: UnsafeMutablePointer<CChar>?
        var outPayloadPtr: UnsafeMutablePointer<UInt8>?
        var outPayloadLen: Int = 0
        var outError: UnsafeMutablePointer<CChar>?

        let status: Int32 = broker.withRawBroker { rawBroker in
            guard let rawBroker else { return Int32(ADECK_DESK_ERR_UNAVAILABLE.rawValue) }
            return surfaceId.withCString { sidPtr in
                op.withCString { opPtr in
                    fieldsJSON.withCString { fieldsPtr in
                        payload.withUnsafeBytes { rawBuf in
                            let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                            return adeck_desk_broker_request_json(
                                rawBroker,
                                sidPtr,
                                opPtr,
                                fieldsPtr,
                                base,
                                rawBuf.count,
                                timeoutMs,
                                &outHeader,
                                &outPayloadPtr,
                                &outPayloadLen,
                                &outError
                            )
                        }
                    }
                }
            }
        }

        let headerStr = takeOwnedCString(outHeader)
        let respPayload = takeOwnedBytes(outPayloadPtr, count: outPayloadLen)
        let errMessage = takeOwnedCString(outError) ?? "Remote RPC failed"

        guard status == Int32(ADECK_DESK_OK.rawValue) else {
            return .failure(Self.mapStatusError(status: status, message: errMessage, dataCount: payload.count))
        }
        guard let headerStr,
              let headerData = headerStr.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: headerData)) as? [String: Any] else {
            return .failure(.other("Malformed JSON header from AdeckDeskCore"))
        }
        return .success((dict, respPayload))
    }

    private static func mapStatusError(status: Int32, message: String, dataCount: Int) -> RemoteSSHChannelError {
        switch status {
        case Int32(ADECK_DESK_ERR_CANCELLED.rawValue):
            return .cancelled
        case Int32(ADECK_DESK_ERR_PAYLOAD_TOO_LARGE.rawValue):
            return .payloadTooLarge(bytes: dataCount, limit: RemoteSSHChannelProtocol.maxSingleImageBytes)
        case Int32(ADECK_DESK_ERR_INVALID_IMAGE.rawValue):
            return .invalidImageData
        case Int32(ADECK_DESK_ERR_UNAVAILABLE.rawValue):
            return .disconnected
        case Int32(ADECK_DESK_ERR_TIMEOUT.rawValue):
            return .timeout
        case Int32(ADECK_DESK_ERR_REMOTE.rawValue):
            return .remoteError(message)
        default:
            return .other(message)
        }
    }

    func resolveAbsolutePathSync(_ path: String, timeout: TimeInterval = 8) -> String? {
        guard case .success(let resp) = requestJSONSync(op: "resolve_path", fields: ["path": path], timeout: timeout),
              let resolved = resp.header["path"] as? String, !resolved.isEmpty else { return nil }
        return resolved
    }

    func statFileSync(_ path: String, timeout: TimeInterval = 8) -> RemoteSSHStatResult? {
        guard case .success(let resp) = requestJSONSync(op: "stat_file", fields: ["path": path], timeout: timeout) else {
            return nil
        }
        return RemoteSSHStatResult(
            exists: resp.header["exists"] as? Bool ?? false,
            isDirectory: resp.header["is_dir"] as? Bool ?? false,
            size: (resp.header["size"] as? NSNumber)?.int64Value ?? 0,
            mtime: (resp.header["mtime"] as? NSNumber)?.doubleValue ?? 0
        )
    }

    func readFileSync(_ path: String, maxBytes: Int = 20 * 1024 * 1024, timeout: TimeInterval = 20) -> Data? {
        guard case .success(let resp) = requestJSONSync(
            op: "read_file",
            fields: ["path": path, "max_bytes": maxBytes],
            timeout: timeout
        ) else { return nil }
        return resp.payload
    }

    func listDirectorySync(
        _ path: String,
        limit: Int = 500,
        showHidden: Bool = true,
        timeout: TimeInterval = 12
    ) -> (entries: [RemoteSSHDirEntry], isTruncated: Bool)? {
        guard case .success(let resp) = requestJSONSync(
            op: "list_dir",
            fields: ["path": path, "limit": limit, "show_hidden": showHidden],
            timeout: timeout
        ) else { return nil }
        let rawEntries = resp.header["entries"] as? [[String: Any]] ?? []
        let truncated = resp.header["truncated"] as? Bool ?? false
        let entries: [RemoteSSHDirEntry] = rawEntries.compactMap { item in
            guard let name = item["name"] as? String,
                  let fullPath = item["full_path"] as? String else { return nil }
            return RemoteSSHDirEntry(
                name: name,
                fullPath: fullPath,
                isDirectory: item["is_dir"] as? Bool ?? false,
                isSymlink: item["is_symlink"] as? Bool ?? false,
                size: (item["size"] as? NSNumber)?.int64Value ?? 0,
                mtime: (item["mtime"] as? NSNumber)?.doubleValue ?? 0
            )
        }
        return (entries, truncated)
    }

    func searchFilesSync(root: String, query: String, limit: Int = 200, timeout: TimeInterval = 12) -> [String]? {
        guard case .success(let resp) = requestJSONSync(
            op: "search_files",
            fields: ["root": root, "query": query, "limit": limit],
            timeout: timeout
        ) else { return nil }
        return resp.header["paths"] as? [String] ?? []
    }

    func writeFileAtomicSync(
        path: String,
        data: Data,
        expectedMtime: Double?,
        timeout: TimeInterval = 20
    ) -> RemoteSSHWriteFileResult {
        var fields: [String: Any] = ["path": path]
        if let expectedMtime { fields["expected_mtime"] = expectedMtime }
        switch requestJSONSync(op: "write_file_atomic", fields: fields, payload: data, timeout: timeout) {
        case .success(let resp):
            if resp.header["conflict"] as? Bool == true {
                return .conflict(remoteMtime: (resp.header["remote_mtime"] as? NSNumber)?.doubleValue ?? 0)
            }
            return .saved(newMtime: (resp.header["new_mtime"] as? NSNumber)?.doubleValue ?? 0)
        case .failure(let err):
            return .failed(err.localizedDescription)
        }
    }

    func mutateFilesystemSync(
        action: String,
        path: String,
        dest: String? = nil,
        timeout: TimeInterval = 12
    ) -> Result<Void, Error> {
        var fields: [String: Any] = ["action": action, "path": path]
        if let dest { fields["dest"] = dest }
        switch requestJSONSync(op: "fs_mutate", fields: fields, timeout: timeout) {
        case .success: return .success(())
        case .failure(let err): return .failure(err)
        }
    }

    func detectAgentCLIsSync(candidates: [String], timeout: TimeInterval = 8) -> [String]? {
        guard case .success(let resp) = requestJSONSync(
            op: "detect_agent_clis",
            fields: ["clis": candidates],
            timeout: timeout
        ) else { return nil }
        return resp.header["clis"] as? [String] ?? []
    }

    func runGitSync(
        cwd: String,
        arguments: [String],
        stdinData: Data = Data(),
        timeout: TimeInterval = 15
    ) -> RemoteSSHGitResult? {
        guard case .success(let resp) = requestJSONSync(
            op: "git",
            fields: ["cwd": cwd, "args": arguments, "timeout": timeout],
            payload: stdinData,
            timeout: timeout + 3
        ) else { return nil }
        let exitCode = (resp.header["exit_code"] as? NSNumber)?.int32Value ?? -1
        let stderrStr = resp.header["stderr"] as? String ?? ""
        return RemoteSSHGitResult(status: exitCode, stdout: resp.payload, stderr: Data(stderrStr.utf8))
    }

    func detectGitOperationSync(gitDirectory: String, timeout: TimeInterval = 6) -> RemoteSSHGitOperation? {
        guard case .success(let resp) = requestJSONSync(
            op: "detect_git_op",
            fields: ["git_dir": gitDirectory],
            timeout: timeout
        ) else { return nil }
        guard let kind = resp.header["kind"] as? String, !kind.isEmpty else { return nil }
        return RemoteSSHGitOperation(
            kind: kind,
            current: (resp.header["current"] as? NSNumber)?.intValue,
            total: (resp.header["total"] as? NSNumber)?.intValue
        )
    }
}

/// Thin Swift facade over the cross-platform Rust `AdeckDeskBroker` (`Desktop/AdeckDeskCore`).
final class RemoteSSHChannelBroker: @unchecked Sendable {
    static let shared = RemoteSSHChannelBroker()
    static let channelStateDidChangeNotification = Notification.Name(
        "dev.adeck.remoteSSHChannelStateDidChange"
    )

    private let lock = NSLock()
    private var rawBroker: OpaquePointer?
    private var resolverBox: ResolverBox?

    private final class ResolverBox: @unchecked Sendable {
        let resolver: RemoteSSHPeerSurfaceResolver
        init(_ resolver: @escaping RemoteSSHPeerSurfaceResolver) {
            self.resolver = resolver
        }
    }

    init() {
        self.rawBroker = adeck_desk_broker_new()
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        if let rawBroker {
            let stateCb: adeck_desk_state_cb_fn = { sidPtr, connected, _ in
                guard let sidPtr else { return }
                let sid = String(cString: sidPtr)
                DispatchQueue.main.async {
                    NotificationCenter.default.post(
                        name: RemoteSSHChannelBroker.channelStateDidChangeNotification,
                        object: nil,
                        userInfo: ["surfaceId": sid, "connected": connected]
                    )
                }
            }
            adeck_desk_broker_set_state_callback(rawBroker, stateCb, selfPtr)
        }
    }

    deinit {
        stop()
        lock.lock()
        let ptr = rawBroker
        rawBroker = nil
        resolverBox = nil
        lock.unlock()
        if let ptr {
            adeck_desk_broker_free(ptr)
        }
    }

    fileprivate func withRawBroker<T>(_ body: (OpaquePointer?) -> T) -> T {
        lock.lock()
        let ptr = rawBroker
        lock.unlock()
        return body(ptr)
    }

    var socketPath: String? {
        withRawBroker { ptr in
            guard let ptr else { return nil }
            return takeOwnedCString(adeck_desk_broker_socket_path(ptr))
        }
    }

    func setPeerSurfaceResolver(_ resolver: @escaping RemoteSSHPeerSurfaceResolver) {
        let box = ResolverBox(resolver)
        let boxPtr = Unmanaged.passUnretained(box).toOpaque()
        lock.lock()
        resolverBox = box
        let ptr = rawBroker
        lock.unlock()
        guard let ptr else { return }
        let trampoline: adeck_desk_peer_resolver_fn = { pid, exePtr, outBuf, outCap, ctx in
            guard let ctx, let outBuf, outCap > 1 else { return false }
            let holder = Unmanaged<ResolverBox>.fromOpaque(ctx).takeUnretainedValue()
            let exe = exePtr.map { String(cString: $0) }
            guard let surfaceId = holder.resolver(pid, exe), !surfaceId.isEmpty else {
                return false
            }
            let utf8 = Array(surfaceId.utf8)
            guard utf8.count < outCap else { return false }
            for (idx, byte) in utf8.enumerated() {
                outBuf[idx] = CChar(bitPattern: byte)
            }
            outBuf[utf8.count] = 0
            return true
        }
        adeck_desk_broker_set_peer_resolver(ptr, trampoline, boxPtr)
    }

    @discardableResult
    func start(customDirectory: String? = nil) -> String? {
        withRawBroker { ptr in
            guard let ptr else { return nil }
            var outErr: UnsafeMutablePointer<CChar>?
            let sockPtr: UnsafeMutablePointer<CChar>?
            if let customDirectory {
                sockPtr = customDirectory.withCString { dirPtr in
                    adeck_desk_broker_start(ptr, dirPtr, &outErr)
                }
            } else {
                sockPtr = adeck_desk_broker_start(ptr, nil, &outErr)
            }
            _ = takeOwnedCString(outErr)
            return takeOwnedCString(sockPtr)
        }
    }

    func stop() {
        withRawBroker { ptr in
            if let ptr { adeck_desk_broker_stop(ptr) }
        }
    }

    func registerLiveSurface(_ surfaceId: String) {
        withRawBroker { ptr in
            guard let ptr else { return }
            surfaceId.withCString { adeck_desk_broker_register_surface(ptr, $0) }
        }
    }

    func unregisterLiveSurface(_ surfaceId: String) {
        withRawBroker { ptr in
            guard let ptr else { return }
            surfaceId.withCString { adeck_desk_broker_unregister_surface(ptr, $0) }
        }
    }

    func snapshotLiveSurfaceIds() -> [String] {
        withRawBroker { ptr in
            guard let ptr,
                  let jsonStr = takeOwnedCString(adeck_desk_broker_snapshot_surfaces_json(ptr)),
                  let data = jsonStr.data(using: .utf8),
                  let list = (try? JSONSerialization.jsonObject(with: data)) as? [String] else {
                return []
            }
            return list
        }
    }

    func hasLiveChannel(forSurfaceId surfaceId: String) -> Bool {
        withRawBroker { ptr in
            guard let ptr else { return false }
            return surfaceId.withCString { adeck_desk_broker_has_live_channel(ptr, $0) }
        }
    }

    func channel(forSurfaceId surfaceId: String) -> RemoteSSHChannel? {
        guard hasLiveChannel(forSurfaceId: surfaceId) else { return nil }
        return RemoteSSHChannel(broker: self, surfaceId: surfaceId)
    }

    func disconnectSurface(_ surfaceId: String) {
        withRawBroker { ptr in
            guard let ptr else { return }
            surfaceId.withCString { adeck_desk_broker_disconnect_surface(ptr, $0) }
        }
    }
}
