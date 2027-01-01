import AVFoundation
import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Disk-backed video transferable so iOS copies/clones picked videos straight
/// to a temporary staging file instead of loading multi-megabyte clips into RAM.
struct PickedVideoTransferable: Transferable, Sendable {
    let url: URL
    let suggestedFilename: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let staged = try MobileComposerAttachmentStaging.stageTemporaryCopy(from: received.file)
            return Self(url: staged.url, suggestedFilename: staged.originalFilename)
        }
    }
}

enum MobileComposerAttachmentStaging {
    static var stagingDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-upload-staging", isDirectory: true)
    }

    static func stageTemporaryCopy(
        from sourceURL: URL,
        preferredFilename: String? = nil
    ) throws -> (url: URL, originalFilename: String) {
        let fm = FileManager.default
        let dir = stagingDirectory
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let rawName = (preferredFilename?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? sourceURL.lastPathComponent
        let cleanName = rawName.isEmpty ? "attachment" : rawName
        let ext = URL(fileURLWithPath: cleanName).pathExtension
        let uniqueName = ext.isEmpty
            ? UUID().uuidString
            : "\(UUID().uuidString).\(ext)"
        let destination = dir.appendingPathComponent(uniqueName)
        if fm.fileExists(atPath: destination.path) {
            try? fm.removeItem(at: destination)
        }
        try fm.copyItem(at: sourceURL, to: destination)
        return (destination, cleanName)
    }

    static func removeIfStaged(_ url: URL?) {
        guard let url else { return }
        let stagedRoot = stagingDirectory.standardizedFileURL.path
        guard url.standardizedFileURL.path.hasPrefix(stagedRoot) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func fileSize(at url: URL) -> UInt64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]),
              values.isDirectory != true,
              let size = values.fileSize,
              size >= 0 else {
            return nil
        }
        return UInt64(size)
    }

    static func inferredMimeType(for filename: String, fallback: String = "application/octet-stream") -> String {
        let ext = URL(fileURLWithPath: filename).pathExtension
        if !ext.isEmpty,
           let utType = UTType(filenameExtension: ext),
           let mime = utType.preferredMIMEType,
           !mime.isEmpty {
            return mime
        }
        return fallback
    }

    nonisolated static func generateVideoPreview(at url: URL) async -> (thumbnail: UIImage?, duration: Double?) {
        let asset = AVURLAsset(url: url)
        let durationSeconds: Double? = await {
            guard let cm = try? await asset.load(.duration) else { return nil }
            let sec = CMTimeGetSeconds(cm)
            return sec.isFinite && sec > 0 ? sec : nil
        }()

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        let thumbnail: UIImage? = await {
            if let result = try? await generator.image(at: .zero) {
                return UIImage(cgImage: result.image)
            }
            return nil
        }()

        return (thumbnail, durationSeconds)
    }

    nonisolated static func generateImageThumbnail(at url: URL, maxPixelSize: Int = 240) -> UIImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary) else {
            return nil
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

/// Summary of active composer attachment transfers for the compact status bar.
struct CodexComposerTransferSummary: Equatable, Sendable {
    let activeCount: Int
    let failedCount: Int
    let bytesSent: UInt64
    let totalBytes: UInt64
    let transport: String
    let hasPreparing: Bool

    var isVisible: Bool {
        activeCount > 0 || failedCount > 0
    }

    var fractionCompleted: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(bytesSent) / Double(totalBytes))
    }

    var percentInt: Int {
        Int((fractionCompleted * 100.0).rounded())
    }
}

/// Shared `@MainActor` attachment manager for iOS Agent and Bot composers.
/// Handles photos, videos (via `PhotosPicker`), arbitrary files (via
/// `fileImporter`), camera capture, clipboard paste, strict size validation,
/// streaming E2EE binary uploads, live byte progress, cancellation, and retry.
@MainActor
final class MobileComposerAttachmentCoordinator: ObservableObject {
    @Published var attachments: [CodexMobileComposerAttachment] = []
    @Published private(set) var preparingCount: Int = 0

    private let transferClient = MobileFileTransferClient()
    private var uploadTasks: [UUID: Task<Void, Never>] = [:]

