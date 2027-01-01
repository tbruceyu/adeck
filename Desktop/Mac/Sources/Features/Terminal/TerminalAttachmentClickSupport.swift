import AppKit
import AdeckHUD
import AdeckCore
import Foundation
import UniformTypeIdentifiers

/// Parsed metadata for a clickable Antigravity (`agy`) attachment chip
/// rendered in the terminal viewport (images, videos, audio, documents, etc.).
struct TerminalAttachmentChip: Equatable, Sendable {
    enum MediaCategory: Equatable, Sendable {
        case any
        case image
        case video
        case audio
        case document
    }

    enum Kind: Equatable, Sendable {
        /// Staged composer attachment, e.g.
        /// `▸ 📎 1 media attached (file, 774 KB, image/png)  (ctrl+o to expand)`
        /// or `▸ 📎 1 media attached (file, 1.1 MB, video/mp4)  (ctrl+o to expand)`.
        case stagedMedia(sourceKind: String?, mimeType: String?)
        /// Sent user-turn attachment, e.g.
        /// `▸ 📎 1 image(s) (64 KB)  (ctrl+o to expand)`
        /// or `▸ 📎 1 video(s) (1.1 MB)  (ctrl+o to expand)`.
        case sentMedia(category: MediaCategory)
    }

    let kind: Kind
    let count: Int
    let reportedByteSize: Int64?
    /// Approximate terminal display-column range of the clickable chip
    /// (excluding trailing `(ctrl+o to expand)` and empty trailing space).
    let columnRange: Range<Int>

    var expectedMimeType: String? {
        if case let .stagedMedia(_, mimeType) = kind {
            return mimeType
        }
        return nil
    }

    var expectedCategory: MediaCategory {
        switch kind {
        case let .stagedMedia(_, mimeType):
            return Self.category(forMimeType: mimeType)
        case let .sentMedia(category):
            return category
        }
    }

    private static let stagedPattern = try? NSRegularExpression(
        pattern: #"(\d+)\s+media attached(?:\s*\(([^)]*)\))?"#,
        options: [.caseInsensitive]
    )
    private static let sentPluralPattern = try? NSRegularExpression(
        pattern: #"(\d+)\s+(image|video|audio|file|document|attachment|media|pdf)\(s\)(?:\s*\(([^)]*)\))?"#,
        options: [.caseInsensitive]
    )
    private static let sentPaperclipPattern = try? NSRegularExpression(
        pattern: #"📎\s*(\d+)\s+(image|video|audio|file|document|attachment|media|pdf)s?(?:\s*\(([^)]*)\))?"#,
        options: [.caseInsensitive]
    )
    private static let sizePattern = try? NSRegularExpression(
        pattern: #"^(\d+(?:\.\d+)?)\s*(B|KB|MB|GB)$"#,
        options: [.caseInsensitive]
    )

    /// Parse a single visual viewport row for an Antigravity attachment chip.
    static func parse(rowText: String) -> TerminalAttachmentChip? {
        guard !rowText.isEmpty else { return nil }
        let nsText = rowText as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        if let match = stagedPattern?.firstMatch(in: rowText, options: [], range: fullRange) {
            let count = Int(nsText.substring(with: match.range(at: 1))) ?? 1
            let details = match.range(at: 2).location != NSNotFound
                ? nsText.substring(with: match.range(at: 2))
                : ""
            let parsed = parseDetails(details)
            let columns = chipColumnRange(in: rowText, matchRange: match.range)
            return TerminalAttachmentChip(
                kind: .stagedMedia(sourceKind: parsed.sourceKind, mimeType: parsed.mimeType),
                count: max(1, count),
                reportedByteSize: parsed.byteSize,
                columnRange: columns
            )
        }

        if let match = sentPluralPattern?.firstMatch(in: rowText, options: [], range: fullRange)
            ?? sentPaperclipPattern?.firstMatch(in: rowText, options: [], range: fullRange) {
            let count = Int(nsText.substring(with: match.range(at: 1))) ?? 1
            let noun = nsText.substring(with: match.range(at: 2)).lowercased()
            let details = match.range(at: 3).location != NSNotFound
                ? nsText.substring(with: match.range(at: 3))
                : ""
            let parsed = parseDetails(details)
            let columns = chipColumnRange(in: rowText, matchRange: match.range)
            return TerminalAttachmentChip(
                kind: .sentMedia(category: category(forNoun: noun)),
                count: max(1, count),
                reportedByteSize: parsed.byteSize,
                columnRange: columns
            )
        }

        return nil
    }

    static func category(forMimeType mimeType: String?) -> MediaCategory {
        guard let mime = mimeType?.lowercased(), !mime.isEmpty else { return .any }
        if mime.hasPrefix("image/") { return .image }
        if mime.hasPrefix("video/") { return .video }
        if mime.hasPrefix("audio/") { return .audio }
        if mime == "application/pdf"
            || mime.contains("document")
            || mime.contains("spreadsheet")
            || mime.contains("epub") {
            return .document
        }
        return .any
    }

