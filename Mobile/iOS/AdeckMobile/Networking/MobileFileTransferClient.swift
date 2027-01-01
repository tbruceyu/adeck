import CryptoKit
import Foundation

struct RemoteFileUploadProgress: Equatable, Sendable {
    let bytesSent: UInt64
    let totalBytes: UInt64
    let transport: String

    var fractionCompleted: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(bytesSent) / Double(totalBytes))
    }
}

struct RemoteFileUploadResult: Equatable, Sendable {
    let remotePath: String
    let size: UInt64
    let filename: String
    let mediaType: String
    let transport: String
}

enum RemoteFileUploadReply: Sendable {
    case ack(uploadID: String, acceptedOffset: UInt64, maxChunkBytes: Int?)
    case complete(RemoteFileUploadResult)
    case error(code: String)
}

struct RemoteFileTransferProgress: Equatable, Sendable {
    let bytesReceived: UInt64
    let totalBytes: UInt64
    let wireBytesReceived: UInt64
    let usedCompression: Bool
    let transport: String

    var fractionCompleted: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(bytesReceived) / Double(totalBytes))
    }

    var compressionSavingsPercent: Int? {
        guard usedCompression, bytesReceived > 0, wireBytesReceived < bytesReceived else { return nil }
        let saved = Double(bytesReceived - wireBytesReceived) / Double(bytesReceived) * 100.0
        let rounded = Int(saved.rounded())
        return rounded > 0 ? rounded : nil
    }
}

struct RemoteFileDownloadResult: Equatable, Sendable {
    let fileURL: URL
    let totalBytes: UInt64
    let wireBytes: UInt64
    let usedCompression: Bool
    let transport: String
}

struct RemoteFileStreamSummary: Equatable, Sendable {
    let totalBytes: UInt64
    let wireBytes: UInt64
    let usedCompression: Bool
    let transport: String
}

/// Manages a dedicated WebRTC P2P binary (with WebSocket relay fallback) file transfer channel
/// between iOS and Mac, supporting pipelined random-access chunk reads and disk-streaming downloads.
@MainActor
final class MobileFileTransferClient: ObservableObject {
    static let backgroundSuspendedError = RemoteAPIError(code: "background_suspended", status: 0)

    @Published private(set) var connected = false
    @Published private(set) var transport = ""

    var onUnauthorized: ((String) -> Void)?

    private let socket = RemoteSocket()
    private let splice = RemoteE2EESpliceClientChannel()
    private var peer: RemotePeer?
    private var connectionID: String?
    private var hostPublicKeyBase64: String?
    private var relayRequested = false
    private var usedMode = "auto"
    private var currentDeviceID: String?
    private var currentAPI: RemoteAPI?
    private var generation = UUID()
    private var fallbackTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?
    private var isConnecting = false
    private var connectWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    private var nextReqID = 1
    private var pendingReads: [Int: CheckedContinuation<RemoteFileDecodedChunk, Error>] = [:]
    private var pendingUploads: [Int: CheckedContinuation<RemoteFileUploadReply, Error>] = [:]
    private var readTimeoutTasks: [Int: Task<Void, Never>] = [:]

    var preferredChunkBytes: Int {
        transport == "p2p" ? RemoteFileLimits.p2pChunkBytes : RemoteFileLimits.relayChunkBytes
    }

