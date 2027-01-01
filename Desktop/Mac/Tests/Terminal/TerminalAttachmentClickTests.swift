import AppKit
import Foundation
import Testing
@testable import Adeck

struct TerminalAttachmentClickTests {
    @Test
    func parsesStagedComposerAttachmentRowAndExcludesExpandHint() throws {
        let row = "  ▸ 📎 1 media attached (file, 774 KB, image/png)  (ctrl+o to expand)"
        let chip = try #require(TerminalAttachmentChip.parse(rowText: row))

        #expect(chip.kind == .stagedMedia(sourceKind: "file", mimeType: "image/png"))
        #expect(chip.expectedCategory == .image)
        #expect(chip.count == 1)
        #expect(chip.reportedByteSize == Int64(774 * 1024))
        #expect(chip.columnRange.contains(5))
        #expect(chip.columnRange.contains(20))
        #expect(!chip.columnRange.contains(65))
    }

    @Test
    func parsesStagedAndSentVideoAttachmentRows() throws {
        let stagedRow = "  ▸ 📎 1 media attached (file, 1.1 MB, video/mp4)  (ctrl+o to expand)"
        let stagedChip = try #require(TerminalAttachmentChip.parse(rowText: stagedRow))
        #expect(stagedChip.kind == .stagedMedia(sourceKind: "file", mimeType: "video/mp4"))
        #expect(stagedChip.expectedCategory == .video)
        #expect(stagedChip.reportedByteSize == Int64((1.1 * 1024.0 * 1024.0).rounded()))

        let sentRow = "  ▸ 📎 1 video(s) (1.1 MB)  (ctrl+o to expand)"
        let sentChip = try #require(TerminalAttachmentChip.parse(rowText: sentRow))
        #expect(sentChip.kind == .sentMedia(category: .video))
        #expect(sentChip.expectedCategory == .video)
        #expect(sentChip.count == 1)
    }

    @Test
    func parsesSentMessageImageRow() throws {
        let row = "  ▸ 📎 1 image(s) (64 KB)  (ctrl+o to expand)"
        let chip = try #require(TerminalAttachmentChip.parse(rowText: row))

        #expect(chip.kind == .sentMedia(category: .image))
        #expect(chip.count == 1)
        #expect(chip.reportedByteSize == Int64(64 * 1024))
        #expect(chip.columnRange.contains(10))
        #expect(!chip.columnRange.contains(40))
    }

    @Test
    func ignoresRegularTerminalLines() {
        #expect(TerminalAttachmentChip.parse(rowText: "> 帮我看看这个问题") == nil)
        #expect(TerminalAttachmentChip.parse(rowText: "Ran 4 commands (+3 · rg -n)") == nil)
        #expect(TerminalAttachmentChip.parse(rowText: "Loaded 3 videos (12 MB)") == nil)
    }

    @Test
    func extractsPrecedingUserPromptAboveSentAttachment() {
        let rowsAbove = [
            "────────────────────────────────────────",
            "> 这个里面没有唤起键盘呢",
        ]
        #expect(TerminalAttachmentChip.extractPrecedingPrompt(rowsAbove: rowsAbove) == "这个里面没有唤起键盘呢")
    }

