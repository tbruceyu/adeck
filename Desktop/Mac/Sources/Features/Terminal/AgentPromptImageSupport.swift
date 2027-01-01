import AppKit
import AVFoundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// Extracts and cleans composer-injected local image/video attachment lines
/// (e.g. `Attached image: /path/to/pasted.png`, `附加图片：/path/to/pasted.png`,
/// `Attached annotated image: /path/to/annotated.png`) so user prompt bubbles
/// render real clickable thumbnails instead of exposing raw temporary paths.
enum AgentComposerPromptAttachmentExtractor {
    private static let linePrefixes: [String] = [
        "attached annotated image:",
        "attached annotated image：",
        "attached image:",
        "attached image：",
        "附加标注图片:",
        "附加标注图片：",
        "附加图片:",
        "附加图片：",
    ]

    private static let supportedImageExtensions: Set<String> = {
        var exts = Set(FilePreviewKind.wincNativeImageExtensions)
        exts.formUnion(["heic", "heif", "tif", "tiff", "icns", "svg"])
        return exts
    }()

    private static func isSupportedMediaURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty else { return false }
        if supportedImageExtensions.contains(ext) || FilePreviewKind.isVideoURL(url) {
            return true
        }
        if let type = UTType(filenameExtension: ext) {
            return type.conforms(to: .image)
        }
        return false
    }

    static func parseAttachmentLine(_ rawLine: Substring) -> URL? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()
        var matchedPrefixCount: Int?
        for prefix in linePrefixes where lowered.hasPrefix(prefix) {
            matchedPrefixCount = prefix.count
            break
        }
        guard let prefixCount = matchedPrefixCount else { return nil }

        let remainderStart = trimmed.index(trimmed.startIndex, offsetBy: prefixCount)
        var rawPath = trimmed[remainderStart...].trimmingCharacters(in: .whitespacesAndNewlines)
        if (rawPath.hasPrefix("\"") && rawPath.hasSuffix("\"") && rawPath.count >= 2)
            || (rawPath.hasPrefix("'") && rawPath.hasSuffix("'") && rawPath.count >= 2) {
            rawPath = String(rawPath.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard rawPath.hasPrefix("/"), !rawPath.contains("\0") else { return nil }

        let url = URL(fileURLWithPath: rawPath).standardizedFileURL
        guard isSupportedMediaURL(url) else {
            return nil
        }
        return url
    }

    static func mergingAttachments(
        in text: String,
        existing: [ConversationImageAttachment]
    ) -> [ConversationImageAttachment] {
        guard !text.isEmpty else { return existing }
        var result = existing
        var seenKeys = Set(existing.map(\.stableIdentity))
        var nextOrdinal = (existing.map(\.ordinal).max() ?? 0) + 1

        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            guard result.count < AgentPromptEmbeddedImageValidator.maximumImageCount else { break }
            guard let url = parseAttachmentLine(line) else { continue }
            let candidate = ConversationImageAttachment(ordinal: nextOrdinal, source: .file(url))
            guard seenKeys.insert(candidate.stableIdentity).inserted else { continue }
            result.append(candidate)
            nextOrdinal += 1
        }
        return result
    }

    static func strippingAttachmentLines(from text: String) -> String {
        guard !text.isEmpty else { return text }
        var keptLines: [Substring] = []
        var strippedAny = false
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if parseAttachmentLine(line) != nil {
                strippedAny = true
                continue
            }
            keptLines.append(line)
        }
        guard strippedAny else { return text }
        return collapseExtraBlankLines(keptLines)
    }

    fileprivate static func replacingAttachmentLines(
        in text: String,
        attachments: [ConversationImageAttachment],
        resolvedOrdinals: Set<Int>,
        imageLabel: (Int) -> String
    ) -> String {
        guard !text.isEmpty else { return text }
        var ordinalByPath: [String: Int] = [:]
        for attachment in attachments {
            if let fileURL = attachment.fileURL {
                ordinalByPath[fileURL.standardizedFileURL.path(percentEncoded: false)] = attachment.ordinal
            }
        }

        var outputLines: [String] = []
        var changed = false
        var fallbackOrdinal = 1

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if let url = parseAttachmentLine(rawLine) {
                changed = true
                let canonicalPath = url.standardizedFileURL.path(percentEncoded: false)
                let ordinal = ordinalByPath[canonicalPath] ?? fallbackOrdinal
                fallbackOrdinal = max(fallbackOrdinal + 1, ordinal + 1)
                if resolvedOrdinals.contains(ordinal) {
                    // Thumbnail is rendered natively inside the bubble; omit raw path line.
                    continue
                }
                outputLines.append("[\(imageLabel(ordinal))]")
            } else {
                outputLines.append(String(rawLine))
            }
        }

        guard changed else { return text }
        return collapseExtraBlankLines(outputLines.map { Substring($0) })
    }

    fileprivate static func collapseExtraBlankLines(_ lines: [Substring]) -> String {
        var result: [Substring] = []
        var previousBlank = true
        for line in lines {
            let isBlank = line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if isBlank {
                if !previousBlank {
                    result.append("")
                }
            } else {
                result.append(line)
            }
            previousBlank = isBlank
        }
        while let last = result.last, last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result.removeLast()
        }
        return result.joined(separator: "\n")
    }
}