    private static func category(forNoun noun: String) -> MediaCategory {
        switch noun {
        case "image": return .image
        case "video": return .video
        case "audio": return .audio
        case "pdf", "document": return .document
        default: return .any
        }
    }

    /// Extract the visible user prompt text immediately preceding a sent
    /// attachment row (scanning upward from `rowsAbove.last` to the `> ` line).
    static func extractPrecedingPrompt(rowsAbove: [String]) -> String? {
        var collected: [String] = []
        var foundPromptPrefix = false

        for rawRow in rowsAbove.reversed() {
            let trimmed = rawRow.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if !collected.isEmpty { break }
                continue
            }
            if trimmed.hasPrefix("> ") || trimmed.hasPrefix("❯ ") {
                let body = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty {
                    collected.append(body)
                }
                foundPromptPrefix = true
                break
            }
            if trimmed == ">" || trimmed == "❯" {
                foundPromptPrefix = true
                break
            }
            // Stop if we hit a separator line or another attachment/tool line.
            if trimmed.allSatisfy({ $0 == "─" || $0 == "━" || $0 == "-" }) {
                break
            }
            collected.append(trimmed)
        }

        guard foundPromptPrefix, !collected.isEmpty else { return nil }
        return collected.reversed().joined(separator: " ")
    }

    static func parseByteSize(_ raw: String) -> Int64? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let nsText = trimmed as NSString
        let range = NSRange(location: 0, length: nsText.length)
        guard let match = sizePattern?.firstMatch(in: trimmed, options: [], range: range),
              let number = Double(nsText.substring(with: match.range(at: 1))) else {
            return nil
        }
        let unit = nsText.substring(with: match.range(at: 2)).uppercased()
        switch unit {
        case "B": return Int64(number.rounded())
        case "KB": return Int64((number * 1024.0).rounded())
        case "MB": return Int64((number * 1024.0 * 1024.0).rounded())
        case "GB": return Int64((number * 1024.0 * 1024.0 * 1024.0).rounded())
        default: return nil
        }
    }

    static func matchesReportedSize(actualBytes: Int64, reportedBytes: Int64) -> Bool {
        guard actualBytes > 0, reportedBytes > 0 else { return false }
        let diff = abs(actualBytes - reportedBytes)
        if reportedBytes < 1024 {
            return diff <= 64
        }
        if reportedBytes < 1024 * 1024 {
            // Antigravity formats KB via integer division/rounding, so allow ±2 KB.
            return diff <= 2048
        }
        // MB/GB values are shown with 1 decimal place and may use base-1000 or
        // base-1024 units, so allow at least 128 KB or ~8% tolerance.
        return diff <= max(128 * 1024, reportedBytes / 12)
    }

    private static func parseDetails(_ details: String) -> (sourceKind: String?, byteSize: Int64?, mimeType: String?) {
        var sourceKind: String?
        var byteSize: Int64?
        var mimeType: String?

        for part in details.split(separator: ",") {
            let token = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            let lower = token.lowercased()
            if lower.contains("/") {
                mimeType = lower
            } else if let size = parseByteSize(token) {
                byteSize = size
            } else if sourceKind == nil {
                sourceKind = lower
            }
        }
        return (sourceKind, byteSize, mimeType)
    }

    private static func chipColumnRange(in rowText: String, matchRange: NSRange) -> Range<Int> {
        guard let swiftRange = Range(matchRange, in: rowText) else {
            return 0..<max(1, displayWidth(of: rowText))
        }
        let prefix = String(rowText[..<swiftRange.lowerBound])
        var startIndex = swiftRange.lowerBound
        // Include leading disclosure/paperclip glyphs (`▸ 📎 `) in the hit zone.
        if let glyphIndex = prefix.lastIndex(where: { $0 == "▸" || $0 == "▾" || $0 == "📎" }) {
            let candidate = prefix[glyphIndex...]
            if candidate.count <= 8 {
                startIndex = glyphIndex
            }
        }
        let startCol = displayWidth(of: rowText[..<startIndex])
        let endCol = displayWidth(of: rowText[..<swiftRange.upperBound])
        // Give a 1-column cushion on each side for emoji/glyph width differences.
        return max(0, startCol - 1)..<max(startCol + 1, endCol + 2)
    }

    private static func displayWidth<S: StringProtocol>(of text: S) -> Int {
        var width = 0
        for scalar in text.unicodeScalars {
            width += scalarDisplayWidth(scalar)
        }
        return width
    }

    private static func scalarDisplayWidth(_ scalar: Unicode.Scalar) -> Int {
        let v = scalar.value
        if v == 0xFE0F || v == 0xFE0E || v == 0x200D { return 0 }
        if (0x1F300...0x1FAFF).contains(v)
            || (0x2E80...0x9FFF).contains(v)
            || (0xAC00...0xD7AF).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFF01...0xFF60).contains(v) {
            return 2
        }
        return 1
    }
}

