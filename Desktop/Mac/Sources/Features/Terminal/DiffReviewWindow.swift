import AppKit
import AdeckHUD
import Combine
import SwiftUI

enum DiffReviewFileStatus: Equatable, Sendable {
    case added
    case changed
    case conflict
    case copied
    case deleted
    case modified
    case new
    case renamed

    var title: LocalizedStringKey {
        switch self {
        case .added: "Added"
        case .changed: "Changed"
        case .conflict: "Conflict"
        case .copied: "Copied"
        case .deleted: "Deleted"
        case .modified: "Modified"
        case .new: "New"
        case .renamed: "Renamed"
        }
    }

    var tint: Color {
        switch self {
        case .added, .new: .green
        case .conflict: .orange
        case .deleted: .red
        case .changed, .copied, .modified, .renamed: AdeckHighlight.foreground
        }
    }

    var symbol: String {
        switch self {
        case .added, .new: "A"
        case .changed, .modified: "M"
        case .conflict: "U"
        case .copied: "C"
        case .deleted: "D"
        case .renamed: "R"
        }
    }
}

enum DiffReviewLayout: String, CaseIterable, Identifiable {
    case inline
    case sideBySide

    var id: Self { self }
}

enum DiffReviewMetrics {
    static let minimumWindowSize = NSSize(width: 760, height: 480)
    static let minimumNavigationWidth: CGFloat = 200
    static let maximumNavigationWidth: CGFloat = 420
    static let minimumEditorWidth: CGFloat = 480
    static let minimumSideBySideEditorWidth: CGFloat = 640
    static let windowScreenMargin: CGFloat = 24

    static func navigationWidth(for availableWidth: CGFloat) -> CGFloat {
        min(max(availableWidth * 0.21, 220), 300)
    }

    static func clampedNavigationWidth(
        _ proposedWidth: CGFloat,
        for availableWidth: CGFloat
    ) -> CGFloat {
        let maxAllowed = min(
            maximumNavigationWidth,
            max(minimumNavigationWidth, availableWidth - minimumEditorWidth)
        )
        return min(max(proposedWidth, minimumNavigationWidth), maxAllowed)
    }

    static func effectiveLayout(
        preferred: DiffReviewLayout,
        editorWidth: CGFloat
    ) -> DiffReviewLayout {
        guard preferred == .sideBySide else { return .inline }
        return editorWidth >= minimumSideBySideEditorWidth ? .sideBySide : .inline
    }

    static func splitPaneWidths(for availableWidth: CGFloat) -> (left: CGFloat, right: CGFloat) {
        let usableWidth = max(availableWidth - 1, 0)
        let left = floor(usableWidth / 2)
        let right = max(usableWidth - left, 0)
        return (left, right)
    }

    static func splitColumnContentWidth(
        forPaneWidth paneWidth: CGFloat,
        maximumLineLength: Int
    ) -> CGFloat {
        let codeWidth = CGFloat(min(max(maximumLineLength, 1), 320)) * 7.2
        return max(paneWidth, codeWidth + 92)
    }

    static func editorWidth(
        for availableWidth: CGFloat,
        maximumLineLength: Int,
        layout: DiffReviewLayout
    ) -> CGFloat {
        let codeWidth = CGFloat(min(max(maximumLineLength, 1), 320)) * 7.2
        switch layout {
        case .inline:
            return max(availableWidth, codeWidth + 142)
        case .sideBySide:
            let panes = splitPaneWidths(for: availableWidth)
            let leftWidth = splitColumnContentWidth(
                forPaneWidth: panes.left,
                maximumLineLength: maximumLineLength
            )
            let rightWidth = splitColumnContentWidth(
                forPaneWidth: panes.right,
                maximumLineLength: maximumLineLength
            )
            return leftWidth + rightWidth + 1
        }
    }

    static func splitDocumentHeight(for document: DiffReviewDocument) -> CGFloat {
        let hunksHeight = document.hunks.reduce(CGFloat(0)) { total, hunk in
            total
                + DiffReviewCodeMetrics.hunkTopPadding
                + DiffReviewCodeMetrics.hunkHeaderHeight
                + CGFloat(hunk.splitRows.count) * DiffReviewCodeMetrics.rowHeight
        }
        return hunksHeight + DiffReviewCodeMetrics.bottomPadding
    }

    static func splitHunkYOffset(
        for hunkID: String,
        in document: DiffReviewDocument
    ) -> CGFloat? {
        var y: CGFloat = 0
        for hunk in document.hunks {
            if hunk.id == hunkID {
                return y
            }
            y += DiffReviewCodeMetrics.hunkTopPadding
                + DiffReviewCodeMetrics.hunkHeaderHeight
                + CGFloat(hunk.splitRows.count) * DiffReviewCodeMetrics.rowHeight
        }
        return nil
    }

    static func windowFrame(
        visibleFrame: NSRect,
        anchorFrame: NSRect?,
        minSize: NSSize = minimumWindowSize
    ) -> NSRect {
        let horizontalInset = min(windowScreenMargin, max((visibleFrame.width - minSize.width) / 2, 0))
        let verticalInset = min(windowScreenMargin, max((visibleFrame.height - minSize.height) / 2, 0))
        let safeFrame = visibleFrame.insetBy(dx: horizontalInset, dy: verticalInset)
        let availableWidth = max(safeFrame.width, min(visibleFrame.width, minSize.width))
        let availableHeight = max(safeFrame.height, min(visibleFrame.height, minSize.height))

        let targetWidth = min(max(visibleFrame.width * 0.80, 1180), 1560)
        let targetHeight = min(max(visibleFrame.height * 0.82, 680), 960)
        let width = min(max(targetWidth, min(minSize.width, availableWidth)), availableWidth)
        let height = min(max(targetHeight, min(minSize.height, availableHeight)), availableHeight)

        let referenceFrame = anchorFrame ?? visibleFrame
        let proposed = NSRect(
            x: referenceFrame.midX - width / 2,
            y: referenceFrame.midY - height / 2,
            width: width,
            height: height
        )
        return clampedWindowFrame(proposed, within: visibleFrame, minSize: minSize)
    }

    static func clampedWindowFrame(
        _ frame: NSRect,
        within visibleFrame: NSRect,
        minSize: NSSize = minimumWindowSize
    ) -> NSRect {
        let horizontalInset = min(windowScreenMargin, max((visibleFrame.width - minSize.width) / 2, 0))
        let verticalInset = min(windowScreenMargin, max((visibleFrame.height - minSize.height) / 2, 0))
        let safeFrame = visibleFrame.insetBy(dx: horizontalInset, dy: verticalInset)

        let width = min(frame.width, safeFrame.width)
        let height = min(frame.height, safeFrame.height)
        let x = min(max(frame.minX, safeFrame.minX), max(safeFrame.minX, safeFrame.maxX - width))
        let y = min(max(frame.minY, safeFrame.minY), max(safeFrame.minY, safeFrame.maxY - height))
        return NSRect(x: x, y: y, width: width, height: height)
    }
}

enum DiffReviewLineKind: Equatable, Sendable {
    case context
    case addition
    case deletion
    case note
}

struct DiffReviewInlineChange: Equatable, Sendable {
    let start: Int
    let length: Int
}

struct DiffReviewLine: Identifiable, Equatable, Sendable {
    let id: String
    let kind: DiffReviewLineKind
    let oldLineNumber: Int?
    let newLineNumber: Int?
    let text: String
    var inlineChange: DiffReviewInlineChange?
}

struct DiffReviewSplitRow: Identifiable, Equatable, Sendable {
    let id: String
    let original: DiffReviewLine?
    let modified: DiffReviewLine?
}

struct DiffReviewHunk: Identifiable, Equatable, Sendable {
    let id: String
    let header: String
    let lines: [DiffReviewLine]
    let splitRows: [DiffReviewSplitRow]
}

struct DiffReviewDocument: Equatable, Sendable {
    let hunks: [DiffReviewHunk]

    init(patch: String) {
        let rawLines = patch.components(separatedBy: "\n")
        var parsedHunks: [DiffReviewHunk] = []
        var currentID: String?
        var currentHeader = ""
        var currentPrefixWidth = 1
        var currentLines: [DiffReviewLine] = []
        var oldLineNumber = 0
        var newLineNumber = 0

        func finishCurrentHunk() {
            guard let currentID else { return }
            let lines = Self.annotatingInlineChanges(in: currentLines)
            parsedHunks.append(DiffReviewHunk(
                id: currentID,
                header: currentHeader,
                lines: lines,
                splitRows: Self.splitRows(from: lines, hunkID: currentID)
            ))
        }

        for (offset, rawLine) in rawLines.enumerated() {
            if let header = Self.parseHunkHeader(rawLine) {
                finishCurrentHunk()
                currentID = "hunk-\(offset)"
                currentHeader = rawLine
                currentPrefixWidth = header.prefixWidth
                currentLines = []
                oldLineNumber = header.oldStart
                newLineNumber = header.newStart
                continue
            }

            guard let currentID else { continue }
            if offset == rawLines.count - 1, rawLine.isEmpty { continue }

            let lineID = "\(currentID)-line-\(currentLines.count)"
            if currentPrefixWidth > 1 {
                currentLines.append(Self.parseCombinedLine(
                    rawLine,
                    lineID: lineID,
                    prefixWidth: currentPrefixWidth,
                    oldLineNumber: &oldLineNumber,
                    newLineNumber: &newLineNumber
                ))
                continue
            }

            switch rawLine.first {
            case " ":
                currentLines.append(DiffReviewLine(
                    id: lineID,
                    kind: .context,
                    oldLineNumber: oldLineNumber,
                    newLineNumber: newLineNumber,
                    text: String(rawLine.dropFirst()),
                    inlineChange: nil
                ))
                oldLineNumber += 1
                newLineNumber += 1
            case "+":
                currentLines.append(DiffReviewLine(
                    id: lineID,
                    kind: .addition,
                    oldLineNumber: nil,
                    newLineNumber: newLineNumber,
                    text: String(rawLine.dropFirst()),
                    inlineChange: nil
                ))
                newLineNumber += 1
            case "-":
                currentLines.append(DiffReviewLine(
                    id: lineID,
                    kind: .deletion,
                    oldLineNumber: oldLineNumber,
                    newLineNumber: nil,
                    text: String(rawLine.dropFirst()),
                    inlineChange: nil
                ))
                oldLineNumber += 1
            case "\\":
                currentLines.append(DiffReviewLine(
                    id: lineID,
                    kind: .note,
                    oldLineNumber: nil,
                    newLineNumber: nil,
                    text: rawLine,
                    inlineChange: nil
                ))
            default:
                currentLines.append(DiffReviewLine(
                    id: lineID,
                    kind: .context,
                    oldLineNumber: oldLineNumber,
                    newLineNumber: newLineNumber,
                    text: rawLine,
                    inlineChange: nil
                ))
                oldLineNumber += 1
                newLineNumber += 1
            }
        }
        finishCurrentHunk()
        hunks = parsedHunks
    }

    var additions: Int {
        hunks.reduce(0) { count, hunk in
            count + hunk.lines.count(where: { $0.kind == .addition })
        }
    }

    var deletions: Int {
        hunks.reduce(0) { count, hunk in
            count + hunk.lines.count(where: { $0.kind == .deletion })
        }
    }

    var maximumLineLength: Int {
        hunks.lazy
            .flatMap(\.lines)
            .map(\.text.count)
            .max() ?? 0
    }

    var maximumVisualLineLength: Int {
        hunks.lazy
            .flatMap(\.lines)
            .map(Self.visualWidth(of:))
            .max() ?? 0
    }

    private static func visualWidth(of line: DiffReviewLine) -> Int {
        var width = 0
        for scalar in line.text.unicodeScalars {
            if scalar == "\t" {
                width += 4
            } else if scalar.isASCII {
                width += 1
            } else {
                width += 2
            }
        }
        return width
    }

    private static func parseHunkHeader(
        _ line: String
    ) -> (oldStart: Int, newStart: Int, prefixWidth: Int)? {
        guard line.hasPrefix("@@") else { return nil }
        let fields = line.split(separator: " ", omittingEmptySubsequences: true)
        guard let marker = fields.first,
              marker.count >= 2,
              marker.allSatisfy({ $0 == "@" }) else { return nil }
        let prefixWidth = marker.count - 1
        guard fields.count >= prefixWidth + 2,
              let oldStart = lineStart(in: fields[1], prefix: "-"),
              fields[1...prefixWidth].allSatisfy({ lineStart(in: $0, prefix: "-") != nil }),
              let newStart = lineStart(in: fields[prefixWidth + 1], prefix: "+") else {
            return nil
        }
        return (oldStart, newStart, prefixWidth)
    }

    private static func parseCombinedLine(
        _ rawLine: String,
        lineID: String,
        prefixWidth: Int,
        oldLineNumber: inout Int,
        newLineNumber: inout Int
    ) -> DiffReviewLine {
        if rawLine.first == "\\" {
            return DiffReviewLine(
                id: lineID,
                kind: .note,
                oldLineNumber: nil,
                newLineNumber: nil,
                text: rawLine,
                inlineChange: nil
            )
        }

        guard rawLine.count >= prefixWidth else {
            let line = DiffReviewLine(
                id: lineID,
                kind: .context,
                oldLineNumber: oldLineNumber,
                newLineNumber: newLineNumber,
                text: rawLine,
                inlineChange: nil
            )
            oldLineNumber += 1
            newLineNumber += 1
            return line
        }

        let prefix = rawLine.prefix(prefixWidth)
        guard prefix.allSatisfy({ $0 == " " || $0 == "+" || $0 == "-" }) else {
            let line = DiffReviewLine(
                id: lineID,
                kind: .context,
                oldLineNumber: oldLineNumber,
                newLineNumber: newLineNumber,
                text: rawLine,
                inlineChange: nil
            )
            oldLineNumber += 1
            newLineNumber += 1
            return line
        }

        let text = String(rawLine.dropFirst(prefixWidth))
        if prefix.contains("-") {
            let removedFromFirstParent = prefix.first == "-"
            let line = DiffReviewLine(
                id: lineID,
                kind: .deletion,
                oldLineNumber: removedFromFirstParent ? oldLineNumber : nil,
                newLineNumber: nil,
                text: text,
                inlineChange: nil
            )
            if removedFromFirstParent {
                oldLineNumber += 1
            }
            return line
        }

        if prefix.contains("+") {
            let line = DiffReviewLine(
                id: lineID,
                kind: .addition,
                oldLineNumber: nil,
                newLineNumber: newLineNumber,
                text: text,
                inlineChange: nil
            )
            if prefix.first == " " {
                oldLineNumber += 1
            }
            newLineNumber += 1
            return line
        }

        let line = DiffReviewLine(
            id: lineID,
            kind: .context,
            oldLineNumber: oldLineNumber,
            newLineNumber: newLineNumber,
            text: text,
            inlineChange: nil
        )
        oldLineNumber += 1
        newLineNumber += 1
        return line
    }

    private static func lineStart(in field: Substring, prefix: Character) -> Int? {
        guard field.first == prefix else { return nil }
        return Int(field.dropFirst().split(separator: ",", maxSplits: 1)[0])
    }