/// Pure presentation model for a composer-injected `@path` file/directory reference
/// rendered as a compact chip inside user prompt bubbles (matching composer chips).
struct PromptFileAttachment: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let rawPath: String
    let displayName: String
    let subtitle: String
    let isDirectory: Bool

    /// Resolves `rawPath` against `workingDirectory` without touching the filesystem.
    func resolvedURL(workingDirectory: String?) -> URL? {
        if rawPath.hasPrefix("~/") {
            let expanded = (rawPath as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: isDirectory).standardizedFileURL
        }
        if rawPath.hasPrefix("/") {
            return URL(fileURLWithPath: rawPath, isDirectory: isDirectory).standardizedFileURL
        }
        guard let workingDirectory, !workingDirectory.isEmpty else { return nil }
        return URL(fileURLWithPath: workingDirectory, isDirectory: true)
            .appendingPathComponent(rawPath, isDirectory: isDirectory)
            .standardizedFileURL
    }
}

/// Extracts standalone composer-injected `@path` / `@"path with spaces"` file reference
/// lines (produced by `AgentComposerAttachmentFormatter.composePrompt`) so user prompt
/// bubbles render compact file chips matching the composer instead of dumping raw paths.
/// Pure and filesystem-free.
enum AgentComposerPromptFileExtractor {
    static func extract(from text: String) -> (cleanedText: String, files: [PromptFileAttachment]) {
        guard !text.isEmpty, text.contains("@") else { return (text, []) }
        var keptLines: [Substring] = []
        var files: [PromptFileAttachment] = []
        var seen = Set<String>()
        var strippedAny = false

        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if let parsed = parseFileRefLine(line), !parsed.isEmpty {
                strippedAny = true
                for file in parsed where seen.insert(file.id).inserted {
                    files.append(file)
                }
                continue
            }
            keptLines.append(line)
        }