/// Captures local files dragged or pasted into a terminal surface so unsent
/// `1 media attached (...)` chips in Antigravity (images, videos, audio,
/// documents, etc.) can be clicked to preview or open externally before the
/// message is submitted.
@MainActor
final class TerminalStagedImageStore {
    static let shared = TerminalStagedImageStore()

    struct StagedImage: Equatable, Sendable {
        let url: URL
        let byteSize: Int64
        let mimeType: String?
        let recordedAt: Date
        let isTemporaryCopy: Bool
    }

    private static let maxEntriesPerSurface = 16
    nonisolated static let maxResolvedURLs = 8

    private nonisolated static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp", "svg", "avif", "ico", "icns",
    ]
    private nonisolated static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "webm", "mkv", "avi", "wmv", "flv", "3gp", "mpeg", "mpg",
    ]
    private nonisolated static let audioExtensions: Set<String> = [
        "mp3", "wav", "m4a", "aac", "flac", "ogg", "opus", "aiff", "caf",
    ]
    private nonisolated static let documentExtensions: Set<String> = [
        "pdf", "docx", "xlsx", "pptx", "epub", "csv", "tsv",
    ]

    private var entriesBySurface: [UUID: [StagedImage]] = [:]
    private var lastPasteboardChangeCount: [UUID: Int] = [:]

    /// Record any local files present on a drag-and-drop pasteboard.
    func recordDraggedPasteboard(_ pasteboard: NSPasteboard, forSurface surfaceID: UUID) {
        let urls = extractFileURLs(from: pasteboard)
        if !urls.isEmpty {
            for url in urls {
                recordFileURL(url, forSurface: surfaceID, allowAnyRegularFile: true)
            }
            return
        }
        if let text = pasteboard.string(forType: .string) {
            for url in extractAttachmentURLsFromText(text) {
                recordFileURL(url, forSurface: surfaceID, allowAnyRegularFile: false)
            }
        }
    }

    /// Inspect `pasteboard` (typically `.general`) when the user pastes into a
    /// terminal, recording either referenced files or a temporary PNG preview
    /// copy of raw clipboard image data.
    func recordClipboardIfImage(
        from pasteboard: NSPasteboard = .general,
        forSurface surfaceID: UUID,
        materializeRawImage: Bool = true
    ) {
        let changeCount = pasteboard.changeCount
        guard lastPasteboardChangeCount[surfaceID] != changeCount else { return }
        lastPasteboardChangeCount[surfaceID] = changeCount

        let fileURLs = extractFileURLs(from: pasteboard)
        if !fileURLs.isEmpty {
            for url in fileURLs {
                recordFileURL(url, forSurface: surfaceID, allowAnyRegularFile: true)
            }
            return
        }

        if let text = pasteboard.string(forType: .string) {
            let textURLs = extractAttachmentURLsFromText(text)
            if !textURLs.isEmpty {
                for url in textURLs {
                    recordFileURL(url, forSurface: surfaceID, allowAnyRegularFile: false)
                }
                return
            }
        }

        if materializeRawImage, let materialized = materializeClipboardImage(from: pasteboard) {
            append(materialized, forSurface: surfaceID)
        }
    }

    func snapshotEntries(forSurface surfaceID: UUID) -> [StagedImage] {
        entriesBySurface[surfaceID] ?? []
    }

    func resolve(
        forSurface surfaceID: UUID,
        chip: TerminalAttachmentChip,
        livePasteboard: NSPasteboard? = .general
    ) -> [URL] {
        if let livePasteboard {
            recordClipboardIfImage(
                from: livePasteboard,
                forSurface: surfaceID,
                materializeRawImage: false
            )
        }
        pruneMissingFiles(forSurface: surfaceID)
        let candidates = entriesBySurface[surfaceID] ?? []
        return Self.resolve(entries: candidates, chip: chip)
    }

    /// Pure, off-main-safe matcher for staged attachment entries.
    nonisolated static func resolve(
        entries: [StagedImage],
        chip: TerminalAttachmentChip
    ) -> [URL] {
        let fm = FileManager.default
        let existing = entries.filter { fm.fileExists(atPath: $0.url.path(percentEncoded: false)) }
        guard !existing.isEmpty else { return [] }

        let expectedMime = chip.expectedMimeType
        let expectedCategory = chip.expectedCategory
        let limit = min(max(1, chip.count), maxResolvedURLs)

        let recentFirst = Array(existing.reversed())
        let compatible = recentFirst.filter { entry in
            isCompatible(
                url: entry.url,
                mimeType: entry.mimeType,
                expectedMime: expectedMime,
                expectedCategory: expectedCategory
            )
        }
        guard !compatible.isEmpty else { return [] }

        if let reportedSize = chip.reportedByteSize {
            if let expectedMime {
                let exactMimeAndSize = compatible.filter {
                    $0.mimeType == expectedMime
                        && TerminalAttachmentChip.matchesReportedSize(
                            actualBytes: $0.byteSize,
                            reportedBytes: reportedSize
                        )
                }
                if !exactMimeAndSize.isEmpty {
                    return Array(exactMimeAndSize.prefix(limit)).map(\.url)
                }
            }

            let exactSize = compatible.filter {
                TerminalAttachmentChip.matchesReportedSize(
                    actualBytes: $0.byteSize,
                    reportedBytes: reportedSize
                )
            }
            if !exactSize.isEmpty {
                return Array(exactSize.prefix(limit)).map(\.url)
            }

            // Multi-file attachment: check if the most recent `limit` compatible entries sum to reportedSize.
            if limit > 1, compatible.count >= limit {
                let slice = Array(compatible.prefix(limit))
                let total = slice.reduce(Int64(0)) { $0 + $1.byteSize }
                if TerminalAttachmentChip.matchesReportedSize(actualBytes: total, reportedBytes: reportedSize) {
                    return slice.reversed().map(\.url)
                }
            }

            // For explicit file attachments with a reported byte size, do not
            // blindly open an unrelated file of a different size; allow the
            // caller to fall back to `.user_uploaded/` or no-op safely.
            if case let .stagedMedia(sourceKind, _) = chip.kind, sourceKind == "file" {
                return []
            }
        }

        if let expectedMime {
            let mimeMatches = compatible.filter { $0.mimeType == expectedMime }
            if !mimeMatches.isEmpty {
                return Array(mimeMatches.prefix(limit)).map(\.url)
            }
        }

        return Array(compatible.prefix(limit)).reversed().map(\.url)
    }

    func forgetSurface(_ surfaceID: UUID) {
        lastPasteboardChangeCount.removeValue(forKey: surfaceID)
        guard let removed = entriesBySurface.removeValue(forKey: surfaceID) else { return }
        for entry in removed where entry.isTemporaryCopy {
            try? FileManager.default.removeItem(at: entry.url)
        }
    }

    func forgetSurface(_ surfaceIDString: String) {
        guard let uuid = UUID(uuidString: surfaceIDString) else { return }
        forgetSurface(uuid)
    }

    /// Record a staged local file entry (also used directly by unit tests).
    func recordFileURL(
        _ url: URL,
        forSurface surfaceID: UUID,
        now: Date = Date(),
        allowAnyRegularFile: Bool = false
    ) {
        guard url.isFileURL else { return }
        // Construct a native Swift file URL to avoid propagating bridged NSURLs.
        let standardizedPath = url.standardizedFileURL.path(percentEncoded: false)
        guard !standardizedPath.isEmpty else { return }
        let standardized = URL(fileURLWithPath: standardizedPath)
        guard FileManager.default.fileExists(atPath: standardizedPath),
              allowAnyRegularFile || Self.isSupportedMediaURL(standardized) else {
            return
        }
        let values = try? standardized.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values?.isRegularFile != false else { return }
        let byteSize = Int64(values?.fileSize ?? 0)
        guard byteSize > 0 else { return }

        append(
            StagedImage(
                url: standardized,
                byteSize: byteSize,
                mimeType: Self.mimeType(for: standardized),
                recordedAt: now,
                isTemporaryCopy: false
            ),
            forSurface: surfaceID
        )
    }

    private func append(_ entry: StagedImage, forSurface surfaceID: UUID) {
        var list = entriesBySurface[surfaceID] ?? []
        if let existingIndex = list.firstIndex(where: { $0.url == entry.url }) {
            let previous = list.remove(at: existingIndex)
            if previous.isTemporaryCopy && previous.url != entry.url {
                try? FileManager.default.removeItem(at: previous.url)
            }
        }
        list.append(entry)
        while list.count > Self.maxEntriesPerSurface {
            let evicted = list.removeFirst()
            if evicted.isTemporaryCopy {
                try? FileManager.default.removeItem(at: evicted.url)
            }
        }
        entriesBySurface[surfaceID] = list
    }

    private func pruneMissingFiles(forSurface surfaceID: UUID) {
        guard var list = entriesBySurface[surfaceID] else { return }
        list.removeAll { !FileManager.default.fileExists(atPath: $0.url.path(percentEncoded: false)) }
        entriesBySurface[surfaceID] = list
    }

    private func extractFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else {
            return []
        }
        return objects.compactMap { raw in
            guard raw.isFileURL else { return nil }
            let path = raw.standardizedFileURL.path(percentEncoded: false)
            guard !path.isEmpty else { return nil }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else {
                return nil
            }
            return URL(fileURLWithPath: path)
        }
    }

    private func extractAttachmentURLsFromText(_ rawText: String) -> [URL] {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count < 4096 else { return [] }
        var candidates: [String] = [trimmed]
        for line in trimmed.split(whereSeparator: \.isNewline) {
            let item = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            if !item.isEmpty, item != trimmed {
                candidates.append(item)
            }
        }
        var urls: [URL] = []
        var seen: Set<String> = []
        for candidate in candidates {
            let unquoted = unquotePath(candidate)
            let expanded = (unquoted as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { continue }
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            let path = url.path(percentEncoded: false)
            guard Self.isSupportedMediaURL(url),
                  FileManager.default.fileExists(atPath: path),
                  seen.insert(path).inserted else {
                continue
            }
            urls.append(URL(fileURLWithPath: path))
        }
        return urls
    }

    private func unquotePath(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if (text.hasPrefix("'") && text.hasSuffix("'"))
            || (text.hasPrefix("\"") && text.hasSuffix("\"")),
           text.count >= 2 {
            text = String(text.dropFirst().dropLast())
        }
        // Unescape shell-escaped spaces (e.g. from terminal drag-and-drop).
        return text.replacingOccurrences(of: "\\ ", with: " ")
    }

    private func materializeClipboardImage(from pasteboard: NSPasteboard) -> StagedImage? {
        let directTypes: [(NSPasteboard.PasteboardType, String, String)] = [
            (.png, "png", "image/png"),
            (NSPasteboard.PasteboardType(UTType.jpeg.identifier), "jpg", "image/jpeg"),
            (NSPasteboard.PasteboardType(UTType.webP.identifier), "webp", "image/webp"),
            (NSPasteboard.PasteboardType(UTType.gif.identifier), "gif", "image/gif"),
        ]
        for (pbType, ext, mime) in directTypes {
            if let data = pasteboard.data(forType: pbType), !data.isEmpty {
                return writeTempImage(data: data, fileExtension: ext, mimeType: mime)
            }
        }
        if let tiffData = pasteboard.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiffData),
           let pngData = rep.representation(using: .png, properties: [:]),
           !pngData.isEmpty {
            return writeTempImage(data: pngData, fileExtension: "png", mimeType: "image/png")
        }
        return nil
    }

    private func writeTempImage(data: Data, fileExtension: String, mimeType: String) -> StagedImage? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AdeckTerminalImagePreviews", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let filePath = directory
                .appendingPathComponent("staged-\(UUID().uuidString).\(fileExtension)")
                .standardizedFileURL
                .path(percentEncoded: false)
            let fileURL = URL(fileURLWithPath: filePath)
            try data.write(to: fileURL, options: .atomic)
            return StagedImage(
                url: fileURL,
                byteSize: Int64(data.count),
                mimeType: mimeType,
                recordedAt: Date(),
                isTemporaryCopy: true
            )
        } catch {
            return nil
        }
    }

    nonisolated static func isSupportedMediaURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty else { return false }
        if imageExtensions.contains(ext)
            || videoExtensions.contains(ext)
            || audioExtensions.contains(ext)
            || documentExtensions.contains(ext) {
            return true
        }
        if let type = UTType(filenameExtension: ext) {
            return type.conforms(to: .image)
                || type.conforms(to: .movie)
                || type.conforms(to: .video)
                || type.conforms(to: .audio)
                || type.conforms(to: .pdf)
        }
        return false
    }

    nonisolated static func mimeType(for url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "tif", "tiff": return "image/tiff"
        case "bmp": return "image/bmp"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "icns": return "image/icns"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "m4v": return "video/x-m4v"
        case "webm": return "video/webm"
        case "mkv": return "video/x-matroska"
        case "avi": return "video/x-msvideo"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "m4a": return "audio/mp4"
        case "aac": return "audio/aac"
        case "flac": return "audio/flac"
        case "ogg": return "audio/ogg"
        case "pdf": return "application/pdf"
        default:
            return UTType(filenameExtension: ext)?.preferredMIMEType?.lowercased()
        }
    }

    nonisolated static func mediaCategory(
        for url: URL,
        mimeType: String?
    ) -> TerminalAttachmentChip.MediaCategory {
        let fromMime = TerminalAttachmentChip.category(forMimeType: mimeType)
        if fromMime != .any { return fromMime }
        let ext = url.pathExtension.lowercased()
        if imageExtensions.contains(ext) { return .image }
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .audio }
        if documentExtensions.contains(ext) { return .document }
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .image) { return .image }
            if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
            if type.conforms(to: .audio) { return .audio }
            if type.conforms(to: .pdf) { return .document }
        }
        return .any
    }

    nonisolated static func isCompatible(
        url: URL,
        mimeType: String?,
        expectedMime: String?,
        expectedCategory: TerminalAttachmentChip.MediaCategory
    ) -> Bool {
        let candidateMime = (mimeType ?? Self.mimeType(for: url))?.lowercased()
        let candidateCategory = mediaCategory(for: url, mimeType: candidateMime)

        if let expectedMime, !expectedMime.isEmpty {
            let expectedLower = expectedMime.lowercased()
            if let candidateMime, !candidateMime.isEmpty {
                if candidateMime == expectedLower {
                    return true
                }
                let expectedPrimary = expectedLower.split(separator: "/").first
                let candidatePrimary = candidateMime.split(separator: "/").first
                if let expectedPrimary, let candidatePrimary {
                    return expectedPrimary == candidatePrimary
                }
            }
            if expectedCategory != .any && candidateCategory != .any {
                return candidateCategory == expectedCategory
            }
            return true
        }

        if expectedCategory != .any {
            return candidateCategory == expectedCategory
        }
        return true
    }
}

