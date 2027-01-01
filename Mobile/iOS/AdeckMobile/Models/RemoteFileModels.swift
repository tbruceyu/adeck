import CryptoKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum RemoteFileLimits {
    /// Files strictly larger than 1 GiB are never transferred.
    static let maxFileBytes: UInt64 = 1 * 1024 * 1024 * 1024
    /// Files at or above 100 MiB use adaptive per-chunk zlib compression for compressible formats.
    static let compressionThresholdBytes: UInt64 = 100 * 1024 * 1024
    static let p2pChunkBytes = 256 * 1024
    static let relayChunkBytes = 192 * 1024
    static let inlineTextPreviewMaxBytes = 512 * 1024
    static let inlineImagePreviewMaxBytes: UInt64 = 50 * 1024 * 1024
    /// Maximum size for a single uploaded video or file attachment (50 MiB).
    static let maxAttachmentUploadBytes: UInt64 = 50 * 1024 * 1024
    /// Maximum combined size for uploaded video/file attachments in one message (100 MiB).
    static let maxMessageAttachmentUploadTotalBytes: UInt64 = 100 * 1024 * 1024
    /// Maximum number of attachments allowed per composer message.
    static let maxAttachmentsPerMessage = 6
}

enum RemoteFileKind: Equatable, Sendable {
    case directory
    case video
    case audio
    case image
    case text
    case pdf
    case office
    case archive
    case other

    var symbolName: String {
        switch self {
        case .directory: "folder.fill"
        case .video: "film.fill"
        case .audio: "waveform"
        case .image: "photo.fill"
        case .text: "doc.text.fill"
        case .pdf: "doc.richtext.fill"
        case .office: "doc.fill"
        case .archive: "doc.zipper"
        case .other: "doc"
        }
    }

    var accentColor: Color {
        switch self {
        case .directory: Theme.accent
        case .video: Color(hex: 0x9B6BFF)
        case .audio: Color(hex: 0xE0569C)
        case .image: Theme.success
        case .text: Color(hex: 0x4FC3F7)
        case .pdf: Theme.danger
        case .office: Color(hex: 0xF08C2E)
        case .archive: Theme.textSecondary
        case .other: Theme.textSecondary
        }
    }

    static func classify(name: String, isDir: Bool, mimeType: String?) -> RemoteFileKind {
        if isDir { return .directory }
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        switch ext {
        case "mp4", "mov", "m4v", "mkv", "avi", "webm", "3gp":
            return .video
        case "ts":
            if mimeType?.lowercased().hasPrefix("video/") == true {
                return .video
            }
            return .text
        case "mp3", "m4a", "wav", "aac", "aiff", "aif", "flac", "ogg", "opus":
            return .audio
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif", "ico":
            return .image
        case "pdf":
            return .pdf
        case "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key":
            return .office
        case "zip", "gz", "gzip", "tgz", "tar", "bz2", "xz", "7z", "rar", "zst", "dmg", "pkg", "ipa":
            return .archive
        case "txt", "md", "markdown", "json", "jsonl", "yaml", "yml", "toml", "xml", "html", "htm",
             "css", "scss", "js", "jsx", "tsx", "swift", "py", "rb", "rs", "go", "zig",
             "c", "h", "cc", "cpp", "hpp", "m", "mm", "java", "kt", "sh", "zsh", "bash", "fish",
             "sql", "csv", "tsv", "log", "env", "ini", "conf", "cfg", "gitignore", "dockerfile",
             "makefile", "cmake", "gradle", "pbxproj", "plist", "xcconfig", "svg":
            return .text
        default:
            break
        }
        let lower = name.lowercased()
        if ["makefile", "dockerfile", "readme", "license", "gemfile", "podfile", "vagrantfile", "cmakelists.txt"].contains(lower) {
            return .text
        }
        if let mime = mimeType?.lowercased() {
            if mime.hasPrefix("video/") { return .video }
            if mime.hasPrefix("audio/") { return .audio }
            if mime.hasPrefix("image/") { return .image }
            if mime == "application/pdf" { return .pdf }
            if mime.hasPrefix("text/") || mime == "application/json" || mime == "application/xml" {
                return .text
            }
        }
        return .other
    }