        guard strippedAny else { return (text, []) }
        let cleaned = AgentComposerPromptAttachmentExtractor.collapseExtraBlankLines(keptLines)
        return (cleaned, files)
    }

    static func strippingFileRefLines(from text: String) -> String {
        extract(from: text).cleanedText
    }

    static func parseFileRefLine(_ rawLine: Substring) -> [PromptFileAttachment]? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.first == "@" else { return nil }

        var attachments: [PromptFileAttachment] = []
        var idx = trimmed.startIndex
        let end = trimmed.endIndex

        while idx < end {
            while idx < end && (trimmed[idx] == " " || trimmed[idx] == "\t") {
                idx = trimmed.index(after: idx)
            }
            guard idx < end else { break }
            guard trimmed[idx] == "@" else { return nil }
            idx = trimmed.index(after: idx)
            guard idx < end else { return nil }

            let path: String
            if trimmed[idx] == "\"" || trimmed[idx] == "'" {
                let quote = trimmed[idx]
                idx = trimmed.index(after: idx)
                var buf = ""
                var closed = false
                while idx < end {
                    let ch = trimmed[idx]
                    if ch == "\\" {
                        let next = trimmed.index(after: idx)
                        if next < end && (trimmed[next] == quote || trimmed[next] == "\\") {
                            buf.append(trimmed[next])
                            idx = trimmed.index(after: next)
                            continue
                        }
                    }
                    if ch == quote {
                        closed = true
                        idx = trimmed.index(after: idx)
                        break
                    }
                    buf.append(ch)
                    idx = trimmed.index(after: idx)
                }
                guard closed else { return nil }
                // Must be followed by whitespace or end-of-line.
                if idx < end && trimmed[idx] != " " && trimmed[idx] != "\t" {
                    return nil
                }
                path = buf
            } else {
                let start = idx
                while idx < end && trimmed[idx] != " " && trimmed[idx] != "\t" {
                    idx = trimmed.index(after: idx)
                }
                path = String(trimmed[start..<idx])
            }

            guard let attachment = makeAttachment(for: path) else { return nil }
            attachments.append(attachment)
        }

        return attachments.isEmpty ? nil : attachments
    }

    private static func makeAttachment(for rawPath: String) -> PromptFileAttachment? {
        guard !rawPath.isEmpty,
              !rawPath.contains("\0"),
              !rawPath.contains("://") else { return nil }

        let hasPathPrefix = rawPath.hasPrefix("/")
            || rawPath.hasPrefix("~/")
            || rawPath.hasPrefix("./")
            || rawPath.hasPrefix("../")
        let containsSlash = rawPath.contains("/")
        guard hasPathPrefix || containsSlash else { return nil }

        let isDirectory = rawPath.hasSuffix("/")
        var normalized = rawPath
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        guard !normalized.isEmpty,
              normalized != "/",
              normalized != "~",
              normalized != ".",
              normalized != ".." else { return nil }

        let ns = normalized as NSString
        let displayName = ns.lastPathComponent
        guard !displayName.isEmpty,
              displayName != "/",
              displayName != "~",
              displayName != ".",
              displayName != ".." else { return nil }

        let parentDir = ns.deletingLastPathComponent
        let subtitle = (parentDir.isEmpty || parentDir == ".") ? "" : parentDir

        return PromptFileAttachment(
            id: rawPath,
            rawPath: rawPath,
            displayName: displayName,
            subtitle: subtitle,
            isDirectory: isDirectory
        )
    }
}

/// Pure display transformation for provider `[Image #N]` markers and composer-injected
/// image attachment lines inside user prompt bubbles.
enum AgentPromptImagePresentation {
    private static let markerExpression = try? NSRegularExpression(
        pattern: #"\[Image #(\d+)\]"#
    )

    static func displayText(
        _ source: String,
        resolvedOrdinals: Set<Int>,
        attachments: [ConversationImageAttachment] = [],
        imageLabel: (Int) -> String
    ) -> String {
        guard !source.isEmpty else { return source }
        let cleaned = AgentComposerPromptAttachmentExtractor.replacingAttachmentLines(
            in: source,
            attachments: attachments,
            resolvedOrdinals: resolvedOrdinals,
            imageLabel: imageLabel
        )
        guard !cleaned.isEmpty,
              !resolvedOrdinals.isEmpty,
              let markerExpression else { return cleaned }
        let result = NSMutableString(string: cleaned)
        let matches = markerExpression.matches(
            in: cleaned,
            range: NSRange(cleaned.startIndex..., in: cleaned)
        )

        for match in matches.reversed() {
            guard match.numberOfRanges == 2,
                  let ordinalRange = Range(match.range(at: 1), in: cleaned),
                  let ordinal = Int(cleaned[ordinalRange]),
                  resolvedOrdinals.contains(ordinal) else { continue }
            result.replaceCharacters(in: match.range(at: 0), with: imageLabel(ordinal))
        }
        return result as String
    }
}

