import AppKit
import Foundation
import Testing
@testable import Adeck

@Suite
@MainActor
struct QPPasterTests {
    @Test
    func imageCopyRestoresNativeRepresentationsInsteadOfFilename() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("clipboard-image.png")
        let png = try imagePNG()
        try png.write(to: url)
        let pasteboard = NSPasteboard(name: .init("QPPasterTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        QPPaster.copyText("previous contents", to: pasteboard)

        #expect(QPPaster.copyImage(at: url, to: pasteboard))
        #expect(pasteboard.pasteboardItems?.count == 1)
        #expect(pasteboard.data(forType: .png) == png)
        #expect(pasteboard.string(forType: .string) == nil)
        #expect(pasteboard.canReadObject(forClasses: [NSImage.self], options: nil))
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            let data = try #require(pasteboard.data(forType: type))
            let image = try #require(NSBitmapImageRep(data: data))
            #expect(image.pixelsWide == 2)
            #expect(image.pixelsHigh == 1)
            let red = try #require(image.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB))
            let blue = try #require(image.colorAt(x: 1, y: 0)?.usingColorSpace(.deviceRGB))
            #expect(red.redComponent > 0.99)
            #expect(blue.blueComponent > 0.99)
        }
    }

    @Test(arguments: [false, true])
    func missingOrCorruptImagesKeepExistingClipboard(corrupt: Bool) throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("clipboard-image.png")
        if corrupt {
            try Data("not an image".utf8).write(to: url)
        }
        let pasteboard = NSPasteboard(name: .init("QPPasterTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        QPPaster.copyText("previous contents", to: pasteboard)
        let changeCount = pasteboard.changeCount

        #expect(!QPPaster.copyImage(at: url, to: pasteboard))
        #expect(pasteboard.changeCount == changeCount)
        #expect(pasteboard.string(forType: .string) == "previous contents")
    }

    @Test
    func filenameShapedTextIsStillCopiedAsText() {
        let pasteboard = NSPasteboard(name: .init("QPPasterTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let text = "581f8d4768a29e25.png"

        QPPaster.copyText(text, to: pasteboard)

        #expect(pasteboard.string(forType: .string) == text)
        #expect(pasteboard.data(forType: .png) == nil)
        #expect(pasteboard.data(forType: .tiff) == nil)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("QPPasterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func imagePNG() throws -> Data {
        let image = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 1,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        image.setColor(NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1), atX: 0, y: 0)
        image.setColor(NSColor(deviceRed: 0, green: 0, blue: 1, alpha: 1), atX: 1, y: 0)
        return try #require(image.representation(using: .png, properties: [:]))
    }
}
