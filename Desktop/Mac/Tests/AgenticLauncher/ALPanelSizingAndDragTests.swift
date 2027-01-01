import AppKit
import Testing
@testable import Adeck

@Suite
struct ALPanelSizingAndDragTests {
    @Test
    func defaultMinimumAndMaximumPreserveExactAspectRatio() {
        #expect(ALPanelSizingPolicy.defaultSize == NSSize(width: 750, height: 475))
        #expect(ALPanelSizingPolicy.minimumSize == NSSize(width: 600, height: 380))
        #expect(ALPanelSizingPolicy.maximumSize == NSSize(width: 1050, height: 665))

        let defaultRatio = ALPanelSizingPolicy.defaultSize.width / ALPanelSizingPolicy.defaultSize.height
        let minRatio = ALPanelSizingPolicy.minimumSize.width / ALPanelSizingPolicy.minimumSize.height
        let maxRatio = ALPanelSizingPolicy.maximumSize.width / ALPanelSizingPolicy.maximumSize.height
        #expect(abs(minRatio - defaultRatio) < 0.001)
        #expect(abs(maxRatio - defaultRatio) < 0.001)
    }

    @Test
    func maximumSizeAdaptsToDisplayBounds() {
        let studioDisplay = NSRect(x: 0, y: 0, width: 2560, height: 1370)
        #expect(ALPanelSizingPolicy.maximumSize(for: studioDisplay) == NSSize(width: 1050, height: 665))

        let macbook14 = NSRect(x: 0, y: 0, width: 1512, height: 900)
        #expect(ALPanelSizingPolicy.maximumSize(for: macbook14) == NSSize(width: 1050, height: 665))

        let compactDisplay = NSRect(x: 0, y: 0, width: 1280, height: 730)
        let compactMax = ALPanelSizingPolicy.maximumSize(for: compactDisplay)
        #expect(compactMax.width <= compactDisplay.width * ALPanelSizingPolicy.maxScreenWidthFraction + 1)
        #expect(compactMax.height <= compactDisplay.height * ALPanelSizingPolicy.maxScreenHeightFraction + 1)
        #expect(compactMax.width > ALPanelSizingPolicy.defaultSize.width)
        #expect(abs((compactMax.width / compactMax.height) - ALPanelSizingPolicy.aspectRatio) < 0.01)
    }

    @Test
    func proportionalResizeLocksAspectRatioAndClampsBounds() {
        let display = NSRect(x: 0, y: 0, width: 2560, height: 1370)
        let current = ALPanelSizingPolicy.defaultSize

        let wider = ALPanelSizingPolicy.proportionalResize(
            from: current,
            to: NSSize(width: 900, height: 475),
            visibleFrame: display
        )
        #expect(wider == NSSize(width: 900, height: 570))

        let taller = ALPanelSizingPolicy.proportionalResize(
            from: current,
            to: NSSize(width: 750, height: 570),
            visibleFrame: display
        )
        #expect(taller == NSSize(width: 900, height: 570))

        let oversized = ALPanelSizingPolicy.proportionalResize(
            from: current,
            to: NSSize(width: 1600, height: 1000),
            visibleFrame: display
        )
        #expect(oversized == ALPanelSizingPolicy.maximumSize)

        let undersized = ALPanelSizingPolicy.proportionalResize(
            from: current,
            to: NSSize(width: 400, height: 220),
            visibleFrame: display
        )
        #expect(undersized == ALPanelSizingPolicy.minimumSize)
    }

    @Test
    func normalizedSizePreservesDefaultAndClampsLegacyNonProportionalFrames() {
        let display = NSRect(x: 0, y: 0, width: 2560, height: 1370)
        #expect(ALPanelSizingPolicy.normalizedSize(for: NSSize(width: 750, height: 475), visibleFrame: display) == NSSize(width: 750, height: 475))

        let normalized = ALPanelSizingPolicy.normalizedSize(
            for: NSSize(width: 1200, height: 400),
            visibleFrame: display
        )
        #expect(abs((normalized.width / normalized.height) - ALPanelSizingPolicy.aspectRatio) < 0.01)
        #expect(normalized.width >= ALPanelSizingPolicy.minimumSize.width)
        #expect(normalized.width <= ALPanelSizingPolicy.maximumSize.width)
    }

    @Test
    func steppedFrameGrowsShrinksResetsAndStaysInsideScreen() {
        let display = NSRect(x: 0, y: 0, width: 1512, height: 900)
        let initial = NSRect(x: 381, y: 212, width: 750, height: 475)

        let grown = ALPanelSizingPolicy.steppedFrame(from: initial, direction: 1, visibleFrame: display)
        #expect(grown.size == ALPanelSizingPolicy.size(forScale: 1.10))
        #expect(abs(grown.midX - initial.midX) <= 1)
        #expect(abs(grown.midY - initial.midY) <= 1)

        let reset = ALPanelSizingPolicy.steppedFrame(from: grown, direction: 0, visibleFrame: display)
        #expect(reset.size == ALPanelSizingPolicy.defaultSize)

        let shrunk = ALPanelSizingPolicy.steppedFrame(from: initial, direction: -1, visibleFrame: display)
        #expect(shrunk.size == ALPanelSizingPolicy.size(forScale: 0.90))

        let nearEdge = NSRect(x: 750, y: 420, width: 750, height: 475)
        let clampedGrow = ALPanelSizingPolicy.steppedFrame(from: nearEdge, direction: 1, visibleFrame: display)
        #expect(clampedGrow.maxX <= display.maxX)
        #expect(clampedGrow.maxY <= display.maxY)
        #expect(clampedGrow.minX >= display.minX)
        #expect(clampedGrow.minY >= display.minY)
    }