enum AgentPromptEmbeddedImageValidator {
    static let maximumImageCount = 32
    static let maximumDecodedBytesPerImage = 5 * 1024 * 1024
    static let maximumDecodedBytesPerMessage = 20 * 1024 * 1024
    static let maximumDimension = 65_535
    static let maximumPixelCount = 100_000_000
    static let maximumFrameCount = 256

    private static let allowedMediaTypes: Set<String> = [
        "image/png", "image/jpeg", "image/gif", "image/webp",
    ]

    static func decodeSource(
        encoded: String,
        mediaType: String
    ) -> ConversationImageAttachmentSource? {
        let normalizedMediaType = mediaType.lowercased()
        guard allowedMediaTypes.contains(normalizedMediaType),
              isStrictBase64(encoded),
              encoded.utf8.count <= maximumEncodedLength else { return nil }
        guard let data = Data(base64Encoded: encoded, options: []),
              !data.isEmpty,
              data.count <= maximumDecodedBytesPerImage,
              validateImage(data, mediaType: normalizedMediaType) else { return nil }
        return .embedded(
            data: data,
            mediaType: normalizedMediaType,
            digest: digest(data)
        )
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static var maximumEncodedLength: Int {
        ((maximumDecodedBytesPerImage + 2) / 3) * 4
    }

    private static func isStrictBase64(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count.isMultiple(of: 4) else { return false }
        var paddingStart: Int?
        for (index, byte) in bytes.enumerated() {
            let valid = (byte >= 65 && byte <= 90)
                || (byte >= 97 && byte <= 122)
                || (byte >= 48 && byte <= 57)
                || byte == 43
                || byte == 47
            if valid {
                guard paddingStart == nil else { return false }
            } else if byte == 61 {
                paddingStart = paddingStart ?? index
            } else {
                return false
            }
        }
        if let paddingStart {
            let paddingCount = bytes.count - paddingStart
            guard paddingCount <= 2 else { return false }
        }
        return true
    }

    private static func validateImage(_ data: Data, mediaType: String) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, [
            kCGImageSourceShouldCache: false,
        ] as CFDictionary),
        let sourceType = CGImageSourceGetType(source) as String?,
        let expectedType = UTType(mimeType: mediaType),
        UTType(sourceType) == expectedType else { return false }

        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 0, frameCount <= maximumFrameCount else { return false }
        var totalPixels: Int64 = 0
        for frameIndex in 0..<frameCount {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(
                source,
                frameIndex,
                nil
            ) as? [CFString: Any],
            let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
            let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
            width > 0, height > 0,
            width <= maximumDimension, height <= maximumDimension else { return false }
            totalPixels += Int64(width) * Int64(height)
            guard totalPixels <= Int64(maximumPixelCount) else { return false }
        }
        return true
    }
}

struct AgentPromptImageThumbnail: @unchecked Sendable {
    let image: NSImage
    let pixelWidth: Int
    let pixelHeight: Int
}

private final class AgentPromptImageThumbnailBox: NSObject {
    let thumbnail: AgentPromptImageThumbnail

    init(_ thumbnail: AgentPromptImageThumbnail) {
        self.thumbnail = thumbnail
    }
}

private final class AgentPromptImageThumbnailCache: @unchecked Sendable {
    let values: NSCache<NSString, AgentPromptImageThumbnailBox>

    init() {
        values = NSCache()
        values.countLimit = 128
        values.totalCostLimit = 32 * 1024 * 1024
    }
}

enum AgentPromptImageThumbnailLoader {
    private static let cache = AgentPromptImageThumbnailCache()

