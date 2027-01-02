import AVFoundation
import Foundation
import os

/// Bounded LRU block cache (default 32 MiB = 128 x 256 KiB blocks) so streaming a 1 GB video
/// keeps memory strictly bounded while making backward/forward scrubbing instant.
struct RemoteMediaBlockCache: Sendable {
    let maxBlocks: Int
    private var entries: [UInt64: Data] = [:]
    private var order: [UInt64] = []

    init(maxBlocks: Int = 128) {
        self.maxBlocks = max(1, maxBlocks)
    }

    var count: Int { entries.count }

    mutating func get(_ blockIndex: UInt64) -> Data? {
        guard let value = entries[blockIndex] else { return nil }
        if let idx = order.firstIndex(of: blockIndex) {
            order.remove(at: idx)
            order.append(blockIndex)
        }
        return value
    }

    mutating func insert(_ data: Data, for blockIndex: UInt64) {
        if entries[blockIndex] != nil {
            entries[blockIndex] = data
            if let idx = order.firstIndex(of: blockIndex) {
                order.remove(at: idx)
                order.append(blockIndex)
            }
            return
        }
        while entries.count >= maxBlocks, let evicted = order.first {
            order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        entries[blockIndex] = data
        order.append(blockIndex)
    }

    mutating func clear() {
        entries.removeAll()
        order.removeAll()
    }
}

/// Bridges AVPlayer's byte-range loading requests onto MobileFileTransferClient (WebRTC P2P binary
/// or WS Relay fallback), enabling instant playback and scrubbing for videos up to 1 GiB.
final class RemoteMediaResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "adeck-media"
    private static let blockSize: UInt64 = 192 * 1024
    private static let maxPrefetchCount = 2

    private let stat: RemoteFileStat
    private let api: RemoteAPI
    private let deviceID: String
    private let modeProvider: @MainActor () -> String
    private let client: MobileFileTransferClient
    private let delegateQueue = DispatchQueue(label: "dev.adeck.ios.media-loader")

    /// Optional error callback invoked on `@MainActor` when playback chunk loading fails.
    @MainActor var onError: ((Error) -> Void)?

    // Lock-protected cancellation set synchronized immediately on `delegateQueue`
    // so early `didCancel` callbacks are never lost before task registration.
    private let cancelledRequests = OSAllocatedUnfairLock(initialState: Set<ObjectIdentifier>())

    // All cache and task state is confined to @MainActor.
    @MainActor private var cache = RemoteMediaBlockCache(maxBlocks: 160) // ~30 MiB
    @MainActor private var inFlightBlocks: [UInt64: (id: UUID, task: Task<Data, Error>)] = [:]
    @MainActor private var prefetchTasks: [UInt64: Task<Void, Never>] = [:]
    @MainActor private var requestTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    @MainActor private var closed = false

    init(
        stat: RemoteFileStat,
        api: RemoteAPI,
        deviceID: String,
        client: MobileFileTransferClient,
        modeProvider: @escaping @MainActor () -> String
    ) {
        self.stat = stat
        self.api = api
        self.deviceID = deviceID
        self.client = client
        self.modeProvider = modeProvider
        super.init()
    }