/// Resolves a clicked Antigravity attachment chip in a terminal surface into
/// concrete local file URL(s) that `FilePreviewController` can either preview
/// in-process or hand off asynchronously to the system opener.
enum TerminalAntigravityImageResolver {
    struct ResolutionContext: Sendable {
        let stagedEntries: [TerminalStagedImageStore.StagedImage]
        let transcriptPath: String?
        let uploadedDirectory: String?
    }

    @MainActor
    static func captureContext(
        forSurface surfaceID: UUID,
        livePasteboard: NSPasteboard? = .general
    ) -> ResolutionContext {
        if let livePasteboard {
            TerminalStagedImageStore.shared.recordClipboardIfImage(
                from: livePasteboard,
                forSurface: surfaceID,
                materializeRawImage: false
            )
        }
        let entries = TerminalStagedImageStore.shared.snapshotEntries(forSurface: surfaceID)
        let paths = activeSessionPaths(forSurfaceID: surfaceID)
        return ResolutionContext(
            stagedEntries: entries,
            transcriptPath: paths?.transcriptPath,
            uploadedDirectory: paths?.uploadedDirectory
        )
    }

    /// Runs transcript and filesystem resolution off the main actor so clicking
    /// an attachment chip can never stall the terminal UI.
    nonisolated static func resolveOffMain(
        chip: TerminalAttachmentChip,
        rowsAbove: [String],
        context: ResolutionContext
    ) async -> [URL] {
        await Task.detached(priority: .userInitiated) {
            resolve(chip: chip, rowsAbove: rowsAbove, context: context)
        }.value
    }