    @MainActor
    @Test
    func stagedImageStoreMatchesByMimeAndReportedSize() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("staged-img-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let smallFile = dir.appendingPathComponent("small.png")
        let targetFile = dir.appendingPathComponent("target.png")
        try Data(repeating: 0x1, count: 32 * 1024).write(to: smallFile)
        try Data(repeating: 0x2, count: 774 * 1024 + 400).write(to: targetFile)

        let surfaceID = UUID()
        let store = TerminalStagedImageStore.shared
        defer { store.forgetSurface(surfaceID) }

        store.recordFileURL(smallFile, forSurface: surfaceID)
        store.recordFileURL(targetFile, forSurface: surfaceID)

        let chip = try #require(
            TerminalAttachmentChip.parse(rowText: "▸ 📎 1 media attached (file, 774 KB, image/png)  (ctrl+o to expand)")
        )
        let resolved = store.resolve(forSurface: surfaceID, chip: chip, livePasteboard: nil)
        #expect(resolved == [URL(fileURLWithPath: targetFile.standardizedFileURL.path(percentEncoded: false))])
    }

    @MainActor
    @Test
    func stagedStoreSupportsVideoAndNeverFallsBackToImageForVideoChip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("staged-video-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let imageFile = dir.appendingPathComponent("shot.jpg")
        let videoFile = dir.appendingPathComponent("recording.mp4")
        try Data(repeating: 0xA, count: 345_000).write(to: imageFile)
        try Data(repeating: 0xB, count: 1_190_799).write(to: videoFile)

        let surfaceID = UUID()
        let store = TerminalStagedImageStore.shared
        defer { store.forgetSurface(surfaceID) }

        store.recordFileURL(imageFile, forSurface: surfaceID)

        let videoChip = try #require(
            TerminalAttachmentChip.parse(rowText: "▸ 📎 1 media attached (file, 1.1 MB, video/mp4)  (ctrl+o to expand)")
        )
        // Before the video is recorded, must NOT fall back to the unrelated image.
        #expect(store.resolve(forSurface: surfaceID, chip: videoChip, livePasteboard: nil).isEmpty)

        store.recordFileURL(videoFile, forSurface: surfaceID)
        #expect(
            store.resolve(forSurface: surfaceID, chip: videoChip, livePasteboard: nil)
                == [URL(fileURLWithPath: videoFile.standardizedFileURL.path(percentEncoded: false))]
        )
    }

    @Test
    func sentImageResolverMatchesPromptTurnFromTranscript() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sent-img-test-\(UUID().uuidString)", isDirectory: true)
        let uploadedDir = dir.appendingPathComponent(".user_uploaded", isDirectory: true)
        let logsDir = dir.appendingPathComponent(".system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: uploadedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let img1 = uploadedDir.appendingPathComponent("uploaded_media_1.jpg")
        let img2 = uploadedDir.appendingPathComponent("uploaded_media_2.png")
        let vid1 = uploadedDir.appendingPathComponent("uploaded_media_3.mp4")
        try Data(repeating: 0xA, count: 66_124).write(to: img1)
        try Data(repeating: 0xB, count: 128_939).write(to: img2)
        try Data(repeating: 0xC, count: 1_190_799).write(to: vid1)

        let transcript = logsDir.appendingPathComponent("transcript.jsonl")
        let line1 = """
        {"step_index":1,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\\n这个里面没有唤起键盘呢\\n</USER_REQUEST>","media":[{"mime_type":"image/jpeg","uri":"\(img1.path)"}]}
        """
        let line2 = """
        {"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\\n这里为啥我看不到问题？\\n</USER_REQUEST>","media":[{"mime_type":"image/png","uri":"\(img2.path)"}]}
        """
        let line3 = """
        {"step_index":3,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\\n看看这个录屏\\n</USER_REQUEST>","media":[{"mime_type":"video/mp4","uri":"\(vid1.path)"}]}
        """
        try "\(line1)\n\(line2)\n\(line3)\n".write(to: transcript, atomically: true, encoding: .utf8)

        let imageChip = try #require(TerminalAttachmentChip.parse(rowText: "▸ 📎 1 image(s) (64 KB)  (ctrl+o to expand)"))
        let resolvedImage = TerminalAntigravityImageResolver.resolveSentImages(
            chip: imageChip,
            rowsAbove: ["> 这个里面没有唤起键盘呢"],
            transcriptPath: transcript.path,
            uploadedDirectory: uploadedDir.path
        )
        #expect(resolvedImage == [URL(fileURLWithPath: img1.standardizedFileURL.path(percentEncoded: false))])

        let videoChip = try #require(TerminalAttachmentChip.parse(rowText: "▸ 📎 1 video(s) (1.1 MB)  (ctrl+o to expand)"))
        let resolvedVideo = TerminalAntigravityImageResolver.resolveSentImages(
            chip: videoChip,
            rowsAbove: ["> 看看这个录屏"],
            transcriptPath: transcript.path,
            uploadedDirectory: uploadedDir.path
        )
        #expect(resolvedVideo == [URL(fileURLWithPath: vid1.standardizedFileURL.path(percentEncoded: false))])

        // Antigravity CLI also labels sent video attachments as `1 image(s)` in
        // its terminal UI (e.g. `▸ 📎 1 image(s) (1.1 MB)  (ctrl+o to expand)`).
        // Command+clicking that chip must still resolve the video by prompt text
        // or byte size so FilePreviewController routes it to system playback.
        let mislabeledVideoChip = try #require(
            TerminalAttachmentChip.parse(rowText: "▸ 📎 1 image(s) (1.1 MB)  (ctrl+o to expand)")
        )
        let resolvedByPrompt = TerminalAntigravityImageResolver.resolveSentImages(
            chip: mislabeledVideoChip,
            rowsAbove: ["> 看看这个录屏"],
            transcriptPath: transcript.path,
            uploadedDirectory: uploadedDir.path
        )
        #expect(resolvedByPrompt == [URL(fileURLWithPath: vid1.standardizedFileURL.path(percentEncoded: false))])

        let resolvedBySizeOnly = TerminalAntigravityImageResolver.resolveSentImages(
            chip: mislabeledVideoChip,
            rowsAbove: [],
            transcriptPath: transcript.path,
            uploadedDirectory: uploadedDir.path
        )
        #expect(resolvedBySizeOnly == [URL(fileURLWithPath: vid1.standardizedFileURL.path(percentEncoded: false))])
    }

    @Test
    func conversationParsersExtractVideoAttachmentsAcrossAgentsAndGenerateThumbnails() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("video-att-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let vidURL = dir.appendingPathComponent("recording.mp4")
        try Data(repeating: 0x22, count: 4096).write(to: vidURL)

        // 1. Antigravity USER_INPUT with video/mp4 media entry.
        let agyTranscript = dir.appendingPathComponent("agy.jsonl")
        let agyLine = """
        {"step_index":463,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\\n看看这个录屏\\n</USER_REQUEST>","media":[{"mime_type":"video/mp4","uri":"\(vidURL.path)"}]}
        """
        try "\(agyLine)\n".write(to: agyTranscript, atomically: true, encoding: .utf8)
        let agyMessages = TranscriptParser.agyConversation(path: agyTranscript.path)
        let agyAtt = try #require(agyMessages.first?.imageAttachments.first)
        #expect(agyAtt.isVideo)
        #expect(agyAtt.fileURL == vidURL.standardizedFileURL)

        // 2. Cursor prompt envelope with video file path.
        let cursorPrompt = "<image_files>\n1. \(vidURL.path)\n</image_files>\nCheck this video"
        let cursorAttachments = CursorPromptAttachmentParser.attachments(in: cursorPrompt)
        let cursorAtt = try #require(cursorAttachments.first)
        #expect(cursorAtt.isVideo)
        #expect(cursorAtt.fileURL == vidURL.standardizedFileURL)

        // 3. Gemini JSON chat with fileData video attachment.
        let geminiTranscript = dir.appendingPathComponent("gemini.json")
        let geminiJSON = """
        {"messages":[{"id":"m1","type":"user","content":[{"type":"text","text":"Review clip"},{"fileData":{"mimeType":"video/mp4","fileUri":"\(vidURL.path)"}}]}]}
        """
        try geminiJSON.write(to: geminiTranscript, atomically: true, encoding: .utf8)
        let geminiMessages = TranscriptParser.geminiConversation(path: geminiTranscript.path)
        let geminiAtt = try #require(geminiMessages.first?.imageAttachments.first)
        #expect(geminiAtt.isVideo)
        #expect(geminiAtt.fileURL == vidURL.standardizedFileURL)

        // 4. Materializer produces a PNG thumbnail for Winc while keeping original `.mp4` for previewURL.
        let cacheRoot = dir.appendingPathComponent("thumb-cache", isDirectory: true)
        let materializer = AgentPromptImageMaterializer(rootURL: cacheRoot)
        let thumbURL = try #require(
            await materializer.thumbnailFileURL(for: agyAtt, displayName: "recording.mp4")
        )
        #expect(thumbURL.pathExtension.lowercased() == "png")
        #expect(FilePreviewKind.detect(for: thumbURL) == .image)

        let playbackURL = try #require(
            await materializer.previewURL(for: agyAtt, displayName: "recording.mp4")
        )
        #expect(playbackURL == vidURL.standardizedFileURL)
        #expect(FilePreviewKind.isVideoURL(playbackURL))
        #expect(FilePreviewKind.detect(for: playbackURL) == nil)
    }

    @Test
    func filePreviewKindRejectsVideosAndCorruptImagesWhileAcceptingValidPNG() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("preview-kind-media-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Video and audio must never sniff as code/text even without NUL bytes.
        let fakeTextMP4 = dir.appendingPathComponent("clip.mp4")
        try "ftypisom".write(to: fakeTextMP4, atomically: true, encoding: .utf8)
        #expect(FilePreviewKind.detect(for: fakeTextMP4) == nil)

        let fakeTextMP3 = dir.appendingPathComponent("voice.mp3")
        try "ID3test".write(to: fakeTextMP3, atomically: true, encoding: .utf8)
        #expect(FilePreviewKind.detect(for: fakeTextMP3) == nil)

        // Empty, plain-text, and truncated files with image extensions must not open as `.image`.
        let emptyPNG = dir.appendingPathComponent("empty.png")
        try Data().write(to: emptyPNG)
        #expect(FilePreviewKind.detect(for: emptyPNG) == nil)

        let fakePNG = dir.appendingPathComponent("not-an-image.png")
        try "<html>error</html>".write(to: fakePNG, atomically: true, encoding: .utf8)
        #expect(FilePreviewKind.detect(for: fakePNG) == nil)

        let truncatedPNG = dir.appendingPathComponent("truncated.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00]).write(to: truncatedPNG)
        #expect(FilePreviewKind.detect(for: truncatedPNG) == nil)

        // A valid 1x1 PNG must still detect as `.image`.
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let pngData = try #require(rep.representation(using: .png, properties: [:]))
        let validPNG = dir.appendingPathComponent("valid.png")
        try pngData.write(to: validPNG)
        #expect(FilePreviewKind.detect(for: validPNG) == .image)
    }

    @Test
    func attachmentLinkModifierRequiresCommandOnly() {
        #expect(!Ghostty.SurfaceView.isAttachmentLinkModifierActive([]))
        #expect(Ghostty.SurfaceView.isAttachmentLinkModifierActive(.command))
        #expect(Ghostty.SurfaceView.isAttachmentLinkModifierActive([.command, .capsLock]))
        #expect(!Ghostty.SurfaceView.isAttachmentLinkModifierActive(.shift))
        #expect(!Ghostty.SurfaceView.isAttachmentLinkModifierActive(.control))
        #expect(!Ghostty.SurfaceView.isAttachmentLinkModifierActive(.option))
        #expect(!Ghostty.SurfaceView.isAttachmentLinkModifierActive([.command, .shift]))
        #expect(!Ghostty.SurfaceView.isAttachmentLinkModifierActive([.command, .option]))
        #expect(!Ghostty.SurfaceView.isAttachmentLinkModifierActive([.command, .control]))
    }
}