    func makeAsset() -> AVURLAsset {
        let encodedName = stat.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "media"
        let url = URL(string: "\(Self.scheme)://stream/\(UUID().uuidString)/\(encodedName)")!
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: delegateQueue)
        return asset
    }

    /// Suspends background network prefetching cleanly without closing the loader
    /// or discarding cached playback blocks, so returning from background keeps the
    /// active `AVPlayer` paused at its current position without reloading from scratch.
    @MainActor
    func suspendForBackground() {
        for task in prefetchTasks.values { task.cancel() }
        prefetchTasks.removeAll()
    }

    @MainActor
    func stop() {
        closed = true
        for task in requestTasks.values { task.cancel() }
        requestTasks.removeAll()
        for task in prefetchTasks.values { task.cancel() }
        prefetchTasks.removeAll()
        for entry in inFlightBlocks.values { entry.task.cancel() }
        inFlightBlocks.removeAll()
        cache.clear()
        cancelledRequests.withLock { $0.removeAll() }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard loadingRequest.request.url?.scheme == Self.scheme else { return false }

        if let info = loadingRequest.contentInformationRequest {
            info.contentType = RemoteFileKind.utTypeIdentifier(forName: stat.name, mimeType: stat.mime_type)
            info.contentLength = Int64(stat.size)
            info.isByteRangeAccessSupported = true
        }

        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }

        let requestKey = ObjectIdentifier(loadingRequest)
        let startOffset = UInt64(max(0, dataRequest.currentOffset))
        let requestedEnd: UInt64
        if dataRequest.requestsAllDataToEndOfResource {
            requestedEnd = stat.size
        } else {
            let requestedLen = UInt64(max(0, dataRequest.requestedLength))
            let end = UInt64(max(0, dataRequest.requestedOffset)) + requestedLen
            requestedEnd = min(stat.size, end)
        }

        let box = LoadingRequestBox(request: loadingRequest, queue: delegateQueue)
        Task { @MainActor [weak self] in
            guard let self, !self.closed else {
                box.finish(with: CancellationError())
                return
            }
            let alreadyCancelled = self.cancelledRequests.withLock { $0.remove(requestKey) != nil }
            if alreadyCancelled {
                box.finish(with: CancellationError())
                return
            }
            let task = Task { @MainActor [weak self] in
                guard let self else {
                    box.finish(with: CancellationError())
                    return
                }
                await self.serve(box: box, requestKey: requestKey, from: startOffset, to: requestedEnd)
                self.requestTasks.removeValue(forKey: requestKey)
                self.cancelledRequests.withLock { _ = $0.remove(requestKey) }
            }
            self.requestTasks[requestKey] = task
        }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let requestKey = ObjectIdentifier(loadingRequest)
        cancelledRequests.withLock { _ = $0.insert(requestKey) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.requestTasks.removeValue(forKey: requestKey)?.cancel()
            // Cancel stale prefetches when AVPlayer seeks or cancels an active range.
            for task in self.prefetchTasks.values { task.cancel() }
            self.prefetchTasks.removeAll()
        }
    }

    @MainActor
    private func isCancelled(_ requestKey: ObjectIdentifier) -> Bool {
        Task.isCancelled || closed || cancelledRequests.withLock { $0.contains(requestKey) }
    }

    @MainActor
    private func serve(
        box: LoadingRequestBox,
        requestKey: ObjectIdentifier,
        from startOffset: UInt64,
        to endOffset: UInt64
    ) async {
        guard startOffset < endOffset else {
            box.finishLoading()
            return
        }

        var cursor = startOffset
        while cursor < endOffset {
            if isCancelled(requestKey) {
                box.finish(with: CancellationError())
                return
            }
            let blockIndex = cursor / Self.blockSize
            let blockStart = blockIndex * Self.blockSize
            do {
                let blockData = try await fetchBlockWithRetry(blockIndex, requestKey: requestKey)
                if isCancelled(requestKey) {
                    box.finish(with: CancellationError())
                    return
                }
                let sliceStart = Int(cursor - blockStart)
                guard sliceStart < blockData.count else {
                    let shortErr = RemoteAPIError(code: "file_changed", status: 0)
                    onError?(shortErr)
                    box.finish(with: shortErr)
                    return
                }
                let needed = Int(min(UInt64(blockData.count - sliceStart), endOffset - cursor))
                let slice = blockData.subdata(in: sliceStart..<(sliceStart + needed))
                box.respond(with: slice)
                cursor += UInt64(slice.count)

                // Bounded sequential prefetch (up to 2 blocks ahead) for smooth playback.
                prefetch(blockIndex: blockIndex + 1)
                prefetch(blockIndex: blockIndex + 2)
            } catch is CancellationError {
                box.finish(with: CancellationError())
                return
            } catch {
                onError?(error)
                box.finish(with: error)
                return
            }
        }
        box.finishLoading()
    }

    @MainActor
    private func fetchBlockWithRetry(_ blockIndex: UInt64, requestKey: ObjectIdentifier) async throws -> Data {
        do {
            return try await fetchBlock(blockIndex)
        } catch is CancellationError {
            throw CancellationError()
        } catch let apiError as RemoteAPIError where apiError.code == "file_changed" || apiError.unauthorized {
            throw apiError
        } catch {
            guard !isCancelled(requestKey) else { throw CancellationError() }
            try? await Task.sleep(for: .milliseconds(250))
            guard !isCancelled(requestKey) else { throw CancellationError() }
            return try await fetchBlock(blockIndex)
        }
    }

    @MainActor
    private func prefetch(blockIndex: UInt64) {
        guard !closed, prefetchTasks.count < Self.maxPrefetchCount else { return }
        let blockStart = blockIndex * Self.blockSize
        guard blockStart < stat.size else { return }
        if cache.get(blockIndex) != nil || inFlightBlocks[blockIndex] != nil || prefetchTasks[blockIndex] != nil {
            return
        }
        let task = Task { @MainActor [weak self] in
            defer { self?.prefetchTasks.removeValue(forKey: blockIndex) }
            guard let self, !self.closed else { return }
            _ = try? await self.fetchBlock(blockIndex)
        }
        prefetchTasks[blockIndex] = task
    }

    @MainActor
    private func fetchBlock(_ blockIndex: UInt64) async throws -> Data {
        if let cached = cache.get(blockIndex) {
            return cached
        }
        let task = inFlightBlocks[blockIndex]?.task ?? startBlockTask(blockIndex)
        return try await task.value
    }

    @MainActor
    private func startBlockTask(_ blockIndex: UInt64) -> Task<Data, Error> {
        let blockStart = blockIndex * Self.blockSize
        let blockLength = Int(min(Self.blockSize, stat.size - blockStart))
        let expectedSize = stat.size
        let expectedMtime = stat.mtime
        let path = stat.path
        let api = self.api
        let deviceID = self.deviceID
        let client = self.client
        let mode = modeProvider()
        let shouldCompress = RemoteFileKind.isCompressibleCandidate(name: stat.name, size: stat.size)
        let token = UUID()

        let task = Task<Data, Error> { @MainActor [weak self] in
            defer {
                if self?.inFlightBlocks[blockIndex]?.id == token {
                    self?.inFlightBlocks.removeValue(forKey: blockIndex)
                }
            }
            let chunk = try await client.readChunk(
                api: api,
                deviceID: deviceID,
                mode: mode,
                path: path,
                offset: blockStart,
                length: blockLength,
                compress: shouldCompress
            )
            guard chunk.size == expectedSize, abs(chunk.mtime - expectedMtime) < 1.0 else {
                throw RemoteAPIError(code: "file_changed", status: 0)
            }
            if let self, !self.closed {
                self.cache.insert(chunk.rawData, for: blockIndex)
            }
            return chunk.rawData
        }
        inFlightBlocks[blockIndex] = (token, task)
        return task
    }
}

private final class LoadingRequestBox: @unchecked Sendable {
    private let request: AVAssetResourceLoadingRequest
    private let queue: DispatchQueue

    init(request: AVAssetResourceLoadingRequest, queue: DispatchQueue) {
        self.request = request
        self.queue = queue
    }

    func respond(with data: Data) {
        let request = self.request
        queue.async {
            guard !request.isCancelled, !request.isFinished else { return }
            request.dataRequest?.respond(with: data)
        }
    }

    func finishLoading() {
        let request = self.request
        queue.async {
            guard !request.isCancelled, !request.isFinished else { return }
            request.finishLoading()
        }
    }

    func finish(with error: Error) {
        let request = self.request
        queue.async {
            guard !request.isCancelled, !request.isFinished else { return }
            request.finishLoading(with: error)
        }
    }
}