    private static func annotatingInlineChanges(in input: [DiffReviewLine]) -> [DiffReviewLine] {
        var lines = input
        var index = 0
        while index < lines.count {
            guard lines[index].kind == .deletion else {
                index += 1
                continue
            }

            let deletionStart = index
            while index < lines.count, lines[index].kind == .deletion {
                index += 1
            }
            let additionStart = index
            while index < lines.count, lines[index].kind == .addition {
                index += 1
            }

            let pairCount = min(additionStart - deletionStart, index - additionStart)
            guard pairCount > 0 else { continue }
            for pairOffset in 0..<pairCount {
                let deletionIndex = deletionStart + pairOffset
                let additionIndex = additionStart + pairOffset
                let changes = inlineChanges(
                    original: lines[deletionIndex].text,
                    modified: lines[additionIndex].text
                )
                lines[deletionIndex].inlineChange = changes.original
                lines[additionIndex].inlineChange = changes.modified
            }
        }
        return lines
    }

    private static func inlineChanges(
        original: String,
        modified: String
    ) -> (original: DiffReviewInlineChange?, modified: DiffReviewInlineChange?) {
        let originalCharacters = Array(original)
        let modifiedCharacters = Array(modified)
        var prefixLength = 0
        while prefixLength < min(originalCharacters.count, modifiedCharacters.count),
              originalCharacters[prefixLength] == modifiedCharacters[prefixLength] {
            prefixLength += 1
        }

        var suffixLength = 0
        while suffixLength < originalCharacters.count - prefixLength,
              suffixLength < modifiedCharacters.count - prefixLength,
              originalCharacters[originalCharacters.count - suffixLength - 1]
                == modifiedCharacters[modifiedCharacters.count - suffixLength - 1] {
            suffixLength += 1
        }

        let originalLength = originalCharacters.count - prefixLength - suffixLength
        let modifiedLength = modifiedCharacters.count - prefixLength - suffixLength
        return (
            originalLength > 0
                ? DiffReviewInlineChange(start: prefixLength, length: originalLength)
                : nil,
            modifiedLength > 0
                ? DiffReviewInlineChange(start: prefixLength, length: modifiedLength)
                : nil
        )
    }

    private static func splitRows(
        from lines: [DiffReviewLine],
        hunkID: String
    ) -> [DiffReviewSplitRow] {
        var rows: [DiffReviewSplitRow] = []
        var index = 0
        while index < lines.count {
            if lines[index].kind == .deletion {
                let deletionStart = index
                while index < lines.count, lines[index].kind == .deletion {
                    index += 1
                }
                let additionStart = index
                while index < lines.count, lines[index].kind == .addition {
                    index += 1
                }
                let rowCount = max(additionStart - deletionStart, index - additionStart)
                for rowOffset in 0..<rowCount {
                    let deletionIndex = deletionStart + rowOffset
                    let additionIndex = additionStart + rowOffset
                    rows.append(DiffReviewSplitRow(
                        id: "\(hunkID)-split-\(rows.count)",
                        original: deletionIndex < additionStart ? lines[deletionIndex] : nil,
                        modified: additionIndex < index ? lines[additionIndex] : nil
                    ))
                }
                continue
            }

            if lines[index].kind == .addition {
                rows.append(DiffReviewSplitRow(
                    id: "\(hunkID)-split-\(rows.count)",
                    original: nil,
                    modified: lines[index]
                ))
            } else {
                rows.append(DiffReviewSplitRow(
                    id: "\(hunkID)-split-\(rows.count)",
                    original: lines[index],
                    modified: lines[index]
                ))
            }
            index += 1
        }
        return rows
    }
}

struct DiffReviewContent: Equatable, Sendable {
    let patch: String
    let additions: Int
    let deletions: Int
    let document: DiffReviewDocument
    let oldContent: Data?
    let newContent: Data?

    init(
        patch: String,
        additions: Int? = nil,
        deletions: Int? = nil,
        oldContent: Data? = nil,
        newContent: Data? = nil
    ) {
        let document = DiffReviewDocument(patch: patch)
        self.patch = patch
        self.additions = additions ?? document.additions
        self.deletions = deletions ?? document.deletions
        self.document = document
        self.oldContent = oldContent
        self.newContent = newContent
    }
}

struct DiffReviewPatchContext: Equatable, Hashable, Sendable {
    let workingDirectory: String?
    var remoteEndpoint: RemoteWorkspaceEndpoint? = nil
    /// Chronological patches applied to the same file after this diff within the
    /// same Agent session so earlier turns can unwind disk state before reverse-applying.
    var subsequentPatches: [String] = []

    func resolvedFilePath(for entryPath: String) -> String? {
        let trimmed = entryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/") {
            return (trimmed as NSString).standardizingPath
        }
        guard let workingDirectory, !workingDirectory.isEmpty else { return nil }
        return URL(fileURLWithPath: workingDirectory)
            .appendingPathComponent(trimmed)
            .standardizedFileURL
            .path
    }
}

struct DiffReviewEntryGroupInfo: Equatable, Hashable, Sendable {
    let id: String
    let title: String
    let subtitle: String?
    let detailPath: String?

    init(
        id: String,
        title: String,
        subtitle: String? = nil,
        detailPath: String? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.detailPath = detailPath
    }
}

struct DiffReviewSourceLocation: Equatable, Hashable, Sendable {
    let diffRoot: String
    let repoRelativePath: String
    var remoteEndpoint: RemoteWorkspaceEndpoint? = nil
}

struct DiffReviewCommitDiffRef: Equatable, Hashable, Sendable {
    let repoRoot: String
    let baseRef: String?
    let headRef: String?
    let oldPath: String?
    let newPath: String
    var remoteEndpoint: RemoteWorkspaceEndpoint? = nil
}

struct DiffReviewEntry: Identifiable, Equatable, Sendable {
    let id: String
    let path: String
    let status: DiffReviewFileStatus
    let initialContent: DiffReviewContent?
    let initialStats: DiffReviewEntryStats?
    let group: DiffReviewEntryGroupInfo?
    let sourceLocation: DiffReviewSourceLocation?
    let commitDiffRef: DiffReviewCommitDiffRef?
    let patchContext: DiffReviewPatchContext?

    init(
        id: String,
        path: String,
        status: DiffReviewFileStatus,
        initialContent: DiffReviewContent?,
        initialStats: DiffReviewEntryStats? = nil,
        group: DiffReviewEntryGroupInfo? = nil,
        sourceLocation: DiffReviewSourceLocation? = nil,
        commitDiffRef: DiffReviewCommitDiffRef? = nil,
        patchContext: DiffReviewPatchContext? = nil
    ) {
        self.id = id
        self.path = path
        self.status = status
        self.initialContent = initialContent
        self.initialStats = initialStats
        self.group = group
        self.sourceLocation = sourceLocation
        self.commitDiffRef = commitDiffRef
        self.patchContext = patchContext
    }
}

struct DiffReviewEntrySection: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let subtitle: String?
    let detailPath: String?
    let entries: [DiffReviewEntry]
}

enum DiffReviewEntryGrouping {
    /// Groups diff entries by their `group` metadata while preserving the first-seen
    /// project order. Returns `nil` when entries do not carry group metadata.
    static func sections(from entries: [DiffReviewEntry]) -> [DiffReviewEntrySection]? {
        guard entries.contains(where: { $0.group != nil }) else { return nil }
        var order: [String] = []
        var metadata: [String: DiffReviewEntryGroupInfo] = [:]
        var buckets: [String: [DiffReviewEntry]] = [:]

        for entry in entries {
            let group = entry.group ?? DiffReviewEntryGroupInfo(id: "__default__", title: "")
            if buckets[group.id] == nil {
                order.append(group.id)
                metadata[group.id] = group
                buckets[group.id] = []
            }
            buckets[group.id]?.append(entry)
        }

        return order.compactMap { id in
            guard let info = metadata[id], let items = buckets[id] else { return nil }
            return DiffReviewEntrySection(
                id: id,
                title: info.title,
                subtitle: info.subtitle,
                detailPath: info.detailPath,
                entries: items
            )
        }
    }
}

struct DiffReviewSummary: Equatable, Sendable {
    let files: Int
    let additions: Int
    let deletions: Int
    let isComplete: Bool
}

private struct DiffReviewSearchMatch: Identifiable, Equatable {
    let id: String
    let hunkID: String?
}

private struct DiffReviewSearchResult: Equatable {
    static let empty = DiffReviewSearchResult(matches: [])

    let matches: [DiffReviewSearchMatch]

    var count: Int { matches.count }
}

private struct DiffReviewOrderedSearchMatch: Equatable {
    let entryID: String
    let match: DiffReviewSearchMatch
}

private struct DiffReviewSearchState: Equatable {
    static let empty = DiffReviewSearchState(
        results: [:],
        orderedMatches: []
    )

    let results: [String: DiffReviewSearchResult]
    let orderedMatches: [DiffReviewOrderedSearchMatch]

    var totalMatches: Int { orderedMatches.count }
    var matchingEntryIDs: Set<String> { Set(orderedMatches.map(\.entryID)) }
}

private enum DiffReviewSearch {
    private static func search(
        entry: DiffReviewEntry,
        document: DiffReviewDocument,
        pattern: AgentSessionSearchPattern
    ) -> DiffReviewSearchResult {
        var matches: [DiffReviewSearchMatch] = []
        appendMatches(
            in: entry.path,
            hunkID: document.hunks.first?.id,
            sourceID: "\(entry.id):path",
            pattern: pattern,
            matches: &matches
        )
        for hunk in document.hunks {
            appendMatches(
                in: hunk.header,
                hunkID: hunk.id,
                sourceID: "\(hunk.id):header",
                pattern: pattern,
                matches: &matches
            )
            for line in hunk.lines {
                appendMatches(
                    in: line.text,
                    hunkID: hunk.id,
                    sourceID: line.id,
                    pattern: pattern,
                    matches: &matches
                )
            }
        }
        return DiffReviewSearchResult(matches: matches)
    }

    static func search(
        entries: [DiffReviewEntry],
        contents: [String: DiffReviewContent],
        query: String,
        options: AgentSessionSearchOptions
    ) -> DiffReviewSearchState? {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let pattern = try? AgentSessionSearchPattern(
                query: query,
                options: options
              ) else {
            return nil
        }

        var results: [String: DiffReviewSearchResult] = [:]
        var orderedMatches: [DiffReviewOrderedSearchMatch] = []
        for entry in entries {
            guard let content = contents[entry.id] else {
                continue
            }
            let result = search(
                entry: entry,
                document: content.document,
                pattern: pattern
            )
            guard result.count > 0 else { continue }
            results[entry.id] = result
            orderedMatches.append(contentsOf: result.matches.map {
                DiffReviewOrderedSearchMatch(entryID: entry.id, match: $0)
            })
        }

        return DiffReviewSearchState(
            results: results,
            orderedMatches: orderedMatches
        )
    }

    private static func appendMatches(
        in text: String,
        hunkID: String?,
        sourceID: String,
        pattern: AgentSessionSearchPattern,
        matches: inout [DiffReviewSearchMatch]
    ) {
        guard !text.isEmpty else { return }
        let count = pattern.ranges(in: text).count
        guard count > 0 else { return }
        for ordinal in 0..<count {
            matches.append(DiffReviewSearchMatch(
                id: "\(sourceID):\(ordinal)",
                hunkID: hunkID
            ))
        }
    }
}

struct DiffReviewReconstructedBuffers: Equatable, Sendable {
    let old: Data
    let new: Data
    let oldMissing: Bool
    let newMissing: Bool
}

extension DiffReviewDocument {
    static let maxFullFileContextBytes = 16 * 1024 * 1024

    /// Reconstructs old/new UTF-8 buffers from parsed unified diff hunks so
    /// synthetic patches (without a working-tree file) render safely through
    /// Winc's virtualized diff engine.
    func reconstructedBuffers() -> (old: Data, new: Data) {
        var oldLines: [String] = []
        var newLines: [String] = []
        for (hunkIndex, hunk) in hunks.enumerated() {
            if hunkIndex > 0 {
                oldLines.append(hunk.header)
                newLines.append(hunk.header)
            }
            for line in hunk.lines {
                switch line.kind {
                case .context:
                    oldLines.append(line.text)
                    newLines.append(line.text)
                case .deletion:
                    oldLines.append(line.text)
                case .addition:
                    newLines.append(line.text)
                case .note:
                    break
                }
            }
        }
        let oldStr = oldLines.isEmpty ? "" : oldLines.joined(separator: "\n") + "\n"
        let newStr = newLines.isEmpty ? "" : newLines.joined(separator: "\n") + "\n"
        return (Data(oldStr.utf8), Data(newStr.utf8))
    }

    /// Reconstructs full-file old/new UTF-8 buffers by embedding this patch's hunks
    /// into the current file bytes from disk so Winc renders real file line numbers,
    /// complete syntax context, and auto-folded unchanged regions just like Changes.
    /// Returns `nil` when the disk file is binary/oversized/non-UTF-8 or when any
    /// hunk cannot be reliably located, allowing the caller to fall back cleanly.
    func reconstructedFullFileBuffers(
        status: DiffReviewFileStatus,
        diskBytes: Data,
        subsequentPatches: [String] = []
    ) -> DiffReviewReconstructedBuffers? {
        guard status != .deleted,
              hunks.contains(where: { !$0.lines.isEmpty }),
              diskBytes.count <= Self.maxFullFileContextBytes,
              !Self.looksBinary(diskBytes),
              let fileText = String(data: diskBytes, encoding: .utf8) else {
            return nil
        }

        let (fileLines, lineEnding, hasTrailingNewline) = Self.splitPreservingFormat(fileText)

        func join(_ lines: [String]) -> Data {
            guard !lines.isEmpty else { return Data() }
            let body = lines.joined(separator: lineEnding)
            return Data((hasTrailingNewline ? body + lineEnding : body).utf8)
        }

        // 1. If viewing an earlier turn, unwind later turns' patches for the same file
        //    first so we reconstruct the exact pre/post snapshots for that turn.
        if !subsequentPatches.isEmpty {
            let subsequentDocs = subsequentPatches
                .map(DiffReviewDocument.init(patch:))
                .filter { $0.hunks.contains(where: { !$0.lines.isEmpty }) }
            if !subsequentDocs.isEmpty {
                var postTurnLines: [String]? = fileLines
                for laterDoc in subsequentDocs.reversed() {
                    guard let current = postTurnLines,
                          let unwound = laterDoc.applyHunks(to: current, reverse: true) else {
                        postTurnLines = nil
                        break
                    }
                    postTurnLines = unwound
                }
                if let postTurnLines,
                   let preTurnLines = applyHunks(to: postTurnLines, reverse: true) {
                    return DiffReviewReconstructedBuffers(
                        old: join(preTurnLines),
                        new: join(postTurnLines),
                        oldMissing: status == .added && preTurnLines.isEmpty,
                        newMissing: false
                    )
                }
            }
        }

        // 2. Primary path: reverse-apply this patch (new -> old) onto the current file.
        //    This handles committed changes and unrelated edits elsewhere in the file.
        if let oldLines = applyHunks(to: fileLines, reverse: true) {
            return DiffReviewReconstructedBuffers(
                old: join(oldLines),
                new: join(fileLines),
                oldMissing: status == .added && oldLines.isEmpty,
                newMissing: false
            )
        }

        // 3. Fallback path: forward-apply this patch (old -> new) in case the user
        //    reverted the Agent's changes or switched branches.
        if let newLines = applyHunks(to: fileLines, reverse: false) {
            return DiffReviewReconstructedBuffers(
                old: join(fileLines),
                new: join(newLines),
                oldMissing: status == .added && fileLines.isEmpty,
                newMissing: false
            )
        }

        return nil
    }