    var isPreparing: Bool { preparingCount > 0 }

    var hasInFlightUploads: Bool {
        preparingCount > 0 || attachments.contains(where: { $0.transferState.isInFlight })
    }

    var hasFailedUploads: Bool {
        attachments.contains(where: { $0.transferState.isFailed })
    }

    var canAddMore: Bool {
        attachments.count < CodexComposerAttachmentLimits.maxCount
    }

    var remainingSlots: Int {
        max(0, CodexComposerAttachmentLimits.maxCount - attachments.count)
    }

    var existingUploadedTotalBytes: UInt64 {
        attachments.reduce(into: UInt64(0)) { total, item in
            if item.attachment.isUploadedPath || item.localFileURL != nil {
                total = total &+ item.fileSizeBytes
            }
        }
    }

    var transferSummary: CodexComposerTransferSummary {
        var active = preparingCount
        var failed = 0
        var sent: UInt64 = 0
        var total: UInt64 = 0
        var transport = ""
        var hasPreparing = preparingCount > 0

        for item in attachments {
            switch item.transferState {
            case .preparing:
                active += 1
                hasPreparing = true
            case .uploading(let s, let t, let tr):
                active += 1
                sent &+= s
                total &+= t
                if !tr.isEmpty { transport = tr }
            case .failed:
                failed += 1
            case .ready:
                break
            }
        }
        return CodexComposerTransferSummary(
            activeCount: active,
            failedCount: failed,
            bytesSent: sent,
            totalBytes: total,
            transport: transport,
            hasPreparing: hasPreparing
        )
    }

