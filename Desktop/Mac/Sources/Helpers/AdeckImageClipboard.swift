import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Structured payload written alongside native RTFD / HTML / plain-text
/// representations when copying a conversation prompt that includes images, so
/// pasting back into any Adeck composer restores both text and attachments
/// faithfully without creating duplicate `Attached image:` lines.
struct AdeckPromptClipboardBundle: Codable, Equatable, Sendable {
    let text: String
    let filePaths: [String]
}

/// Outcome returned by `AdeckImageClipboard.copyPromptMessage`.
enum AdeckPromptCopyOutcome: Equatable, Sendable {
    case nothing
    case plainText
    case singleImage
    case promptAndImages(imageCount: Int)
    case imagesOnly(imageCount: Int)
}

/// Single canonical clipboard engine for copying raster/vector images and mixed
/// text+image prompt messages across every macOS surface in Adeck.
///
/// Design invariants:
/// - Every single-image copy writes BOTH lossless `public.png` and `public.tiff`
///   onto one `NSPasteboardItem` so browsers, Electron/chat apps (Lark, WeChat,
///   Slack, Notion, Figma), native AppKit apps (Preview, Notes, Mail), and Adeck's
///   own composers all receive crisp full-alpha image data.
/// - Whole-message copy (text + images) writes four synchronized representations
///   onto one `NSPasteboardItem`:
///   1. `dev.adeck.prompt-bundle` — exact clean text + local image paths for Adeck
///      composers and QuickPalette.
///   2. `com.apple.flat-rtfd` — native macOS rich text with embedded PNG
///      `NSTextAttachment`s for Apple Notes, TextEdit, Mail, Pages, and WeChat.
///   3. `public.html` — UTF-8 HTML with escaped paragraphs and inline PNG data URIs
///      for Lark/Feishu, Notion, Google Docs, Chrome, Slack, and Electron editors.
///   4. `public.utf8-plain-text` — clean text fallback for terminals and plain inputs.
enum AdeckImageClipboard {
    static let promptBundlePasteboardType = NSPasteboard.PasteboardType("dev.adeck.prompt-bundle")

    /// Caps single-image re-encoding dimension so gigantic images stay bounded in memory.
    static let maxSingleImagePixelDimension = 8_192

    /// Caps embedded rich-message image dimension for RTFD/HTML clipboard payloads so
    /// multi-image copies stay fast and never exceed clipboard transfer budgets.
    static let maxRichEmbedPixelDimension = 2_048

    /// Maximum direct PNG passthrough size before re-encoding/downsizing for HTML/RTFD.
    private static let maxDirectRichPNGBytes = 4 * 1024 * 1024

    struct EncodedImagePayload: Sendable {
        let pngData: Data
        let tiffData: Data
    }

    struct PreparedRichImage: Sendable {
        let filename: String
        let pngData: Data
        let fileURL: URL?
    }

    // MARK: - Single Image Copy

    @MainActor
    @discardableResult
    static func copyImage(
        _ image: NSImage,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard let encoded = encodePNGAndTIFF(from: image) else { return false }
        return writeEncodedImage(encoded, to: pasteboard)
    }

    @MainActor
    @discardableResult
    static func copyImage(
        at url: URL,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard let encoded = encodePNGAndTIFF(from: url) else { return false }
        return writeEncodedImage(encoded, to: pasteboard)
    }

    @MainActor
    @discardableResult
    static func copyImage(
        data: Data,
        displayName: String? = nil,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard let encoded = encodePNGAndTIFF(from: data, displayName: displayName) else {
            return false
        }
        return writeEncodedImage(encoded, to: pasteboard)
    }

    @discardableResult
    static func copyAttachment(
        _ attachment: ConversationImageAttachment,
        to pasteboard: NSPasteboard = .general
    ) async -> Bool {
        guard !attachment.isVideo else { return false }
        let source = attachment.source
        let encoded = await Task.detached(priority: .userInitiated) { () -> EncodedImagePayload? in
            switch source {
            case .file(let url):
                return encodePNGAndTIFF(from: url)
            case .embedded(let data, _, _):
                return encodePNGAndTIFF(from: data, displayName: nil)
            }
        }.value
        guard let encoded else { return false }
        return await MainActor.run {
            writeEncodedImage(encoded, to: pasteboard)
        }
    }