    private struct ParsedHunkHeader {
        let oldStart: Int
        let oldCount: Int
        let newStart: Int
        let newCount: Int
        let contextLabel: String?

        var isPotentiallySynthetic: Bool {
            oldStart <= 1 && newStart <= 1 && oldStart != 0
        }
    }

    private static func looksBinary(_ data: Data) -> Bool {
        let probeLength = min(data.count, 8_192)
        guard probeLength > 0 else { return false }
        return data.prefix(probeLength).contains(0)
    }

    private static func splitPreservingFormat(
        _ text: String
    ) -> (lines: [String], lineEnding: String, hasTrailingNewline: Bool) {
        guard !text.isEmpty else { return ([], "\n", false) }
        let lineEnding = text.contains("\r\n") ? "\r\n" : "\n"
        let normalized = lineEnding == "\r\n"
            ? text.replacingOccurrences(of: "\r\n", with: "\n")
            : text
        let hasTrailingNewline = normalized.hasSuffix("\n")
        let body = hasTrailingNewline ? String(normalized.dropLast()) : normalized
        let lines = body.components(separatedBy: "\n")
        return (lines, lineEnding, hasTrailingNewline)
    }

    private static func parseHeaderMetadata(_ header: String) -> ParsedHunkHeader? {
        guard header.hasPrefix("@@") else { return nil }
        let markerCount = header.prefix(while: { $0 == "@" }).count
        guard markerCount >= 2 else { return nil }
        let marker = String(repeating: "@", count: markerCount)
        let afterOpen = header.dropFirst(markerCount)
        guard let closeRange = afterOpen.range(of: marker) else { return nil }
        let rangeBody = afterOpen[..<closeRange.lowerBound]
        let trailing = afterOpen[closeRange.upperBound...]
            .trimmingCharacters(in: .whitespaces)
        let contextLabel = trailing.isEmpty ? nil : trailing

        let fields = rangeBody.split(separator: " ", omittingEmptySubsequences: true)
        guard let oldField = fields.first(where: { $0.hasPrefix("-") }),
              let newField = fields.first(where: { $0.hasPrefix("+") }),
              let oldRange = parseRangeToken(oldField.dropFirst()),
              let newRange = parseRangeToken(newField.dropFirst()) else {
            return nil
        }
        return ParsedHunkHeader(
            oldStart: oldRange.start,
            oldCount: oldRange.count,
            newStart: newRange.start,
            newCount: newRange.count,
            contextLabel: contextLabel
        )
    }

    private static func parseRangeToken(_ token: Substring) -> (start: Int, count: Int)? {
        let parts = token.split(separator: ",", maxSplits: 1)
        guard let start = Int(parts[0]) else { return nil }
        let count = parts.count > 1 ? (Int(parts[1]) ?? 1) : 1
        return (start, count)
    }

    private func applyHunks(to workingLines: [String], reverse: Bool) -> [String]? {
        guard !hunks.isEmpty else { return nil }
        var lines = workingLines

        if reverse {
            // Apply in reverse order so both multi-hunk unified diffs (bottom-to-top)
            // and chronologically concatenated edits (newest-to-oldest) unwind cleanly.
            for hunk in hunks.reversed() {
                guard !hunk.lines.isEmpty else { continue }
                let header = Self.parseHeaderMetadata(hunk.header)
                let preferredStart = max(0, (header?.newStart ?? 1) - 1)
                let isSynthetic = header?.isPotentiallySynthetic ?? true
                let needle = hunk.lines.compactMap { line -> String? in
                    (line.kind == .context || line.kind == .addition) ? line.text : nil
                }
                let replacement = hunk.lines.compactMap { line -> String? in
                    (line.kind == .context || line.kind == .deletion) ? line.text : nil
                }
                guard let match = Self.locateHunk(
                    hunk: hunk,
                    needle: needle,
                    replacement: replacement,
                    in: lines,
                    preferredStart: preferredStart,
                    isSynthetic: isSynthetic,
                    contextLabel: header?.contextLabel
                ) else {
                    return nil
                }
                lines.replaceSubrange(match.range, with: match.replacement)
            }
            return lines
        }

        var lineDelta = 0
        for hunk in hunks {
            guard !hunk.lines.isEmpty else { continue }
            let header = Self.parseHeaderMetadata(hunk.header)
            let rawStart = max(0, (header?.oldStart ?? 1) - 1)
            let isSynthetic = header?.isPotentiallySynthetic ?? true
            let preferredStart = isSynthetic ? rawStart : max(0, rawStart + lineDelta)
            let needle = hunk.lines.compactMap { line -> String? in
                (line.kind == .context || line.kind == .deletion) ? line.text : nil
            }
            let replacement = hunk.lines.compactMap { line -> String? in
                (line.kind == .context || line.kind == .addition) ? line.text : nil
            }
            guard let match = Self.locateHunk(
                hunk: hunk,
                needle: needle,
                replacement: replacement,
                in: lines,
                preferredStart: preferredStart,
                isSynthetic: isSynthetic,
                contextLabel: header?.contextLabel
            ) else {
                return nil
            }
            lines.replaceSubrange(match.range, with: match.replacement)
            lineDelta += match.replacement.count - match.range.count
        }
        return lines
    }

    private static func locateHunk(
        hunk: DiffReviewHunk,
        needle: [String],
        replacement: [String],
        in lines: [String],
        preferredStart: Int,
        isSynthetic: Bool,
        contextLabel: String?
    ) -> (range: Range<Int>, replacement: [String])? {
        if needle.isEmpty {
            if lines.isEmpty {
                return (0..<0, replacement)
            }
            if !isSynthetic {
                let idx = min(max(preferredStart, 0), lines.count)
                return (idx..<idx, replacement)
            }
            return nil
        }

        if let start = findMatchStart(
            needle: needle,
            in: lines,
            preferredStart: preferredStart,
            isSynthetic: isSynthetic,
            contextLabel: contextLabel
        ) {
            return (start..<(start + needle.count), replacement)
        }

        // Fuzz fallback: trim outer context lines only (never drop changed lines)
        // and accept only a unique file match or an exact real-line-number match.
        let effectiveLines = hunk.lines.filter { $0.kind != .note }
        guard let firstChange = effectiveLines.firstIndex(where: { $0.kind != .context }),
              let lastChange = effectiveLines.lastIndex(where: { $0.kind != .context }) else {
            return nil
        }
        let leadingContext = firstChange
        let trailingContext = effectiveLines.count - 1 - lastChange
        guard leadingContext > 0 || trailingContext > 0 else { return nil }

        for totalTrim in 1...(leadingContext + trailingContext) {
            let minTop = max(0, totalTrim - trailingContext)
            let maxTop = min(totalTrim, leadingContext)
            for trimTop in minTop...maxTop {
                let trimBottom = totalTrim - trimTop
                guard trimTop < needle.count - trimBottom,
                      trimTop <= replacement.count - trimBottom else {
                    continue
                }
                let trimmedNeedle = Array(needle[trimTop..<(needle.count - trimBottom)])
                let trimmedReplacement = Array(replacement[trimTop..<(replacement.count - trimBottom)])
                guard trimmedNeedle.count >= 2
                        || trimmedNeedle[0].trimmingCharacters(in: .whitespaces).count >= 12 else {
                    continue
                }

                let adjustedStart = preferredStart + trimTop
                if !isSynthetic,
                   adjustedStart >= 0,
                   adjustedStart + trimmedNeedle.count <= lines.count,
                   matchesExact(lines, at: adjustedStart, needle: trimmedNeedle) {
                    return (adjustedStart..<(adjustedStart + trimmedNeedle.count), trimmedReplacement)
                }

                let exactMatches = allExactMatchStarts(needle: trimmedNeedle, in: lines)
                if exactMatches.count == 1 {
                    let start = exactMatches[0]
                    return (start..<(start + trimmedNeedle.count), trimmedReplacement)
                }
            }
        }

        return nil
    }

    private static func findMatchStart(
        needle: [String],
        in lines: [String],
        preferredStart: Int,
        isSynthetic: Bool,
        contextLabel: String?
    ) -> Int? {
        guard !needle.isEmpty, needle.count <= lines.count else { return nil }

        if preferredStart >= 0,
           preferredStart + needle.count <= lines.count,
           matchesExact(lines, at: preferredStart, needle: needle) {
            return preferredStart
        }

        var candidates = allExactMatchStarts(needle: needle, in: lines)
        if candidates.isEmpty {
            candidates = allTrimmedTrailingWhitespaceMatchStarts(needle: needle, in: lines)
        }
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 {
            return candidates[0]
        }

        if let contextLabel, !contextLabel.isEmpty {
            let narrowed = candidates.filter { idx in
                let searchStart = max(0, idx - 200)
                for lineIdx in stride(from: idx - 1, through: searchStart, by: -1) {
                    if lines[lineIdx].contains(contextLabel) {
                        return true
                    }
                }
                return false
            }
            if !narrowed.isEmpty {
                candidates = narrowed
            }
            if candidates.count == 1 {
                return candidates[0]
            }
        }

        if !isSynthetic {
            return candidates.min { abs($0 - preferredStart) < abs($1 - preferredStart) }
        }

        // For synthetic headers (line 1) with multiple matches, require at least
        // 2 lines so a generic single line (such as "}" or "return true") is never
        // placed onto an unrelated location in the file.
        guard needle.count >= 2 else { return nil }
        return candidates.min { abs($0 - preferredStart) < abs($1 - preferredStart) }
    }

    private static func allExactMatchStarts(needle: [String], in lines: [String]) -> [Int] {
        guard !needle.isEmpty, needle.count <= lines.count else { return [] }
        let first = needle[0]
        let maxStart = lines.count - needle.count
        var matches: [Int] = []
        for idx in 0...maxStart where lines[idx] == first {
            if matchesExact(lines, at: idx, needle: needle) {
                matches.append(idx)
            }
        }
        return matches
    }

    private static func matchesExact(_ lines: [String], at start: Int, needle: [String]) -> Bool {
        for offset in 0..<needle.count {
            if lines[start + offset] != needle[offset] {
                return false
            }
        }
        return true
    }

    private static func allTrimmedTrailingWhitespaceMatchStarts(
        needle: [String],
        in lines: [String]
    ) -> [Int] {
        guard !needle.isEmpty, needle.count <= lines.count else { return [] }
        let trimmedNeedle = needle.map(trimTrailingWhitespace)
        let first = trimmedNeedle[0]
        let maxStart = lines.count - needle.count
        var matches: [Int] = []
        for idx in 0...maxStart where trimTrailingWhitespace(lines[idx]) == first {
            var matched = true
            for offset in 1..<trimmedNeedle.count {
                if trimTrailingWhitespace(lines[idx + offset]) != trimmedNeedle[offset] {
                    matched = false
                    break
                }
            }
            if matched {
                matches.append(idx)
            }
        }
        return matches
    }

    private static func trimTrailingWhitespace(_ line: String) -> Substring {
        var end = line.endIndex
        while end > line.startIndex {
            let prev = line.index(before: end)
            let ch = line[prev]
            if ch == " " || ch == "\t" {
                end = prev
            } else {
                break
            }
        }
        return line[..<end]
    }
}

struct DiffReviewEntryStats: Equatable, Sendable {
    let additions: Int
    let deletions: Int
}

@MainActor
final class DiffReviewViewModel: ObservableObject {
    typealias ContentLoader = @Sendable (DiffReviewEntry) async -> DiffReviewContent

    @Published private(set) var sourceTitle = ""
    @Published private(set) var entries: [DiffReviewEntry] = []
    @Published private(set) var selectedID: String?
    @Published private(set) var contents: [String: DiffReviewContent] = [:]
    @Published private(set) var statsByID: [String: DiffReviewEntryStats] = [:]
    @Published private(set) var fileSizesByID: [String: Int64] = [:]
    @Published private(set) var statsLoaded = false
    @Published private(set) var loadingIDs: Set<String> = []
    @Published var searchQuery = ""
    @Published var searchOptions = AgentSessionSearchOptions()
    /// Hook set by `DiffReviewWindow` so window-level `⌘C` fallback copies the
    /// active image preview when no text responder holds focus/selection.
    var onCopyActiveImage: (() -> Bool)?
    @Published private(set) var liveChangesModel: ChangesSidebarModel?

    var onFileSaved: (@MainActor () -> Void)?
    weak var activeEditorController: WincEditorController?

    private var loader: ContentLoader?
    private var loadTasks: [String: Task<Void, Never>] = [:]
    private var statsTask: Task<Void, Never>?
    private var liveChangesCancellable: AnyCancellable?
    private var generation = UUID()

    deinit {
        loadTasks.values.forEach { $0.cancel() }
        statsTask?.cancel()
        liveChangesCancellable?.cancel()
    }

    /// Releases cached diff payloads, tasks, and model references when the window closes.
    func clear() {
        loadTasks.values.forEach { $0.cancel() }
        loadTasks.removeAll()
        statsTask?.cancel()
        statsTask = nil
        liveChangesCancellable?.cancel()
        liveChangesCancellable = nil
        generation = UUID()
        sourceTitle = ""
        entries = []
        selectedID = nil
        contents = [:]
        statsByID = [:]
        fileSizesByID = [:]
        statsLoaded = false
        loadingIDs = []
        searchQuery = ""
        liveChangesModel = nil
        loader = nil
        onFileSaved = nil
        activeEditorController = nil
    }

    var usesWorkingTreeFiles: Bool {
        entries.contains { $0.sourceLocation != nil }
    }

    var usesDirectGitObjects: Bool {
        entries.contains { $0.commitDiffRef != nil }
    }

    var selectedEntry: DiffReviewEntry? {
        entries.first { $0.id == selectedID }
    }

    var selectedContent: DiffReviewContent? {
        guard let selectedID else { return nil }
        return contents[selectedID]
    }

    var summary: DiffReviewSummary {
        if usesWorkingTreeFiles || usesDirectGitObjects || !statsByID.isEmpty {
            var additions = 0
            var deletions = 0
            for entry in entries {
                if let content = contents[entry.id] {
                    additions += content.additions
                    deletions += content.deletions
                } else if let stats = statsByID[entry.id] {
                    additions += stats.additions
                    deletions += stats.deletions
                }
            }
            return DiffReviewSummary(
                files: entries.count,
                additions: additions,
                deletions: deletions,
                isComplete: statsLoaded
            )
        }
        return DiffReviewSummary(
            files: entries.count,
            additions: contents.values.reduce(0) { $0 + $1.additions },
            deletions: contents.values.reduce(0) { $0 + $1.deletions },
            isComplete: contents.count == entries.count
        )
    }