    static func thumbnail(
        for attachment: ConversationImageAttachment,
        maxPixelSize: Int = 192
    ) async -> AgentPromptImageThumbnail? {
        guard maxPixelSize > 0 else { return nil }
        let clamped = min(maxPixelSize, 4_096)
        let isVideo = attachment.isVideo
        let task = Task.detached(priority: .utility) {
            loadThumbnail(
                for: attachment.source,
                isVideo: isVideo,
                maxPixelSize: clamped
            )
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func thumbnail(
        for url: URL,
        maxPixelSize: Int = 192
    ) async -> AgentPromptImageThumbnail? {
        await thumbnail(
            for: ConversationImageAttachment(ordinal: 1, source: .file(url)),
            maxPixelSize: maxPixelSize
        )
    }

    private static func loadThumbnail(
        for attachmentSource: ConversationImageAttachmentSource,
        isVideo: Bool,
        maxPixelSize: Int
    ) -> AgentPromptImageThumbnail? {
        guard !Task.isCancelled else { return nil }

        if case .file(let rawURL) = attachmentSource {
            let url = rawURL.standardizedFileURL
            if isVideo || FilePreviewKind.isVideoURL(url) {
                return loadVideoThumbnail(for: url, maxPixelSize: maxPixelSize)
            }
        }

        let source: CGImageSource
        let cacheKey: NSString
        switch attachmentSource {
        case .file(let rawURL):
            let url = rawURL.standardizedFileURL
            guard url.isFileURL,
                  FilePreviewKind.detect(for: url) == .image else { return nil }
            let path = url.path(percentEncoded: false)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  let fileSize = (attributes[.size] as? NSNumber)?.int64Value,
                  let imageSource = CGImageSourceCreateWithURL(
                      url as CFURL,
                      [kCGImageSourceShouldCache: false] as CFDictionary
                  ) else { return nil }
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            cacheKey = "file:\(path)\u{0}\(fileSize)\u{0}\(modified.bitPattern)\u{0}\(maxPixelSize)" as NSString
            source = imageSource

        case .embedded(let data, let mediaType, let digest):
            guard let imageSource = CGImageSourceCreateWithData(
                data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary
            ) else { return nil }
            cacheKey = "embedded:\(mediaType):\(digest):\(maxPixelSize)" as NSString
            source = imageSource
        }

        if let cached = cache.values.object(forKey: cacheKey) {
            return cached.thumbnail
        }
        guard !Task.isCancelled, CGImageSourceGetCount(source) > 0 else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard !Task.isCancelled,
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        let thumbnail = AgentPromptImageThumbnail(
            image: NSImage(
                cgImage: cgImage,
                size: NSSize(width: cgImage.width, height: cgImage.height)
            ),
            pixelWidth: cgImage.width,
            pixelHeight: cgImage.height
        )
        guard !Task.isCancelled else { return nil }
        cache.values.setObject(
            AgentPromptImageThumbnailBox(thumbnail),
            forKey: cacheKey,
            cost: cgImage.width * cgImage.height * 4
        )
        return thumbnail
    }

    /// Generates a first-frame video thumbnail with a centered translucent play
    /// badge and optional duration pill, falling back to a stylized dark video
    /// card for containers AVFoundation cannot decode (e.g. MKV/WebM).
    private static func loadVideoThumbnail(
        for url: URL,
        maxPixelSize: Int
    ) -> AgentPromptImageThumbnail? {
        guard url.isFileURL else { return nil }
        let path = url.path(percentEncoded: false)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let fileSize = (attributes[.size] as? NSNumber)?.int64Value,
              fileSize > 0 else { return nil }

        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let cacheKey = "video:\(path)\u{0}\(fileSize)\u{0}\(modified.bitPattern)\u{0}\(maxPixelSize)" as NSString
        if let cached = cache.values.object(forKey: cacheKey) {
            return cached.thumbnail
        }
        guard !Task.isCancelled else { return nil }

        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let maxDim = CGFloat(max(96, maxPixelSize))
        generator.maximumSize = CGSize(width: maxDim, height: maxDim)

        let durationSeconds: Double? = {
            let cm = asset.duration
            guard cm.isNumeric && cm.isValid else { return nil }
            let secs = CMTimeGetSeconds(cm)
            return (secs.isFinite && secs > 0) ? secs : nil
        }()

        var frameCG: CGImage?
        let sampleTimes: [CMTime] = {
            if let d = durationSeconds, d > 0.6 {
                return [
                    CMTime(seconds: min(0.5, d * 0.15), preferredTimescale: 600),
                    .zero,
                ]
            }
            return [.zero]
        }()
        for time in sampleTimes {
            guard !Task.isCancelled else { return nil }
            if let cg = try? generator.copyCGImage(at: time, actualTime: nil),
               cg.width > 0, cg.height > 0 {
                frameCG = cg
                break
            }
        }
        guard !Task.isCancelled else { return nil }

        let badgeText = durationSeconds.map(formatVideoDuration)
            ?? (url.pathExtension.isEmpty ? "VIDEO" : url.pathExtension.uppercased())
        guard let rendered = renderVideoThumbnailCard(
            frame: frameCG,
            badgeText: badgeText,
            targetWidth: max(168, min(maxPixelSize, 336)),
            targetHeight: max(128, min((maxPixelSize * 64) / 84, 256))
        ) else {
            return nil
        }

        let thumbnail = AgentPromptImageThumbnail(
            image: NSImage(
                cgImage: rendered,
                size: NSSize(width: rendered.width, height: rendered.height)
            ),
            pixelWidth: rendered.width,
            pixelHeight: rendered.height
        )
        cache.values.setObject(
            AgentPromptImageThumbnailBox(thumbnail),
            forKey: cacheKey,
            cost: rendered.width * rendered.height * 4
        )
        return thumbnail
    }

    private static func formatVideoDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    private static func renderVideoThumbnailCard(
        frame: CGImage?,
        badgeText: String,
        targetWidth: Int,
        targetHeight: Int
    ) -> CGImage? {
        let width = max(84, targetWidth)
        let height = max(64, targetHeight)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.interpolationQuality = .high

        if let frame {
            // Aspect-fill crop so vertical or wide recordings fill the 84x64 card cleanly.
            let srcW = CGFloat(frame.width)
            let srcH = CGFloat(frame.height)
            let scale = max(bounds.width / srcW, bounds.height / srcH)
            let drawW = srcW * scale
            let drawH = srcH * scale
            let drawRect = CGRect(
                x: (bounds.width - drawW) * 0.5,
                y: (bounds.height - drawH) * 0.5,
                width: drawW,
                height: drawH
            )
            ctx.draw(frame, in: drawRect)

            // Subtle dark scrim so the centered play icon stays legible on bright frames.
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.22))
            ctx.fill(bounds)
        } else {
            ctx.setFillColor(CGColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1.0))
            ctx.fill(bounds)
        }