    static func supportsNativeAVPlayer(name: String) -> Bool {
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "mp3", "m4a", "wav", "aac", "aiff", "aif"].contains(ext)
    }

    static func utTypeIdentifier(forName name: String, mimeType: String?) -> String {
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        if !ext.isEmpty, let utType = UTType(filenameExtension: ext) {
            return utType.identifier
        }
        if let mimeType, let utType = UTType(mimeType: mimeType) {
            return utType.identifier
        }
        return UTType.data.identifier
    }

    static func isCompressibleCandidate(name: String, size: UInt64) -> Bool {
        guard size >= RemoteFileLimits.compressionThresholdBytes else { return false }
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        let incompressible: Set<String> = [
            "mp4", "mov", "m4v", "mkv", "avi", "webm", "ts", "m2ts", "flv", "wmv", "3gp",
            "mp3", "m4a", "aac", "ogg", "opus", "flac", "wma",
            "jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "avif", "jp2",
            "zip", "gz", "gzip", "tgz", "bz2", "xz", "7z", "rar", "zst", "lz4",
            "dmg", "pkg", "ipa", "apk", "jar", "war", "pdf", "woff", "woff2", "br",
        ]
        return !incompressible.contains(ext)
    }
}

struct RemoteFileEntry: Codable, Identifiable, Equatable, Hashable, Sendable {
    let name: String
    let path: String
    let is_dir: Bool
    let hidden: Bool
    let size: UInt64
    let mtime: Double
    let mime_type: String?
    let transferable: Bool

    var id: String { path }

    var kind: RemoteFileKind {
        RemoteFileKind.classify(name: name, isDir: is_dir, mimeType: mime_type)
    }

    var isOverLimit: Bool {
        !is_dir && (!transferable || size > RemoteFileLimits.maxFileBytes)
    }

    var willAttemptCompression: Bool {
        !is_dir && !isOverLimit && RemoteFileKind.isCompressibleCandidate(name: name, size: size)
    }
}

struct RemoteFileListing: Codable, Equatable, Sendable {
    let path: String
    let parent_path: String?
    let total_count: Int
    let has_more: Bool
    let entries: [RemoteFileEntry]
}

struct RemoteFileStat: Codable, Equatable, Sendable {
    let name: String
    let path: String
    let is_dir: Bool
    let size: UInt64
    let mtime: Double
    let mime_type: String?
    let transferable: Bool
    let compressible: Bool

    var kind: RemoteFileKind {
        RemoteFileKind.classify(name: name, isDir: is_dir, mimeType: mime_type)
    }
}

struct RemoteFileChunk: Codable, Equatable, Sendable {
    let path: String
    let offset: UInt64
    let raw_length: Int
    let encoding: String
    let data: String
    let eof: Bool
    let size: UInt64
    let mtime: Double
}

struct RemoteFileDecodedChunk: Equatable, Sendable {
    let path: String
    let offset: UInt64
    let rawData: Data
    let wireBytes: Int
    let wasCompressed: Bool
    let eof: Bool
    let size: UInt64
    let mtime: Double
}

enum RemoteFileCompression {
    static func decompress(payload: Data, encoding: String, expectedRawLength: Int) throws -> Data {
        switch encoding {
        case "raw":
            guard payload.count == expectedRawLength else {
                throw RemoteAPIError(code: "file_changed", status: 0)
            }
            return payload
        case "zlib":
            let decompressed = try (payload as NSData).decompressed(using: .zlib) as Data
            guard decompressed.count == expectedRawLength else {
                throw RemoteAPIError(code: "file_changed", status: 0)
            }
            return decompressed
        default:
            throw RemoteAPIError(code: "network", status: 0)
        }
    }
}

enum RemoteFileBinaryFrame {
    enum Decoded: Equatable, Sendable {
        case chunk(reqID: Int, chunk: RemoteFileDecodedChunk)
        case error(reqID: Int, code: String)
    }

    static func encodeUploadChunk(
        reqID: Int,
        uploadID: String,
        offset: UInt64,
        payload: Data
    ) throws -> Data {
        let meta: [String: Any] = [
            "type": "upload_chunk",
            "req_id": reqID,
            "upload_id": uploadID,
            "offset": NSNumber(value: offset),
        ]
        let metaData = try JSONSerialization.data(withJSONObject: meta)
        var frame = Data(capacity: 4 + metaData.count + payload.count)
        var metaLen = UInt32(metaData.count).bigEndian
        withUnsafeBytes(of: &metaLen) { frame.append(contentsOf: $0) }
        frame.append(metaData)
        frame.append(payload)
        return frame
    }

