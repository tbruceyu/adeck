import AppKit
import Foundation
import Testing

@testable import Adeck

@Suite
struct ALClipboardInformationTests {
    @Test
    func metadataDecodesClipboardJSON() throws {
        let data = Data(
            """
            {"source_app":"com.apple.TextEdit","last_copied_at":1795089600,"copy_count":3}
            """.utf8)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let metadata = ALClipboardMetadata(json: json)

        #expect(metadata.sourceApp == "com.apple.TextEdit")
        #expect(metadata.lastCopiedAt == Date(timeIntervalSince1970: 1_795_089_600))
        #expect(metadata.copyCount == 3)
    }

    @Test
    func unavailableMetadataDoesNotInventValues() {
        let records: [[String: Any]] = [
            [:], ["source_app": NSNull()],
            ["source_app": "", "last_copied_at": 0, "copy_count": 0],
        ]
        for json in records {
            let metadata = ALClipboardMetadata(json: json)
            #expect(metadata.sourceApp == nil)
            #expect(metadata.lastCopiedAt == nil)
            #expect(metadata.copyCount == nil)
        }
    }

    @Test
    func textCountsUseCompletePayloadAndUnicodeCharacters() {
        let text = String(repeating: "Hello world\n", count: 20) + "👨‍👩‍👧‍👦"
        let info = ALClipboardContentInfo.load(type: .text, payload: text, imageDirectory: nil)

        #expect(info.characterCount == text.count)
        #expect(info.characterCount == 241)
        #expect(info.wordCount == 40)
        #expect(info.byteCount == nil)
        #expect(info.fileURL == nil)
    }

    @Test
    func textPreviewKeepsShortAndEmptyPayloads() {
        #expect(ALClipboardContentInfo.previewText("").isEmpty)
        #expect(ALClipboardContentInfo.previewText("Short preview\nSecond line") == "Short preview\nSecond line")
    }

    @Test
    func textPreviewCapsDisplayWithoutChangingFullContentStatistics() {
        let payload = String(repeating: "Hello ", count: 3_000)
        let preview = ALClipboardContentInfo.previewText(payload)
        #expect(preview.count == 10_000)
        #expect(preview == String(payload.prefix(10_000)))
        #expect(payload.count == 18_000)
        let info = ALClipboardContentInfo.load(type: .text, payload: payload, imageDirectory: nil)
        #expect(info.characterCount == 18_000)
        #expect(info.wordCount == 3_000)
    }

    @Test
    func textPreviewPreservesUnicodeCharactersAtTheLimit() {
        let payload = String(repeating: "a", count: 9_999) + "👨‍👩‍👧‍👦" + "tail"
        let preview = ALClipboardContentInfo.previewText(payload)
        #expect(preview.count == 10_000)
        #expect(preview.last == "👨‍👩‍👧‍👦")
        #expect(ALClipboardContentInfo.previewText(String(repeating: "a", count: 10_000)).count == 10_000)
    }

    @Test
    func emptyTextAndFilenameShapedTextRemainText() {
        let empty = ALClipboardContentInfo.load(type: .text, payload: "", imageDirectory: nil)
        #expect(empty.characterCount == 0)
        #expect(empty.wordCount == 0)
        let filename = ALClipboardContentInfo.load(type: .text, payload: "image.png", imageDirectory: "/tmp")
        #expect(filename.characterCount == 9)
        #expect(filename.fileURL == nil)
        #expect(filename.pixelWidth == nil)
    }

    @Test
    func chineseTextHasWordBoundaries() throws {
        let info = ALClipboardContentInfo.load(type: .text, payload: "剪贴板预览信息", imageDirectory: nil)
        #expect(info.characterCount == 7)
        #expect(try #require(info.wordCount) > 0)
    }

    @Test
    func storedImageReportsPixelsRatherThanDisplayPoints() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        image.size = NSSize(width: 2, height: 1)
        let png = try #require(image.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent("image.png"))

        let info = ALClipboardContentInfo.load(type: .image, payload: "image.png", imageDirectory: directory.path)
        #expect(info.pixelWidth == 4)
        #expect(info.pixelHeight == 2)
        #expect(info.byteCount == Int64(png.count))
        #expect(info.characterCount == nil)
    }

    @Test
    func fileSizeAndMissingImagesAreHandledWithoutFakeDimensions() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("sample.txt")
        try Data("hello".utf8).write(to: url)
        let file = ALClipboardContentInfo.load(type: .file, payload: url.path, imageDirectory: nil)
        #expect(file.byteCount == 5)
        #expect(file.pixelWidth == nil)
        let missing = ALClipboardContentInfo.load(type: .image, payload: "missing.png", imageDirectory: directory.path)
        #expect(missing.byteCount == nil)
        #expect(missing.pixelWidth == nil)
        let unavailable = ALClipboardContentInfo.load(type: .image, payload: "image.png", imageDirectory: nil)
        #expect(unavailable.fileURL == nil)
        let folder = ALClipboardContentInfo.load(type: .file, payload: directory.path, imageDirectory: nil)
        #expect(folder.byteCount == nil)
    }

    @Test
    func paginationSlicesExactAndOverflowPages() {
        let exact = ALClipboardHistoryPagination.slicePage([1, 2, 3], pageSize: 3)
        #expect(exact.rows == [1, 2, 3])
        #expect(!exact.hasMore)

        let overflow = ALClipboardHistoryPagination.slicePage([1, 2, 3, 4], pageSize: 3)
        #expect(overflow.rows == [1, 2, 3])
        #expect(overflow.hasMore)

        let partial = ALClipboardHistoryPagination.slicePage([1, 2], pageSize: 3)
        #expect(partial.rows == [1, 2])
        #expect(!partial.hasMore)
    }

    @Test
    func paginationAppendsUniqueItemsInOrder() {
        let existing = [
            clipboardItem(id: "clip:3"),
            clipboardItem(id: "clip:2"),
        ]
        let incoming = [
            clipboardItem(id: "clip:2"),
            clipboardItem(id: "clip:1"),
            clipboardItem(id: "clip:0"),
        ]
        let merged = ALClipboardHistoryPagination.appendUnique(existing, incoming: incoming)
        #expect(merged.map(\.id) == ["clip:3", "clip:2", "clip:1", "clip:0"])
    }

    @Test
    func paginationPrefetchTriggersNearEndOfLoadedItems() {
        let items = (0..<20).map { clipboardItem(id: "clip:\($0)") }

        #expect(!ALClipboardHistoryPagination.shouldLoadMore(
            currentItemID: "clip:9",
            items: items,
            hasMore: true,
            isLoading: false,
            threshold: 10
        ))
        #expect(ALClipboardHistoryPagination.shouldLoadMore(
            currentItemID: "clip:10",
            items: items,
            hasMore: true,
            isLoading: false,
            threshold: 10
        ))
        #expect(!ALClipboardHistoryPagination.shouldLoadMore(
            currentItemID: "clip:19",
            items: items,
            hasMore: false,
            isLoading: false,
            threshold: 10
        ))
        #expect(!ALClipboardHistoryPagination.shouldLoadMore(
            currentItemID: "clip:19",
            items: items,
            hasMore: true,
            isLoading: true,
            threshold: 10
        ))
    }

    private func clipboardItem(id: String) -> ALItem {
        ALItem(
            id: id,
            kind: .clipboard,
            title: id,
            subtitle: "Clipboard",
            systemImage: "doc.on.clipboard",
            accentColor: .orange,
            payload: id,
            clipboardContentType: .text
        )
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ALClipboardInformationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}