    nonisolated static func resolve(
        chip: TerminalAttachmentChip,
        rowsAbove: [String],
        context: ResolutionContext
    ) -> [URL] {
        switch chip.kind {
        case .stagedMedia:
            let staged = TerminalStagedImageStore.resolve(entries: context.stagedEntries, chip: chip)
            if !staged.isEmpty {
                return staged
            }
            // Fallback: if the user already pressed Return or restarted Adeck,
            // check the active Antigravity session's `.user_uploaded/` directory.
            if let uploadedDirectory = context.uploadedDirectory {
                return resolveFromUploadedDirectory(
                    chip: chip,
                    uploadedDirectory: uploadedDirectory
                )
            }
            return []

        case .sentMedia:
            guard let transcriptPath = context.transcriptPath,
                  let uploadedDirectory = context.uploadedDirectory else {
                return TerminalStagedImageStore.resolve(entries: context.stagedEntries, chip: chip)
            }
            return resolveSentImages(
                chip: chip,
                rowsAbove: rowsAbove,
                transcriptPath: transcriptPath,
                uploadedDirectory: uploadedDirectory
            )
        }
    }

    /// Pure resolution helper for sent Antigravity message attachments (images,
    /// videos, audio, documents, or arbitrary uploaded files).
    nonisolated static func resolveSentImages(
        chip: TerminalAttachmentChip,
        rowsAbove: [String],
        transcriptPath: String,
        uploadedDirectory: String
    ) -> [URL] {
        let limit = min(max(1, chip.count), TerminalStagedImageStore.maxResolvedURLs)
        let rawTurns = AdeckDaemonAgentClient.parseAgyMediaTurnsSync(path: transcriptPath)

        // Antigravity CLI renders sent video/audio/document chips with the same
        // `N image(s)` label as images (e.g. `1 image(s) (3.9 MB)` for an `.mp4`).
        // Try strict category matching first, and when a sent `image` chip
        // matches a turn by prompt text or byte size whose media is a video or
        // other uploaded file, allow matching across all media categories.
        let allowCategoryRelaxation: Bool = {
            if case .sentMedia(let category) = chip.kind, category == .image {
                return true
            }
            return false
        }()

        let strictTurns: [(text: String, urls: [URL])] = rawTurns.compactMap { turn in
            let compatibleURLs = existingCompatibleURLs(from: turn.media, chip: chip, ignoreCategory: false)
            guard !compatibleURLs.isEmpty else { return nil }
            return (text: turn.text, urls: Array(compatibleURLs.prefix(TerminalStagedImageStore.maxResolvedURLs)))
        }
        let allTurns: [(text: String, urls: [URL])] = allowCategoryRelaxation
            ? rawTurns.compactMap { turn in
                let urls = existingCompatibleURLs(from: turn.media, chip: chip, ignoreCategory: true)
                guard !urls.isEmpty else { return nil }
                return (text: turn.text, urls: Array(urls.prefix(TerminalStagedImageStore.maxResolvedURLs)))
            }
            : strictTurns

        func matchTurnByPrompt(in candidates: [(text: String, urls: [URL])], normalizedSnippet: String) -> [URL]? {
            let matchingTurns = candidates.reversed().filter { turn in
                let normalizedTurn = normalizeForMatch(turn.text)
                return !normalizedTurn.isEmpty && (
                    normalizedTurn == normalizedSnippet
                        || normalizedTurn.hasPrefix(normalizedSnippet)
                        || normalizedSnippet.hasPrefix(normalizedTurn)
                        || normalizedTurn.contains(normalizedSnippet)
                )
            }
            guard !matchingTurns.isEmpty else { return nil }
            if let reportedSize = chip.reportedByteSize {
                for turn in matchingTurns where turn.urls.count == chip.count {
                    let totalBytes = turn.urls.reduce(Int64(0)) { $0 + fileSize(of: $1) }
                    if TerminalAttachmentChip.matchesReportedSize(actualBytes: totalBytes, reportedBytes: reportedSize) {
                        return Array(turn.urls.prefix(limit))
                    }
                }
            }
            if let exactCount = matchingTurns.first(where: { $0.urls.count == chip.count }) {
                return Array(exactCount.urls.prefix(limit))
            }
            return Array(matchingTurns[0].urls.prefix(limit))
        }

        func matchTurnBySize(in candidates: [(text: String, urls: [URL])], reportedSize: Int64) -> [URL]? {
            for turn in candidates.reversed() where turn.urls.count == chip.count {
                let totalBytes = turn.urls.reduce(Int64(0)) { $0 + fileSize(of: $1) }
                if TerminalAttachmentChip.matchesReportedSize(actualBytes: totalBytes, reportedBytes: reportedSize) {
                    return Array(turn.urls.prefix(limit))
                }
            }
            return nil
        }

        // 1. Match by the user prompt text immediately above the attachment row.
        if let promptSnippet = TerminalAttachmentChip.extractPrecedingPrompt(rowsAbove: rowsAbove) {
            let normalizedSnippet = normalizeForMatch(promptSnippet)
            if !normalizedSnippet.isEmpty {
                if let matched = matchTurnByPrompt(in: strictTurns, normalizedSnippet: normalizedSnippet) {
                    return matched
                }
                if allowCategoryRelaxation,
                   let matched = matchTurnByPrompt(in: allTurns, normalizedSnippet: normalizedSnippet) {
                    return matched
                }
            }
        }

        // 2. Match by reported byte size across turns with matching count.
        if let reportedSize = chip.reportedByteSize {
            if let matched = matchTurnBySize(in: strictTurns, reportedSize: reportedSize) {
                return matched
            }
            if allowCategoryRelaxation,
               let matched = matchTurnBySize(in: allTurns, reportedSize: reportedSize) {
                return matched
            }
        }

        // 3. Fallback: match directly inside `.user_uploaded/` by type & file size.
        let uploaded = resolveFromUploadedDirectory(
            chip: chip,
            uploadedDirectory: uploadedDirectory,
            ignoreCategory: false
        )
        if !uploaded.isEmpty {
            return uploaded
        }
        if allowCategoryRelaxation {
            let relaxedUploaded = resolveFromUploadedDirectory(
                chip: chip,
                uploadedDirectory: uploadedDirectory,
                ignoreCategory: true
            )
            if !relaxedUploaded.isEmpty {
                return relaxedUploaded
            }
        }

        // 4. Last resort: only fall back to the latest compatible turn when no
        // reported size contradicts it.
        if chip.reportedByteSize == nil {
            if let latestTurn = strictTurns.last {
                return Array(latestTurn.urls.prefix(limit))
            }
            if allowCategoryRelaxation, let latestAny = allTurns.last {
                return Array(latestAny.urls.prefix(limit))
            }
        }
        return []
    }