    @MainActor
    @discardableResult
    static func writeEncodedImage(
        _ encoded: EncodedImagePayload,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        let item = NSPasteboardItem()
        guard item.setData(encoded.pngData, forType: .png),
              item.setData(encoded.tiffData, forType: .tiff) else {
            return false
        }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    // MARK: - Whole-Message Copy (Text + Images)

    @discardableResult
    static func copyPromptMessage(
        text rawText: String,
        attachments: [ConversationImageAttachment],
        to pasteboard: NSPasteboard = .general
    ) async -> AdeckPromptCopyOutcome {
        let cleanText = cleanedPromptText(rawText)
        let imageAttachments = attachments.filter { !$0.isVideo }

        // Plain-text-only prompt: keep exact lightweight string copy.
        if imageAttachments.isEmpty {
            let fallbackText = cleanText.isEmpty ? rawText : cleanText
            guard !fallbackText.isEmpty else { return .nothing }
            await MainActor.run {
                pasteboard.clearContents()
                pasteboard.setString(fallbackText, forType: .string)
            }
            return .plainText
        }

        // Resolve local file URLs (materializing embedded images into the bounded cache)
        // and prepare crisp PNG bytes off the main thread.
        var preparedImages: [PreparedRichImage] = []
        var bundleFilePaths: [String] = []
        var seenBundlePaths = Set<String>()

        for (index, att) in attachments.enumerated() {
            let fallbackName = att.fileURL?.lastPathComponent ?? "image-\(index + 1).png"
            let materializedURL: URL?
            switch att.source {
            case .file(let url):
                materializedURL = AgentComposerAttachmentStore.resolveExistingFileURL(url)
            case .embedded:
                materializedURL = await AgentPromptImageMaterializer.shared.previewURL(
                    for: att,
                    displayName: fallbackName
                )
            }

            if let url = materializedURL {
                let path = url.standardizedFileURL.path(percentEncoded: false)
                if seenBundlePaths.insert(path).inserted {
                    bundleFilePaths.append(path)
                }
            }

            guard !att.isVideo else { continue }
            let source = att.source
            let pngData = await Task.detached(priority: .userInitiated) { () -> Data? in
                switch source {
                case .file(let url):
                    return encodeRichEmbedPNG(from: url)
                case .embedded(let data, _, _):
                    return encodeRichEmbedPNG(from: data, displayName: fallbackName)
                }
            }.value

            if let pngData, !pngData.isEmpty {
                let uniqueName = uniquePNGFilename(baseName: fallbackName, index: preparedImages.count + 1)
                preparedImages.append(PreparedRichImage(
                    filename: uniqueName,
                    pngData: pngData,
                    fileURL: materializedURL
                ))
            }
        }

        // If every referenced file is missing on disk, still copy the prompt text cleanly.
        if preparedImages.isEmpty {
            let fallbackText = cleanText.isEmpty ? rawText : cleanText
            guard !fallbackText.isEmpty else { return .nothing }
            await MainActor.run {
                pasteboard.clearContents()
                pasteboard.setString(fallbackText, forType: .string)
            }
            return .plainText
        }

        // Single image with no accompanying text or extra attachments: write as a pure image
        // so pasting anywhere (Preview, chat apps, browsers, Adeck composer) treats it directly
        // as an image.
        if cleanText.isEmpty && preparedImages.count == 1 && bundleFilePaths.count <= 1 {
            let singleAtt = imageAttachments[0]
            let copied = await copyAttachment(singleAtt, to: pasteboard)
            return copied ? .singleImage : .nothing
        }

        // Multi-representation whole-message copy onto one pasteboard item.
        let bundle = AdeckPromptClipboardBundle(text: cleanText, filePaths: bundleFilePaths)
        let bundleData = try? JSONEncoder().encode(bundle)
        let htmlString = buildHTML(text: cleanText, images: preparedImages)
        let rtfdData = buildRTFD(text: cleanText, images: preparedImages)

        let wrote = await MainActor.run { () -> Bool in
            writePromptBundleItem(
                plainText: cleanText,
                bundleData: bundleData,
                rtfdData: rtfdData,
                htmlString: htmlString,
                to: pasteboard
            )
        }
        guard wrote else { return .nothing }
        return cleanText.isEmpty
            ? .imagesOnly(imageCount: preparedImages.count)
            : .promptAndImages(imageCount: preparedImages.count)
    }

    @MainActor
    @discardableResult
    static func writePromptBundleItem(
        plainText: String,
        bundleData: Data?,
        rtfdData: Data?,
        htmlString: String?,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        let item = NSPasteboardItem()
        var wroteAny = false

        if let bundleData, !bundleData.isEmpty {
            wroteAny = item.setData(bundleData, forType: promptBundlePasteboardType) || wroteAny
        }
        if let rtfdData, !rtfdData.isEmpty {
            wroteAny = item.setData(rtfdData, forType: .rtfd) || wroteAny
        }
        if let htmlString, !htmlString.isEmpty {
            wroteAny = item.setString(htmlString, forType: .html) || wroteAny
        }
        if !plainText.isEmpty {
            wroteAny = item.setString(plainText, forType: .string) || wroteAny
        }

        guard wroteAny else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    // MARK: - Paste Reading Helpers (Adeck Bundle & External RTFD)

    /// Reads an Adeck whole-message bundle (`dev.adeck.prompt-bundle`) if present on
    /// `pasteboard`, validating that referenced attachment files still exist on disk.
    nonisolated static func readPromptBundle(
        from pasteboard: NSPasteboard = .general
    ) -> (text: String, fileURLs: [URL])? {
        guard let data = pasteboard.data(forType: promptBundlePasteboardType),
              !data.isEmpty,
              let bundle = try? JSONDecoder().decode(AdeckPromptClipboardBundle.self, from: data) else {
            return nil
        }
        var urls: [URL] = []
        var seen = Set<String>()
        for path in bundle.filePaths where !path.isEmpty {
            let candidate = URL(fileURLWithPath: path)
            guard let resolved = AgentComposerAttachmentStore.resolveExistingFileURL(candidate) else {
                continue
            }
            let key = resolved.path(percentEncoded: false)
            if seen.insert(key).inserted {
                urls.append(resolved)
            }
        }
        guard !urls.isEmpty else { return nil }
        return (text: bundle.text, fileURLs: urls)
    }

    /// Extracts clean text and embedded image attachments from native macOS flat-RTFD
    /// clipboard content (e.g., copied from Apple Notes, TextEdit, Mail, or WeChat),
    /// returning `nil` when no embedded images are present or when spreadsheet
    /// `.tabularText` is present.
    nonisolated static func readRichTextWithImages(
        from pasteboard: NSPasteboard = .general
    ) -> (text: String, imagePNGs: [Data])? {
        guard pasteboard.availableType(from: [.tabularText]) == nil,
              let rtfdData = pasteboard.data(forType: .rtfd),
              !rtfdData.isEmpty,
              let attributed = NSAttributedString(rtfd: rtfdData, documentAttributes: nil) else {
            return nil
        }

        var imagePNGs: [Data] = []
        let fullRange = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttribute(.attachment, in: fullRange, options: []) { value, _, stop in
            guard let attachment = value as? NSTextAttachment else { return }
            if let wrapperData = attachment.fileWrapper?.regularFileContents, !wrapperData.isEmpty {
                let filename = attachment.fileWrapper?.preferredFilename
                if let png = encodeRichEmbedPNG(from: wrapperData, displayName: filename) {
                    imagePNGs.append(png)
                }
            } else if let contents = attachment.contents, !contents.isEmpty {
                if let png = encodeRichEmbedPNG(from: contents, displayName: nil) {
                    imagePNGs.append(png)
                }
            } else if let image = attachment.image,
                      let encoded = encodePNGAndTIFF(from: image) {
                imagePNGs.append(encoded.pngData)
            }
            if imagePNGs.count >= AgentComposerAttachmentStore.maxAttachments {
                stop.pointee = true
            }
        }

        guard !imagePNGs.isEmpty else { return nil }

        // Remove U+FFFC attachment placeholders while preserving user paragraphs cleanly.
        let cleaned = attributed.string
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return (text: cleaned, imagePNGs: imagePNGs)
    }

    // MARK: - Pure Encoding & Formatting Helpers

    nonisolated static func cleanedPromptText(_ rawText: String) -> String {
        AgentComposerPromptAttachmentExtractor
            .strippingAttachmentLines(from: rawText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func uniquePNGFilename(baseName: String, index: Int) -> String {
        let stem = ((baseName as NSString).deletingPathExtension)
            .components(separatedBy: CharacterSet(charactersIn: "/:\\\0\"'<>|?*"))
            .filter { !$0.isEmpty }
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let safeStem = stem.isEmpty ? "image" : String(stem.prefix(48))
        return "\(index)-\(safeStem).png"
    }

    nonisolated static func buildRTFD(
        text: String,
        images: [PreparedRichImage]
    ) -> Data? {
        guard !text.isEmpty || !images.isEmpty else { return nil }
        let mutable = NSMutableAttributedString()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13),
        ]

        if !text.isEmpty {
            mutable.append(NSAttributedString(string: text, attributes: attrs))
        }

        for image in images {
            if mutable.length > 0 {
                mutable.append(NSAttributedString(string: "\n", attributes: attrs))
            }
            let wrapper = FileWrapper(regularFileWithContents: image.pngData)
            wrapper.preferredFilename = image.filename
            let attachment = NSTextAttachment(fileWrapper: wrapper)
            mutable.append(NSAttributedString(attachment: attachment))
        }

        let range = NSRange(location: 0, length: mutable.length)
        return mutable.rtfd(from: range, documentAttributes: [:])
    }

    nonisolated static func buildHTML(
        text: String,
        images: [PreparedRichImage]
    ) -> String? {
        guard !text.isEmpty || !images.isEmpty else { return nil }
        var parts: [String] = ["<meta charset=\"utf-8\">"]

        if !text.isEmpty {
            let escaped = escapeHTML(text).replacingOccurrences(of: "\n", with: "<br>")
            parts.append("<p>\(escaped)</p>")
        }

        for image in images {
            let base64 = image.pngData.base64EncodedString()
            let alt = escapeHTML(image.filename)
            parts.append("<p><img src=\"data:image/png;base64,\(base64)\" alt=\"\(alt)\"></p>")
        }

        return parts.joined()
    }

    nonisolated static func escapeHTML(_ text: String) -> String {
        var result = String()
        result.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "&": result.append("&amp;")
            case "<": result.append("&lt;")
            case ">": result.append("&gt;")
            case "\"": result.append("&quot;")
            case "'": result.append("&#39;")
            default: result.append(ch)
            }
        }
        return result
    }

