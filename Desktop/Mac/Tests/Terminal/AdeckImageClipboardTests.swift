import AppKit
import Foundation
import Testing
@testable import Adeck

@Suite("Adeck Image Clipboard & Whole-Message Copy")
struct AdeckImageClipboardTests {
    private static func makePNGData(width: Int = 16, height: Int = 12, color: NSColor = .systemRed) throws -> Data {
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    private static func makeJPEGData(width: Int = 16, height: Int = 12, color: NSColor = .systemBlue) throws -> Data {
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try #require(rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]))
    }

    private static func isValidPNGSignature(_ data: Data) -> Bool {
        data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    }

    private static func makeIsolatedPasteboard() -> NSPasteboard {
        NSPasteboard(name: .init("dev.adeck.tests.\(UUID().uuidString)"))
    }

    @Test("single image copy writes valid PNG and TIFF for PNG, JPEG, SVG, and NSImage")
    @MainActor
    func singleImageCopyFormats() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-img-clip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. JPEG file -> converted to valid PNG + TIFF (not raw JPEG bytes under .png!)
        let jpgURL = tempDir.appendingPathComponent("photo.jpg")
        try Self.makeJPEGData().write(to: jpgURL)
        let pb1 = Self.makeIsolatedPasteboard()
        #expect(AdeckImageClipboard.copyImage(at: jpgURL, to: pb1))
        let png1 = try #require(pb1.data(forType: .png))
        let tiff1 = try #require(pb1.data(forType: .tiff))
        #expect(Self.isValidPNGSignature(png1))
        #expect(!tiff1.isEmpty)
        #expect(pb1.string(forType: .string) == nil)

        // 2. SVG bytes -> rasterized to crisp 2x PNG + TIFF
        let svgString = """
        <svg xmlns="http://www.w3.org/2000/svg" width="40" height="30">
          <rect width="40" height="30" fill="#47B8DB"/>
        </svg>
        """
        let pb2 = Self.makeIsolatedPasteboard()
        #expect(AdeckImageClipboard.copyImage(data: Data(svgString.utf8), displayName: "icon.svg", to: pb2))
        let png2 = try #require(pb2.data(forType: .png))
        let tiff2 = try #require(pb2.data(forType: .tiff))
        #expect(Self.isValidPNGSignature(png2))
        #expect(!tiff2.isEmpty)
        let decodedSVG = try #require(NSBitmapImageRep(data: png2))
        #expect(decodedSVG.pixelsWide == 80)
        #expect(decodedSVG.pixelsHigh == 60)

        // 3. Direct NSImage copy
        let rawPNG = try Self.makePNGData(width: 24, height: 18)
        let nsImage = try #require(NSImage(data: rawPNG))
        let pb3 = Self.makeIsolatedPasteboard()
        #expect(AdeckImageClipboard.copyImage(nsImage, to: pb3))
        #expect(Self.isValidPNGSignature(try #require(pb3.data(forType: .png))))
        #expect(pb3.data(forType: .tiff) != nil)
    }

    @Test("copyAttachment copies embedded base64 images without requiring a file URL")
    func copyEmbeddedAttachment() async throws {
        let pngData = try Self.makePNGData(width: 20, height: 14, color: .systemGreen)
        let digest = AgentPromptEmbeddedImageValidator.digest(pngData)
        let attachment = ConversationImageAttachment(
            ordinal: 1,
            source: .embedded(data: pngData, mediaType: "image/png", digest: digest)
        )

        let pb = Self.makeIsolatedPasteboard()
        let copied = await AdeckImageClipboard.copyAttachment(attachment, to: pb)
        #expect(copied)
        let pastedPNG = try #require(pb.data(forType: .png))
        #expect(Self.isValidPNGSignature(pastedPNG))
        #expect(pb.data(forType: .tiff) != nil)
    }

    @Test("whole-message copy writes Adeck bundle, flat RTFD, HTML, and clean plain text together")
    func wholeMessageCopyAndComposerRoundTrip() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-bundle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("first.png")
        let png1 = try Self.makePNGData(width: 18, height: 12, color: .systemRed)
        try png1.write(to: fileURL)

        let png2 = try Self.makePNGData(width: 22, height: 14, color: .systemOrange)
        let digest2 = AgentPromptEmbeddedImageValidator.digest(png2)

        let rawText = """
        Check <table & layout> here

        Attached image: \(fileURL.path(percentEncoded: false))
        """
        let attachments = [
            ConversationImageAttachment(ordinal: 1, source: .file(fileURL)),
            ConversationImageAttachment(
                ordinal: 2,
                source: .embedded(data: png2, mediaType: "image/png", digest: digest2)
            ),
        ]

