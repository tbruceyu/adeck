import AudioToolbox
import AdeckHUD
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The kind of preview we can render for a given file. Anything that isn't one
/// of these cases is not previewable and should fall back to the system opener.
enum FilePreviewKind: String, Codable, Equatable, Sendable {
    /// Markdown rendered natively via Winc (`winc-preview` + `winc-typeset`).
    case markdown
    /// Native Winc document / spreadsheet / PDF previews (PDF, DOCX, EPUB, XLSX).
    case document
    /// Local HTML rendered in the system WKWebView (with Winc source editing toggle).
    case html
    /// A raster image rendered natively via Winc (with ImageIO RGBA decode for HEIC/TIFF/ICNS).
    case image
    /// A vector SVG rendered natively via Winc with Source / Split / Preview.
    case svg
    /// Audio file played natively via AVFoundation with waveform scrubbing.
    case audio
    /// Source code / plain text / CSV / TSV / LaTeX opened in Winc (up to 4 GiB).
    case code

    var settingsCategory: FilePreviewCategory {
        switch self {
        case .markdown: .markdown
        case .document: .document
        case .html: .html
        case .image: .image
        case .svg: .svg
        case .audio: .audio
        case .code: .code
        }
    }

    /// Maximum size of a JSON file we allow pretty-printing in memory.
    static let maxFormatJSONBytes = 4 * 1024 * 1024
    /// Source code and plain text files open in the native Winc editor, which
    /// streams files above 16 MiB via disk-backed `LargeText` up to 4 GiB.
    static let maxCodeBytes: Int64 = 4 * 1024 * 1024 * 1024
    /// Self-contained HTML pages (e.g., reports with embedded assets) load
    /// directly via `WKWebView.loadFileURL` without copying strings in Swift.
    static let maxHTMLBytes = 32 * 1024 * 1024
    /// Images larger than this are skipped (opened externally).
    static let maxImageBytes: Int64 = 256 * 1024 * 1024
    /// Binary documents (PDF, DOCX, EPUB, XLSX) up to Winc's 256 MiB ceiling.
    static let maxDocumentBytes: Int64 = 256 * 1024 * 1024
    /// Audio files stream from disk via AVPlayer up to 512 MiB.
    static let maxAudioBytes: Int64 = 512 * 1024 * 1024

