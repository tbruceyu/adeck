import Foundation
import Testing
@testable import Adeck

struct ComposerAttachmentUploadTests {
    @Test func attachmentLimitsEnforcePerFileTotalAndCountCaps() {
        let singleLimit = CodexComposerAttachmentLimits.maxUploadFileBytes
        let totalLimit = CodexComposerAttachmentLimits.maxMessageUploadTotalBytes

        #expect(singleLimit == 50 * 1024 * 1024)
        #expect(totalLimit == 100 * 1024 * 1024)
        #expect(CodexComposerAttachmentLimits.maxCount == 6)

        // Empty file rejected.
        #expect(
            CodexComposerAttachmentLimits.validateUploadCandidate(
                filename: "empty.txt",
                fileSize: 0,
                existingCount: 0,
                existingUploadedTotalBytes: 0
            ) == .emptyFile(filename: "empty.txt")
        )

        // Exact 50 MiB file allowed.
        #expect(
            CodexComposerAttachmentLimits.validateUploadCandidate(
                filename: "demo.mp4",
                fileSize: singleLimit,
                existingCount: 0,
                existingUploadedTotalBytes: 0
            ) == nil
        )

        // 50 MiB + 1 byte rejected.
        #expect(
            CodexComposerAttachmentLimits.validateUploadCandidate(
                filename: "huge.mov",
                fileSize: singleLimit + 1,
                existingCount: 0,
                existingUploadedTotalBytes: 0
            ) == .fileTooLarge(filename: "huge.mov", actualBytes: singleLimit + 1, limitBytes: singleLimit)
        )

        // Two 50 MiB files fit in 100 MiB message cap, third overflows.
        #expect(
            CodexComposerAttachmentLimits.validateUploadCandidate(
                filename: "second.mp4",
                fileSize: singleLimit,
                existingCount: 1,
                existingUploadedTotalBytes: singleLimit
            ) == nil
        )
        #expect(
            CodexComposerAttachmentLimits.validateUploadCandidate(
                filename: "third.pdf",
                fileSize: 1024,
                existingCount: 2,
                existingUploadedTotalBytes: totalLimit
            ) == .totalSizeExceeded(filename: "third.pdf", projectedTotalBytes: totalLimit + 1024, limitBytes: totalLimit)
        )

        // 6-item cap enforced.
        #expect(
            CodexComposerAttachmentLimits.validateUploadCandidate(
                filename: "seventh.txt",
                fileSize: 128,
                existingCount: 6,
                existingUploadedTotalBytes: 0
            ) == .maxCountReached(limit: 6)
        )
    }

    @Test func byteCountAndDurationFormattersProduceCompactReadouts() {
        #expect(CodexComposerAttachmentLimits.formatDuration(0) == "0:00")
        #expect(CodexComposerAttachmentLimits.formatDuration(65) == "1:05")
        #expect(CodexComposerAttachmentLimits.formatDuration(3661) == "1:01:01")
        #expect(!CodexComposerAttachmentLimits.formatByteCount(12_582_912).isEmpty)
    }

    @Test func uploadChunkBinaryFrameEncodesHeaderAndPayload() throws {
        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x42])
        let frame = try RemoteFileBinaryFrame.encodeUploadChunk(
            reqID: 1,
            uploadID: "up-9",
            offset: 65_536,
            payload: payload
        )

        #expect(frame.count > 4 + payload.count)
        let headerLen = frame.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        #expect(4 + headerLen + payload.count == frame.count)

        let headerData = frame.subdata(in: 4..<(4 + headerLen))
        let header = try JSONSerialization.jsonObject(with: headerData) as? [String: Any]
        #expect(header?["type"] as? String == "upload_chunk")
        #expect(header?["req_id"] as? Int == 1)
        #expect(header?["upload_id"] as? String == "up-9")
        #expect((header?["offset"] as? NSNumber)?.uint64Value == 65_536)

        let trailing = frame.subdata(in: (4 + headerLen)..<frame.count)
        #expect(trailing == payload)
    }

    @Test func uploadedRemoteAgentAttachmentEmitsUploadedPathPayload() {
        let uploaded = RemoteAgentAttachment.uploaded(
            path: "/tmp/adeck/attachments/remote/demo.mp4",
            filename: "demo.mp4",
            mediaType: "video/mp4",
            kind: .video,
            fileSizeBytes: 1_048_576
        )
        #expect(uploaded.isUploadedPath)
        #expect(uploaded.kind == .video)
        #expect(uploaded.uploadedRemotePath == "/tmp/adeck/attachments/remote/demo.mp4")

        let payload = uploaded.payload
        #expect(payload["kind"] as? String == "uploaded_path")
        #expect(payload["path"] as? String == "/tmp/adeck/attachments/remote/demo.mp4")
        #expect(payload["filename"] as? String == "demo.mp4")
        #expect(payload["media_type"] as? String == "video/mp4")
        #expect(payload["data"] == nil)
    }

    @Test func promptDefaultsDistinguishImagesVideosAndFiles() {
        let image = RemoteAgentAttachment(
            filename: "a.jpg",
            mediaType: "image/jpeg",
            data: Data([0xFF, 0xD8])
        )
        let video = RemoteAgentAttachment.uploaded(
            path: "/tmp/a.mp4",
            filename: "a.mp4",
            mediaType: "video/mp4",
            kind: .video,
            fileSizeBytes: 2048
        )
        let pdf = RemoteAgentAttachment.uploaded(
            path: "/tmp/spec.pdf",
            filename: "spec.pdf",
            mediaType: "application/pdf",
            kind: .file,
            fileSizeBytes: 4096
        )

        #expect(RemoteAttachmentPromptDefaults.defaultText(for: []) == nil)
        #expect(RemoteAttachmentPromptDefaults.defaultText(for: [image]) != nil)
        #expect(RemoteAttachmentPromptDefaults.defaultText(for: [video]) != nil)
        #expect(RemoteAttachmentPromptDefaults.defaultText(for: [pdf]) != nil)
        #expect(RemoteAttachmentPromptDefaults.defaultText(for: [image, video, pdf]) != nil)
        #expect(
            RemoteAttachmentPromptDefaults.defaultText(for: [video])
                != RemoteAttachmentPromptDefaults.defaultText(for: [image])
        )
        #expect(
            RemoteAttachmentPromptDefaults.defaultText(for: [pdf])
                != RemoteAttachmentPromptDefaults.defaultText(for: [image])
        )
    }

    @Test func userPromptExtractorParsesImagesVideosAndFilesInEnglishAndChinese() {
        let prompt = """
        Check these logs and recording

        Attached image: /tmp/adeck/shot.jpg
        Attached video: /tmp/adeck/repro.mp4
        Attached file: /tmp/adeck/trace.log
        附加视频: /tmp/adeck/clip2.mov
        附加文件: /tmp/adeck/notes.pdf
        """

        let extracted = CodexUserPromptImageExtractor.extract(from: prompt)
        #expect(extracted.cleanedText == "Check these logs and recording")
        #expect(extracted.imagePaths == ["/tmp/adeck/shot.jpg"])
        #expect(extracted.attachments.count == 5)
        #expect(extracted.attachments[0] == .init(path: "/tmp/adeck/shot.jpg", kind: .image))
        #expect(extracted.attachments[1] == .init(path: "/tmp/adeck/repro.mp4", kind: .video))
        #expect(extracted.attachments[2] == .init(path: "/tmp/adeck/trace.log", kind: .file))
        #expect(extracted.attachments[3] == .init(path: "/tmp/adeck/clip2.mov", kind: .video))
        #expect(extracted.attachments[4] == .init(path: "/tmp/adeck/notes.pdf", kind: .file))
    }

    @Test func transferStateProgressAndFlags() {
        let uploading = CodexAttachmentTransferState.uploading(
            bytesSent: 500,
            totalBytes: 1000,
            transport: "p2p"
        )
        #expect(uploading.isInFlight)
        #expect(!uploading.isReady)
        #expect(!uploading.isFailed)
        #expect(uploading.progressFraction == 0.5)

        let ready = CodexAttachmentTransferState.ready
        #expect(ready.isReady)
        #expect(!ready.isInFlight)
        #expect(ready.progressFraction == 1.0)

        let failed = CodexAttachmentTransferState.failed(message: "Upload failed")
        #expect(failed.isFailed)
        #expect(!failed.isReady)
        #expect(!failed.isInFlight)
        #expect(failed.progressFraction == 0.0)
    }
}