        let pb = Self.makeIsolatedPasteboard()
        let outcome = await AdeckImageClipboard.copyPromptMessage(
            text: rawText,
            attachments: attachments,
            to: pb
        )
        #expect(outcome == .promptAndImages(imageCount: 2))

        // 1. Clean plain text (stripped of raw Attached image line)
        #expect(pb.string(forType: .string) == "Check <table & layout> here")

        // 2. HTML with escaped text + 2 inline PNG data URIs
        let html = try #require(pb.string(forType: .html))
        #expect(html.contains("Check &lt;table &amp; layout&gt; here"))
        #expect(html.components(separatedBy: "data:image/png;base64,").count == 3)

        // 3. Flat RTFD round-trip preserves text + 2 embedded PNG attachments
        let rtfd = try #require(pb.data(forType: .rtfd))
        let attributed = try #require(NSAttributedString(rtfd: rtfd, documentAttributes: nil))
        #expect(attributed.string.contains("Check <table & layout> here"))
        var rtfdAttachmentCount = 0
        var rtfdFilenames: [String] = []
        attributed.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: attributed.length),
            options: []
        ) { value, _, _ in
            if let att = value as? NSTextAttachment,
               let data = att.fileWrapper?.regularFileContents,
               Self.isValidPNGSignature(data) {
                rtfdAttachmentCount += 1
                if let name = att.fileWrapper?.preferredFilename {
                    rtfdFilenames.append(name)
                }
            }
        }
        #expect(rtfdAttachmentCount == 2)
        #expect(Set(rtfdFilenames).count == 2)

        // 4. Composer preferredPastePayload decodes Adeck prompt bundle with both existing URLs
        let payload = AgentComposerAttachmentStore.preferredPastePayload(from: pb)
        if case .promptBundle(let text, let urls, let pngs) = payload {
            #expect(text == "Check <table & layout> here")
            #expect(urls.count == 2)
            #expect(urls[0].standardizedFileURL == fileURL.standardizedFileURL)
            #expect(FileManager.default.fileExists(atPath: urls[1].path(percentEncoded: false)))
            #expect(pngs.isEmpty)
        } else {
            Issue.record("Expected .promptBundle payload from whole-message clipboard copy")
        }

        // 5. QuickPalette paste resolver combines clean text and attachment paths
        let alText = try #require(ALPastePathResolver.pastedAttachmentText(from: pb))
        #expect(alText.hasPrefix("Check <table & layout> here "))
        #expect(alText.contains("first.png"))
    }

    @Test("single image prompt with no text copies directly as a pure image")
    func singleImageWithoutTextCopiesPureImage() async throws {
        let pngData = try Self.makePNGData(width: 12, height: 12)
        let digest = AgentPromptEmbeddedImageValidator.digest(pngData)
        let attachment = ConversationImageAttachment(
            ordinal: 1,
            source: .embedded(data: pngData, mediaType: "image/png", digest: digest)
        )

        let pb = Self.makeIsolatedPasteboard()
        let outcome = await AdeckImageClipboard.copyPromptMessage(
            text: "",
            attachments: [attachment],
            to: pb
        )
        #expect(outcome == .singleImage)
        #expect(Self.isValidPNGSignature(try #require(pb.data(forType: .png))))
        #expect(pb.data(forType: .tiff) != nil)
        #expect(pb.string(forType: .string) == nil)
    }

    @Test("composer paste extracts text and images from external RTFD while ignoring spreadsheet tabularText")
    func externalRTFDAndSpreadsheetHandling() throws {
        let png = try Self.makePNGData(width: 10, height: 10)
        let rtfd = try #require(
            AdeckImageClipboard.buildRTFD(
                text: "Notes summary",
                images: [.init(filename: "1-note.png", pngData: png, fileURL: nil)]
            )
        )

        // External rich-text app (e.g. Apple Notes / TextEdit)
        let notesPB = Self.makeIsolatedPasteboard()
        let notesItem = NSPasteboardItem()
        notesItem.setData(rtfd, forType: .rtfd)
        notesItem.setString("Notes summary", forType: .string)
        notesPB.clearContents()
        notesPB.writeObjects([notesItem])

        let notesPayload = AgentComposerAttachmentStore.preferredPastePayload(from: notesPB)
        if case .promptBundle(let text, let urls, let pngs) = notesPayload {
            #expect(text == "Notes summary")
            #expect(urls.isEmpty)
            #expect(pngs.count == 1)
            #expect(Self.isValidPNGSignature(pngs[0]))
        } else {
            Issue.record("Expected .promptBundle extracted from external RTFD with image attachment")
        }

        // Spreadsheet copy carrying tabularText must stay plain text
        let sheetPB = Self.makeIsolatedPasteboard()
        let sheetItem = NSPasteboardItem()
        sheetItem.setData(rtfd, forType: .rtfd)
        sheetItem.setString("A\tB\n1\t2", forType: .tabularText)
        sheetItem.setString("A\tB\n1\t2", forType: .string)
        sheetPB.clearContents()
        sheetPB.writeObjects([sheetItem])

        if case .plainText = AgentComposerAttachmentStore.preferredPastePayload(from: sheetPB) {
            // Expected
        } else {
            Issue.record("Spreadsheet paste with tabularText must fall back to plainText")
        }
    }

    @Test("WincEditorController copies file-backed images, in-memory git blobs, and SVG previews")
    @MainActor
    func wincEditorControllerPreviewImageCopy() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-winc-img-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. In-memory git blob (no contextAbsoluteFileURL)
        let blobController = WincEditorController(fontSize: 13, initialSize: CGSize(width: 400, height: 300))
        let blobPNG = try Self.makePNGData(width: 32, height: 24, color: .systemPurple)
        #expect(blobController.openImageDataWithFallback(blobPNG, displayName: "before.png"))
        #expect(blobController.canCopyPreviewImage)
        #expect(blobController.shouldCopyPreviewImageOnCommandC)

        let pb1 = Self.makeIsolatedPasteboard()
        #expect(blobController.copyPreviewImage(to: pb1))
        #expect(Self.isValidPNGSignature(try #require(pb1.data(forType: .png))))
        #expect(pb1.data(forType: .tiff) != nil)

        // 2. SVG preview mode supports Copy Image; SVG source mode does not hijack Copy
        let svgURL = tempDir.appendingPathComponent("diagram.svg")
        let svgMarkup = """
        <svg xmlns="http://www.w3.org/2000/svg" width="50" height="25">
          <rect width="50" height="25" fill="#2485A8"/>
        </svg>
        """
        try svgMarkup.write(to: svgURL, atomically: true, encoding: .utf8)

        let svgController = WincEditorController(fontSize: 13, initialSize: CGSize(width: 400, height: 300))
        #expect(svgController.openFile(path: svgURL.path(percentEncoded: false), initialMode: .preview))
        #expect(svgController.canCopyPreviewImage)
        let pb2 = Self.makeIsolatedPasteboard()
        #expect(svgController.copyPreviewImage(to: pb2))
        #expect(Self.isValidPNGSignature(try #require(pb2.data(forType: .png))))

        svgController.setPreviewMode(.source)
        #expect(!svgController.canCopyPreviewImage)
    }

    @Test("conversation context menu exposes Copy Image and Copy Prompt & Images for prompt attachments")
    @MainActor
    func conversationContextMenuIncludesImageAndWholeCopyActions() throws {
        let png = try Self.makePNGData()
        let digest = AgentPromptEmbeddedImageValidator.digest(png)
        let embedded = ConversationImageAttachment(
            ordinal: 1,
            source: .embedded(data: png, mediaType: "image/png", digest: digest)
        )
        let message = ConversationMessage(
            id: UUID(),
            isUser: true,
            text: "Inspect this screenshot",
            timestamp: Date(),
            imageAttachments: [embedded]
        )
        let turn = AgentConversationTurn(
            id: "turn-1",
            turnID: "turn-1",
            prompt: message,
            responses: [],
            tools: [],
            diffs: [],
            startedAt: Date(),
            endedAt: nil
        )

        var dispatchedActions: [WincConversationAction] = []

        let imageMenu = AgentSessionConversationBuilder.buildContextMenu(
            target: .image(turnID: "turn-1", attachmentID: embedded.id),
            selectedText: nil,
            turns: [turn],
            expansionState: AgentPreviewExpansionState(),
            workingDirectory: nil,
            onSelectAll: {},
            onAction: { dispatchedActions.append($0) }
        )
        let imageTitles = imageMenu.items.map { $0.title }
        #expect(imageTitles.contains(String(localized: "Copy Image")))
        #expect(imageTitles.contains(String(localized: "Copy Prompt & Images")))

        let copyImageItem = try #require(imageMenu.items.first(where: { $0.title == String(localized: "Copy Image") }))
        if let action = copyImageItem.action {
            _ = (copyImageItem.target as AnyObject?)?.perform(action, with: copyImageItem)
        }
        #expect(dispatchedActions.contains(.copyImage(turnID: "turn-1", attachmentID: embedded.id)))

        let promptMenu = AgentSessionConversationBuilder.buildContextMenu(
            target: .prompt(turnID: "turn-1"),
            selectedText: nil,
            turns: [turn],
            expansionState: AgentPreviewExpansionState(),
            workingDirectory: nil,
            onSelectAll: {},
            onAction: { dispatchedActions.append($0) }
        )
        let promptTitles = promptMenu.items.map { $0.title }
        #expect(promptTitles.contains(String(localized: "Copy Prompt & Images")))
        #expect(promptTitles.contains(String(localized: "Copy Prompt Text Only")))
    }
}