    func configure(
        sourceTitle: String,
        entries: [DiffReviewEntry],
        selectedID: String,
        loader: ContentLoader?,
        onFileSaved: (@MainActor () -> Void)? = nil,
        liveChangesModel: ChangesSidebarModel? = nil,
        initialSearchQuery: String = "",
        initialSearchOptions: AgentSessionSearchOptions = AgentSessionSearchOptions()
    ) {
        loadTasks.values.forEach { $0.cancel() }
        loadTasks.removeAll()
        statsTask?.cancel()
        statsTask = nil
        liveChangesCancellable?.cancel()
        liveChangesCancellable = nil
        generation = UUID()
        self.liveChangesModel = liveChangesModel
        self.sourceTitle = sourceTitle
        self.entries = entries
        self.loader = loader
        self.onFileSaved = onFileSaved
        contents = Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            entry.initialContent.map { (entry.id, $0) }
        })
        statsByID = Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            entry.initialStats.map { (entry.id, $0) }
        })
        fileSizesByID = [:]
        statsLoaded = !entries.contains { $0.sourceLocation != nil }
        loadingIDs = []
        self.selectedID = entries.contains(where: { $0.id == selectedID })
            ? selectedID
            : entries.first?.id
        searchQuery = initialSearchQuery
        searchOptions = initialSearchOptions

        if let liveChangesModel {
            liveChangesModel.selectedEntryID = self.selectedID
            liveChangesCancellable = liveChangesModel.$projectScans
                .dropFirst()
                .sink { [weak self] _ in
                    self?.syncFromLiveChangesModel()
                }
        }

        if usesWorkingTreeFiles {
            // Avoid eagerly running `git diff` across every file on open; instead
            // collect lightweight `--numstat` counts and stat(2) file sizes off-main.
            refreshStats()
        } else if !usesDirectGitObjects, let selectedID = self.selectedID {
            // Load only the initially selected entry instead of spawning a git
            // subprocess for every file in a large commit or stash.
            loadIfNeeded(selectedID)
        }
    }

    private func syncFromLiveChangesModel() {
        guard let live = liveChangesModel else { return }
        let updatedTitle = live.currentDiffSourceTitle()
        if sourceTitle != updatedTitle {
            sourceTitle = updatedTitle
        }
        let updatedEntries = live.currentDiffReviewEntries()
        if entries != updatedEntries {
            entries = updatedEntries
            if let current = selectedID, !updatedEntries.contains(where: { $0.id == current }) {
                selectedID = updatedEntries.first?.id
                live.selectedEntryID = selectedID
            } else if selectedID == nil {
                selectedID = updatedEntries.first?.id
                live.selectedEntryID = selectedID
            }
            refreshStats()
        }
    }

    func refreshStats() {
        guard usesWorkingTreeFiles else { return }
        statsTask?.cancel()
        let currentGeneration = generation
        let snapshotEntries = entries
        statsTask = Task { [weak self] in
            let computed = await Task.detached(priority: .utility) {
                var numstatsByRoot: [String: [String: (additions: Int, deletions: Int)]] = [:]
                var statsResult: [String: DiffReviewEntryStats] = [:]
                var sizesResult: [String: Int64] = [:]
                let fm = FileManager.default

                for entry in snapshotEntries {
                    guard let loc = entry.sourceLocation else { continue }
                    let rootStats: [String: (additions: Int, deletions: Int)]
                    if let cached = numstatsByRoot[loc.diffRoot] {
                        rootStats = cached
                    } else {
                        let fetched = ChangesSidebarModel.numstatByPath(cwd: loc.diffRoot)
                        numstatsByRoot[loc.diffRoot] = fetched
                        rootStats = fetched
                    }
                    if let pair = rootStats[loc.repoRelativePath] {
                        statsResult[entry.id] = DiffReviewEntryStats(
                            additions: pair.additions,
                            deletions: pair.deletions
                        )
                    }
                    let fullPath = URL(fileURLWithPath: loc.diffRoot)
                        .appendingPathComponent(loc.repoRelativePath).path
                    if let attrs = try? fm.attributesOfItem(atPath: fullPath),
                       let size = attrs[.size] as? NSNumber {
                        sizesResult[entry.id] = size.int64Value
                    }
                }
                return (statsResult, sizesResult)
            }.value

            guard !Task.isCancelled,
                  let self,
                  self.generation == currentGeneration else { return }
            self.statsByID = computed.0
            self.fileSizesByID = computed.1
            self.statsLoaded = true
        }
    }

    func select(_ id: String) {
        guard entries.contains(where: { $0.id == id }) else { return }
        selectedID = id
        liveChangesModel?.selectedEntryID = id
        if !usesWorkingTreeFiles && !usesDirectGitObjects {
            loadIfNeeded(id)
        }
    }

    func content(for id: String) -> DiffReviewContent? {
        contents[id]
    }

    func stats(for id: String) -> DiffReviewEntryStats? {
        if let content = contents[id] {
            return DiffReviewEntryStats(additions: content.additions, deletions: content.deletions)
        }
        return statsByID[id]
    }

    func fileSize(for id: String) -> Int64? {
        fileSizesByID[id]
    }

    private func loadIfNeeded(_ id: String) {
        guard contents[id] == nil,
              loadTasks[id] == nil,
              let entry = entries.first(where: { $0.id == id }),
              let loader else { return }
        let currentGeneration = generation
        loadingIDs.insert(id)
        loadTasks[id] = Task { [weak self] in
            let content = await loader(entry)
            guard !Task.isCancelled,
                  let self,
                  self.generation == currentGeneration else { return }
            self.contents[id] = content
            self.loadingIDs.remove(id)
            self.loadTasks[id] = nil
        }
    }
}

@MainActor
final class DiffReviewWindowController: NSWindowController, NSWindowDelegate {
    static let shared = DiffReviewWindowController()

    private let viewModel: DiffReviewViewModel
    private var hasPositioned = false
    private var hasUserAdjustedFrame = false
    private var isApplyingProgrammaticFrame = false
    private var lastPositionedVisibleFrame: NSRect?

    init() {
        let viewModel = DiffReviewViewModel()
        self.viewModel = viewModel
        let window = EscapeClosableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        window.identifier = .init(rawValue: "dev.adeck.mac.diffReview")
        window.title = String(localized: "Code Changes")
        window.minSize = DiffReviewMetrics.minimumWindowSize
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        IsolatedPreviewHost.applyChrome(to: window)
        window.delegate = self
        window.onHandleEscape = { [weak self] in
            guard let self else { return false }
            if !self.viewModel.searchQuery.isEmpty {
                self.viewModel.searchQuery = ""
                return true
            }
            return false
        }
        window.onCopyFallback = { [weak self] in
            self?.viewModel.onCopyActiveImage?() ?? false
        }
    }

    var hasInstalledHostingView: Bool {
        window?.contentView is NSHostingView<DiffReviewWindow>
    }

    func ensureContentViewInstalled(in window: NSWindow) {
        // AppKit initializes a new NSWindow with a default empty NSView as its
        // contentView (non-nil), so check for our hosting view type rather than nil.
        guard !(window.contentView is NSHostingView<DiffReviewWindow>) else { return }
        let hostingView = NSHostingView(rootView: DiffReviewWindow(viewModel: viewModel))
        hostingView.autoresizingMask = [.width, .height]
        window.contentView = hostingView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present(
        sourceTitle: String,
        entries: [DiffReviewEntry],
        selectedID: String,
        initialSearchQuery: String = "",
        initialSearchOptions: AgentSessionSearchOptions = AgentSessionSearchOptions(),
        loader: DiffReviewViewModel.ContentLoader? = nil,
        onFileSaved: (@MainActor () -> Void)? = nil,
        liveChangesModel: ChangesSidebarModel? = nil,
        over anchor: NSWindow? = nil
    ) {
        guard !entries.isEmpty else { return }
        if EmbeddedToolTabManager.shared.openDiffReview(
            EmbeddedDiffReviewPayload(
                sourceTitle: sourceTitle,
                entries: entries,
                selectedID: selectedID,
                initialSearchQuery: initialSearchQuery,
                initialSearchOptions: initialSearchOptions,
                loader: loader,
                onFileSaved: onFileSaved,
                liveChangesModel: liveChangesModel
            ),
            over: anchor
        ) {
            return
        }
        presentInFloatingWindow(
            sourceTitle: sourceTitle,
            entries: entries,
            selectedID: selectedID,
            initialSearchQuery: initialSearchQuery,
            initialSearchOptions: initialSearchOptions,
            loader: loader,
            onFileSaved: onFileSaved,
            liveChangesModel: liveChangesModel,
            over: anchor
        )
    }

    func presentInFloatingWindow(
        sourceTitle: String,
        entries: [DiffReviewEntry],
        selectedID: String,
        initialSearchQuery: String = "",
        initialSearchOptions: AgentSessionSearchOptions = AgentSessionSearchOptions(),
        loader: DiffReviewViewModel.ContentLoader? = nil,
        onFileSaved: (@MainActor () -> Void)? = nil,
        liveChangesModel: ChangesSidebarModel? = nil,
        over anchor: NSWindow? = nil
    ) {
        guard !entries.isEmpty, let window else { return }
        IsolatedPreviewHost.applyChrome(to: window)
        viewModel.configure(
            sourceTitle: sourceTitle,
            entries: entries,
            selectedID: selectedID,
            loader: loader,
            onFileSaved: onFileSaved,
            liveChangesModel: liveChangesModel,
            initialSearchQuery: initialSearchQuery,
            initialSearchOptions: initialSearchOptions
        )
        ensureContentViewInstalled(in: window)
        NSApp.activate(ignoringOtherApps: true)
        positionIfNeeded(window, over: anchor)
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let controller = viewModel.activeEditorController,
              controller.snapshot.isDirty else {
            return true
        }
        let fileName = viewModel.selectedEntry.map {
            ($0.path as NSString).lastPathComponent
        } ?? ""
        return Self.confirmDiscardOrSave(
            fileName: fileName,
            save: { controller.save() }
        )
    }

    func windowWillClose(_ notification: Notification) {
        viewModel.clear()
        // Tear down the SwiftUI hierarchy so the 3 embedded WincEditorController
        // instances, Rust handles, and diff caches are freed while the window is closed.
        window?.contentView = nil
    }

    static func confirmDiscardOrSave(
        fileName: String,
        save: () -> Bool
    ) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            format: String(localized: "Save changes to \"%@\"?"),
            fileName
        )
        alert.informativeText = String(
            localized: "Your edits will be lost if you don't save them."
        )
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Don't Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return save()
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard !isApplyingProgrammaticFrame else { return }
        hasUserAdjustedFrame = true
    }

    func windowDidMove(_ notification: Notification) {
        guard !isApplyingProgrammaticFrame, window?.isVisible == true else { return }
        hasUserAdjustedFrame = true
    }

    private func positionIfNeeded(_ window: NSWindow, over anchor: NSWindow?) {
        let anchor = anchor === window ? nil : anchor
        let visibleFrame = anchor?.screen?.visibleFrame
            ?? window.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame

        guard let visibleFrame else {
            if !hasPositioned {
                window.center()
                hasPositioned = true
            }
            return
        }

        if !hasPositioned || (!hasUserAdjustedFrame && lastPositionedVisibleFrame != visibleFrame) {
            let frame = DiffReviewMetrics.windowFrame(
                visibleFrame: visibleFrame,
                anchorFrame: anchor?.frame,
                minSize: window.minSize
            )
            applyProgrammaticFrame(frame, to: window)
            hasPositioned = true
            lastPositionedVisibleFrame = visibleFrame
        } else {
            let clamped = DiffReviewMetrics.clampedWindowFrame(
                window.frame,
                within: visibleFrame,
                minSize: window.minSize
            )
            if clamped != window.frame {
                applyProgrammaticFrame(clamped, to: window)
            }
        }
    }

    private func applyProgrammaticFrame(_ frame: NSRect, to window: NSWindow) {
        isApplyingProgrammaticFrame = true
        defer { isApplyingProgrammaticFrame = false }
        window.setFrame(frame, display: true)
    }
}

private enum DiffReviewImageDiffMode: String, CaseIterable, Identifiable {
    case sideBySide
    case after
    case before

    var id: Self { self }
}

private struct DiffReviewImageMeta: Equatable {
    let width: UInt32
    let height: UInt32
    let fileSize: Int64

    var formattedDimensions: String {
        guard width > 0 && height > 0 else { return "" }
        return "\(width) × \(height)"
    }