    /// Pretty-prints a JSON document with sorted keys and unescaped slashes.
    static func formattedJSON(_ text: String) throws -> String {
        let data = Data(text.utf8)
        let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        let pretty = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        )
        return String(decoding: pretty, as: UTF8.self)
    }

    private static let markdownExtensions = Set(FilePreviewSettings.markdownExtensions)

    private static let documentExtensions = Set(FilePreviewSettings.documentExtensions)

    private static let htmlExtensions = Set(FilePreviewSettings.htmlExtensions)

    /// Raster image formats macOS can decode natively via Winc or `NSImage`.
    private static let imageExtensions = Set(FilePreviewSettings.imageExtensions)

    /// Audio formats playable natively via AVFoundation / Core Audio.
    private static let audioExtensions = Set(FilePreviewSettings.audioExtensions)

    /// Common video container extensions (routed to system playback unless an
    /// in-app previewer is available).
    static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "webm", "mkv", "avi", "wmv", "flv", "3gp", "mpeg", "mpg", "ts", "mts", "m2ts", "ogv",
    ]

    /// True when `url` refers to a video container by extension or UTType.
    static func isVideoURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty else { return false }
        if videoExtensions.contains(ext) { return true }
        if let type = UTType(filenameExtension: ext) {
            return type.conforms(to: .movie) || type.conforms(to: .video)
        }
        return false
    }

    /// Raster image formats decoded natively by Winc's `winc-preview::image`.
    static let wincNativeImageExtensions: Set<String> = [
        "png", "apng", "jpg", "jpeg", "jpe", "jfif", "gif", "webp", "bmp", "dib", "ico", "cur",
    ]

    /// Source / config / plain-text extensions we render with Winc.
    private static let codeExtensions = Set(FilePreviewSettings.codeExtensions)

    /// Filenames (no extension, or dotfiles) we still treat as text.
    private static let textFilenames: Set<String> = [
        "makefile", "dockerfile", "readme", "license", "licence", "authors",
        "changelog", "contributing", "notice", "copying", "todo",
        ".gitignore", ".gitattributes", ".gitconfig", ".editorconfig",
        ".env", ".bashrc", ".zshrc", ".bash_profile", ".profile", ".vimrc",
        ".npmrc", ".prettierrc", ".eslintrc", ".babelrc", ".zshenv",
    ]

    static func settingsFormat(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty,
              markdownExtensions.contains(ext)
                || documentExtensions.contains(ext)
                || htmlExtensions.contains(ext)
                || imageExtensions.contains(ext)
                || ext == "svg"
                || audioExtensions.contains(ext)
                || codeExtensions.contains(ext)
        else { return FilePreviewSettings.otherTextIdentifier }
        return ext
    }

    /// True when the file renders directly inside Winc's native Rust engine.
    static func usesNativeWinc(url: URL, kind: FilePreviewKind) -> Bool {
        switch kind {
        case .markdown, .document, .image, .svg, .code:
            return true
        case .html, .audio:
            return false
        }
    }

    /// Detect the preview kind for a URL, or `nil` if it isn't previewable.
    /// Only existing, regular (non-directory) files are considered.
    static func detect(for url: URL) -> FilePreviewKind? {
        let path = url.path(percentEncoded: false)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }

        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
        let ext = url.pathExtension.lowercased()

        if imageExtensions.contains(ext) {
            return size > 0 && size <= maxImageBytes && isReadableImage(url) ? .image : nil
        }
        if audioExtensions.contains(ext) {
            return size > 0 && size <= maxAudioBytes && isReadableAudio(url) ? .audio : nil
        }
        if documentExtensions.contains(ext) {
            return size <= maxDocumentBytes ? .document : nil
        }
        if ext == "svg" {
            return size <= maxCodeBytes ? .svg : nil
        }
        if htmlExtensions.contains(ext) {
            return size <= Int64(maxHTMLBytes) ? .html : nil
        }
        if markdownExtensions.contains(ext) {
            return size <= maxCodeBytes ? .markdown : nil
        }
        if codeExtensions.contains(ext) {
            return size <= maxCodeBytes ? .code : nil
        }
        if isNonPreviewableMediaOrBinaryExtension(ext) {
            return nil
        }

        // Unknown / no extension: treat well-known names or anything that
        // sniffs as UTF-8 text as code (opened in Winc, supporting LargeText).
        guard size <= maxCodeBytes else { return nil }
        let name = url.lastPathComponent.lowercased()
        if textFilenames.contains(name) { return .code }
        if looksLikeText(url) { return .code }
        return nil
    }

    /// Stat and a possible 8 KB sniff — never run this on the main actor.
    static func detectOffMain(for url: URL) async -> FilePreviewKind? {
        await Task.detached(priority: .userInitiated) {
            detect(for: url)
        }.value
    }

    /// True if the file appears to be UTF-8 (or ASCII) text: no NUL bytes in
    /// the first chunk and the sampled bytes decode as UTF-8.
    private static func looksLikeText(_ url: URL, sampleBytes: Int = 8192) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: sampleBytes)) ?? Data()
        if data.isEmpty { return true } // empty file: harmless to show
        if data.contains(0) { return false } // NUL byte => binary
        // Accept if the sample decodes as UTF-8. Trim a possibly-split trailing
        // multibyte sequence before validating.
        if String(data: data, encoding: .utf8) != nil { return true }
        var trimmed = data
        for _ in 0..<3 where !trimmed.isEmpty {
            trimmed.removeLast()
            if String(data: trimmed, encoding: .utf8) != nil { return true }
        }
        return false
    }

    /// Validates image headers off-main so empty, truncated, or misnamed binary
    /// files (such as a video or corrupt payload with an image extension) fall
    /// back safely instead of entering the in-process image decoder.
    private static func isReadableImage(_ url: URL) -> Bool {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(
                  source,
                  0,
                  options as CFDictionary
              ) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else {
            return false
        }
        return width > 0 && height > 0
    }

    /// Validates audio headers off-main so empty, truncated, unsupported, or
    /// misnamed text/binary files fall back safely instead of opening in the
    /// in-app audio player.
    private static func isReadableAudio(_ url: URL) -> Bool {
        var audioFile: AudioFileID?
        let status = AudioFileOpenURL(url as CFURL, .readPermission, 0, &audioFile)
        guard status == noErr, let audioFile else { return false }
        defer { AudioFileClose(audioFile) }

        var streamDesc = AudioStreamBasicDescription()
        var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let formatStatus = AudioFileGetProperty(
            audioFile,
            kAudioFilePropertyDataFormat,
            &propSize,
            &streamDesc
        )
        return formatStatus == noErr
            && streamDesc.mSampleRate > 0
            && streamDesc.mChannelsPerFrame > 0
    }

    /// Rejects audiovisual and binary container extensions before text sniffing
    /// so unsupported videos, audio, and archives always route to the system opener.
    private static func isNonPreviewableMediaOrBinaryExtension(_ ext: String) -> Bool {
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return false }
        return type.conforms(to: .audiovisualContent)
            || type.conforms(to: .audio)
            || type.conforms(to: .movie)
            || type.conforms(to: .video)
            || type.conforms(to: .archive)
            || type.conforms(to: .diskImage)
            || type.conforms(to: .executable)
            || type.conforms(to: .application)
    }
}