    nonisolated static func encodePNGAndTIFF(from url: URL) -> EncodedImagePayload? {
        let resolved = url.standardizedFileURL
        guard resolved.isFileURL,
              let data = try? Data(contentsOf: resolved, options: [.mappedIfSafe]),
              !data.isEmpty else {
            return nil
        }
        return encodePNGAndTIFF(from: data, displayName: resolved.lastPathComponent)
    }

    nonisolated static func encodePNGAndTIFF(
        from data: Data,
        displayName: String? = nil
    ) -> EncodedImagePayload? {
        guard !data.isEmpty else { return nil }

        // Fast path: standard upright PNG keeps lossless original bytes directly.
        if let source = CGImageSourceCreateWithData(
            data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ), CGImageSourceGetCount(source) > 0 {
            let sourceType = (CGImageSourceGetType(source) as String?).flatMap { UTType($0) }
            let props = CGImageSourceCopyPropertiesAtIndex(
                source,
                0,
                [kCGImageSourceShouldCache: false] as CFDictionary
            ) as? [CFString: Any]
            let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let rawW = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let rawH = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            let maxSide = max(rawW, rawH)

            if sourceType == .png,
               orientation == 1,
               maxSide > 0,
               maxSide <= maxSingleImagePixelDimension,
               let rep = NSBitmapImageRep(data: data),
               let tiff = rep.representation(using: .tiff, properties: [:]),
               !tiff.isEmpty {
                return EncodedImagePayload(pngData: data, tiffData: tiff)
            }

            if let cgImage = decodeOrientedCGImage(
                from: source,
                maxPixelDimension: maxSingleImagePixelDimension
            ) {
                return encodePNGAndTIFF(from: cgImage)
            }
        }

        // Vector fallback (e.g., SVG / PDF / EPS) via AppKit NSImage rasterization at 2x scale.
        if let nsImage = NSImage(data: data) {
            let isSVG = displayName?.lowercased().hasSuffix(".svg") == true
                || isLikelySVGData(data)
            return encodePNGAndTIFF(from: nsImage, vectorScale: isSVG ? 2.0 : 1.0)
        }
        return nil
    }