    func ensureConnected(api: RemoteAPI, deviceID: String, mode: String) async throws {
        if connected, currentAPI === api, currentDeviceID == deviceID {
            return
        }
        if currentAPI !== api || currentDeviceID != deviceID || (!isConnecting && connectionID == nil) {
            disconnect(error: nil)
            beginConnect(api: api, deviceID: deviceID, mode: mode)
        }
        if connected { return }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if connected {
                    continuation.resume()
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    connectWaiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if let waiter = self?.connectWaiters.removeValue(forKey: waiterID) {
                    waiter.resume(throwing: CancellationError())
                }
            }
        }
    }

    /// Tears down the transfer channel because iOS is suspending the process in
    /// the background. Fails waiters with `backgroundSuspendedError` instead of
    /// `CancellationError` so active file viewers can distinguish OS background
    /// suspension from view teardown and auto-recover on foreground resume.
    func disconnectForBackground() {
        disconnect(error: Self.backgroundSuspendedError)
    }

    func disconnect(error: Error? = nil) {
        generation = UUID()
        fallbackTask?.cancel()
        fallbackTask = nil
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        isConnecting = false
        for task in readTimeoutTasks.values { task.cancel() }
        readTimeoutTasks.removeAll()
        if let id = connectionID {
            socket.send(["type": "detach", "connection_id": id])
        }
        socket.close()
        splice.close()
        peer?.close()
        peer = nil
        connectionID = nil
        hostPublicKeyBase64 = nil
        relayRequested = false
        currentDeviceID = nil
        currentAPI = nil
        connected = false
        transport = ""

        let failure = error ?? CancellationError()
        let waiters = connectWaiters
        connectWaiters.removeAll()
        for waiter in waiters.values {
            waiter.resume(throwing: failure)
        }

        let reads = pendingReads
        pendingReads.removeAll()
        for continuation in reads.values {
            continuation.resume(throwing: failure)
        }

        let uploads = pendingUploads
        pendingUploads.removeAll()
        for continuation in uploads.values {
            continuation.resume(throwing: failure)
        }
    }

    /// Streams a local file (<= 50 MiB) to the remote host's private attachment
    /// storage over the E2EE binary P2P/Splice `file_attach` channel with constant
    /// memory usage, SHA-256 verification, and host-confirmed byte progress.
    func uploadFile(
        api: RemoteAPI,
        deviceID: String,
        mode: String,
        fileURL: URL,
        filename: String,
        mediaType: String,
        fileSize: UInt64,
        onProgress: @escaping @MainActor (RemoteFileUploadProgress) -> Void
    ) async throws -> RemoteFileUploadResult {
        guard fileSize > 0 else {
            throw RemoteAPIError(code: "empty_file", status: 400)
        }
        guard fileSize <= RemoteFileLimits.maxAttachmentUploadBytes else {
            throw RemoteAPIError(code: "file_too_large", status: 413)
        }
        try await ensureConnected(api: api, deviceID: deviceID, mode: mode)

        let uploadID = UUID().uuidString.lowercased()
        let currentTransport = transport
        onProgress(RemoteFileUploadProgress(
            bytesSent: 0,
            totalBytes: fileSize,
            transport: currentTransport
        ))

        let beginReqID = allocateReqID()
        let beginReply = try await sendUploadJSONAndAwaitReply(
            reqID: beginReqID,
            uploadID: uploadID,
            payload: [
                "type": "upload_begin",
                "req_id": beginReqID,
                "upload_id": uploadID,
                "filename": filename,
                "media_type": mediaType,
                "size": NSNumber(value: fileSize),
            ]
        )
        let hostMaxChunk: Int
        switch beginReply {
        case .ack(_, _, let maxChunk):
            hostMaxChunk = max(16 * 1024, min(maxChunk ?? preferredChunkBytes, preferredChunkBytes))
        case .error(let code):
            throw RemoteAPIError(code: code, status: code == "file_too_large" ? 413 : 0)
        case .complete(let result):
            return result
        }

        let reader = try BackgroundDiskReader(url: fileURL)
        defer {
            Task { await reader.close() }
        }

        var hasher = SHA256()
        var offset: UInt64 = 0
        var completed = false
        defer {
            if !completed {
                sendUploadAbort(uploadID: uploadID)
            }
        }

        while offset < fileSize {
            try Task.checkCancellation()
            let remaining = fileSize - offset
            let step = Int(min(UInt64(hostMaxChunk), remaining))
            let chunkData = try await reader.read(maxBytes: step)
            guard !chunkData.isEmpty else {
                throw RemoteAPIError(code: "file_changed", status: 0)
            }
            hasher.update(data: chunkData)

            let chunkReqID = allocateReqID()
            let frame = try RemoteFileBinaryFrame.encodeUploadChunk(
                reqID: chunkReqID,
                uploadID: uploadID,
                offset: offset,
                payload: chunkData
            )
            let chunkReply = try await sendUploadBinaryAndAwaitReply(
                reqID: chunkReqID,
                uploadID: uploadID,
                frame: frame
            )
            switch chunkReply {
            case .ack(_, let acceptedOffset, _):
                offset = acceptedOffset
                onProgress(RemoteFileUploadProgress(
                    bytesSent: offset,
                    totalBytes: fileSize,
                    transport: transport.isEmpty ? currentTransport : transport
                ))
            case .error(let code):
                throw RemoteAPIError(code: code, status: code == "file_too_large" ? 413 : 0)
            case .complete(let result):
                completed = true
                return result
            }
        }

        await reader.close()
        try Task.checkCancellation()

        let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let finishReqID = allocateReqID()
        let finishReply = try await sendUploadJSONAndAwaitReply(
            reqID: finishReqID,
            uploadID: uploadID,
            payload: [
                "type": "upload_finish",
                "req_id": finishReqID,
                "upload_id": uploadID,
                "sha256": digestHex,
            ]
        )
        switch finishReply {
        case .complete(let result):
            completed = true
            onProgress(RemoteFileUploadProgress(
                bytesSent: fileSize,
                totalBytes: fileSize,
                transport: result.transport
            ))
            return result
        case .error(let code):
            throw RemoteAPIError(code: code, status: code == "file_too_large" ? 413 : 0)
        case .ack:
            throw RemoteAPIError(code: "network", status: 0)
        }
    }

    private func allocateReqID() -> Int {
        let id = nextReqID
        nextReqID += 1
        return id
    }

    private func sendUploadJSONAndAwaitReply(
        reqID: Int,
        uploadID: String,
        payload: [String: Any]
    ) async throws -> RemoteFileUploadReply {
        try await awaitUploadReply(reqID: reqID, uploadID: uploadID) {
            self.sendRequest(payload)
        }
    }

    private func sendUploadBinaryAndAwaitReply(
        reqID: Int,
        uploadID: String,
        frame: Data
    ) async throws -> RemoteFileUploadReply {
        try await awaitUploadReply(reqID: reqID, uploadID: uploadID) {
            self.sendBinaryFrame(frame)
        }
    }

    private func awaitUploadReply(
        reqID: Int,
        uploadID: String,
        send: @escaping @MainActor () -> Bool
    ) async throws -> RemoteFileUploadReply {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pendingUploads[reqID] = continuation
                if !send() {
                    pendingUploads.removeValue(forKey: reqID)
                    continuation.resume(throwing: RemoteAPIError(code: "network", status: 0))
                    return
                }
                let current = generation
                readTimeoutTasks[reqID] = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(20))
                    guard !Task.isCancelled, let self, self.generation == current else { return }
                    self.readTimeoutTasks.removeValue(forKey: reqID)
                    guard self.pendingUploads[reqID] != nil else { return }
                    self.sendUploadAbort(uploadID: uploadID)
                    self.disconnect(error: RemoteAPIError(code: "file_timeout", status: 504))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.readTimeoutTasks.removeValue(forKey: reqID)?.cancel()
                if let cancelled = self.pendingUploads.removeValue(forKey: reqID) {
                    self.sendUploadAbort(uploadID: uploadID)
                    cancelled.resume(throwing: CancellationError())
                }
            }
        }
    }

    private func sendUploadAbort(uploadID: String) {
        guard connected else { return }
        _ = sendRequest(["type": "upload_abort", "upload_id": uploadID])
    }

    func readChunk(
        api: RemoteAPI,
        deviceID: String,
        mode: String,
        path: String,
        offset: UInt64,
        length: Int,
        compress: Bool = true
    ) async throws -> RemoteFileDecodedChunk {
        try await ensureConnected(api: api, deviceID: deviceID, mode: mode)
        let reqID = nextReqID
        nextReqID += 1
        let clampedLength = max(1, min(length, preferredChunkBytes))
        let request: [String: Any] = [
            "type": "read_chunk",
            "req_id": reqID,
            "path": path,
            "offset": NSNumber(value: offset),
            "length": clampedLength,
            "compress": compress,
        ]

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pendingReads[reqID] = continuation
                if !sendRequest(request) {
                    pendingReads.removeValue(forKey: reqID)
                    continuation.resume(throwing: RemoteAPIError(code: "network", status: 0))
                    return
                }
                let current = generation
                readTimeoutTasks[reqID] = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(20))
                    guard !Task.isCancelled, let self, self.generation == current else { return }
                    self.readTimeoutTasks.removeValue(forKey: reqID)
                    guard self.pendingReads[reqID] != nil else { return }
                    self.sendCancel(reqIDs: [reqID])
                    // A 20s chunk read timeout strongly indicates a wedged or half-open
                    // P2P/Relay transport (e.g. after backgrounding). Tear down the dead
                    // connection immediately so retries establish a fresh channel instead
                    // of blocking for another 20s on the same dead socket.
                    self.disconnect(error: RemoteAPIError(code: "file_timeout", status: 504))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.readTimeoutTasks.removeValue(forKey: reqID)?.cancel()
                if let cancelled = self.pendingReads.removeValue(forKey: reqID) {
                    self.sendCancel(reqIDs: [reqID])
                    cancelled.resume(throwing: CancellationError())
                }
            }
        }
    }

    /// Streams a remote file (<= 1 GiB) directly to an account-isolated temporary file on disk
    /// using a 4-way pipelined sliding window so memory usage stays constant (~1 MB).
    func downloadToDisk(
        api: RemoteAPI,
        deviceID: String,
        mode: String,
        accountID: String?,
        stat: RemoteFileStat,
        onProgress: @escaping @MainActor (RemoteFileTransferProgress) -> Void
    ) async throws -> RemoteFileDownloadResult {
        guard !stat.is_dir else { throw RemoteAPIError(code: "is_directory", status: 409) }
        guard stat.transferable, stat.size <= RemoteFileLimits.maxFileBytes else {
            throw RemoteAPIError(code: "file_too_large", status: 413)
        }
        try await ensureConnected(api: api, deviceID: deviceID, mode: mode)

        let destinationURL = RemoteFileTempStorage.makeTemporaryFileURL(
            accountID: accountID,
            filename: stat.name
        )
        let runDirectory = destinationURL.deletingLastPathComponent()
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)

        var succeeded = false
        defer {
            if !succeeded {
                try? FileManager.default.removeItem(at: runDirectory)
            }
        }

        let writer = try BackgroundDiskWriter(url: destinationURL)
        defer {
            Task { await writer.close() }
        }

        let summary = try await streamFileChunks(
            api: api,
            deviceID: deviceID,
            mode: mode,
            stat: stat,
            onChunk: { data in
                try await writer.write(data)
            },
            onProgress: onProgress
        )

        await writer.close()
        succeeded = true
        return RemoteFileDownloadResult(
            fileURL: destinationURL,
            totalBytes: summary.totalBytes,
            wireBytes: summary.wireBytes,
            usedCompression: summary.usedCompression,
            transport: summary.transport
        )
    }

    /// Streams a remote file (<= inlineImagePreviewMaxBytes) as ordered contiguous data chunks
    /// without writing temporary files on disk. Ideal for Nuke `DataLoading` image pipelines.
    func streamChunks(
        api: RemoteAPI,
        deviceID: String,
        mode: String,
        stat: RemoteFileStat,
        onChunk: @escaping @Sendable (Data) async throws -> Void,
        onProgress: @escaping @MainActor (RemoteFileTransferProgress) -> Void
    ) async throws -> RemoteFileStreamSummary {
        guard !stat.is_dir else { throw RemoteAPIError(code: "is_directory", status: 409) }
        guard stat.transferable, stat.size <= RemoteFileLimits.inlineImagePreviewMaxBytes else {
            throw RemoteAPIError(code: "file_too_large", status: 413)
        }
        try await ensureConnected(api: api, deviceID: deviceID, mode: mode)
        return try await streamFileChunks(
            api: api,
            deviceID: deviceID,
            mode: mode,
            stat: stat,
            onChunk: onChunk,
            onProgress: onProgress
        )
    }

    private func streamFileChunks(
        api: RemoteAPI,
        deviceID: String,
        mode: String,
        stat: RemoteFileStat,
        onChunk: @escaping @Sendable (Data) async throws -> Void,
        onProgress: @escaping @MainActor (RemoteFileTransferProgress) -> Void
    ) async throws -> RemoteFileStreamSummary {
        let totalBytes = stat.size
        if totalBytes == 0 {
            onProgress(RemoteFileTransferProgress(
                bytesReceived: 0,
                totalBytes: 0,
                wireBytesReceived: 0,
                usedCompression: false,
                transport: transport
            ))
            return RemoteFileStreamSummary(
                totalBytes: 0,
                wireBytes: 0,
                usedCompression: false,
                transport: transport
            )
        }

        let shouldCompress = RemoteFileKind.isCompressibleCandidate(name: stat.name, size: stat.size)
        let chunkSize = preferredChunkBytes
        let maxInFlight = 4
        var nextDispatchOffset: UInt64 = 0
        var nextWriteOffset: UInt64 = 0
        var bufferedChunks: [UInt64: (chunk: RemoteFileDecodedChunk, requestedLength: Int)] = [:]
        var wireBytesTotal: UInt64 = 0
        var usedCompression = false

        try await withThrowingTaskGroup(of: (RemoteFileDecodedChunk, Int).self) { group in
            func scheduleRange(offset: UInt64, length: Int) {
                group.addTask { [self] in
                    let chunk = try await self.readChunk(
                        api: api,
                        deviceID: deviceID,
                        mode: mode,
                        path: stat.path,
                        offset: offset,
                        length: length,
                        compress: shouldCompress
                    )
                    return (chunk, length)
                }
            }

            // Prime the 4-chunk pipeline
            for _ in 0..<maxInFlight {
                if nextDispatchOffset >= totalBytes { break }
                let offset = nextDispatchOffset
                let length = Int(min(UInt64(chunkSize), totalBytes - offset))
                nextDispatchOffset += UInt64(length)
                scheduleRange(offset: offset, length: length)
            }

            while let (chunk, requestedLength) = try await group.next() {
                try Task.checkCancellation()
                guard chunk.size == stat.size, abs(chunk.mtime - stat.mtime) < 1.0 else {
                    group.cancelAll()
                    throw RemoteAPIError(code: "file_changed", status: 0)
                }
                bufferedChunks[chunk.offset] = (chunk, requestedLength)
                wireBytesTotal += UInt64(chunk.wireBytes)
                if chunk.wasCompressed {
                    usedCompression = true
                }

                while let ready = bufferedChunks.removeValue(forKey: nextWriteOffset) {
                    let received = ready.chunk.rawData.count
                    if received == 0 && nextWriteOffset < totalBytes {
                        group.cancelAll()
                        throw RemoteAPIError(code: "file_changed", status: 0)
                    }
                    if received > 0 {
                        try await onChunk(ready.chunk.rawData)
                    }
                    let previousOffset = nextWriteOffset
                    nextWriteOffset += UInt64(received)
                    onProgress(RemoteFileTransferProgress(
                        bytesReceived: nextWriteOffset,
                        totalBytes: totalBytes,
                        wireBytesReceived: wireBytesTotal,
                        usedCompression: usedCompression,
                        transport: transport
                    ))
                    // If transport returned a shorter chunk than requested (e.g. P2P -> relay cap),
                    // request the remaining sub-range so nextWriteOffset never stalls on a gap.
                    let expectedEnd = min(totalBytes, previousOffset + UInt64(ready.requestedLength))
                    if nextWriteOffset < expectedEnd {
                        let missingLen = Int(expectedEnd - nextWriteOffset)
                        scheduleRange(offset: nextWriteOffset, length: missingLen)
                        break
                    }
                }

                if nextDispatchOffset < totalBytes && bufferedChunks.count < maxInFlight * 2 {
                    let offset = nextDispatchOffset
                    let length = Int(min(UInt64(preferredChunkBytes), totalBytes - offset))
                    nextDispatchOffset += UInt64(length)
                    scheduleRange(offset: offset, length: length)
                }
            }
        }

        guard nextWriteOffset == totalBytes else {
            throw RemoteAPIError(code: "file_changed", status: 0)
        }

        return RemoteFileStreamSummary(
            totalBytes: totalBytes,
            wireBytes: wireBytesTotal,
            usedCompression: usedCompression,
            transport: transport
        )
    }

    // MARK: - Connection lifecycle

    private func beginConnect(api: RemoteAPI, deviceID: String, mode: String) {
        currentAPI = api
        currentDeviceID = deviceID
        usedMode = mode
        relayRequested = false
        connected = false
        isConnecting = true
        transport = ""
        generation = UUID()
        let current = generation

        socket.onMessage = { [weak self] message in
            guard let self, self.generation == current else { return }
            self.handleSocketMessage(message)
        }
        socket.onClose = { [weak self] _ in
            guard let self, self.generation == current else { return }
            self.disconnect(error: RemoteAPIError(code: "network", status: 0))
        }
        socket.open(api: api, role: "mobile")
        socket.send(["type": "connect_files", "device_id": deviceID, "mode": mode])

        connectTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self, self.generation == current, !self.connected else { return }
            self.disconnect(error: RemoteAPIError(code: "file_timeout", status: 504))
        }
    }

    private func handleSocketMessage(_ object: [String: Any]) {
        switch object["type"] as? String {
        case "file_connected":
            guard let id = object["connection_id"] as? String else { return }
            connectionID = id
            if let pub = object["host_public_key_b64"] as? String, !pub.isEmpty {
                hostPublicKeyBase64 = pub
            }
            if usedMode == "relay" || RemoteE2EEP2PClientCodec.hostLacksP2PE2EECapability(object) {
                requestRelay()
                return
            }
            guard let api = currentAPI,
                  let devID = currentDeviceID,
                  let pub = hostPublicKeyBase64, !pub.isEmpty else {
                disconnect(error: RemoteAPIError(code: "e2ee_required", status: 0))
                return
            }
            let peer = RemotePeer(
                servers: object["ice_servers"] as? [String] ?? [],
                initiator: true,
                channelLabel: "adeck-files-v1",
                e2ee: .init(
                    serverOrigin: api.baseURL.absoluteString,
                    deviceID: devID,
                    connectionID: id,
                    advertisedHostPublicKeyBase64: pub
                )
            )
            self.peer = peer
            let current = generation
            peer.onSignal = { [weak self] signal in
                guard let self, self.generation == current else { return }
                self.socket.send(["type": "signal", "connection_id": id, "signal": signal])
            }
            peer.onTransportOpen = { [weak self] in
                guard let self, self.generation == current else { return }
                self.fallbackTask?.cancel()
                self.fallbackTask = nil
            }
            peer.onOpen = { [weak self] in
                guard let self, self.generation == current, !self.relayRequested else { return }
                self.fallbackTask?.cancel()
                self.fallbackTask = nil
                self.markReady(transport: "p2p")
            }
            peer.onData = { [weak self] data in
                guard let self, self.generation == current else { return }
                self.handleBinaryFrame(data)
            }
            peer.onHostKeyMismatch = { [weak self] _ in
                guard let self, self.generation == current else { return }
                self.fallbackTask?.cancel()
                self.fallbackTask = nil
                self.disconnect(error: RemoteAPIError(code: "host_key_mismatch", status: 0))
            }
            peer.onFailure = { [weak self] in
                guard let self, self.generation == current else { return }
                self.requestRelay()
            }
            fallbackTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, let self, self.generation == current, !self.connected else { return }
                self.requestRelay()
            }
            peer.offer()

        case "signal":
            if !relayRequested, let signal = object["signal"] as? [String: Any] {
                peer?.signal(signal)
            }

        case "relay_ready":
            guard let api = currentAPI,
                  let devID = currentDeviceID,
                  let cid = connectionID,
                  let relayPath = object["relay_path"] as? String,
                  let ticket = object["ticket"] as? String else {
                disconnect(error: RemoteAPIError(code: "network", status: 0))
                return
            }
            if let pub = object["host_public_key_b64"] as? String, !pub.isEmpty {
                hostPublicKeyBase64 = pub
            }
            fallbackTask?.cancel()
            fallbackTask = nil
            peer?.close()
            peer = nil
            relayRequested = true
            let current = generation
            splice.onReady = { [weak self] in
                guard let self, self.generation == current else { return }
                self.markReady(transport: "ws_relay")
            }
            splice.onBinaryMessage = { [weak self] data in
                guard let self, self.generation == current else { return }
                self.handleBinaryFrame(data)
            }
            splice.onJSONMessage = { [weak self] payload in
                guard let self, self.generation == current else { return }
                self.handleRelayPayload(payload)
            }
            splice.onClose = { [weak self] code in
                guard let self, self.generation == current else { return }
                self.disconnect(error: RemoteAPIError(code: code, status: 0))
            }
            splice.open(
                api: api,
                relayPath: relayPath,
                ticket: ticket,
                deviceID: devID,
                connectionID: cid,
                advertisedHostPublicKeyBase64: hostPublicKeyBase64
            )

        case "detached":
            disconnect(error: RemoteAPIError(code: "network", status: 0))

        case "error":
            let code = object["code"] as? String ?? "network"
            if ["session_revoked", "account_disabled", "unauthorized"].contains(code) {
                disconnect(error: RemoteAPIError(code: code, status: 401))
                onUnauthorized?(code)
            } else {
                disconnect(error: RemoteAPIError(code: code, status: 0))
            }

        default:
            break
        }
    }

    private func requestRelay() {
        guard let id = connectionID, !relayRequested else { return }
        relayRequested = true
        let wasConnected = connected
        connected = false
        isConnecting = true
        transport = ""
        peer?.close()
        peer = nil
        if wasConnected {
            for task in readTimeoutTasks.values { task.cancel() }
            readTimeoutTasks.removeAll()
            let inFlight = pendingReads
            pendingReads.removeAll()
            let err = RemoteAPIError(code: "network", status: 0)
            for continuation in inFlight.values {
                continuation.resume(throwing: err)
            }
            let inFlightUploads = pendingUploads
            pendingUploads.removeAll()
            for continuation in inFlightUploads.values {
                continuation.resume(throwing: err)
            }
            let current = generation
            connectTimeoutTask?.cancel()
            connectTimeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let self, self.generation == current, !self.connected else { return }
                self.disconnect(error: RemoteAPIError(code: "file_timeout", status: 504))
            }
        }
        var relayReq: [String: Any] = ["type": "relay", "connection_id": id]
        if let api = currentAPI, let devID = currentDeviceID, let pub = hostPublicKeyBase64, !pub.isEmpty {
            do {
                relayReq["e2ee_hello"] = try splice.prepareHello(
                    serverOrigin: api.baseURL.absoluteString,
                    deviceID: devID,
                    connectionID: id,
                    advertisedHostPublicKeyBase64: pub
                )
            } catch RemoteE2EEClientError.hostKeyMismatch {
                disconnect(error: RemoteAPIError(code: "host_key_mismatch", status: 0))
                return
            } catch {}
        }
        socket.send(relayReq)
    }

    private func markReady(transport value: String) {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        isConnecting = false
        transport = value
        connected = true
        let waiters = connectWaiters
        connectWaiters.removeAll()
        for waiter in waiters.values {
            waiter.resume()
        }
    }

    private func handleBinaryFrame(_ data: Data) {
        // Host replies over WebRTC P2P can be either binary `[4B len][meta][payload]`
        // frames (downloads) or UTF-8 JSON control replies (`upload_ack`,
        // `upload_complete`, `upload_error`, `chunk_error`).
        if data.first == 0x7B,
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            handleRelayPayload(json)
            return
        }
        do {
            let decoded = try RemoteFileBinaryFrame.decode(data)
            deliver(decoded)
        } catch {
            // Try to extract req_id from the binary frame JSON header so the caller fails immediately.
            if data.count >= 4 {
                let headerLen = data.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
                if headerLen > 0, data.count >= 4 + headerLen,
                   let header = try? JSONSerialization.jsonObject(with: data.subdata(in: 4..<(4 + headerLen))) as? [String: Any],
                   let reqID = header["req_id"] as? Int {
                    readTimeoutTasks.removeValue(forKey: reqID)?.cancel()
                    if let continuation = pendingReads.removeValue(forKey: reqID) {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    private func handleRelayPayload(_ payload: [String: Any]) {
        if handleUploadControlMessage(payload) {
            return
        }
        do {
            let decoded = try RemoteFileBinaryFrame.decodeRelayPayload(payload)
            deliver(decoded)
        } catch {
            if let reqID = payload["req_id"] as? Int {
                readTimeoutTasks.removeValue(forKey: reqID)?.cancel()
                if let continuation = pendingReads.removeValue(forKey: reqID) {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func handleUploadControlMessage(_ payload: [String: Any]) -> Bool {
        guard let type = payload["type"] as? String else { return false }
        let reqID = payload["req_id"] as? Int ?? 0
        switch type {
        case "upload_ack":
            readTimeoutTasks.removeValue(forKey: reqID)?.cancel()
            guard let continuation = pendingUploads.removeValue(forKey: reqID) else { return true }
            let uploadID = payload["upload_id"] as? String ?? ""
            let acceptedOffset = (payload["accepted_offset"] as? NSNumber)?.uint64Value ?? 0
            let maxChunk = payload["max_chunk_bytes"] as? Int
            continuation.resume(returning: .ack(
                uploadID: uploadID,
                acceptedOffset: acceptedOffset,
                maxChunkBytes: maxChunk
            ))
            return true

        case "upload_complete":
            readTimeoutTasks.removeValue(forKey: reqID)?.cancel()
            guard let continuation = pendingUploads.removeValue(forKey: reqID) else { return true }
            guard let path = payload["path"] as? String, !path.isEmpty else {
                continuation.resume(returning: .error(code: "invalid_attachment"))
                return true
            }
            let size = (payload["size"] as? NSNumber)?.uint64Value ?? 0
            let filename = payload["filename"] as? String ?? URL(fileURLWithPath: path).lastPathComponent
            let mediaType = payload["media_type"] as? String ?? "application/octet-stream"
            continuation.resume(returning: .complete(RemoteFileUploadResult(
                remotePath: path,
                size: size,
                filename: filename,
                mediaType: mediaType,
                transport: transport
            )))
            return true

        case "upload_error":
            readTimeoutTasks.removeValue(forKey: reqID)?.cancel()
            guard let continuation = pendingUploads.removeValue(forKey: reqID) else { return true }
            let code = payload["code"] as? String ?? payload["error"] as? String ?? "upload_failed"
            continuation.resume(returning: .error(code: code))
            return true

        default:
            return false
        }
    }

    private func deliver(_ decoded: RemoteFileBinaryFrame.Decoded) {
        switch decoded {
        case .chunk(let reqID, let chunk):
            readTimeoutTasks.removeValue(forKey: reqID)?.cancel()
            if let continuation = pendingReads.removeValue(forKey: reqID) {
                continuation.resume(returning: chunk)
            }
        case .error(let reqID, let code):
            readTimeoutTasks.removeValue(forKey: reqID)?.cancel()
            if let continuation = pendingReads.removeValue(forKey: reqID) {
                let status = code == "file_too_large" ? 413 : 0
                continuation.resume(throwing: RemoteAPIError(code: code, status: status))
            }
        }
    }

    private func sendCancel(reqIDs: [Int]) {
        guard !reqIDs.isEmpty else { return }
        _ = sendRequest(["type": "cancel_reads", "req_ids": reqIDs])
    }

    @discardableResult
    private func sendRequest(_ object: [String: Any]) -> Bool {
        guard connected, connectionID != nil else { return false }
        if transport == "ws_relay" {
            return splice.sendJSON(object)
        }
        guard transport == "p2p",
              let data = try? JSONSerialization.data(withJSONObject: object) else { return false }
        return peer?.send(data) ?? false
    }

    @discardableResult
    private func sendBinaryFrame(_ data: Data) -> Bool {
        guard connected, connectionID != nil else { return false }
        if transport == "ws_relay" {
            return splice.sendBinary(data)
        }
        guard transport == "p2p" else { return false }
        return peer?.send(data) ?? false
    }
}

/// Offloads sequential file reads from `@MainActor` during streaming binary uploads.
private actor BackgroundDiskReader {
    private var handle: FileHandle?

    init(url: URL) throws {
        self.handle = try FileHandle(forReadingFrom: url)
    }

    func read(maxBytes: Int) throws -> Data {
        guard let handle else { return Data() }
        return try handle.read(upToCount: maxBytes) ?? Data()
    }

    func close() {
        try? handle?.close()
        handle = nil
    }
}

/// Offloads sequential file writes from `@MainActor` during large streaming downloads.
private actor BackgroundDiskWriter {
    private var handle: FileHandle?

    init(url: URL) throws {
        self.handle = try FileHandle(forWritingTo: url)
    }

    func write(_ data: Data) throws {
        guard let handle else { return }
        try handle.write(contentsOf: data)
    }

    func close() {
        try? handle?.close()
        handle = nil
    }
}