    var formattedFileSize: String {
        guard fileSize > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    var metadataSummary: String {
        [formattedDimensions, formattedFileSize]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}

private struct DiffReviewImageState {
    var before: DiffReviewImageMeta?
    var after: DiffReviewImageMeta?
    var isLoading = false
    var error: String?
    var displayMode: DiffReviewImageDiffMode = .after

    var hasBothVersions: Bool {
        before != nil && after != nil
    }

    var activeSingleMeta: DiffReviewImageMeta? {
        switch displayMode {
        case .before: before ?? after
        case .after, .sideBySide: after ?? before
        }
    }
}

struct DiffReviewWindow: View {
    private static let largeFileThresholdBytes: Int64 = 16 * 1024 * 1024
    /// Default automatic inline-diff size cap for commit blobs so giant lockfiles
    /// or generated artifacts open instantly with an explicit opt-in override.
    private static let commitDiffAutoThresholdBytes: Int64 = 4 * 1024 * 1024
    private static let supportedImageExtensions: Set<String> = Set(
        FilePreviewSettings.imageExtensions
    ).union(FilePreviewKind.wincNativeImageExtensions)

    static func isImagePath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return !ext.isEmpty && supportedImageExtensions.contains(ext)
    }

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared
    @ObservedObject var viewModel: DiffReviewViewModel
    @ObservedObject private var annotationStore = DiffReviewAnnotationStore.shared
    @StateObject private var editorController = WincEditorController()
    @StateObject private var beforeImageController = WincEditorController()
    @StateObject private var afterImageController = WincEditorController()
    @AppStorage("diffReview.layout") private var layout = DiffReviewLayout.sideBySide
    @State private var isReviewInspectorVisible = false
    @State private var searchState = DiffReviewSearchState.empty
    @State private var activeSearchMatchIndex = 0
    @State private var searchError: String?
    @State private var isSidebarVisible = true
    @State private var customNavigationWidth: CGFloat?
    @State private var dragStartNavigationWidth: CGFloat?
    @State private var isHoveringSidebarDivider = false
    @State private var collapsedGroupIDs: Set<String> = []
    @State private var isLoadingEditor = false
    @State private var imageState: DiffReviewImageState?
    @State private var tooLargeCommitDiffBytes: Int64?
    @State private var forceLoadLargeCommitEntryID: String?
    @State private var loadEditorTask: Task<Void, Never>?
    @State private var loadEditorEntryID: String?
    @State private var lastLoadedMemoryDiffKey: String?
    @State private var showSavedToast = false
    @State private var toastMessage: String = ""
    @State private var savedToastTask: Task<Void, Never>?
    @State private var lastEffectiveLayout: DiffReviewLayout = .sideBySide
    @State private var searchFocusTrigger = 0
    @FocusState private var isSearchFieldFocused: Bool

    private var chromePalette: WincChromePalette {
        WincChromePalette.forScheme(colorScheme)
    }

    private var isShowingImagePreview: Bool {
        imageState != nil
    }

    var body: some View {
        GeometryReader { geometry in
            let totalWidth = geometry.size.width
            let sidebarWidth: CGFloat = isSidebarVisible
                ? DiffReviewMetrics.clampedNavigationWidth(
                    customNavigationWidth ?? DiffReviewMetrics.navigationWidth(for: totalWidth),
                    for: totalWidth
                )
                : 0
            let editorWidth = max(totalWidth - sidebarWidth - (isSidebarVisible ? 1 : 0), 0)
            let effectiveLayout = DiffReviewMetrics.effectiveLayout(
                preferred: layout,
                editorWidth: editorWidth
            )

            HStack(spacing: 0) {
                if isSidebarVisible {
                    navigation
                        .frame(width: sidebarWidth)
                    sidebarResizeDivider(
                        currentWidth: sidebarWidth,
                        totalWidth: totalWidth
                    )
                }
                preview(
                    totalWidth: totalWidth,
                    effectiveLayout: effectiveLayout
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if isReviewInspectorVisible && !isShowingImagePreview {
                    Divider()
                    DiffReviewAnnotationsInspectorView(
                        repositoryRoot: activeRepositoryRoot,
                        selectedFilePath: viewModel.selectedEntry?.path,
                        currentCursorLine: Int(max(1, editorController.snapshot.cursorLine)),
                        currentAnchorProvider: { editorController.resolveCurrentLineRange() },
                        onJumpToAnnotation: { annotation in
                            jumpToAnnotation(annotation)
                        }
                    )
                    .frame(width: 300)
                }
            }
            .onChange(of: effectiveLayout) { _, newLayout in
                lastEffectiveLayout = newLayout
                editorController.setLayout(newLayout)
            }
            .floatingBubbleHost(
                scope: .codeOrDiffPreview,
                isEligible: !isShowingImagePreview && viewModel.selectedEntry != nil,
                onTriggerEntry: { bubbleID in
                    if bubbleID == FloatingBubbleID.inlineReviewAnnotation {
                        isReviewInspectorVisible = true
                    }
                }
            )
            .onChange(of: isReviewInspectorVisible) { _, visible in
                if visible {
                    FloatingBubbleCoordinator.shared.noteFeatureUsed(FloatingBubbleID.inlineReviewAnnotation)
                }
            }
            .onAppear {
                lastEffectiveLayout = effectiveLayout
                viewModel.activeEditorController = editorController
                syncEditorContextMenuHooks()
                editorController.onSaved = {
                    if let loc = viewModel.selectedEntry?.sourceLocation,
                       let remoteEndpoint = loc.remoteEndpoint {
                        let remotePath = URL(fileURLWithPath: loc.diffRoot)
                            .appendingPathComponent(loc.repoRelativePath)
                            .path(percentEncoded: false)
                        let cachedURL = RemoteFileCache.shared.localCacheURL(
                            for: remotePath,
                            hostKey: remoteEndpoint.hostKey
                        )
                        Task { @MainActor in
                            _ = await RemoteFileCache.shared.uploadSavedFile(at: cachedURL)
                            viewModel.onFileSaved?()
                            viewModel.refreshStats()
                            flashSavedToast()
                        }
                    } else {
                        viewModel.onFileSaved?()
                        viewModel.refreshStats()
                        flashSavedToast()
                    }
                }
                loadSelectedEntryIntoEditor(effectiveLayout: effectiveLayout)
                updateSearchResult()
                if hasSearchQuery {
                    searchFocusTrigger &+= 1
                }
            }
        }
        .frame(
            minWidth: DiffReviewMetrics.minimumWindowSize.width,
            minHeight: DiffReviewMetrics.minimumWindowSize.height
        )
        .background {
            Group {
                Button("") { selectNextSearchMatch() }
                    .keyboardShortcut("g", modifiers: .command)
                Button("") { selectPreviousSearchMatch() }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                Button("") {
                    lastLoadedMemoryDiffKey = nil
                    loadSelectedEntryIntoEditor(effectiveLayout: lastEffectiveLayout)
                }
                    .keyboardShortcut("r", modifiers: .command)
                if let img = imageState {
                    Button("") { zoomImageDiff(img, factor: 1.2) }
                        .keyboardShortcut("=", modifiers: .command)
                    Button("") { zoomImageDiff(img, factor: 1.2) }
                        .keyboardShortcut("+", modifiers: [.command, .shift])
                    Button("") { zoomImageDiff(img, factor: 1.0 / 1.2) }
                        .keyboardShortcut("-", modifiers: .command)
                    Button("") { resetImageDiffZoom(img, fit: true) }
                        .keyboardShortcut("0", modifiers: .command)
                    Button("") { resetImageDiffZoom(img, fit: false) }
                        .keyboardShortcut("1", modifiers: .command)
                }
            }
            .frame(width: 0, height: 0)
            .opacity(0.001)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .preferredColorScheme(IsolatedPreviewHost.preferredColorScheme)
        .onDisappear {
            loadEditorTask?.cancel()
            savedToastTask?.cancel()
            lastLoadedMemoryDiffKey = nil
            viewModel.onCopyActiveImage = nil
            DiffReviewAnnotationPopoverController.shared.dismiss()
        }
        .onChange(of: viewModel.selectedID) {
            if let groupID = viewModel.selectedEntry?.group?.id {
                collapsedGroupIDs.remove(groupID)
            }
            syncEditorContextMenuHooks()
            loadSelectedEntryIntoEditor(effectiveLayout: lastEffectiveLayout)
        }
        .onChange(of: viewModel.entries) {
            collapsedGroupIDs.removeAll()
            forceLoadLargeCommitEntryID = nil
            syncEditorContextMenuHooks()
            loadSelectedEntryIntoEditor(effectiveLayout: lastEffectiveLayout)
            updateSearchResult(syncToActiveMatch: true)
        }
        .onChange(of: viewModel.contents) {
            if !viewModel.usesWorkingTreeFiles && !viewModel.usesDirectGitObjects {
                updateSearchResult()
            }
        }
        .onChange(of: viewModel.selectedContent) { _, _ in
            if viewModel.selectedEntry?.sourceLocation == nil && viewModel.selectedEntry?.commitDiffRef == nil {
                loadSelectedEntryIntoEditor(effectiveLayout: lastEffectiveLayout)
            }
        }
        .onChange(of: viewModel.searchQuery) {
            updateSearchResult(syncToActiveMatch: true)
        }
        .onChange(of: viewModel.searchOptions) {
            updateSearchResult(syncToActiveMatch: true)
        }
    }

    private func sidebarResizeDivider(
        currentWidth: CGFloat,
        totalWidth: CGFloat
    ) -> some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 7)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        guard hovering != isHoveringSidebarDivider else { return }
                        isHoveringSidebarDivider = hovering
                        if hovering {
                            NSCursor.resizeLeftRight.push()
                        } else {
                            NSCursor.pop()
                        }
                    }
                    .onTapGesture(count: 2) {
                        customNavigationWidth = nil
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                if dragStartNavigationWidth == nil {
                                    dragStartNavigationWidth = currentWidth
                                }
                                let startWidth = dragStartNavigationWidth ?? currentWidth
                                customNavigationWidth = DiffReviewMetrics.clampedNavigationWidth(
                                    startWidth + value.translation.width,
                                    for: totalWidth
                                )
                            }
                            .onEnded { _ in
                                dragStartNavigationWidth = nil
                            }
                    )
            }
            .onDisappear {
                if isHoveringSidebarDivider {
                    isHoveringSidebarDivider = false
                    NSCursor.pop()
                }
            }
    }

    @ViewBuilder
    private var navigation: some View {
        let dirtyID: String? = (!isShowingImagePreview && editorController.snapshot.isDirty)
            ? viewModel.selectedID
            : nil
        let matchCounts = searchState.results.mapValues(\.count)

        if let liveModel = viewModel.liveChangesModel {
            WincGitChangesPanelView(
                model: liveModel,
                mode: .diffReview(
                    selectedID: viewModel.selectedID,
                    dirtyEntryID: dirtyID,
                    loadingIDs: viewModel.loadingIDs,
                    searchPattern: activeSearchPattern,
                    searchMatchCounts: matchCounts,
                    visibleEntryIDs: hasSearchQuery ? Set(visibleEntries.map(\.id)) : nil,
                    fileSizesByID: viewModel.fileSizesByID,
                    onSelectEntryID: { id in
                        selectEntry(id)
                    }
                ),
                hostingWindow: NSApp.keyWindow
            )
        } else {
            WincStaticDiffSidebarView(
                sourceTitle: viewModel.sourceTitle,
                visibleEntries: visibleEntries,
                summary: viewModel.summary,
                selectedID: viewModel.selectedID,
                dirtyEntryID: dirtyID,
                loadingIDs: viewModel.loadingIDs,
                statsForID: { viewModel.stats(for: $0) },
                fileSizeForID: { viewModel.fileSize(for: $0) },
                searchPattern: activeSearchPattern,
                searchMatchCounts: matchCounts,
                onSelectEntryID: { id in
                    selectEntry(id)
                },
                onOpenFile: { entry in
                    guard let loc = entry.sourceLocation else { return }
                    let url = URL(fileURLWithPath: loc.diffRoot)
                        .appendingPathComponent(loc.repoRelativePath)
                    FilePreviewController.shared.present(
                        url: url,
                        over: NSApp.keyWindow,
                        fallbackToSystemOpen: true
                    )
                }
            )
        }
    }

    @ViewBuilder
    private func preview(
        totalWidth: CGFloat,
        effectiveLayout: DiffReviewLayout
    ) -> some View {
        if let entry = viewModel.selectedEntry {
            VStack(alignment: .leading, spacing: 0) {
                previewHeader(
                    entry,
                    totalWidth: totalWidth,
                    effectiveLayout: effectiveLayout
                )
                Divider()
                if entry.status == .conflict,
                   let conflictContext = resolveConflictContext(for: entry) {
                    conflictResolutionBanner(
                        file: conflictContext.file,
                        section: conflictContext.section,
                        liveModel: conflictContext.model
                    )
                    Divider()
                }
                if !isShowingImagePreview {
                    searchToolbar
                    Divider()
                }
                previewContent(
                    entry: entry,
                    effectiveLayout: effectiveLayout
                )
            }
        } else {
            DiffReviewEmptyState(
                icon: "doc.text.magnifyingglass",
                title: "Select a file",
                detail: "Select a file to preview its diff."
            )
        }
    }

    private func resolveConflictContext(
        for entry: DiffReviewEntry
    ) -> (file: GitChangedFile, section: ProjectChangesScan, model: ChangesSidebarModel)? {
        guard let liveModel = viewModel.liveChangesModel,
              let loc = entry.sourceLocation else { return nil }
        for section in liveModel.projectScans where section.worktreeRoot == loc.diffRoot {
            if let file = section.files.first(where: { $0.repoRelativePath == loc.repoRelativePath && $0.isConflict }) {
                return (file, section, liveModel)
            }
        }
        return nil
    }

    private func conflictResolutionBanner(
        file: GitChangedFile,
        section: ProjectChangesScan,
        liveModel: ChangesSidebarModel
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.orange)

            Text(String(localized: "Merge conflict in this file"))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.primary)

            Spacer(minLength: 8)

            Button {
                liveModel.openConflictResolver(
                    for: file,
                    in: section,
                    over: DiffReviewWindowController.shared.window
                )
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.merge")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(String(localized: "Open 3-Way Merge Resolver…"))
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Button(String(localized: "Accept Yours")) {
                liveModel.acceptConflictOurs(file: file, in: section)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button(String(localized: "Accept Theirs")) {
                liveModel.acceptConflictTheirs(file: file, in: section)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button(String(localized: "Mark as Resolved")) {
                liveModel.markConflictResolved(file: file, in: section)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.10))
    }

    private func previewHeader(
        _ entry: DiffReviewEntry,
        totalWidth: CGFloat,
        effectiveLayout: DiffReviewLayout
    ) -> some View {
        let snap = editorController.snapshot
        return HStack(spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    isSidebarVisible.toggle()
                }
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSidebarVisible ? .primary : .secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(
                isSidebarVisible
                    ? String(localized: "Hide file list")
                    : String(localized: "Show file list")
            )
            .accessibilityLabel(
                isSidebarVisible
                    ? String(localized: "Hide file list")
                    : String(localized: "Show file list")
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if let group = entry.group, !group.title.isEmpty {
                        Text(group.title)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(Color.primary.opacity(0.08))
                            )
                            .lineLimit(1)
                    }
                    Text((entry.path as NSString).lastPathComponent)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !isShowingImagePreview && snap.isDirty {
                        Circle()
                            .fill(AdeckHighlight.accent)
                            .frame(width: 6, height: 6)
                    }
                }
                Text(entry.path)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            .frame(minWidth: 0, alignment: .leading)
            .help(resolvedLocalFileURL(for: entry)?.path(percentEncoded: false) ?? entry.path)
            .contextMenu {
                let localURL = resolvedLocalFileURL(for: entry)
                if let localURL {
                    Button {
                        DiffReviewAgentDelivery.copyToClipboard(localURL.path(percentEncoded: false))
                        flashToast(String(localized: "Copied"))
                    } label: {
                        Label(String(localized: "Copy Path"), systemImage: "doc.on.doc")
                    }
                }
                Button {
                    DiffReviewAgentDelivery.copyToClipboard(entry.path)
                    flashToast(String(localized: "Copied"))
                } label: {
                    Label(
                        localURL != nil
                            ? String(localized: "Copy Relative Path")
                            : String(localized: "Copy Path"),
                        systemImage: "doc.on.doc"
                    )
                }
                if let diffText = viewModel.selectedContent?.patch, !diffText.isEmpty {
                    Button {
                        DiffReviewAgentDelivery.copyToClipboard(diffText)
                        flashToast(String(localized: "Copied"))
                    } label: {
                        Label(String(localized: "Copy Diff Patch"), systemImage: "doc.plaintext")
                    }
                }
                if let localURL {
                    Divider()
                    Button {
                        FilePreviewController.shared.present(
                            url: localURL,
                            fallbackToSystemOpen: true
                        )
                    } label: {
                        Label(String(localized: "Open in Preview"), systemImage: "doc.text.magnifyingglass")
                    }
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([localURL])
                    } label: {
                        Label(String(localized: "Reveal in Finder"), systemImage: "folder")
                    }
                    Button {
                        NSWorkspace.shared.open(localURL)
                    } label: {
                        Label(String(localized: "Open with System App"), systemImage: "arrow.up.forward.app")
                    }
                }
                Divider()
                Button {
                    lastLoadedMemoryDiffKey = nil
                    loadSelectedEntryIntoEditor(effectiveLayout: lastEffectiveLayout)
                } label: {
                    Label(String(localized: "Reload from Disk"), systemImage: "arrow.clockwise")
                }
            }

            Spacer(minLength: 8)

            if showSavedToast {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10))
                    Text(toastMessage.isEmpty ? String(localized: "Saved") : toastMessage)
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(.green)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(Color.green.opacity(0.12))
                )
                .transition(.opacity)
            }

            if let img = imageState {
                imageHeaderControls(img)
            } else {

                if snap.canSave && snap.isDirty {
                    Button {
                        _ = editorController.save()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 10.5, weight: .medium))
                            Text("Save")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(AdeckHighlight.solidFill)
                        )
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .help("Save changes (⌘S)")
                }

                if snap.mode.isDiff {
                    wincHunkNavigation(snap)
                        .fixedSize()
                    layoutPicker(
                        totalWidth: totalWidth,
                        effectiveLayout: effectiveLayout
                    )
                    .fixedSize()
                }

                reviewInspectorToggleButton
                    .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(chromePalette.frameBg)
    }

    private var activeRepositoryRoot: String? {
        viewModel.selectedEntry?.sourceLocation?.diffRoot
            ?? viewModel.selectedEntry?.commitDiffRef?.repoRoot
            ?? viewModel.selectedEntry?.patchContext?.workingDirectory
            ?? viewModel.entries.compactMap {
                $0.sourceLocation?.diffRoot
                    ?? $0.commitDiffRef?.repoRoot
                    ?? $0.patchContext?.workingDirectory
            }.first
    }

    private func resolvedLocalFileURL(for entry: DiffReviewEntry?) -> URL? {
        guard let entry else { return nil }
        if let loc = entry.sourceLocation, loc.remoteEndpoint == nil {
            let url = URL(fileURLWithPath: loc.diffRoot)
                .appendingPathComponent(loc.repoRelativePath)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        if let ref = entry.commitDiffRef {
            let url = URL(fileURLWithPath: ref.repoRoot)
                .appendingPathComponent(ref.newPath)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        if let ctx = entry.patchContext,
           ctx.remoteEndpoint == nil,
           let path = ctx.resolvedFilePath(for: entry.path),
           FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if entry.path.hasPrefix("/") {
            let url = URL(fileURLWithPath: entry.path)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    private func jumpToAnnotation(_ annotation: DiffReviewAnnotation) {
        let range = FileLineRange(startLine: annotation.startLine, endLine: annotation.endLine)
        if let match = viewModel.entries.first(where: { $0.path == annotation.filePath }) {
            if viewModel.selectedID != match.id {
                viewModel.select(match.id)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    editorController.highlightLines(range)
                }
            } else {
                editorController.highlightLines(range)
            }
        } else {
            editorController.highlightLines(range)
        }
    }

    private func syncEditorContextMenuHooks() {
        let entry = viewModel.selectedEntry
        let localURL = resolvedLocalFileURL(for: entry)
        editorController.contextFilePath = entry?.path
        editorController.contextAbsoluteFileURL = localURL
        editorController.contextRepositoryRoot = activeRepositoryRoot
        editorController.isReviewInspectorVisible = { isReviewInspectorVisible }
        editorController.onAddAnnotation = { anchor in
            guard let path = viewModel.selectedEntry?.path, !path.isEmpty else { return }
            DiffReviewAnnotationPopoverController.shared.present(
                filePath: path,
                anchor: anchor,
                onSubmitted: {
                    withAnimation(.easeOut(duration: 0.16)) {
                        isReviewInspectorVisible = true
                    }
                }
            )
        }
        editorController.onToggleReviewInspector = {
            withAnimation(.easeOut(duration: 0.16)) {
                isReviewInspectorVisible.toggle()
            }
        }
        editorController.onFindRequested = {
            searchFocusTrigger &+= 1
        }
        editorController.onCopiedLineReference = { _ in
            flashToast(String(localized: "Copied"))
        }
        editorController.onSentSelectionToAgent = { message, _ in
            flashToast(message)
        }
        editorController.onReloadFromDisk = {
            loadSelectedEntryIntoEditor(effectiveLayout: lastEffectiveLayout)
        }
        editorController.onOpenWithSystemApp = localURL.map { url in
            { NSWorkspace.shared.open(url) }
        }

        // Also wire media context menu hooks on image diff controllers.
        for imgCtrl in [beforeImageController, afterImageController] {
            imgCtrl.contextFilePath = entry?.path
            imgCtrl.contextAbsoluteFileURL = localURL
            imgCtrl.contextRepositoryRoot = activeRepositoryRoot
            imgCtrl.onCopiedLineReference = { _ in
                flashToast(String(localized: "Copied"))
            }
            imgCtrl.onReloadFromDisk = {
                loadSelectedEntryIntoEditor(effectiveLayout: lastEffectiveLayout)
            }
            imgCtrl.onOpenWithSystemApp = localURL.map { url in
                { NSWorkspace.shared.open(url) }
            }
        }
        viewModel.onCopyActiveImage = {
            guard let img = imageState else { return false }
            return activeSingleImageController(img).copyPreviewImage()
        }
    }

    private func presentInlineAnnotationAtCaret() {
        guard !isShowingImagePreview,
              let path = viewModel.selectedEntry?.path,
              !path.isEmpty,
              let anchor = editorController.makeAnnotationAnchor(at: nil) else {
            return
        }
        DiffReviewAnnotationPopoverController.shared.present(
            filePath: path,
            anchor: anchor,
            onSubmitted: {
                withAnimation(.easeOut(duration: 0.16)) {
                    isReviewInspectorVisible = true
                }
            }
        )
    }

    private var reviewInspectorToggleButton: some View {
        let pendingCount = annotationStore.unresolvedAnnotations(inFilePaths: nil).count
        return Button {
            withAnimation(.easeOut(duration: 0.16)) {
                isReviewInspectorVisible.toggle()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isReviewInspectorVisible ? "text.bubble.fill" : "text.bubble")
                    .font(.system(size: 10.5, weight: .medium))
                Text(String(localized: "Review Notes"))
                    .font(.system(size: 10.5, weight: .medium))
                if pendingCount > 0 {
                    Text("\(pendingCount)")
                        .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 0.5)
                        .background(Capsule().fill(AdeckHighlight.solidFill))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isReviewInspectorVisible ? AdeckHighlight.accent.opacity(0.16) : Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(
                        isReviewInspectorVisible ? AdeckHighlight.accent.opacity(0.45) : Color.primary.opacity(0.08),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .help(String(localized: "Toggle review notes (right-click or ⌘⇧C to annotate)"))
    }

    private var searchToolbar: some View {
        let snap = editorController.snapshot
        let useEngineCounts = viewModel.usesWorkingTreeFiles || snap.searchMatches > 0
        let totalMatches: Int = useEngineCounts
            ? Int(snap.searchMatches)
            : searchState.totalMatches
        let currentPosition: Int = useEngineCounts
            ? (snap.searchCurrent >= 0 ? snap.searchCurrent + 1 : (totalMatches > 0 ? 1 : 0))
            : activeSearchPosition
        let effectiveError: String? = snap.searchHasError
            ? String(localized: "Invalid regular expression")
            : searchError

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                TextField("Search preview", text: $viewModel.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .focused($isSearchFieldFocused)
                    .autoFocusOnAppear(
                        $isSearchFieldFocused,
                        enabled: hasSearchQuery,
                        trigger: searchFocusTrigger
                    )
                    .onSubmit { selectNextSearchMatch() }
                    .layoutPriority(1)

                AgentSearchOptionButton(
                    label: "Aa",
                    tooltip: "Match Case",
                    isEnabled: $viewModel.searchOptions.matchCase
                )
                AgentSearchOptionButton(
                    label: "ab",
                    tooltip: "Match Whole Word",
                    showsWholeWordBracket: true,
                    isEnabled: $viewModel.searchOptions.matchWholeWord
                )
                AgentSearchOptionButton(
                    label: ".*",
                    tooltip: "Use Regular Expression",
                    isEnabled: $viewModel.searchOptions.useRegularExpression
                )

                if hasSearchQuery, effectiveError == nil {
                    if totalMatches > 0 {
                        let suffix = (useEngineCounts && snap.searchTruncated) ? "+" : ""
                        Text(verbatim: "\(currentPosition) / \(totalMatches)\(suffix)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 58, alignment: .trailing)
                    } else {
                        Text("No results")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }

                Button(action: selectPreviousSearchMatch) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .disabled(totalMatches == 0)
                .help(ShortcutTooltipFormatter.tooltip(String(localized: "Previous Match"), shortcut: "⇧⌘G"))

                Button(action: selectNextSearchMatch) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .disabled(totalMatches == 0)
                .help(ShortcutTooltipFormatter.tooltip(String(localized: "Next Match"), shortcut: "⌘G"))

                if hasSearchQuery {
                    Button {
                        viewModel.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear Search")
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.055))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(
                        effectiveError == nil
                            ? Color.primary.opacity(0.08)
                            : Color.red.opacity(0.8),
                        lineWidth: 1
                    )
            )

            Button(action: { searchFocusTrigger &+= 1 }) {
                EmptyView()
            }
            .keyboardShortcut("f", modifiers: .command)
            .frame(width: 0, height: 0)
            .opacity(0)

            Button(action: { presentInlineAnnotationAtCaret() }) {
                EmptyView()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)

            if let effectiveError {
                Text(effectiveError)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 4)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private func wincHunkNavigation(_ snap: WincEditorSnapshot) -> some View {
        let position: String = if snap.hunkCount == 0 {
            "0/0"
        } else {
            "\(max(snap.currentHunkIndex, 0) + 1)/\(snap.hunkCount)"
        }
        return HStack(spacing: 1) {
            Text(position)
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(minWidth: 38)
            Button {
                editorController.moveHunk(by: -1)
            } label: {
                Image(systemName: "chevron.up")
            }
            .help("Previous change")
            Button {
                editorController.moveHunk(by: 1)
            } label: {
                Image(systemName: "chevron.down")
            }
            .help("Next change")
        }
        .buttonStyle(.borderless)
        .disabled(snap.hunkCount < 2)
    }

    private func layoutPicker(
        totalWidth: CGFloat,
        effectiveLayout: DiffReviewLayout
    ) -> some View {
        Picker(
            "Diff layout",
            selection: layoutSelection(
                totalWidth: totalWidth,
                effectiveLayout: effectiveLayout
            )
        ) {
            Image(systemName: "rectangle.split.2x1")
                .tag(DiffReviewLayout.sideBySide)
                .help("Side-by-side diff")
                .accessibilityLabel("Side-by-side diff")
            Image(systemName: "rectangle.split.1x2")
                .tag(DiffReviewLayout.inline)
                .help("Inline diff")
                .accessibilityLabel("Inline diff")
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .frame(width: 76)
    }

    private func layoutSelection(
        totalWidth: CGFloat,
        effectiveLayout: DiffReviewLayout
    ) -> Binding<DiffReviewLayout> {
        Binding(
            get: { effectiveLayout },
            set: { newLayout in
                layout = newLayout
                if newLayout == .sideBySide {
                    let currentSidebarWidth: CGFloat = isSidebarVisible
                        ? DiffReviewMetrics.clampedNavigationWidth(
                            customNavigationWidth ?? DiffReviewMetrics.navigationWidth(for: totalWidth),
                            for: totalWidth
                        )
                        : 0
                    let currentEditorWidth = totalWidth - currentSidebarWidth - (isSidebarVisible ? 1 : 0)
                    if currentEditorWidth < DiffReviewMetrics.minimumSideBySideEditorWidth,
                       isSidebarVisible,
                       totalWidth >= DiffReviewMetrics.minimumSideBySideEditorWidth {
                        withAnimation(.easeOut(duration: 0.16)) {
                            isSidebarVisible = false
                        }
                    }
                }
            }
        )
    }

    @ViewBuilder
    private func previewContent(
        entry: DiffReviewEntry,
        effectiveLayout: DiffReviewLayout
    ) -> some View {
        if let img = imageState {
            imagePreviewContent(entry: entry, img: img)
        } else {
            let snap = editorController.snapshot
            if entry.sourceLocation == nil && entry.commitDiffRef == nil {
                if let content = viewModel.selectedContent {
                    let hasExplicitBuffers = content.oldContent != nil || content.newContent != nil
                    if !hasExplicitBuffers && content.patch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        DiffReviewEmptyState(
                            icon: "doc.text",
                            title: "No diff available",
                            detail: "No text diff is available for this file."
                        )
                    } else if !hasExplicitBuffers && !content.document.hunks.contains(where: { !$0.lines.isEmpty }) {
                        if entry.status == .deleted {
                            DiffReviewEmptyState(
                                icon: "trash",
                                title: "File deleted",
                                detail: "This file was deleted and its previous contents were not recorded in the transcript."
                            )
                        } else {
                            DiffReviewEmptyState(
                                icon: "doc.text",
                                title: "No text changes",
                                detail: "This diff does not contain reviewable text changes."
                            )
                        }
                    } else if isLoadingEditor {
                        DiffReviewEmptyState(
                            icon: "arrow.triangle.2.circlepath",
                            title: "Loading diff",
                            detail: "Preparing the selected file preview.",
                            showsProgress: true
                        )
                    } else {
                        editorHostWithStatusBar(snap: snap)
                    }
                } else {
                    DiffReviewEmptyState(
                        icon: "arrow.triangle.2.circlepath",
                        title: "Loading diff",
                        detail: "Preparing the selected file preview.",
                        showsProgress: true
                    )
                }
            } else if let largeBytes = tooLargeCommitDiffBytes {
                VStack(spacing: 12) {
                    Image(systemName: "doc.badge.ellipsis")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("File is too large for automatic diff")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(String(
                        format: String(localized: "This file is %@ in this commit. Automatic diffing is skipped to keep scrolling responsive."),
                        ByteCountFormatter.string(fromByteCount: largeBytes, countStyle: .file)
                    ))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)

                    if largeBytes <= Self.largeFileThresholdBytes {
                        Button(String(localized: "Load Diff Anyway")) {
                            forceLoadLargeCommitEntryID = entry.id
                            loadSelectedEntryIntoEditor(effectiveLayout: effectiveLayout)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoadingEditor {
                DiffReviewEmptyState(
                    icon: "arrow.triangle.2.circlepath",
                    title: "Loading diff",
                    detail: "Preparing the selected file preview.",
                    showsProgress: true
                )
            } else if snap.mode == .empty, let error = snap.lastError, !error.isEmpty {
                DiffReviewEmptyState(
                    icon: "exclamationmark.triangle",
                    title: "Unable to open file",
                    detail: LocalizedStringKey(error)
                )
            } else {
                editorHostWithStatusBar(snap: snap)
            }
        }
    }

    private func activeSingleImageController(_ img: DiffReviewImageState) -> WincEditorController {
        switch img.displayMode {
        case .before:
            return img.before != nil ? beforeImageController : afterImageController
        case .after, .sideBySide:
            return img.after != nil ? afterImageController : beforeImageController
        }
    }

    private func zoomImageDiff(_ img: DiffReviewImageState, factor: Float) {
        if img.hasBothVersions && img.displayMode == .sideBySide {
            beforeImageController.zoomBy(factor)
            afterImageController.zoomBy(factor)
        } else {
            activeSingleImageController(img).zoomBy(factor)
        }
    }

    private func resetImageDiffZoom(_ img: DiffReviewImageState, fit: Bool) {
        let controllers: [WincEditorController] = (img.hasBothVersions && img.displayMode == .sideBySide)
            ? [beforeImageController, afterImageController]
            : [activeSingleImageController(img)]
        for ctrl in controllers {
            if fit { ctrl.zoomFit() } else { ctrl.zoomActual() }
        }
    }

    @ViewBuilder
    private func imageHeaderControls(_ img: DiffReviewImageState) -> some View {
        HStack(spacing: 8) {
            let ctrl = activeSingleImageController(img)
            let pct = Int((ctrl.snapshot.previewZoom * 100.0).rounded())
            HStack(spacing: 2) {
                Button { zoomImageDiff(img, factor: 1.0 / 1.2) } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 10.5, weight: .medium))
                        .frame(width: 22, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Zoom Out (⌘-)"))

                Button { resetImageDiffZoom(img, fit: true) } label: {
                    Text(verbatim: "\(max(pct, 1))%")
                        .font(.system(size: 10.5, design: .monospaced))
                        .frame(minWidth: 36, minHeight: 20)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Zoom to Fit (⌘0)"))

                Button { zoomImageDiff(img, factor: 1.2) } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10.5, weight: .medium))
                        .frame(width: 22, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Zoom In (⌘+)"))
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(chromePalette.popupBg)
            )

            Button {
                _ = ctrl.copyPreviewImage()
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 24, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(chromePalette.popupBg)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!ctrl.canCopyPreviewImage)
            .help(ShortcutTooltipFormatter.tooltip(String(localized: "Copy Image"), shortcut: "⌘C"))
            .accessibilityLabel(String(localized: "Copy Image"))

            if img.hasBothVersions {
                Picker(
                    String(localized: "Image Diff Mode"),
                    selection: Binding(
                        get: { imageState?.displayMode ?? .sideBySide },
                        set: { nextMode in
                            imageState?.displayMode = nextMode
                        }
                    )
                ) {
                    Text(String(localized: "Side-by-Side"))
                        .tag(DiffReviewImageDiffMode.sideBySide)
                    Text(String(localized: "After"))
                        .tag(DiffReviewImageDiffMode.after)
                    Text(String(localized: "Before"))
                        .tag(DiffReviewImageDiffMode.before)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
        }
    }

    @ViewBuilder
    private func imagePreviewContent(
        entry: DiffReviewEntry,
        img: DiffReviewImageState
    ) -> some View {
        if img.isLoading {
            DiffReviewEmptyState(
                icon: "photo",
                title: "Loading image",
                detail: "Preparing the selected image preview.",
                showsProgress: true
            )
        } else if img.before == nil && img.after == nil {
            DiffReviewEmptyState(
                icon: "exclamationmark.triangle",
                title: "Unable to load image",
                detail: LocalizedStringKey(img.error ?? String(localized: "Unable to load image"))
            )
        } else {
            VStack(spacing: 0) {
                if img.hasBothVersions,
                   img.displayMode == .sideBySide,
                   let before = img.before,
                   let after = img.after {
                    imageSideBySideDiffView(
                        before: before,
                        after: after
                    )
                } else {
                    WincEditorView(controller: activeSingleImageController(img))
                        .id(img.displayMode)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                Divider()
                imageStatusBar(entry: entry, img: img)
            }
        }
    }

    private func imageSideBySideDiffView(
        before: DiffReviewImageMeta,
        after: DiffReviewImageMeta
    ) -> some View {
        HStack(spacing: 0) {
            imageDiffPane(
                title: "Original",
                tint: DiffReviewPalette.deletion,
                meta: before,
                sizeDelta: nil,
                controller: beforeImageController
            )

            Divider()

            imageDiffPane(
                title: "Modified",
                tint: DiffReviewPalette.addition,
                meta: after,
                sizeDelta: after.fileSize - before.fileSize,
                controller: afterImageController
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func imageDiffPane(
        title: LocalizedStringKey,
        tint: Color,
        meta: DiffReviewImageMeta,
        sizeDelta: Int64?,
        controller: WincEditorController
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                statusBadge(title, tint: tint)
                if !meta.formattedDimensions.isEmpty {
                    Text(verbatim: meta.formattedDimensions)
                        .foregroundStyle(.secondary)
                }
                if !meta.formattedFileSize.isEmpty {
                    Text(verbatim: meta.formattedFileSize)
                        .foregroundStyle(.tertiary)
                }
                if let sizeDelta, sizeDelta != 0 {
                    let sign = sizeDelta > 0 ? "+" : "−"
                    let formatted = ByteCountFormatter.string(
                        fromByteCount: abs(sizeDelta),
                        countStyle: .file
                    )
                    Text(verbatim: "\(sign)\(formatted)")
                        .foregroundStyle(sizeDelta > 0 ? DiffReviewPalette.addition : DiffReviewPalette.deletion)
                }
                Spacer(minLength: 4)
                if controller.canCopyPreviewImage {
                    Button {
                        _ = controller.copyPreviewImage()
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Copy Image"))
                    .accessibilityLabel(String(localized: "Copy Image"))
                }
            }
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(chromePalette.frameBg)

            Divider()

            WincEditorView(controller: controller)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func imageStatusBar(
        entry: DiffReviewEntry,
        img: DiffReviewImageState
    ) -> some View {
        let ext = (entry.path as NSString).pathExtension.uppercased()
        return HStack(spacing: 10) {
            statusBadge(entry.status.title, tint: entry.status.tint)

            if img.hasBothVersions, let before = img.before, let after = img.after {
                let beforeSummary = before.metadataSummary
                let afterSummary = after.metadataSummary
                if !beforeSummary.isEmpty || !afterSummary.isEmpty {
                    Text(verbatim: "\(beforeSummary) → \(afterSummary)")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } else if let active = img.activeSingleMeta {
                if !active.formattedDimensions.isEmpty {
                    Text(verbatim: active.formattedDimensions)
                        .foregroundStyle(.secondary)
                }
                if !active.formattedFileSize.isEmpty {
                    Text(verbatim: active.formattedFileSize)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 8)

            if !ext.isEmpty {
                Text(verbatim: ext)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 10, weight: .medium, design: .monospaced))
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background(chromePalette.frameBg)
    }

    private func editorHostWithStatusBar(snap: WincEditorSnapshot) -> some View {
        VStack(spacing: 0) {
            if snap.fellBackFromDiffTooLarge {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                    Text("Diff disabled (>16 MB) — editing file directly")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.10))
                Divider()
            }

            WincEditorView(controller: editorController)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            editorStatusBar(snap: snap)
        }
    }

    private func editorStatusBar(snap: WincEditorSnapshot) -> some View {
        HStack(spacing: 10) {
            if snap.isLargeFile {
                statusBadge("Large File", tint: .orange)
            }
            if snap.isReadOnly {
                statusBadge("Read Only", tint: .secondary)
            } else if snap.canSave {
                statusBadge("Editable", tint: .green)
            }

            if snap.mode.isDiff {
                if snap.diffIsIdentical {
                    Text("No changes from baseline")
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 5) {
                        Text("+\(snap.additions)")
                            .foregroundStyle(DiffReviewPalette.addition)
                        Text("−\(snap.deletions)")
                            .foregroundStyle(DiffReviewPalette.deletion)
                    }
                }
            }

            Spacer(minLength: 8)

            if snap.mode != .empty {
                Text(
                    String(
                        format: String(localized: "Ln %lld, Col %lld"),
                        Int64(snap.cursorLine),
                        Int64(snap.cursorCol)
                    )
                )
                .foregroundStyle(.secondary)

                Text(
                    String(
                        format: String(localized: "%lld lines"),
                        Int64(snap.lineCount)
                    )
                )
                .foregroundStyle(.tertiary)

                if !snap.languageName.isEmpty {
                    Text(snap.languageName)
                        .foregroundStyle(.secondary)
                }

                Text(snap.encodingName)
                    .foregroundStyle(.tertiary)

                Text(snap.lineEndingName)
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.system(size: 10, weight: .medium, design: .monospaced))
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background(chromePalette.frameBg)
    }

    private func statusBadge(_ title: LocalizedStringKey, tint: Color) -> some View {
        Text(title)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Capsule().fill(tint.opacity(0.14))
            )
    }

    private func loadSelectedEntryIntoEditor(effectiveLayout: DiffReviewLayout) {
        loadEditorTask?.cancel()
        loadEditorTask = nil
        tooLargeCommitDiffBytes = nil

        guard let entry = viewModel.selectedEntry else {
            loadEditorEntryID = nil
            lastLoadedMemoryDiffKey = nil
            isLoadingEditor = false
            imageState = nil
            return
        }

        let targetID = entry.id
        loadEditorEntryID = targetID

        if let loc = entry.sourceLocation {
            lastLoadedMemoryDiffKey = nil
            if Self.isImagePath(loc.repoRelativePath) {
                viewModel.activeEditorController = nil
                loadImageEntry(entry: entry, loc: loc, targetID: targetID)
                return
            }

            viewModel.activeEditorController = editorController
            imageState = nil
            let fullPath = URL(fileURLWithPath: loc.diffRoot)
                .appendingPathComponent(loc.repoRelativePath).path

            if let remoteEndpoint = loc.remoteEndpoint {
                isLoadingEditor = true
                let diffRoot = loc.diffRoot
                let repoRelativePath = loc.repoRelativePath
                let status = entry.status
                let displayName = entry.path

                loadEditorTask = Task {
                    let materialized = await RemoteFileCache.shared.materialize(
                        remotePath: fullPath,
                        endpoint: remoteEndpoint
                    )
                    guard !Task.isCancelled, loadEditorEntryID == targetID else { return }

                    let localPath: String? = switch materialized {
                    case .success(let value): value.url.path(percentEncoded: false)
                    case .failure: nil
                    }

                    if status == .new, let localPath {
                        isLoadingEditor = false
                        editorController.openFile(path: localPath)
                        applyActiveSearchToEditor()
                        return
                    }

                    let base = await Task.detached(priority: .userInitiated) {
                        RemoteGitExecutionContext.$endpoint.withValue(remoteEndpoint) {
                            ChangesSidebarModel.baseFileBytes(
                                cwd: diffRoot,
                                path: repoRelativePath,
                                status: status
                            )
                        }
                    }.value

                    guard !Task.isCancelled, loadEditorEntryID == targetID else { return }
                    isLoadingEditor = false

                    if base.tooLarge, let localPath {
                        editorController.openFile(path: localPath)
                    } else {
                        editorController.openDiff(
                            oldBytes: base.data,
                            oldMissing: base.missing,
                            newPath: localPath,
                            newBytes: nil,
                            newMissing: localPath == nil,
                            displayName: displayName,
                            layout: lastEffectiveLayout
                        )
                    }
                    applyActiveSearchToEditor()
                }
                return
            }

            let fm = FileManager.default
            var isDir: ObjCBool = false
            let fileExists = fm.fileExists(atPath: fullPath, isDirectory: &isDir) && !isDir.boolValue
            let fileSize: Int64 = (try? fm.attributesOfItem(atPath: fullPath)[.size] as? NSNumber)?.int64Value ?? 0

            // Untracked files open directly in Winc's fast file editor (Rope <= 16 MiB,
            // LargeText > 16 MiB) without spawning `git diff --no-index`.
            if entry.status == .new {
                isLoadingEditor = false
                editorController.openFile(path: fullPath)
                applyActiveSearchToEditor()
                return
            }

            // Very large modified files (> 16 MiB) skip git base diffing and fall back
            // directly to Winc's LargeText editable mode.
            if fileExists && fileSize > Self.largeFileThresholdBytes {
                isLoadingEditor = false
                editorController.openDiff(
                    oldBytes: nil,
                    oldMissing: false,
                    newPath: fullPath,
                    newBytes: nil,
                    newMissing: false,
                    displayName: entry.path,
                    layout: effectiveLayout
                )
                applyActiveSearchToEditor()
                return
            }

            isLoadingEditor = true
            let diffRoot = loc.diffRoot
            let repoRelativePath = loc.repoRelativePath
            let status = entry.status
            let displayName = entry.path

            loadEditorTask = Task {
                let base = await Task.detached(priority: .userInitiated) {
                    ChangesSidebarModel.baseFileBytes(
                        cwd: diffRoot,
                        path: repoRelativePath,
                        status: status
                    )
                }.value

                guard !Task.isCancelled, loadEditorEntryID == targetID else { return }
                isLoadingEditor = false

                if base.tooLarge && fileExists {
                    editorController.openFile(path: fullPath)
                } else {
                    editorController.openDiff(
                        oldBytes: base.data,
                        oldMissing: base.missing,
                        newPath: fileExists ? fullPath : nil,
                        newBytes: nil,
                        newMissing: !fileExists,
                        displayName: displayName,
                        layout: lastEffectiveLayout
                    )
                }
                applyActiveSearchToEditor()
            }
            return
        }

        if let commitRef = entry.commitDiffRef {
            lastLoadedMemoryDiffKey = nil
            if Self.isImagePath(commitRef.newPath) || (commitRef.oldPath.map { Self.isImagePath($0) } ?? false) {
                viewModel.activeEditorController = nil
                loadCommitImageEntry(entry: entry, ref: commitRef, targetID: targetID)
                return
            }

            viewModel.activeEditorController = editorController
            imageState = nil
            isLoadingEditor = true
            let displayName = entry.path
            let maxBytes = (forceLoadLargeCommitEntryID == targetID)
                ? Int(Self.largeFileThresholdBytes)
                : Int(Self.commitDiffAutoThresholdBytes)

            loadEditorTask = Task {
                let blobs = await Task.detached(priority: .userInitiated) {
                    RemoteGitExecutionContext.$endpoint.withValue(commitRef.remoteEndpoint) {
                        GitLogService.gitShowBlobPair(
                            repoRoot: commitRef.repoRoot,
                            baseRef: commitRef.baseRef,
                            oldPath: commitRef.oldPath,
                            headRef: commitRef.headRef,
                            newPath: commitRef.newPath,
                            maxBytes: maxBytes
                        )
                    }
                }.value

                guard !Task.isCancelled, loadEditorEntryID == targetID else { return }
                isLoadingEditor = false

                if blobs.old.tooLarge || blobs.new.tooLarge {
                    tooLargeCommitDiffBytes = max(blobs.old.byteSize ?? 0, blobs.new.byteSize ?? 0)
                    return
                }

                editorController.openDiff(
                    oldBytes: blobs.old.data,
                    oldMissing: blobs.old.missing,
                    newPath: nil,
                    newBytes: blobs.new.data,
                    newMissing: blobs.new.missing,
                    displayName: displayName,
                    layout: lastEffectiveLayout
                )
                applyActiveSearchToEditor()
            }
            return
        }

        // Synthetic in-memory patch (e.g. AgentSessionDetail or WincWorkspace compareWithDisk).
        viewModel.activeEditorController = editorController
        imageState = nil
        guard let content = viewModel.selectedContent else {
            lastLoadedMemoryDiffKey = nil
            isLoadingEditor = false
            return
        }

        let hasExplicitBuffers = content.oldContent != nil || content.newContent != nil
        guard hasExplicitBuffers || content.document.hunks.contains(where: { !$0.lines.isEmpty }) else {
            lastLoadedMemoryDiffKey = nil
            isLoadingEditor = false
            return
        }

        let memoryDiffKey = [
            targetID,
            String(content.patch.utf8.count),
            String(content.patch.hashValue),
            String(content.oldContent?.count ?? -1),
            String(content.newContent?.count ?? -1),
            entry.patchContext?.workingDirectory ?? "",
            String(entry.patchContext?.subsequentPatches.count ?? 0),
        ].joined(separator: "\u{0}")
        guard lastLoadedMemoryDiffKey != memoryDiffKey else {
            return
        }

        let status = entry.status
        let displayName = entry.path

        if hasExplicitBuffers {
            isLoadingEditor = false
            lastLoadedMemoryDiffKey = memoryDiffKey
            let oldData = content.oldContent ?? Data()
            let newData = content.newContent ?? Data()
            editorController.openDiff(
                oldBytes: oldData,
                oldMissing: status == .added && oldData.isEmpty,
                newPath: nil,
                newBytes: newData,
                newMissing: status == .deleted && newData.isEmpty,
                displayName: displayName,
                layout: effectiveLayout
            )
            applyActiveSearchToEditor()
            return
        }

        let resolvedPath: String? = if let ctx = entry.patchContext {
            ctx.resolvedFilePath(for: entry.path)
        } else if entry.path.hasPrefix("/") {
            (entry.path as NSString).standardizingPath
        } else {
            nil
        }

        // Deleted files or entries without a resolvable disk path render immediately
        // from the patch hunks without disk I/O.
        guard status != .deleted, let targetPath = resolvedPath else {
            isLoadingEditor = false
            lastLoadedMemoryDiffKey = memoryDiffKey
            let (oldData, newData) = content.document.reconstructedBuffers()
            editorController.openDiff(
                oldBytes: oldData,
                oldMissing: status == .added && oldData.isEmpty,
                newPath: nil,
                newBytes: newData,
                newMissing: status == .deleted && newData.isEmpty,
                displayName: displayName,
                layout: effectiveLayout
            )
            applyActiveSearchToEditor()
            return
        }

        isLoadingEditor = true
        let document = content.document
        let remoteEndpoint = entry.patchContext?.remoteEndpoint
        let subsequentPatches = entry.patchContext?.subsequentPatches ?? []

        loadEditorTask = Task {
            let diskBytes: Data?
            if let remoteEndpoint {
                let materialized = await RemoteFileCache.shared.materialize(
                    remotePath: targetPath,
                    endpoint: remoteEndpoint
                )
                guard !Task.isCancelled, loadEditorEntryID == targetID else { return }
                switch materialized {
                case .success(let value):
                    let localPath = value.url.path(percentEncoded: false)
                    diskBytes = await Task.detached(priority: .userInitiated) {
                        Self.readBoundedLocalFileBytes(atPath: localPath)
                    }.value
                case .failure:
                    diskBytes = nil
                }
            } else {
                diskBytes = await Task.detached(priority: .userInitiated) {
                    Self.readBoundedLocalFileBytes(atPath: targetPath)
                }.value
            }

            guard !Task.isCancelled, loadEditorEntryID == targetID else { return }

            let reconstructed: DiffReviewReconstructedBuffers = await Task.detached(priority: .userInitiated) {
                if let diskBytes,
                   let full = document.reconstructedFullFileBuffers(
                    status: status,
                    diskBytes: diskBytes,
                    subsequentPatches: subsequentPatches
                   ) {
                    return full
                }
                let (oldData, newData) = document.reconstructedBuffers()
                return DiffReviewReconstructedBuffers(
                    old: oldData,
                    new: newData,
                    oldMissing: status == .added && oldData.isEmpty,
                    newMissing: status == .deleted && newData.isEmpty
                )
            }.value

            guard !Task.isCancelled, loadEditorEntryID == targetID else { return }
            lastLoadedMemoryDiffKey = memoryDiffKey
            isLoadingEditor = false
            editorController.openDiff(
                oldBytes: reconstructed.old,
                oldMissing: reconstructed.oldMissing,
                newPath: nil,
                newBytes: reconstructed.new,
                newMissing: reconstructed.newMissing,
                displayName: displayName,
                layout: lastEffectiveLayout
            )
            applyActiveSearchToEditor()
        }
    }

    private nonisolated static func readBoundedLocalFileBytes(atPath path: String) -> Data? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        let fileSize = (try? fm.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize >= 0, fileSize <= Int64(DiffReviewDocument.maxFullFileContextBytes) else {
            return nil
        }
        return try? Data(contentsOf: URL(fileURLWithPath: path))
    }

    private enum DiffImageLoadSource: Sendable {
        case file(URL, Int64)
        case bytes(Data, String)
    }

    private func loadIntoWincImageController(
        _ controller: WincEditorController,
        source: DiffImageLoadSource
    ) -> DiffReviewImageMeta? {
        let opened: Bool
        let fileSize: Int64
        switch source {
        case .file(let url, let size):
            opened = controller.openImageFileWithFallback(url: url)
            fileSize = size
        case .bytes(let data, let name):
            opened = controller.openImageDataWithFallback(data, displayName: name)
            fileSize = Int64(data.count)
        }
        guard opened else { return nil }
        let snap = controller.snapshot
        return DiffReviewImageMeta(
            width: snap.mediaWidth,
            height: snap.mediaHeight,
            fileSize: fileSize
        )
    }

    private func loadImageEntry(
        entry: DiffReviewEntry,
        loc: DiffReviewSourceLocation,
        targetID: String
    ) {
        isLoadingEditor = false
        let fullURL = URL(fileURLWithPath: loc.diffRoot)
            .appendingPathComponent(loc.repoRelativePath)
        imageState = DiffReviewImageState(isLoading: true)

        let diffRoot = loc.diffRoot
        let repoRelativePath = loc.repoRelativePath
        let status = entry.status
        let maxImageBytes = Int(min(FilePreviewKind.maxImageBytes, Int64(Int.max)))

        loadEditorTask = Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                var afterSource: DiffImageLoadSource?
                var afterError: String?
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: fullURL.path, isDirectory: &isDir),
                   !isDir.boolValue {
                    let size = (try? FileManager.default.attributesOfItem(atPath: fullURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                    if size > FilePreviewKind.maxImageBytes {
                        afterError = String(localized: "Image file is too large to preview.")
                    } else {
                        afterSource = .file(fullURL, size)
                    }
                }

                var beforeSource: DiffImageLoadSource?
                var beforeError: String?
                if status != .new && status != .added {
                    let base = ChangesSidebarModel.baseFileBytes(
                        cwd: diffRoot,
                        path: repoRelativePath,
                        status: status,
                        maxBytes: maxImageBytes
                    )
                    if let data = base.data, !data.isEmpty {
                        beforeSource = .bytes(data, fullURL.lastPathComponent)
                    } else if base.tooLarge {
                        beforeError = String(localized: "Image file is too large to preview.")
                    }
                }

                return (beforeSource, afterSource, afterError ?? beforeError)
            }.value

            guard !Task.isCancelled, loadEditorEntryID == targetID else { return }
            let (beforeSource, afterSource, errorMessage) = outcome
            let beforeMeta = beforeSource.flatMap { loadIntoWincImageController(beforeImageController, source: $0) }
            let afterMeta = afterSource.flatMap { loadIntoWincImageController(afterImageController, source: $0) }

            let initialMode: DiffReviewImageDiffMode = if beforeMeta != nil && afterMeta != nil {
                .sideBySide
            } else if afterMeta != nil {
                .after
            } else {
                .before
            }

            let resolvedError = (beforeMeta == nil && afterMeta == nil)
                ? (errorMessage ?? afterImageController.snapshot.lastError ?? beforeImageController.snapshot.lastError)
                : nil
            imageState = DiffReviewImageState(
                before: beforeMeta,
                after: afterMeta,
                isLoading: false,
                error: resolvedError,
                displayMode: initialMode
            )
        }
    }

    private func loadCommitImageEntry(
        entry: DiffReviewEntry,
        ref: DiffReviewCommitDiffRef,
        targetID: String
    ) {
        isLoadingEditor = false
        let virtualURL = URL(fileURLWithPath: ref.repoRoot)
            .appendingPathComponent(ref.newPath)
        imageState = DiffReviewImageState(isLoading: true)

        let maxImageBytes = Int(min(FilePreviewKind.maxImageBytes, Int64(Int.max)))

        loadEditorTask = Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                let blobs = RemoteGitExecutionContext.$endpoint.withValue(ref.remoteEndpoint) {
                    GitLogService.gitShowBlobPair(
                        repoRoot: ref.repoRoot,
                        baseRef: ref.baseRef,
                        oldPath: ref.oldPath,
                        headRef: ref.headRef,
                        newPath: ref.newPath,
                        maxBytes: maxImageBytes
                    )
                }

                var beforeSource: DiffImageLoadSource?
                var beforeError: String?
                if let oldPath = ref.oldPath {
                    if let data = blobs.old.data, !data.isEmpty {
                        let name = (oldPath as NSString).lastPathComponent
                        beforeSource = .bytes(data, name)
                    } else if blobs.old.tooLarge {
                        beforeError = String(localized: "Image file is too large to preview.")
                    }
                }

                var afterSource: DiffImageLoadSource?
                var afterError: String?
                if ref.headRef != nil {
                    if let data = blobs.new.data, !data.isEmpty {
                        afterSource = .bytes(data, virtualURL.lastPathComponent)
                    } else if blobs.new.tooLarge {
                        afterError = String(localized: "Image file is too large to preview.")
                    }
                }

                return (beforeSource, afterSource, afterError ?? beforeError)
            }.value

            guard !Task.isCancelled, loadEditorEntryID == targetID else { return }
            let (beforeSource, afterSource, errorMessage) = outcome
            let beforeMeta = beforeSource.flatMap { loadIntoWincImageController(beforeImageController, source: $0) }
            let afterMeta = afterSource.flatMap { loadIntoWincImageController(afterImageController, source: $0) }

            let initialMode: DiffReviewImageDiffMode = if beforeMeta != nil && afterMeta != nil {
                .sideBySide
            } else if afterMeta != nil {
                .after
            } else {
                .before
            }

            let resolvedError = (beforeMeta == nil && afterMeta == nil)
                ? (errorMessage ?? afterImageController.snapshot.lastError ?? beforeImageController.snapshot.lastError)
                : nil
            imageState = DiffReviewImageState(
                before: beforeMeta,
                after: afterMeta,
                isLoading: false,
                error: resolvedError,
                displayMode: initialMode
            )
        }
    }

    private func applyActiveSearchToEditor() {
        let query = trimmedSearchQuery
        if query.isEmpty,
           editorController.snapshot.searchMatches == 0,
           !editorController.snapshot.searchHasError {
            return
        }
        editorController.setSearch(query: query, options: viewModel.searchOptions)
    }

    private func flashSavedToast() {
        flashToast(String(localized: "Saved"))
    }

    private func flashToast(_ message: String) {
        toastMessage = message
        savedToastTask?.cancel()
        withAnimation(.easeOut(duration: 0.15)) {
            showSavedToast = true
        }
        savedToastTask = Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                showSavedToast = false
            }
        }
    }

    private static func formattedFileSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var trimmedSearchQuery: String {
        viewModel.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasSearchQuery: Bool {
        !trimmedSearchQuery.isEmpty
    }

    private var activeSearchPattern: AgentSessionSearchPattern? {
        guard hasSearchQuery, searchError == nil else { return nil }
        return try? AgentSessionSearchPattern(
            query: trimmedSearchQuery,
            options: viewModel.searchOptions
        )
    }

    private var activeSearchPosition: Int {
        min(activeSearchMatchIndex + 1, searchState.totalMatches)
    }

    private var visibleEntries: [DiffReviewEntry] {
        guard !viewModel.usesWorkingTreeFiles,
              hasSearchQuery,
              searchError == nil,
              searchState.totalMatches > 0 else {
            return viewModel.entries
        }
        let ids = searchState.matchingEntryIDs
        return viewModel.entries.filter { ids.contains($0.id) }
    }

    private func updateSearchResult(syncToActiveMatch: Bool = false) {
        let query = trimmedSearchQuery
        editorController.setSearch(query: query, options: viewModel.searchOptions)

        guard !query.isEmpty else {
            searchState = .empty
            activeSearchMatchIndex = 0
            searchError = nil
            return
        }

        do {
            _ = try AgentSessionSearchPattern(query: query, options: viewModel.searchOptions)
            searchError = nil
        } catch {
            searchState = .empty
            activeSearchMatchIndex = 0
            searchError = String(localized: "Invalid regular expression")
            return
        }

        guard !viewModel.usesWorkingTreeFiles, !viewModel.contents.isEmpty else {
            searchState = .empty
            activeSearchMatchIndex = 0
            return
        }

        guard let result = DiffReviewSearch.search(
            entries: viewModel.entries,
            contents: viewModel.contents,
            query: query,
            options: viewModel.searchOptions
        ) else {
            searchState = .empty
            activeSearchMatchIndex = 0
            searchError = String(localized: "Invalid regular expression")
            return
        }

        searchState = result
        activeSearchMatchIndex = min(activeSearchMatchIndex, max(result.totalMatches - 1, 0))
        if syncToActiveMatch {
            synchronizeSelectedEntryWithSearchMatch()
        }
    }

    private func selectEntry(_ id: String) {
        if id != viewModel.selectedID, !isShowingImagePreview, editorController.snapshot.isDirty {
            let fileName = viewModel.selectedEntry.map {
                ($0.path as NSString).lastPathComponent
            } ?? ""
            guard DiffReviewWindowController.confirmDiscardOrSave(
                fileName: fileName,
                save: { editorController.save() }
            ) else {
                return
            }
        }
        viewModel.select(id)
        guard !viewModel.usesWorkingTreeFiles,
              hasSearchQuery,
              searchError == nil,
              let matchIndex = searchState.orderedMatches.firstIndex(where: { $0.entryID == id }) else {
            return
        }
        activeSearchMatchIndex = matchIndex
    }

    private func selectPreviousSearchMatch() {
        if viewModel.usesWorkingTreeFiles || editorController.snapshot.searchMatches > 0 {
            editorController.searchNext(backwards: true)
            return
        }
        guard searchState.totalMatches > 0 else { return }
        activeSearchMatchIndex = (activeSearchMatchIndex + searchState.totalMatches - 1)
            % searchState.totalMatches
        synchronizeSelectedEntryWithSearchMatch()
    }

    private func selectNextSearchMatch() {
        if viewModel.usesWorkingTreeFiles || editorController.snapshot.searchMatches > 0 {
            editorController.searchNext(backwards: false)
            return
        }
        guard searchState.totalMatches > 0 else { return }
        activeSearchMatchIndex = (activeSearchMatchIndex + 1) % searchState.totalMatches
        synchronizeSelectedEntryWithSearchMatch()
    }

    private func synchronizeSelectedEntryWithSearchMatch() {
        guard searchState.orderedMatches.indices.contains(activeSearchMatchIndex) else { return }
        let match = searchState.orderedMatches[activeSearchMatchIndex]
        if viewModel.selectedID != match.entryID {
            viewModel.select(match.entryID)
        }
    }
}

private enum DiffReviewCodeMetrics {
    static let rowHeight: CGFloat = 21
    static let hunkTopPadding: CGFloat = 8
    static let hunkHeaderHeight: CGFloat = 26
    static let bottomPadding: CGFloat = 24
    static let fontSize: CGFloat = 11.5
    static let inlineCodeLeading: CGFloat = 120
    static let splitCodeLeading: CGFloat = 74

    private static let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
    private static let fontLineHeight = font.boundingRectForFont.height
    static let lineSpacing = max(rowHeight - fontLineHeight, 0)
    static let verticalPadding = lineSpacing / 2
}

private enum DiffReviewPalette {
    static let addition = Color(nsColor: .systemGreen)
    static let deletion = Color(nsColor: .systemRed)
    static let editorBackground = Color(nsColor: .textBackgroundColor)
    static let gutter = Color.primary.opacity(0.025)
    static let placeholder = Color.primary.opacity(0.018)
    static var hunkBackground: Color { AdeckHighlight.accent.opacity(0.10) }
    static var hunkText: Color { AdeckHighlight.foreground }

    static func background(for kind: DiffReviewLineKind) -> Color {
        switch kind {
        case .addition: addition.opacity(0.13)
        case .deletion: deletion.opacity(0.13)
        case .context: .clear
        case .note: Color.secondary.opacity(0.06)
        }
    }

    static func inlineBackground(for kind: DiffReviewLineKind) -> Color {
        switch kind {
        case .addition: addition.opacity(0.30)
        case .deletion: deletion.opacity(0.30)
        case .context, .note: .clear
        }
    }

    static func foreground(for kind: DiffReviewLineKind) -> Color {
        switch kind {
        case .addition, .deletion, .context: .primary
        case .note: .secondary
        }
    }

    static func marker(for kind: DiffReviewLineKind) -> Color {
        switch kind {
        case .addition: addition
        case .deletion: deletion
        case .context, .note: .clear
        }
    }
}

private extension DiffReviewLineKind {
    var marker: String {
        switch self {
        case .addition: "+"
        case .deletion: "−"
        case .context, .note: " "
        }
    }
}

private struct DiffReviewEmptyState: View {
    let icon: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    var showsProgress = false

    var body: some View {
        VStack(spacing: 9) {
            Spacer()
            if showsProgress {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.tertiary)
            }
            Text(title)
                .font(.system(size: 13, weight: .semibold))
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