    nonisolated static func encodePNGAndTIFF(
        from image: NSImage,
        vectorScale: CGFloat = 1.0
    ) -> EncodedImagePayload? {
        if vectorScale <= 1.01,
           let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return encodePNGAndTIFF(from: cgImage)
        }

        let logicalSize = image.size
        guard logicalSize.width > 0, logicalSize.height > 0 else {
            if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                return encodePNGAndTIFF(from: cgImage)
            }
            return nil
        }

        let maxDim = CGFloat(maxSingleImagePixelDimension)
        let requestedScale = max(vectorScale, 1.0)
        let cappedScale = min(
            requestedScale,
            maxDim / max(logicalSize.width, 1),
            maxDim / max(logicalSize.height, 1)
        )
        let pixelsW = max(1, Int((logicalSize.width * cappedScale).rounded()))
        let pixelsH = max(1, Int((logicalSize.height * cappedScale).rounded()))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelsW,
            pixelsHigh: pixelsH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = logicalSize
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(
            in: NSRect(origin: .zero, size: logicalSize),
            from: .zero,
            operation: .copy,
            fraction: 1.0
        )
        NSGraphicsContext.restoreGraphicsState()

        guard let png = rep.representation(using: .png, properties: [:]),
              !png.isEmpty,
              let tiff = rep.representation(using: .tiff, properties: [:]),
              !tiff.isEmpty else {
            return nil
        }
        return EncodedImagePayload(pngData: png, tiffData: tiff)
    }

    private nonisolated static func encodePNGAndTIFF(from cgImage: CGImage) -> EncodedImagePayload? {
        guard let png = encodeCGImage(cgImage, type: .png),
              let tiff = encodeCGImage(cgImage, type: .tiff) else {
            let rep = NSBitmapImageRep(cgImage: cgImage)
            guard let png = rep.representation(using: .png, properties: [:]),
                  !png.isEmpty,
                  let tiff = rep.representation(using: .tiff, properties: [:]),
                  !tiff.isEmpty else {
                return nil
            }
            return EncodedImagePayload(pngData: png, tiffData: tiff)
        }
        return EncodedImagePayload(pngData: png, tiffData: tiff)
    }

    private nonisolated static func encodeCGImage(_ cgImage: CGImage, type: UTType) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            type.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest), data.length > 0 else {
            return nil
        }
        return data as Data
    }

    private nonisolated static func encodeRichEmbedPNG(from url: URL) -> Data? {
        let resolved = url.standardizedFileURL
        guard resolved.isFileURL,
              let data = try? Data(contentsOf: resolved, options: [.mappedIfSafe]),
              !data.isEmpty else {
            return nil
        }
        return encodeRichEmbedPNG(from: data, displayName: resolved.lastPathComponent)
    }

    private nonisolated static func encodeRichEmbedPNG(
        from data: Data,
        displayName: String?
    ) -> Data? {
        guard !data.isEmpty else { return nil }
        if let source = CGImageSourceCreateWithData(
            data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ), CGImageSourceGetCount(source) > 0 {
            let sourceType = (CGImageSourceGetType(source) as String?).flatMap { UTType($0) }
            let props = CGImageSourceCopyPropertiesAtIndex(
                source,
                0,
                [kCGImageSourceShouldCache: false] as CFDictionary
            ) as? [CFString: Any]
            let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let rawW = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let rawH = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            let maxSide = max(rawW, rawH)

            if sourceType == .png,
               orientation == 1,
               data.count <= maxDirectRichPNGBytes,
               maxSide > 0,
               maxSide <= maxRichEmbedPixelDimension {
                return data
            }

            if let cgImage = decodeOrientedCGImage(
                from: source,
                maxPixelDimension: maxRichEmbedPixelDimension
            ) {
                return encodeCGImage(cgImage, type: .png)
            }
        }

        if let nsImage = NSImage(data: data) {
            let isSVG = displayName?.lowercased().hasSuffix(".svg") == true
                || isLikelySVGData(data)
            return encodePNGAndTIFF(from: nsImage, vectorScale: isSVG ? 2.0 : 1.0)?.pngData
        }
        return nil
    }

    private nonisolated static func decodeOrientedCGImage(
        from source: CGImageSource,
        maxPixelDimension: Int
    ) -> CGImage? {
        let props = CGImageSourceCopyPropertiesAtIndex(
            source,
            0,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ) as? [CFString: Any]
        let rawW = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let rawH = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let maxSide = max(rawW, rawH)

        if orientation == 1 && maxSide > 0 && maxSide <= maxPixelDimension {
            if let full = CGImageSourceCreateImageAtIndex(
                source,
                0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            ) {
                return full
            }
        }

        let targetMax = maxSide > 0 ? min(maxSide, maxPixelDimension) : maxPixelDimension
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, targetMax),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private nonisolated static func isLikelySVGData(_ data: Data) -> Bool {
        let prefix = String(bytes: data.prefix(512), encoding: .utf8)?.lowercased() ?? ""
        return prefix.contains("<svg")
    }
}
