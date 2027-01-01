import Foundation
import ImageIO

struct ALClipboardMetadata: Hashable, Sendable {
    let sourceApp: String?
    let lastCopiedAt: Date?
    let copyCount: Int?

    init(json: [String: Any]) {
        sourceApp = (json["source_app"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        lastCopiedAt = (json["last_copied_at"] as? NSNumber).flatMap {
            $0.doubleValue > 0 ? Date(timeIntervalSince1970: $0.doubleValue) : nil
        }
        copyCount = (json["copy_count"] as? NSNumber).flatMap { $0.intValue > 0 ? $0.intValue : nil }
    }
}

struct ALClipboardContentInfo: Sendable {
    static let textPreviewCharacterLimit = 10_000

    static func previewText(_ payload: String) -> String {
        String(payload.prefix(textPreviewCharacterLimit))
    }

    var characterCount: Int?
    var wordCount: Int?
    var fileURL: URL?
    var byteCount: Int64?
    var pixelWidth: Int?
    var pixelHeight: Int?

    static func load(
        type: ALItem.ClipboardContentType,
        payload: String,
        imageDirectory: String?
    ) -> Self {
        var info = Self()
        switch type {
        case .text:
            info.characterCount = payload.count
            var words = 0
            payload.enumerateSubstrings(in: payload.startIndex..<payload.endIndex, options: .byWords) { _, _, _, _ in
                words += 1
            }
            info.wordCount = words
        case .file:
            guard !payload.isEmpty else { return info }
            info.fileURL = URL(fileURLWithPath: payload)
        case .image:
            guard let imageDirectory, !payload.isEmpty else { return info }
            info.fileURL = URL(fileURLWithPath: imageDirectory, isDirectory: true)
                .appendingPathComponent(payload)
        }

        if let url = info.fileURL {
            // File rows describe the current file; image rows describe the stored PNG.
            if let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]),
                values.isDirectory == false, let size = values.fileSize
            {
                info.byteCount = Int64(size)
            }
            if type == .image,
                let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            {
                info.pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
                info.pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
            }
        }
        return info
    }
}

enum ALClipboardHistoryPagination {
    static let pageSize: UInt64 = 50
    static let prefetchThreshold = 10

    /// Request one extra row so we know whether another page exists without an empty follow-up fetch.
    static func fetchLimit(pageSize: UInt64 = pageSize) -> UInt64 {
        pageSize + 1
    }

    static func slicePage<T>(_ rawRows: [T], pageSize: UInt64 = pageSize) -> (rows: [T], hasMore: Bool) {
        let count = Int(pageSize)
        guard rawRows.count > count else {
            return (rawRows, false)
        }
        return (Array(rawRows.prefix(count)), true)
    }

    static func appendUnique(_ existing: [ALItem], incoming: [ALItem]) -> [ALItem] {
        guard !incoming.isEmpty else { return existing }
        var seen = Set(existing.map(\.id))
        var merged = existing
        merged.reserveCapacity(existing.count + incoming.count)
        for item in incoming where seen.insert(item.id).inserted {
            merged.append(item)
        }
        return merged
    }

    static func shouldLoadMore(
        currentItemID: ALItem.ID,
        items: [ALItem],
        hasMore: Bool,
        isLoading: Bool,
        threshold: Int = prefetchThreshold
    ) -> Bool {
        guard hasMore, !isLoading, !items.isEmpty else { return false }
        guard let index = items.firstIndex(where: { $0.id == currentItemID }) else { return false }
        let triggerIndex = max(0, items.count - max(1, threshold))
        return index >= triggerIndex
    }
}