    private struct UploadedFileCandidate {
        let url: URL
        let size: Int64
        let mtime: Date
        let mimeType: String?
    }

    private nonisolated static func resolveFromUploadedDirectory(
        chip: TerminalAttachmentChip,
        uploadedDirectory: String,
        ignoreCategory: Bool = false
    ) -> [URL] {
        let fm = FileManager.default
        let dirURL = URL(fileURLWithPath: uploadedDirectory, isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let expectedMime = ignoreCategory ? nil : chip.expectedMimeType
        let expectedCategory: TerminalAttachmentChip.MediaCategory = ignoreCategory ? .any : chip.expectedCategory
        let limit = min(max(1, chip.count), TerminalStagedImageStore.maxResolvedURLs)

        let files: [UploadedFileCandidate] = items.compactMap { rawURL in
            let path = rawURL.standardizedFileURL.path(percentEncoded: false)
            guard !path.isEmpty else { return nil }
            let url = URL(fileURLWithPath: path)
            guard let values = try? rawURL.resourceValues(
                      forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
                  ),
                  values.isRegularFile != false else {
                return nil
            }
            let mime = TerminalStagedImageStore.mimeType(for: url)
            guard TerminalStagedImageStore.isCompatible(
                url: url,
                mimeType: mime,
                expectedMime: expectedMime,
                expectedCategory: expectedCategory
            ) else {
                return nil
            }
            return UploadedFileCandidate(
                url: url,
                size: Int64(values.fileSize ?? 0),
                mtime: values.contentModificationDate ?? .distantPast,
                mimeType: mime
            )
        }
        .sorted { $0.mtime > $1.mtime }

        guard !files.isEmpty else { return [] }

        if let reportedSize = chip.reportedByteSize {
            if let expectedMime {
                let exactMimeAndSize = files.filter {
                    $0.mimeType == expectedMime
                        && TerminalAttachmentChip.matchesReportedSize(
                            actualBytes: $0.size,
                            reportedBytes: reportedSize
                        )
                }
                if !exactMimeAndSize.isEmpty {
                    return Array(exactMimeAndSize.prefix(limit)).map(\.url)
                }
            }

            let sizeMatches = files.filter {
                TerminalAttachmentChip.matchesReportedSize(actualBytes: $0.size, reportedBytes: reportedSize)
            }
            if !sizeMatches.isEmpty {
                return Array(sizeMatches.prefix(limit)).map(\.url)
            }

            if limit > 1, files.count >= limit {
                let slice = Array(files.prefix(limit))
                let total = slice.reduce(Int64(0)) { $0 + $1.size }
                if TerminalAttachmentChip.matchesReportedSize(actualBytes: total, reportedBytes: reportedSize) {
                    return slice.reversed().map(\.url)
                }
            }

            // Do not blindly open a wrong-sized file when the chip gave an explicit size.
            return []
        }

        return Array(files.prefix(limit)).reversed().map(\.url)
    }

    @MainActor
    private static func activeSessionPaths(
        forSurfaceID surfaceID: UUID
    ) -> (transcriptPath: String, uploadedDirectory: String)? {
        guard let match = AdeckHUDManager.shared.session(forSurfaceId: surfaceID.uuidString),
              !match.session.isRemote,
              SessionSnapshot.normalizedSupportedSource(match.session.source) == "google-antigravity" else {
            return nil
        }
        guard let conversationId = match.session.realProviderSessionId(sessionId: match.sessionId) else {
            return nil
        }
        let transcriptPath: String
        if let path = match.session.transcriptPath, !path.isEmpty {
            transcriptPath = path
        } else if let located = AdeckDaemonStoreClient.locateTranscript(
            executorID: "agy",
            sessionID: conversationId,
            workspacePath: match.session.cwd
        ) {
            transcriptPath = located
        } else {
            return nil
        }
        guard let range = transcriptPath.range(of: "/.system_generated/") else {
            return nil
        }
        let uploadedDirectory = String(transcriptPath[..<range.lowerBound]) + "/.user_uploaded"
        return (transcriptPath: transcriptPath, uploadedDirectory: uploadedDirectory)
    }

    private nonisolated static func existingCompatibleURLs(
        from items: [AdeckDaemonAgentClient.RawAgyTranscriptMediaItem],
        chip: TerminalAttachmentChip,
        ignoreCategory: Bool = false
    ) -> [URL] {
        let fm = FileManager.default
        return items.compactMap { item in
            let url = URL(fileURLWithPath: item.path).standardizedFileURL
            let path = url.path(percentEncoded: false)
            guard !path.isEmpty, fm.fileExists(atPath: path) else { return nil }
            let normalizedURL = URL(fileURLWithPath: path)
            if ignoreCategory {
                return normalizedURL
            }
            guard TerminalStagedImageStore.isCompatible(
                url: normalizedURL,
                mimeType: item.mimeType,
                expectedMime: chip.expectedMimeType,
                expectedCategory: chip.expectedCategory
            ) else {
                return nil
            }
            return normalizedURL
        }
    }

    private nonisolated static func fileSize(of url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private nonisolated static func normalizeForMatch(_ text: String) -> String {
        text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