    @Test
    func searchDragHitPolicySeparatesEmptyTrailingAreaFromTypedText() {
        #expect(ALSearchDragHitPolicy.isEmptyDragRegion(localPointX: 20, text: "", usedTextMaxX: 0))
        #expect(ALSearchDragHitPolicy.isEmptyDragRegion(localPointX: 500, text: "", usedTextMaxX: 0))
        #expect(!ALSearchDragHitPolicy.isEmptyDragRegion(localPointX: 40, text: "git status", usedTextMaxX: 80))
        #expect(!ALSearchDragHitPolicy.isEmptyDragRegion(localPointX: 90, text: "git status", usedTextMaxX: 80))
        #expect(ALSearchDragHitPolicy.isEmptyDragRegion(localPointX: 95, text: "git status", usedTextMaxX: 80))
        #expect(!ALSearchDragHitPolicy.isEmptyDragRegion(localPointX: 300, text: "git status", usedTextMaxX: 80, hasShiftModifier: true))
        #expect(!ALSearchDragHitPolicy.isEmptyDragRegion(localPointX: 300, text: "git status", usedTextMaxX: 80, clickCount: 2))

        #expect(!ALSearchDragHitPolicy.exceedsDragThreshold(from: NSPoint(x: 10, y: 10), to: NSPoint(x: 11, y: 11)))
        #expect(ALSearchDragHitPolicy.exceedsDragThreshold(from: NSPoint(x: 10, y: 10), to: NSPoint(x: 13, y: 10)))
    }

    @Test
    @MainActor
    func panelConfiguresBorderlessProportionalBoundsAndDedicatedSearchFieldEditor() {
        let panel = ALPanel(contentRect: NSRect(origin: .zero, size: ALPanelSizingPolicy.defaultSize))
        #expect(panel.styleMask.contains(.borderless))
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.styleMask.contains(.resizable))
        #expect(!panel.styleMask.contains(.fullSizeContentView))
        #expect(panel.minSize == ALPanelSizingPolicy.minimumSize)
        #expect(panel.maxSize == ALPanelSizingPolicy.maximumSize)
        #expect(panel.aspectRatio == ALPanelSizingPolicy.defaultSize)

        let searchField = ALSearchNSTextField(frame: NSRect(x: 0, y: 0, width: 400, height: 24))
        #expect(searchField.usesSingleLineMode)
        #expect(searchField.maximumNumberOfLines == 1)
        #expect(searchField.lineBreakMode == .byTruncatingTail)
        #expect(searchField.clipsToBounds)
        #expect(searchField.cell?.wraps == false)
        #expect(searchField.cell?.truncatesLastVisibleLine == true)

        let editor = panel.fieldEditor(true, for: searchField) as? ALSearchFieldEditor
        #expect(editor != nil)
        #expect(editor?.isRichText == false)
        #expect(editor?.textContainer?.maximumNumberOfLines == 1)
        #expect(editor?.textContainer?.lineBreakMode == .byTruncatingTail)

        let chatField = ALChatNSTextField(frame: NSRect(x: 0, y: 0, width: 400, height: 24))
        let chatEditor = panel.fieldEditor(true, for: chatField) as? ALChatFieldEditor
        #expect(chatEditor != nil)
        #expect(chatEditor?.isRichText == false)
    }

    @Test
    @MainActor
    func searchAndChatFieldEditorsPasteFilesAndImagesAsAbsolutePaths() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-al-paste-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let plainFile = tempDir.appendingPathComponent("report.md")
        try "report".write(to: plainFile, atomically: true, encoding: .utf8)
        let spacedFile = tempDir.appendingPathComponent("my photo.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: spacedFile)

        // 1. Pasting a single file into a non-empty search bar inserts a leading space + absolute path.
        let filePB = NSPasteboard.withUniqueName()
        filePB.clearContents()
        filePB.writeObjects([plainFile as NSURL])

        let searchEditor = ALSearchFieldEditor(frame: NSRect(x: 0, y: 0, width: 400, height: 24))
        searchEditor.string = "inspect"
        searchEditor.setSelectedRange(NSRange(location: 7, length: 0))
        #expect(searchEditor.handleSingleLinePaste(from: filePB))
        #expect(searchEditor.string == "inspect \(plainFile.standardizedFileURL.path)")

        // 2. Paths with spaces are quoted cleanly; multiple files join with a space.
        let multiPB = NSPasteboard.withUniqueName()
        multiPB.clearContents()
        multiPB.writeObjects([plainFile as NSURL, spacedFile as NSURL])
        let chatEditor = ALChatFieldEditor(frame: NSRect(x: 0, y: 0, width: 400, height: 48))
        #expect(chatEditor.handleAttachmentPaste(from: multiPB))
        #expect(
            chatEditor.string
                == "\(plainFile.standardizedFileURL.path) \"\(spacedFile.standardizedFileURL.path)\""
        )

        // 3. Raw PNG clipboard image materializes to disk and pastes its absolute path.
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
        let imagePB = NSPasteboard.withUniqueName()
        imagePB.clearContents()
        imagePB.setData(pngData, forType: .png)

        let pastedImagePath = try #require(ALPastePathResolver.pastedAttachmentText(from: imagePB))
        #expect(pastedImagePath.hasPrefix("/"))
        #expect(pastedImagePath.hasSuffix(".png"))
        #expect(FileManager.default.fileExists(atPath: pastedImagePath))
        try? FileManager.default.removeItem(atPath: pastedImagePath)
    }
}