        // Centered translucent play-button medallion.
        let circleDiameter = min(bounds.width, bounds.height) * 0.40
        let circleRect = CGRect(
            x: (bounds.width - circleDiameter) * 0.5,
            y: (bounds.height - circleDiameter) * 0.5,
            width: circleDiameter,
            height: circleDiameter
        )
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.62))
        ctx.fillEllipse(in: circleRect)
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.35))
        ctx.setLineWidth(max(1.5, circleDiameter * 0.04))
        ctx.strokeEllipse(in: circleRect.insetBy(dx: 1, dy: 1))

        // Crisp white play triangle optically shifted slightly right.
        let triRadius = circleDiameter * 0.23
        let cx = bounds.midX + triRadius * 0.16
        let cy = bounds.midY
        ctx.beginPath()
        ctx.move(to: CGPoint(x: cx - triRadius * 0.85, y: cy + triRadius))
        ctx.addLine(to: CGPoint(x: cx - triRadius * 0.85, y: cy - triRadius))
        ctx.addLine(to: CGPoint(x: cx + triRadius * 1.05, y: cy))
        ctx.closePath()
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
        ctx.fillPath()

        // Bottom-left duration / format pill (leaves bottom-right clear for Winc's `#N` badge).
        if !badgeText.isEmpty {
            let fontSize = max(13.0, min(bounds.height * 0.14, 22.0))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            let attrStr = NSAttributedString(string: badgeText, attributes: attrs)
            let line = CTLineCreateWithAttributedString(attrStr)
            let textBounds = CTLineGetImageBounds(line, ctx)
            let padX = max(6.0, fontSize * 0.42)
            let padY = max(3.5, fontSize * 0.24)
            let pillW = ceil(textBounds.width) + padX * 2
            let pillH = ceil(textBounds.height) + padY * 2
            let margin = max(8.0, bounds.height * 0.065)
            let pillRect = CGRect(x: margin, y: margin, width: pillW, height: pillH)
            let pillPath = CGPath(
                roundedRect: pillRect,
                cornerWidth: pillH * 0.45,
                cornerHeight: pillH * 0.45,
                transform: nil
            )
            ctx.addPath(pillPath)
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.66))
            ctx.fillPath()

            ctx.textPosition = CGPoint(
                x: pillRect.minX + padX - textBounds.minX,
                y: pillRect.minY + padY - textBounds.minY
            )
            CTLineDraw(line, ctx)
        }

        return ctx.makeImage()
    }
}