    /// Loads mixed photos and videos from `PhotosPicker`, returning an optional
    /// localized error message if any selected item failed or exceeded limits.
    func loadPhotosAndVideos(
        from items: [PhotosPickerItem],
        api: RemoteAPI?,
        deviceID: String,
        transportMode: String
    ) async -> String? {
        guard !items.isEmpty else { return nil }
        preparingCount += 1
        defer { preparingCount = max(0, preparingCount - 1) }

        var firstError: String?
        var failedCount = 0
        var addedAny = false

        for item in items {
            guard attachments.count < CodexComposerAttachmentLimits.maxCount else {
                firstError = firstError ?? CodexComposerAttachmentValidationError
                    .maxCountReached(limit: CodexComposerAttachmentLimits.maxCount)
                    .localizedMessage
                break
            }

            let isVideo = item.supportedContentTypes.contains {
                $0.conforms(to: .movie) || $0.conforms(to: .video)
            }

            if isVideo {
                do {
                    guard let picked = try await item.loadTransferable(type: PickedVideoTransferable.self) else {
                        failedCount += 1
                        continue
                    }
                    let result = await enqueueStagedFileUpload(
                        stagedURL: picked.url,
                        originalFilename: picked.suggestedFilename,
                        forcedKind: .video,
                        api: api,
                        deviceID: deviceID,
                        transportMode: transportMode
                    )
                    if let err = result {
                        firstError = firstError ?? err
                    } else {
                        addedAny = true
                    }
                } catch {
                    failedCount += 1
                }
            } else {
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        throw AgentImageAttachmentProcessor.ProcessingError.invalidImage
                    }
                    let processed = try await Task.detached(priority: .userInitiated) {
                        try AgentImageAttachmentProcessor.process(data)
                    }.value
                    if let preview = UIImage(data: processed.data) {
                        attachments.append(CodexMobileComposerAttachment(
                            attachment: processed,
                            previewImage: preview,
                            transferState: .ready
                        ))
                        addedAny = true
                    }
                } catch {
                    failedCount += 1
                }
            }
        }

        if let firstError {
            MobileHaptics.warning()
            return firstError
        }
        if failedCount > 0 {
            MobileHaptics.warning()
            return String(localized: "Some selected media could not be attached.")
        }
        if addedAny {
            MobileHaptics.light()
        }
        return nil
    }

    /// Imports one or more files from iOS `fileImporter`, enforcing size limits
    /// before staging and streaming them immediately to the remote host.
    func loadFiles(
        from urls: [URL],
        api: RemoteAPI?,
        deviceID: String,
        transportMode: String
    ) async -> String? {
        guard !urls.isEmpty else { return nil }
        preparingCount += 1
        defer { preparingCount = max(0, preparingCount - 1) }

        var firstError: String?
        var failedCount = 0
        var addedAny = false

        for url in urls {
            guard attachments.count < CodexComposerAttachmentLimits.maxCount else {
                firstError = firstError ?? CodexComposerAttachmentValidationError
                    .maxCountReached(limit: CodexComposerAttachmentLimits.maxCount)
                    .localizedMessage
                break
            }

            let granted = url.startAccessingSecurityScopedResource()
            defer {
                if granted { url.stopAccessingSecurityScopedResource() }
            }

            let filename = url.lastPathComponent.isEmpty ? "file" : url.lastPathComponent
            guard let size = MobileComposerAttachmentStaging.fileSize(at: url) else {
                failedCount += 1
                continue
            }
            if let validationError = CodexComposerAttachmentLimits.validateUploadCandidate(
                filename: filename,
                fileSize: size,
                existingCount: attachments.count,
                existingUploadedTotalBytes: existingUploadedTotalBytes
            ) {
                firstError = firstError ?? validationError.localizedMessage
                continue
            }

            do {
                let staged = try MobileComposerAttachmentStaging.stageTemporaryCopy(
                    from: url,
                    preferredFilename: filename
                )
                let err = await enqueueStagedFileUpload(
                    stagedURL: staged.url,
                    originalFilename: staged.originalFilename,
                    forcedKind: nil,
                    api: api,
                    deviceID: deviceID,
                    transportMode: transportMode
                )
                if let err {
                    firstError = firstError ?? err
                } else {
                    addedAny = true
                }
            } catch {
                failedCount += 1
            }
        }

        if let firstError {
            MobileHaptics.warning()
            return firstError
        }
        if failedCount > 0 {
            MobileHaptics.warning()
            return String(localized: "Some selected files could not be attached.")
        }
        if addedAny {
            MobileHaptics.light()
        }
        return nil
    }

    /// Attaches a camera-captured or pasted `UIImage` using the fast inline JPEG path.
    func attachUIImage(_ image: UIImage) async -> String? {
        guard attachments.count < CodexComposerAttachmentLimits.maxCount else {
            MobileHaptics.warning()
            return CodexComposerAttachmentValidationError
                .maxCountReached(limit: CodexComposerAttachmentLimits.maxCount)
                .localizedMessage
        }
        preparingCount += 1
        defer { preparingCount = max(0, preparingCount - 1) }

        guard let rawData = image.jpegData(compressionQuality: 0.9) ?? image.pngData() else {
            MobileHaptics.error()
            return String(localized: "The image could not be attached.")
        }
        do {
            let processed = try await Task.detached(priority: .userInitiated) {
                try AgentImageAttachmentProcessor.process(rawData)
            }.value
            let preview = UIImage(data: processed.data) ?? image
            attachments.append(CodexMobileComposerAttachment(
                attachment: processed,
                previewImage: preview,
                transferState: .ready
            ))
            MobileHaptics.light()
            return nil
        } catch {
            MobileHaptics.error()
            return String(localized: "The image could not be attached.")
        }
    }

    func updateAnnotation(id: UUID, attachment: RemoteAgentAttachment, previewImage: UIImage, prompt: String) {
        guard let idx = attachments.firstIndex(where: { $0.id == id }) else { return }
        attachments[idx].attachment = attachment
        attachments[idx].previewImage = previewImage
        attachments[idx].annotationPrompt = prompt
    }

    func retryUpload(
        id: UUID,
        api: RemoteAPI?,
        deviceID: String,
        transportMode: String
    ) {
        guard let item = attachments.first(where: { $0.id == id }),
              let localURL = item.localFileURL else { return }
        startUploadTask(
            id: id,
            localURL: localURL,
            filename: item.filename,
            mediaType: item.attachment.mediaType,
            kind: item.kind,
            fileSize: item.fileSizeBytes,
            api: api,
            deviceID: deviceID,
            transportMode: transportMode
        )
    }

    func retryAllFailed(
        api: RemoteAPI?,
        deviceID: String,
        transportMode: String
    ) {
        let failedIDs = attachments.filter { $0.transferState.isFailed }.map(\.id)
        for id in failedIDs {
            retryUpload(id: id, api: api, deviceID: deviceID, transportMode: transportMode)
        }
    }

    func remove(id: UUID) {
        uploadTasks.removeValue(forKey: id)?.cancel()
        if let idx = attachments.firstIndex(where: { $0.id == id }) {
            let removed = attachments.remove(at: idx)
            MobileComposerAttachmentStaging.removeIfStaged(removed.localFileURL)
        }
        if uploadTasks.isEmpty {
            transferClient.disconnect(error: nil)
        }
    }

    func cancelActiveUploads() {
        let inFlightIDs = attachments.filter { $0.transferState.isInFlight }.map(\.id)
        for id in inFlightIDs {
            remove(id: id)
        }
    }

    /// Consumes all ready attachments synchronously on frame-0 submit and cleans
    /// up local staged temporary copies (already persisted on the remote host).
    func consumeReadyAttachmentsForSubmit() -> [CodexMobileComposerAttachment] {
        let current = attachments
        for task in uploadTasks.values { task.cancel() }
        uploadTasks.removeAll()
        attachments = []
        for item in current {
            MobileComposerAttachmentStaging.removeIfStaged(item.localFileURL)
        }
        transferClient.disconnect(error: nil)
        return current
    }

    func restoreIfEmpty(_ restored: [CodexMobileComposerAttachment]) {
        guard attachments.isEmpty, !restored.isEmpty else { return }
        attachments = restored
    }

    func clearAll() {
        for task in uploadTasks.values { task.cancel() }
        uploadTasks.removeAll()
        let current = attachments
        attachments = []
        for item in current {
            MobileComposerAttachmentStaging.removeIfStaged(item.localFileURL)
        }
        transferClient.disconnect(error: nil)
    }

    // MARK: - Private Upload Pipeline

    private func enqueueStagedFileUpload(
        stagedURL: URL,
        originalFilename: String,
        forcedKind: RemoteAttachmentKind?,
        api: RemoteAPI?,
        deviceID: String,
        transportMode: String
    ) async -> String? {
        guard let size = MobileComposerAttachmentStaging.fileSize(at: stagedURL) else {
            MobileComposerAttachmentStaging.removeIfStaged(stagedURL)
            return String(localized: "Unable to read the selected file.")
        }
        if let validationError = CodexComposerAttachmentLimits.validateUploadCandidate(
            filename: originalFilename,
            fileSize: size,
            existingCount: attachments.count,
            existingUploadedTotalBytes: existingUploadedTotalBytes
        ) {
            MobileComposerAttachmentStaging.removeIfStaged(stagedURL)
            return validationError.localizedMessage
        }

        let mediaType = MobileComposerAttachmentStaging.inferredMimeType(
            for: originalFilename,
            fallback: forcedKind == .video ? "video/mp4" : "application/octet-stream"
        )
        let classified = RemoteFileKind.classify(name: originalFilename, isDir: false, mimeType: mediaType)
        let resolvedKind: RemoteAttachmentKind = forcedKind ?? {
            switch classified {
            case .video: return .video
            case .image:
                // Keep SVG as a code/document file rather than raster image.
                return URL(fileURLWithPath: originalFilename).pathExtension.lowercased() == "svg" ? .file : .image
            default:
                return .file
            }
        }()

        var previewImage: UIImage?
        var duration: Double?
        if resolvedKind == .video {
            let preview = await MobileComposerAttachmentStaging.generateVideoPreview(at: stagedURL)
            previewImage = preview.thumbnail
            duration = preview.duration
        } else if resolvedKind == .image {
            previewImage = await Task.detached(priority: .userInitiated) {
                MobileComposerAttachmentStaging.generateImageThumbnail(at: stagedURL)
            }.value
        }

        let itemID = UUID()
        let placeholderAttachment = RemoteAgentAttachment(
            filename: originalFilename,
            mediaType: mediaType,
            data: Data(),
            kind: resolvedKind,
            uploadedRemotePath: nil,
            fileSizeBytes: size
        )
        let initialState: CodexAttachmentTransferState = (api == nil || deviceID.isEmpty)
            ? .failed(message: String(localized: "Host offline"))
            : .uploading(bytesSent: 0, totalBytes: size, transport: "")

        attachments.append(CodexMobileComposerAttachment(
            id: itemID,
            attachment: placeholderAttachment,
            previewImage: previewImage,
            localFileURL: stagedURL,
            videoDurationSeconds: duration,
            transferState: initialState
        ))

        if api != nil, !deviceID.isEmpty {
            startUploadTask(
                id: itemID,
                localURL: stagedURL,
                filename: originalFilename,
                mediaType: mediaType,
                kind: resolvedKind,
                fileSize: size,
                api: api,
                deviceID: deviceID,
                transportMode: transportMode
            )
        }
        return nil
    }

    private func startUploadTask(
        id: UUID,
        localURL: URL,
        filename: String,
        mediaType: String,
        kind: RemoteAttachmentKind,
        fileSize: UInt64,
        api: RemoteAPI?,
        deviceID: String,
        transportMode: String
    ) {
        uploadTasks.removeValue(forKey: id)?.cancel()
        guard let api, !deviceID.isEmpty else {
            setTransferState(id: id, state: .failed(message: String(localized: "Host offline")))
            return
        }
        setTransferState(
            id: id,
            state: .uploading(bytesSent: 0, totalBytes: fileSize, transport: transferClient.transport)
        )

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.transferClient.uploadFile(
                    api: api,
                    deviceID: deviceID,
                    mode: transportMode,
                    fileURL: localURL,
                    filename: filename,
                    mediaType: mediaType,
                    fileSize: fileSize
                ) { [weak self] progress in
                    guard let self else { return }
                    self.setTransferState(
                        id: id,
                        state: .uploading(
                            bytesSent: progress.bytesSent,
                            totalBytes: progress.totalBytes,
                            transport: progress.transport
                        )
                    )
                }
                guard !Task.isCancelled else { return }
                self.uploadTasks.removeValue(forKey: id)
                if let idx = self.attachments.firstIndex(where: { $0.id == id }) {
                    self.attachments[idx].attachment = RemoteAgentAttachment.uploaded(
                        path: result.remotePath,
                        filename: filename,
                        mediaType: mediaType,
                        kind: kind,
                        fileSizeBytes: result.size > 0 ? result.size : fileSize
                    )
                    self.attachments[idx].transferState = .ready
                    MobileComposerAttachmentStaging.removeIfStaged(self.attachments[idx].localFileURL)
                    self.attachments[idx].localFileURL = nil
                }
                MobileHaptics.light()
                if self.uploadTasks.isEmpty {
                    self.transferClient.disconnect(error: nil)
                }
            } catch is CancellationError {
                self.uploadTasks.removeValue(forKey: id)
            } catch {
                guard !Task.isCancelled else { return }
                self.uploadTasks.removeValue(forKey: id)
                let message = Self.userFacingError(for: error)
                self.setTransferState(id: id, state: .failed(message: message))
                MobileHaptics.warning()
            }
        }
        uploadTasks[id] = task
    }

    private func setTransferState(id: UUID, state: CodexAttachmentTransferState) {
        guard let idx = attachments.firstIndex(where: { $0.id == id }) else { return }
        attachments[idx].transferState = state
    }

    private static func userFacingError(for error: Error) -> String {
        if let apiError = error as? RemoteAPIError {
            switch apiError.code {
            case "file_too_large":
                return String(localized: "Exceeds 50 MB limit")
            case "empty_file":
                return String(localized: "File is empty")
            case "file_timeout":
                return String(localized: "Upload timed out")
            case "host_key_mismatch":
                return String(localized: "Host key mismatch")
            case "too_many_uploads":
                return String(localized: "Too many simultaneous uploads")
            case "checksum_mismatch":
                return String(localized: "Integrity check failed")
            case "device_offline":
                return String(localized: "Host offline")
            default:
                break
            }
        }
        return String(localized: "Upload failed")
    }
}