    static func decode(_ frame: Data) throws -> Decoded {
        guard frame.count >= 4 else { throw RemoteAPIError(code: "network", status: 0) }
        let metaLength = frame.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard metaLength > 0, 4 + metaLength <= frame.count else {
            throw RemoteAPIError(code: "network", status: 0)
        }
        let metaData = frame.subdata(in: 4..<(4 + metaLength))
        guard let meta = try JSONSerialization.jsonObject(with: metaData) as? [String: Any],
              let type = meta["type"] as? String,
              let reqID = meta["req_id"] as? Int else {
            throw RemoteAPIError(code: "network", status: 0)
        }

        if type == "chunk_error" {
            let code = meta["code"] as? String ?? "network"
            return .error(reqID: reqID, code: code)
        }

        guard type == "chunk_data",
              let path = meta["path"] as? String,
              let rawOffset = (meta["offset"] as? NSNumber)?.int64Value, rawOffset >= 0,
              let rawLength = meta["raw_length"] as? Int, rawLength >= 0,
              let encoding = meta["encoding"] as? String,
              let eof = meta["eof"] as? Bool,
              let rawSize = (meta["size"] as? NSNumber)?.int64Value, rawSize >= 0,
              let mtime = (meta["mtime"] as? NSNumber)?.doubleValue else {
            throw RemoteAPIError(code: "network", status: 0)
        }

        let payload = frame.subdata(in: (4 + metaLength)..<frame.count)
        let rawData = try RemoteFileCompression.decompress(
            payload: payload,
            encoding: encoding,
            expectedRawLength: rawLength
        )
        return .chunk(
            reqID: reqID,
            chunk: RemoteFileDecodedChunk(
                path: path,
                offset: UInt64(rawOffset),
                rawData: rawData,
                wireBytes: payload.count,
                wasCompressed: encoding == "zlib",
                eof: eof,
                size: UInt64(rawSize),
                mtime: mtime
            )
        )
    }

    static func decodeRelayPayload(_ payload: [String: Any]) throws -> Decoded {
        guard let type = payload["type"] as? String,
              let reqID = payload["req_id"] as? Int else {
            throw RemoteAPIError(code: "network", status: 0)
        }
        if type == "chunk_error" {
            return .error(reqID: reqID, code: payload["code"] as? String ?? "network")
        }
        guard type == "chunk_data",
              let path = payload["path"] as? String,
              let rawOffset = (payload["offset"] as? NSNumber)?.int64Value, rawOffset >= 0,
              let rawLength = payload["raw_length"] as? Int, rawLength >= 0,
              let encoding = payload["encoding"] as? String,
              let encoded = payload["data"] as? String,
              let wireData = Data(base64Encoded: encoded),
              let eof = payload["eof"] as? Bool,
              let rawSize = (payload["size"] as? NSNumber)?.int64Value, rawSize >= 0,
              let mtime = (payload["mtime"] as? NSNumber)?.doubleValue else {
            throw RemoteAPIError(code: "network", status: 0)
        }
        let rawData = try RemoteFileCompression.decompress(
            payload: wireData,
            encoding: encoding,
            expectedRawLength: rawLength
        )
        return .chunk(
            reqID: reqID,
            chunk: RemoteFileDecodedChunk(
                path: path,
                offset: UInt64(rawOffset),
                rawData: rawData,
                wireBytes: wireData.count,
                wasCompressed: encoding == "zlib",
                eof: eof,
                size: UInt64(rawSize),
                mtime: mtime
            )
        )
    }
}

enum RemoteFileTempStorage {
    static func directory(accountID: String?) -> URL {
        let key = accountID ?? "default"
        let digest = SHA256.hash(data: Data(key.utf8))
        let folder = Array(digest).prefix(12).map { String(format: "%02x", $0) }.joined()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-remote-files", isDirectory: true)
            .appendingPathComponent(folder, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func makeTemporaryFileURL(accountID: String?, filename: String) -> URL {
        let safeName = URL(fileURLWithPath: filename).lastPathComponent
        let sanitized = safeName.isEmpty || safeName == "." || safeName == ".." ? "download" : safeName
        let runDir = directory(accountID: accountID)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        return runDir.appendingPathComponent(sanitized)
    }

    static func cleanupAccountDirectory(accountID: String) {
        let url = directory(accountID: accountID)
        try? FileManager.default.removeItem(at: url)
    }
}