actor AgentPromptImageMaterializer {
    static let shared = AgentPromptImageMaterializer()

    private static let maximumCacheBytes: Int64 = 128 * 1024 * 1024
    private static let maximumCacheFiles = 256
    private static let maximumAge: TimeInterval = 24 * 60 * 60

    private let rootURL: URL
    private var lastCleanup: Date?

    init(rootURL: URL? = nil) {
        if let rootURL {
            self.rootURL = rootURL
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let appID = Bundle.main.bundleIdentifier ?? "dev.adeck.mac"
            self.rootURL = base
                .appendingPathComponent(appID, isDirectory: true)
                .appendingPathComponent("PromptImagePreviews", isDirectory: true)
        }
    }

    func previewURL(
        for attachment: ConversationImageAttachment,
        displayName: String,
        now: Date = Date()
    ) -> URL? {
        switch attachment.source {
        case .file(let url):
            return url.standardizedFileURL
        case .embedded(let data, _, let digest):
            guard digest == AgentPromptEmbeddedImageValidator.digest(data),
                  let ext = attachment.embeddedFileExtension else { return nil }
            cleanupIfNeeded(now: now)
            return materialize(
                data: data,
                digest: digest,
                ordinal: attachment.ordinal,
                displayName: displayName,
                extension: ext
            )
        }
    }

    /// Returns a Winc-decodable raster image URL for inline prompt thumbnail
    /// rendering. Standard raster images pass through directly with zero copy;
    /// videos and non-Winc image formats (e.g. HEIC/TIFF) are rendered once to
    /// a cached PNG thumbnail while clicks still open `previewURL(for:)`.
    func thumbnailFileURL(
        for attachment: ConversationImageAttachment,
        displayName: String,
        now: Date = Date()
    ) async -> URL? {
        switch attachment.source {
        case .file(let rawURL):
            let url = rawURL.standardizedFileURL
            let path = url.path(percentEncoded: false)
            var isDirectory: ObjCBool = false
            guard url.isFileURL,
                  FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else {
                return nil
            }
            let ext = url.pathExtension.lowercased()
            let needsRenderedPNG = attachment.isVideo
                || FilePreviewKind.isVideoURL(url)
                || (!FilePreviewKind.wincNativeImageExtensions.contains(ext) && ext != "svg")
            if !needsRenderedPNG {
                return url
            }

            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  size > 0 else {
                return nil
            }
            let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let keyString = "thumb-v1:\(path)\u{0}\(size)\u{0}\(modified.bitPattern)"
            let digest = AgentPromptEmbeddedImageValidator.digest(Data(keyString.utf8))
            cleanupIfNeeded(now: now)

            guard createSecureDirectory(rootURL) else { return nil }
            let digestDir = rootURL.appendingPathComponent(digest, isDirectory: true)
            guard createSecureDirectory(digestDir) else { return nil }
            let destination = digestDir.appendingPathComponent("thumb.png")
            if isRegularFile(destination) {
                return destination
            }

            guard let thumb = await AgentPromptImageThumbnailLoader.thumbnail(
                for: attachment,
                maxPixelSize: 256
            ),
            let cgImage = thumb.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return nil
            }
            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            guard let pngData = bitmap.representation(using: .png, properties: [:]),
                  !pngData.isEmpty else {
                return nil
            }

            let temporary = digestDir.appendingPathComponent(".tmp-\(UUID().uuidString)")
            do {
                try pngData.write(to: temporary, options: [.atomic])
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
                if FileManager.default.fileExists(atPath: destination.path) {
                    try? FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: temporary, to: destination)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                return destination
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                return nil
            }

        case .embedded:
            return previewURL(for: attachment, displayName: displayName, now: now)
        }
    }

    func cleanup(now: Date = Date()) {
        guard let digestDirectories = try? FileManager.default.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else { return }

        var regularFiles: [(url: URL, modified: Date, size: Int64)] = []
        let cutoff = now.addingTimeInterval(-Self.maximumAge)
        for directory in digestDirectories {
            guard isRegularDirectory(directory) else {
                try? FileManager.default.removeItem(at: directory)
                continue
            }
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                options: []
            ) else { continue }
            for entry in entries {
                guard isRegularFile(entry),
                      let values = try? entry.resourceValues(forKeys: [
                          .contentModificationDateKey, .fileSizeKey,
                      ]),
                      let modified = values.contentModificationDate else {
                    try? FileManager.default.removeItem(at: entry)
                    continue
                }
                if modified < cutoff {
                    try? FileManager.default.removeItem(at: entry)
                } else {
                    regularFiles.append((entry, modified, Int64(values.fileSize ?? 0)))
                }
            }
        }

        regularFiles.sort { $0.modified > $1.modified }
        var retainedBytes: Int64 = 0
        for (index, file) in regularFiles.enumerated() {
            retainedBytes += file.size
            if index >= Self.maximumCacheFiles || retainedBytes > Self.maximumCacheBytes {
                try? FileManager.default.removeItem(at: file.url)
            }
        }
        removeEmptyDirectories()
        lastCleanup = now
    }

    private func cleanupIfNeeded(now: Date) {
        guard lastCleanup.map({ now.timeIntervalSince($0) >= 60 * 60 }) ?? true else { return }
        cleanup(now: now)
    }

    private func materialize(
        data: Data,
        digest: String,
        ordinal: Int,
        displayName: String,
        extension ext: String
    ) -> URL? {
        let fileManager = FileManager.default
        guard createSecureDirectory(rootURL) else { return nil }
        let digestDirectory = rootURL.appendingPathComponent(digest, isDirectory: true)
        guard createSecureDirectory(digestDirectory) else { return nil }

        let safeName = sanitizedFilename(displayName, fallback: "Pasted image \(ordinal)")
        let filename = (safeName as NSString).pathExtension.lowercased() == ext
            ? safeName
            : "\(safeName).\(ext)"
        let destination = digestDirectory.appendingPathComponent(filename)
        if verifiedFile(destination, digest: digest) {
            return destination
        }
        if (try? fileManager.attributesOfItem(atPath: destination.path(percentEncoded: false))) != nil {
            try? fileManager.removeItem(at: destination)
        }

        let temporary = digestDirectory.appendingPathComponent(".tmp-\(UUID().uuidString)")
        do {
            try data.write(to: temporary, options: [.atomic])
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            try fileManager.moveItem(at: temporary, to: destination)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            guard verifiedFile(destination, digest: digest) else {
                try? fileManager.removeItem(at: destination)
                return nil
            }
            return destination
        } catch {
            try? fileManager.removeItem(at: temporary)
            return nil
        }
    }

    private func createSecureDirectory(_ url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            guard isRegularDirectory(url) else { return false }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }

    private func verifiedFile(_ url: URL, digest: String) -> Bool {
        guard isRegularFile(url),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              size <= AgentPromptEmbeddedImageValidator.maximumDecodedBytesPerImage,
              let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              data.count == size else { return false }
        return AgentPromptEmbeddedImageValidator.digest(data) == digest
    }

    private func isRegularFile(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else { return false }
        return type == .typeRegular
    }

    private func isRegularDirectory(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else { return false }
        return type == .typeDirectory
    }

    private func sanitizedFilename(_ input: String, fallback: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\0")
        let pieces = input.components(separatedBy: forbidden).filter { !$0.isEmpty }
        let value = pieces.joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? fallback : String(value.prefix(80))
    }

    private func removeEmptyDirectories() {
        guard let directories = try? FileManager.default.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else { return }
        for directory in directories
            where (try? FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty) == true {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
