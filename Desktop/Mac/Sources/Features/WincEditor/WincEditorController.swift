import AppKit
import Foundation
import ImageIO

enum WincEditorViewMode: Equatable, Sendable {
    case empty
    case file
    case diffSideBySide
    case diffInline
    case mergeThreeWay
    case conversation

    init(_ raw: WincViewMode) {
        switch raw {
        case WINC_MODE_FILE: self = .file
        case WINC_MODE_DIFF_SIDE_BY_SIDE: self = .diffSideBySide
        case WINC_MODE_DIFF_INLINE: self = .diffInline
        case WINC_MODE_MERGE_THREE_WAY: self = .mergeThreeWay
        case WINC_MODE_CONVERSATION: self = .conversation
        default: self = .empty
        }
    }

    var isDiff: Bool {
        self == .diffSideBySide || self == .diffInline
    }
}

struct WincMergeSnapshot: Equatable, Sendable {
    var isActive: Bool = false
    var totalConflicts: Int = 0
    var unresolvedConflicts: Int = 0
    var unappliedNonConflicting: Int = 0
    var focusedConflictUnresolved: Bool = false
    var canUndo: Bool = false
    var canRedo: Bool = false
    var hasUnsavedChanges: Bool = false

    static let empty = WincMergeSnapshot()
}

enum WincEditorPreviewKind: Equatable, Sendable {
    case none
    case markdown
    case svg
    case image
    case table
    case document
    case pdf

    init(_ raw: WincPreviewKind) {
        switch raw {
        case WINC_PREVIEW_MARKDOWN: self = .markdown
        case WINC_PREVIEW_SVG: self = .svg
        case WINC_PREVIEW_IMAGE: self = .image
        case WINC_PREVIEW_TABLE: self = .table
        case WINC_PREVIEW_DOCUMENT: self = .document
        case WINC_PREVIEW_PDF: self = .pdf
        default: self = .none
        }
    }

    var supportsZoom: Bool {
        self == .image || self == .svg || self == .pdf
    }
}

enum WincEditorPreviewMode: Int, CaseIterable, Equatable, Sendable {
    case source = 0
    case split = 1
    case preview = 2

    init(_ raw: WincPreviewMode) {
        switch raw {
        case WINC_PREVIEW_MODE_SPLIT: self = .split
        case WINC_PREVIEW_MODE_PREVIEW: self = .preview
        default: self = .source
        }
    }

    var cValue: WincPreviewMode {
        switch self {
        case .source: return WINC_PREVIEW_MODE_SOURCE
        case .split: return WINC_PREVIEW_MODE_SPLIT
        case .preview: return WINC_PREVIEW_MODE_PREVIEW
        }
    }
}

enum WincEditorCursorKind: Equatable, Sendable {
    case arrow
    case iBeam
    case pointingHand
    case resizeLeftRight

    init(_ raw: WincCursorKind) {
        switch raw {
        case WINC_CURSOR_IBEAM: self = .iBeam
        case WINC_CURSOR_POINTING_HAND: self = .pointingHand
        case WINC_CURSOR_RESIZE_LEFT_RIGHT: self = .resizeLeftRight
        default: self = .arrow
        }
    }

    var nsCursor: NSCursor {
        switch self {
        case .arrow: return .arrow
        case .iBeam: return .iBeam
        case .pointingHand: return .pointingHand
        case .resizeLeftRight: return .resizeLeftRight
        }
    }
}

enum WincEditorHostAction: Equatable, Sendable {
    case openURL(String)
    case openFile(String)
    case copiedText(String)
}

enum WincEditorDiskSyncResult: Equatable, Sendable {
    case unchanged
    case reloaded
    case conflict
    case deleted
    case error

    init(_ raw: WincDiskSyncResult) {
        switch raw {
        case WINC_DISK_SYNC_RELOADED: self = .reloaded
        case WINC_DISK_SYNC_CONFLICT: self = .conflict
        case WINC_DISK_SYNC_DELETED: self = .deleted
        case WINC_DISK_SYNC_ERROR: self = .error
        default: self = .unchanged
        }
    }
}

struct WincDocumentSymbol: Identifiable, Decodable, Equatable, Sendable {
    let name: String
    let kind: String
    let line: Int
    let col: Int
    let depth: Int
    let container: String?

    var id: String { "\(line):\(col):\(kind):\(name)" }

    var systemImage: String {
        switch kind {
        case "function": return "f.cursive"
        case "method": return "m.square"
        case "type": return "t.square"
        case "module": return "shippingbox"
        case "variable": return "v.square"
        case "heading": return "number"
        case "section": return "list.bullet"
        default: return "chevron.left.forwardslash.chevron.right"
        }
    }
}

struct WincExternalFormatError: Error, LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

struct WincBlameCommitInfo: Equatable, Sendable {
    let oid: String
    let author: String
    let timestamp: Int64
    let summary: String

    var shortOID: String {
        String(oid.prefix(7))
    }

    static func parse(payload: String) -> Self? {
        let parts = payload.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return nil }
        let oid = String(parts[0])
        let author = String(parts[1])
        let ts = Int64(parts[2]) ?? 0
        let summary = parts.count >= 4 ? String(parts[3]) : ""
        guard !oid.isEmpty else { return nil }
        return Self(oid: oid, author: author, timestamp: ts, summary: summary)
    }
}

/// Anchor information for presenting an in-place review annotation popover
/// directly next to the clicked or focused code inside `WincEditorNSView`.
struct WincEditorAnnotationAnchor {
    let startLine: Int
    let endLine: Int
    let snippet: String?
    let anchorRectInView: CGRect
    let sourceView: NSView
}

/// Resolves exact 1-based line ranges and quoted code snippets from Winc editor
/// cursor/selection state, supporting downward/upward selections and rendered
/// Markdown previews whose source lines may contain inline formatting syntax.
enum WincEditorLineRangeResolver {
    struct Result: Equatable, Sendable {
        let startLine: Int
        let endLine: Int
        let snippet: String?
    }

    static func resolve(
        cursorLine: Int,
        selectedText: String?,
        fullText: String?
    ) -> Result {
        let safeCursor = max(1, cursorLine)
        let normalizedFullLines: [String]? = fullText.flatMap { text -> [String]? in
            guard !text.isEmpty else { return nil }
            return text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .components(separatedBy: "\n")
        }

        if let selectedText, !selectedText.isEmpty {
            let normalized = selectedText
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let trimmedForRange = normalized.hasSuffix("\n")
                ? String(normalized.dropLast())
                : normalized
            let selectedLines = trimmedForRange.components(separatedBy: "\n")
            let spanLines = max(1, selectedLines.count)
            let snippet = trimmedForRange.trimmingCharacters(in: .newlines)
            let resolvedSnippet = snippet.isEmpty ? nil : snippet

            if spanLines == 1 {
                let query = selectedLines[0].trimmingCharacters(in: .whitespaces)
                if let allLines = normalizedFullLines, !query.isEmpty {
                    // Fast path: cursor line itself matches the selected text.
                    if safeCursor >= 1,
                       safeCursor <= allLines.count,
                       lineMatches(allLines[safeCursor - 1], query: query) {
                        return Result(
                            startLine: safeCursor,
                            endLine: safeCursor,
                            snippet: resolvedSnippet
                        )
                    }

                    // Otherwise locate exact substring matches first, then inline-markdown-stripped matches,
                    // picking the occurrence closest to `safeCursor`.
                    if let matched = closestMatchingLine(in: allLines, query: query, near: safeCursor) {
                        return Result(
                            startLine: matched,
                            endLine: matched,
                            snippet: resolvedSnippet
                        )
                    }
                }
                return Result(
                    startLine: safeCursor,
                    endLine: safeCursor,
                    snippet: resolvedSnippet
                )
            }

            if let allLines = normalizedFullLines {
                let firstSelectedLine = selectedLines.first?.trimmingCharacters(in: .whitespaces) ?? ""
                let lastSelectedLine = selectedLines.last?.trimmingCharacters(in: .whitespaces) ?? ""
                let firstNonEmpty = selectedLines
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .first(where: { !$0.isEmpty }) ?? firstSelectedLine
                let lastNonEmpty = selectedLines
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .last(where: { !$0.isEmpty }) ?? lastSelectedLine

                // Candidate 1: downward selection ending at cursorLine (or cursorLine - 1 after trailing newline).
                for candidateEnd in [safeCursor, max(1, safeCursor - 1)] {
                    let candidateStart = candidateEnd - spanLines + 1
                    if candidateStart >= 1,
                       candidateEnd <= allLines.count,
                       lineMatches(allLines[candidateStart - 1], query: firstSelectedLine),
                       lineMatches(allLines[candidateEnd - 1], query: lastSelectedLine) {
                        return Result(
                            startLine: candidateStart,
                            endLine: candidateEnd,
                            snippet: resolvedSnippet
                        )
                    }
                }

                // Candidate 2: upward selection starting at cursorLine.
                let upwardEnd = safeCursor + spanLines - 1
                if safeCursor >= 1,
                   upwardEnd <= allLines.count,
                   lineMatches(allLines[safeCursor - 1], query: firstSelectedLine),
                   lineMatches(allLines[upwardEnd - 1], query: lastSelectedLine) {
                    return Result(
                        startLine: safeCursor,
                        endLine: upwardEnd,
                        snippet: resolvedSnippet
                    )
                }

                // Candidate 3: exact contiguous span anywhere in the file, disambiguated by proximity to cursorLine.
                if spanLines <= allLines.count, !firstNonEmpty.isEmpty, !lastNonEmpty.isEmpty {
                    var bestExact: (start: Int, end: Int, distance: Int)?
                    for startIdx in 0...(allLines.count - spanLines) {
                        let endIdx = startIdx + spanLines - 1
                        if lineMatches(allLines[startIdx], query: firstSelectedLine),
                           lineMatches(allLines[endIdx], query: lastSelectedLine) {
                            let startLine = startIdx + 1
                            let endLine = endIdx + 1
                            let dist = min(abs(startLine - safeCursor), abs(endLine - safeCursor))
                            if bestExact == nil || dist < bestExact!.distance {
                                bestExact = (startLine, endLine, dist)
                            }
                        }
                    }
                    if let bestExact {
                        return Result(
                            startLine: bestExact.start,
                            endLine: bestExact.end,
                            snippet: resolvedSnippet
                        )
                    }

                    // Candidate 4: Markdown preview collapses blank lines between blocks,
                    // so allow a bounded gap between firstNonEmpty and lastNonEmpty.
                    let maxWindow = spanLines + 12
                    var bestLoose: (start: Int, end: Int, distance: Int)?
                    for startIdx in 0..<allLines.count where lineMatches(allLines[startIdx], query: firstNonEmpty) {
                        let searchEndLimit = min(allLines.count - 1, startIdx + maxWindow)
                        if startIdx <= searchEndLimit {
                            for endIdx in startIdx...searchEndLimit where lineMatches(allLines[endIdx], query: lastNonEmpty) {
                                let startLine = startIdx + 1
                                let endLine = endIdx + 1
                                let dist = min(abs(startLine - safeCursor), abs(endLine - safeCursor))
                                if bestLoose == nil || dist < bestLoose!.distance {
                                    bestLoose = (startLine, endLine, dist)
                                }
                                break
                            }
                        }
                    }
                    if let bestLoose {
                        return Result(
                            startLine: bestLoose.start,
                            endLine: bestLoose.end,
                            snippet: resolvedSnippet
                        )
                    }
                }
            }

            let fallbackStart = max(1, safeCursor - spanLines + 1)
            let fallbackEnd = max(fallbackStart, fallbackStart + spanLines - 1)
            return Result(
                startLine: fallbackStart,
                endLine: fallbackEnd,
                snippet: resolvedSnippet
            )
        }

        var lineSnippet: String? = nil
        if let allLines = normalizedFullLines,
           safeCursor >= 1,
           safeCursor <= allLines.count {
            let candidate = allLines[safeCursor - 1].trimmingCharacters(in: .whitespaces)
            if !candidate.isEmpty {
                lineSnippet = candidate
            }
        }
        return Result(startLine: safeCursor, endLine: safeCursor, snippet: lineSnippet)
    }

    private static func closestMatchingLine(
        in allLines: [String],
        query: String,
        near cursorLine: Int
    ) -> Int? {
        var exactMatches: [Int] = []
        var strippedMatches: [Int] = []
        let strippedQuery = stripInlineMarkdown(query)
        let collapsedQuery = collapseWhitespace(strippedQuery)

        for (index, line) in allLines.enumerated() {
            let lineNumber = index + 1
            if line.contains(query) {
                exactMatches.append(lineNumber)
            } else if !strippedQuery.isEmpty {
                let strippedLine = stripInlineMarkdown(line)
                if strippedLine.contains(strippedQuery)
                    || (!collapsedQuery.isEmpty && collapseWhitespace(strippedLine).contains(collapsedQuery)) {
                    strippedMatches.append(lineNumber)
                }
            }
        }

        let candidates = exactMatches.isEmpty ? strippedMatches : exactMatches
        return candidates.min { lhs, rhs in
            let dl = abs(lhs - cursorLine)
            let dr = abs(rhs - cursorLine)
            return dl == dr ? lhs < rhs : dl < dr
        }
    }

    private static func lineMatches(_ sourceLine: String, query: String) -> Bool {
        if query.isEmpty { return true }
        if sourceLine.contains(query) { return true }
        let strippedLine = stripInlineMarkdown(sourceLine)
        let strippedQuery = stripInlineMarkdown(query)
        if !strippedQuery.isEmpty, strippedLine.contains(strippedQuery) {
            return true
        }
        let collapsedQuery = collapseWhitespace(strippedQuery)
        if !collapsedQuery.isEmpty, collapseWhitespace(strippedLine).contains(collapsedQuery) {
            return true
        }
        return false
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Strips lightweight Markdown formatting (headings, list bullets, links,
    /// inline code, bold/italic/strikethrough) so rendered preview selections
    /// align accurately with raw Markdown source lines.
    private static func stripInlineMarkdown(_ line: String) -> String {
        var working = line.trimmingCharacters(in: .whitespaces)
        // Strip leading blockquote / heading prefixes.
        while working.hasPrefix(">") {
            working = String(working.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        if working.hasPrefix("#") {
            let dropped = working.drop(while: { $0 == "#" })
            if dropped.first == " " || dropped.first == "\t" {
                working = dropped.trimmingCharacters(in: .whitespaces)
            }
        }
        // Strip unordered / checkbox list prefix.
        for prefix in ["- [ ] ", "- [x] ", "- [X] ", "* [ ] ", "* [x] ", "* [X] ", "- ", "* ", "+ "] {
            if working.hasPrefix(prefix) {
                working = String(working.dropFirst(prefix.count))
                break
            }
        }
        // Strip ordered list prefix (e.g. `1. ` or `12) `).
        let digits = working.prefix(while: \.isNumber)
        if !digits.isEmpty {
            let afterDigits = working.dropFirst(digits.count)
            if afterDigits.hasPrefix(". ") || afterDigits.hasPrefix(") ") {
                working = String(afterDigits.dropFirst(2))
            }
        }
        // Convert inline `[label](url)` links to `label` and drop inline markers (`*`, `` ` ``, `~`).
        let chars = Array(working)
        var out = String()
        out.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "[",
               let closeRel = chars[(i + 1)...].firstIndex(of: "]"),
               closeRel + 1 < chars.count,
               chars[closeRel + 1] == "(",
               let closeParen = chars[(closeRel + 2)...].firstIndex(of: ")") {
                for c in chars[(i + 1)..<closeRel] where c != "`" && c != "*" && c != "~" {
                    out.append(c)
                }
                i = closeParen + 1
                continue
            }
            if ch != "`" && ch != "*" && ch != "~" {
                out.append(ch)
            }
            i += 1
        }
        return out
    }

    static func lineReference(filePath: String, startLine: Int, endLine: Int) -> String {
        let safeStart = max(1, startLine)
        let safeEnd = max(safeStart, endLine)
        return safeStart == safeEnd
            ? "\(filePath):L\(safeStart)"
            : "\(filePath):L\(safeStart)-L\(safeEnd)"
    }
}

struct WincEditorSnapshot: Equatable, Sendable {
    var mode: WincEditorViewMode = .empty
    var isLargeFile: Bool = false
    var isDirty: Bool = false
    var isReadOnly: Bool = true
    var canSave: Bool = false
    var inConflict: Bool = false
    var deletedOnDisk: Bool = false
    var hasSelection: Bool = false
    var hasPreedit: Bool = false
    var diffIsIdentical: Bool = false
    var fellBackFromDiffTooLarge: Bool = false
    var lineCount: UInt64 = 0
    var cursorLine: UInt64 = 1
    var cursorCol: UInt64 = 1
    var additions: UInt64 = 0
    var deletions: UInt64 = 0
    var hunkCount: UInt64 = 0
    var currentHunkIndex: Int = -1
    var searchMatches: UInt64 = 0
    var searchCurrent: Int = -1
    var searchTruncated: Bool = false
    var searchHasError: Bool = false
    var previewKind: WincEditorPreviewKind = .none
    var previewMode: WincEditorPreviewMode = .source
    var canPreview: Bool = false
    var canEditSource: Bool = false
    var cursorKind: WincEditorCursorKind = .arrow
    var previewZoom: Float = 1.0
    var mediaWidth: UInt32 = 0
    var mediaHeight: UInt32 = 0
    var pageCount: UInt32 = 0
    var currentPage: UInt32 = 0
    var sheetCount: UInt32 = 0
    var activeSheet: UInt32 = 0
    var cursorCount: UInt32 = 1
    var wordWrap: Bool = true
    var stickyScroll: Bool = true
    var minimap: Bool = true
    var hasFolds: Bool = false
    var blameGutterVisible: Bool = false
    var inlineBlameVisible: Bool = true
    var hasBlameData: Bool = false
    var sheetNames: [String] = []
    var languageName: String = ""
    var encodingName: String = "UTF-8"
    var lineEndingName: String = "LF"
    var lastError: String? = nil
}

/// Owns a native Rust `WincEmbed` instance and bridges state between
/// `WincEditorNSView` and SwiftUI toolbars/status bars.
@MainActor
final class WincEditorController: ObservableObject {
    @Published private(set) var snapshot = WincEditorSnapshot()
    @Published private(set) var mergeSnapshot = WincMergeSnapshot.empty
    @Published private(set) var saveIndicatorToken = 0

    var onSaved: (() -> Void)?
    /// Optional host-level save interceptor (e.g. overwrite-conflict confirmation before `save()`).
    var onSaveRequested: (() -> Bool)?
    var onHostAction: ((WincEditorHostAction) -> Void)?

    /// Context menu and review-annotation host hooks shared by DiffReviewWindow and WincWorkspace.
    var contextFilePath: String?
    var contextAbsoluteFileURL: URL?
    var contextRepositoryRoot: String?

    /// Original source backing an active Winc image or SVG preview so Copy Image
    /// always writes crisp PNG+TIFF bytes even for git blobs, deleted files, or SVGs.
    enum PreviewImageSource: Sendable {
        case file(URL)
        case data(Data, displayName: String)
    }
    private(set) var previewImageSource: PreviewImageSource?

    var canCopyPreviewImage: Bool {
        let snap = snapshot
        guard snap.mode != .empty else { return false }
        let isVisualImage = snap.previewKind == .image
            || (snap.previewKind == .svg && snap.previewMode != .source)
        guard isVisualImage else { return false }
        return previewImageSource != nil || contextAbsoluteFileURL != nil
    }

    var shouldCopyPreviewImageOnCommandC: Bool {
        canCopyPreviewImage && !snapshot.hasSelection
    }

    @discardableResult
    func copyPreviewImage(to pasteboard: NSPasteboard = .general) -> Bool {
        guard canCopyPreviewImage else { return false }
        let copied: Bool
        let label: String
        if let source = previewImageSource {
            switch source {
            case .file(let url):
                copied = AdeckImageClipboard.copyImage(at: url, to: pasteboard)
                label = url.lastPathComponent
            case .data(let data, let displayName):
                copied = AdeckImageClipboard.copyImage(data: data, displayName: displayName, to: pasteboard)
                label = displayName
            }
        } else if let url = contextAbsoluteFileURL {
            copied = AdeckImageClipboard.copyImage(at: url, to: pasteboard)
            label = url.lastPathComponent
        } else {
            return false
        }
        if copied {
            onCopiedLineReference?(label)
        }
        return copied
    }
    var isReviewInspectorVisible: (() -> Bool)?
    var onAddAnnotation: ((WincEditorAnnotationAnchor) -> Void)?
    var onToggleReviewInspector: (() -> Void)?
    var onFindRequested: (() -> Void)?
    var onReplaceRequested: (() -> Void)?
    var onGoToLineRequested: (() -> Void)?
    var onOutlineRequested: (() -> Void)?
    var onFormatDocumentRequested: (() -> Void)?
    var onToggleWordWrapRequested: (() -> Void)?
    var onToggleBlameRequested: (() -> Void)?
    var onBlameCommitClicked: ((WincBlameCommitInfo) -> Void)?
    var onCopiedLineReference: ((String) -> Void)?
    var onReloadFromDisk: (() -> Void)?
    var onOpenWithSystemApp: (() -> Void)?
    var onSentSelectionToAgent: ((String, Bool) -> Void)?

    nonisolated(unsafe) private(set) var handle: OpaquePointer?
    weak var attachedView: WincEditorNSView?

    private var cachedLanguage = ""
    private var cachedEncoding = "UTF-8"
    private var cachedLineEnding = "LF"
    private var cachedSheetNames: [String] = []
    private var lastAppliedThemeDark: Bool?
    private var lastAppliedThemeBackgroundRGB: UInt32?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    init(fontSize: Float = 13.0, initialSize: CGSize = CGSize(width: 800, height: 600)) {
        let scale = Float(NSScreen.main?.backingScaleFactor ?? 2.0)
        let isDark = Self.effectiveAppearanceIsDark(NSApp?.effectiveAppearance)
        let bgRGB = AdeckTerminalTheme.resolvedBackgroundRGB(isDark: isDark)
        self.lastAppliedThemeDark = isDark
        self.lastAppliedThemeBackgroundRGB = bgRGB
        self.handle = winc_embed_new(
            Float(max(initialSize.width, 1)),
            Float(max(initialSize.height, 1)),
            scale,
            isDark,
            fontSize
        )
        if let handle {
            winc_embed_set_theme_background(handle, true, bgRGB)
        }
        self.themeObserver = NotificationCenter.default.addObserver(
            forName: AdeckTerminalTheme.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let dark = self.lastAppliedThemeDark
                    ?? Self.effectiveAppearanceIsDark(self.attachedView?.effectiveAppearance ?? NSApp?.effectiveAppearance)
                self.updateTheme(isDark: dark)
            }
        }
    }

    deinit {
        if let themeObserver {
            NotificationCenter.default.removeObserver(themeObserver)
        }
        if let handle {
            winc_embed_free(handle)
        }
    }

    static func effectiveAppearanceIsDark(_ appearance: NSAppearance?) -> Bool {
        guard let appearance else { return true }
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    func updateTheme(isDark: Bool) {
        guard let handle else { return }
        let bgRGB = AdeckTerminalTheme.resolvedBackgroundRGB(isDark: isDark)
        let darkChanged = lastAppliedThemeDark != isDark
        let bgChanged = lastAppliedThemeBackgroundRGB != bgRGB
        guard darkChanged || bgChanged else { return }
        lastAppliedThemeDark = isDark
        lastAppliedThemeBackgroundRGB = bgRGB
        if darkChanged {
            winc_embed_set_theme(handle, isDark)
        }
        if bgChanged || darkChanged {
            winc_embed_set_theme_background(handle, true, bgRGB)
        }
        requestRender()
    }

    func resize(width: CGFloat, height: CGFloat, scale: CGFloat) {
        guard let handle else { return }
        let clampedW = Float(max(width, 1))
        let clampedH = Float(max(height, 1))
        let clampedScale = Float(max(scale, 1))
        winc_embed_resize(handle, clampedW, clampedH, clampedScale)
    }

    /// Maximum pixel dimension for macOS ImageIO fallback decoding (matches Winc's `KEEP_MAX`).
    private static let fallbackImageMaxDimension: Int = 2560

    @discardableResult
    func openFile(path: String, initialMode: WincEditorPreviewMode? = nil) -> Bool {
        guard let handle else { return false }
        previewImageSource = nil
        let ok = path.withCString { cPath in
            if let initialMode {
                return winc_embed_open_file_with_mode(handle, cPath, initialMode.cValue)
            }
            return winc_embed_open_file(handle, cPath)
        }
        refreshMetadata()
        refreshStatus()
        if ok, snapshot.previewKind == .image || snapshot.previewKind == .svg {
            previewImageSource = .file(URL(fileURLWithPath: path))
        }
        requestRender()
        return ok
    }

    /// Opens in-memory Markdown text directly in Winc's native Markdown preview.
    @discardableResult
    func openMarkdownText(
        _ markdown: String,
        baseDirectory: String?,
        inlineMode: Bool = true,
        backgroundRGB: UInt32? = nil,
        render: Bool = true
    ) -> Bool {
        guard let handle else { return false }
        previewImageSource = nil
        let useCustomBg = backgroundRGB != nil
        let bgValue = backgroundRGB ?? 0
        let ok = markdown.withCString { cMarkdown in
            if let baseDirectory, !baseDirectory.isEmpty {
                return baseDirectory.withCString { cBase in
                    winc_embed_open_markdown_text(handle, cMarkdown, cBase, inlineMode, useCustomBg, bgValue)
                }
            }
            return winc_embed_open_markdown_text(handle, cMarkdown, nil, inlineMode, useCustomBg, bgValue)
        }
        if render {
            refreshStatus()
            requestRender()
        }
        return ok
    }

    func setMarkdownBackground(rgb: UInt32?, render: Bool = true) {
        guard let handle else { return }
        winc_embed_set_markdown_background(handle, rgb != nil, rgb ?? 0)
        if render {
            requestRender()
        }
    }

    func markdownContentHeight(forWidth width: CGFloat) -> CGFloat {
        guard let handle else { return 0 }
        return CGFloat(winc_embed_markdown_content_height(handle, Float(max(width, 120))))
    }

    func setMarkdownScrollY(_ scrollY: CGFloat) {
        guard let handle else { return }
        winc_embed_set_markdown_scroll_y(handle, Float(max(scrollY, 0)))
    }

    @discardableResult
    func markdownHScroll(dx: CGFloat, at point: CGPoint) -> Bool {
        guard let handle else { return false }
        return winc_embed_markdown_hscroll(handle, Float(dx), Float(point.x), Float(point.y))
    }

    func setMarkdownActiveSearchMatch(_ matchIndex: Int?) {
        guard let handle else { return }
        winc_embed_set_markdown_active_match(handle, Int64(matchIndex ?? -1))
    }

    func markdownSearchMatchCount() -> Int {
        guard let handle else { return 0 }
        return Int(winc_embed_markdown_match_count(handle))
    }

    func markdownSearchMatchRect(at matchIndex: Int) -> CGRect? {
        guard let handle, matchIndex >= 0 else { return nil }
        let rect = winc_embed_markdown_match_rect(handle, UInt64(matchIndex))
        guard rect.w > 0, rect.h > 0 else { return nil }
        return CGRect(
            x: CGFloat(rect.x),
            y: CGFloat(rect.y),
            width: CGFloat(rect.w),
            height: CGFloat(rect.h)
        )
    }

    func clearSelection() {
        guard let handle else { return }
        winc_embed_clear_selection(handle)
    }

    func selectAll() {
        guard let handle else { return }
        winc_embed_command(handle, WINC_CMD_SELECT_ALL, false, false)
    }

    /// Opens an encoded image byte buffer (PNG/JPEG/GIF/WebP/BMP/ICO) directly in Winc's
    /// native `PicturePreview`.
    @discardableResult
    func openImageBytes(_ data: Data, displayName: String) -> Bool {
        guard let handle, !data.isEmpty else { return false }
        previewImageSource = nil
        let ok = displayName.withCString { cDisplay in
            withOptionalBytes(data) { ptr, len in
                winc_embed_open_image_bytes(handle, ptr, len, cDisplay)
            }
        }
        refreshMetadata()
        refreshStatus()
        if ok {
            previewImageSource = .data(data, displayName: displayName)
        }
        requestRender()
        return ok
    }

    /// Opens a pre-decoded RGBA8 image buffer directly in Winc's native `PicturePreview`.
    @discardableResult
    func openImageRGBA(
        width: UInt32,
        height: UInt32,
        rgba: Data,
        transparent: Bool,
        density: Float = 1.0,
        fileSize: UInt64,
        displayName: String
    ) -> Bool {
        guard let handle, width > 0, height > 0, !rgba.isEmpty else { return false }
        let densityInt = UInt32(max(1, Int(density.rounded())))
        let ok = displayName.withCString { cDisplay in
            rgba.withUnsafeBytes { rawBuffer -> Bool in
                guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                    return false
                }
                return winc_embed_open_image_rgba(
                    handle,
                    base,
                    rawBuffer.count,
                    width,
                    height,
                    transparent,
                    densityInt,
                    fileSize,
                    cDisplay
                )
            }
        }
        refreshMetadata()
        refreshStatus()
        requestRender()
        return ok
    }

    /// Opens any image file in Winc's native image viewer. Uses Winc's native Rust decoder
    /// first, and falls back to macOS ImageIO -> `openImageRGBA` for formats like HEIC/TIFF/ICNS.
    @discardableResult
    func openImageFileWithFallback(url: URL) -> Bool {
        let path = url.path(percentEncoded: false)
        let ext = url.pathExtension.lowercased()
        if FilePreviewKind.wincNativeImageExtensions.contains(ext), openFile(path: path) {
            previewImageSource = .file(url)
            return true
        }
        if let decoded = Self.decodeImageRGBA(from: url) {
            let opened = openImageRGBA(
                width: decoded.width,
                height: decoded.height,
                rgba: decoded.rgba,
                transparent: decoded.transparent,
                density: decoded.density,
                fileSize: decoded.fileSize,
                displayName: url.lastPathComponent
            )
            if opened {
                previewImageSource = .file(url)
            }
            return opened
        }
        return false
    }

    /// Opens raw encoded image data (e.g., from `git show`) in Winc's native image viewer,
    /// falling back to macOS ImageIO -> `openImageRGBA` for HEIC/TIFF/ICNS blobs.
    @discardableResult
    func openImageDataWithFallback(_ data: Data, displayName: String) -> Bool {
        if openImageBytes(data, displayName: displayName) {
            previewImageSource = .data(data, displayName: displayName)
            return true
        }
        if let decoded = Self.decodeImageRGBA(from: data) {
            let opened = openImageRGBA(
                width: decoded.width,
                height: decoded.height,
                rgba: decoded.rgba,
                transparent: decoded.transparent,
                density: decoded.density,
                fileSize: decoded.fileSize,
                displayName: displayName
            )
            if opened {
                previewImageSource = .data(data, displayName: displayName)
            }
            return opened
        }
        return false
    }

    struct DecodedRGBAImage: Sendable {
        let width: UInt32
        let height: UInt32
        let rgba: Data
        let transparent: Bool
        let density: Float
        let fileSize: UInt64
    }

    /// Decodes a macOS-supported image file into an RGBA8 buffer capped at `fallbackImageMaxDimension`.
    nonisolated static func decodeImageRGBA(from url: URL) -> DecodedRGBAImage? {
        let fileSize = UInt64(
            max(0, (try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.size] as? NSNumber)?.int64Value ?? 0)
        )
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return decodeImageRGBA(from: source, fileSize: fileSize)
    }

    /// Decodes macOS-supported image bytes into an RGBA8 buffer capped at `fallbackImageMaxDimension`.
    nonisolated static func decodeImageRGBA(from data: Data) -> DecodedRGBAImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return decodeImageRGBA(from: source, fileSize: UInt64(data.count))
    }

    private nonisolated static func decodeImageRGBA(
        from source: CGImageSource,
        fileSize: UInt64
    ) -> DecodedRGBAImage? {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let rawW = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let rawH = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let maxSide = max(rawW, rawH)

        let cgImage: CGImage?
        if maxSide == 0 || maxSide > fallbackImageMaxDimension {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: fallbackImageMaxDimension,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        } else {
            let options: [CFString: Any] = [
                kCGImageSourceShouldCacheImmediately: true,
            ]
            cgImage = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
        }
        guard let cgImage, cgImage.width > 0, cgImage.height > 0 else { return nil }

        let targetSize: (width: Int, height: Int) = {
            let maxDecoded = max(cgImage.width, cgImage.height)
            guard maxDecoded > fallbackImageMaxDimension else {
                return (cgImage.width, cgImage.height)
            }
            let scale = Double(fallbackImageMaxDimension) / Double(maxDecoded)
            return (
                max(1, Int((Double(cgImage.width) * scale).rounded())),
                max(1, Int((Double(cgImage.height) * scale).rounded()))
            )
        }()
        let width = targetSize.width
        let height = targetSize.height
        let bytesPerRow = width * 4
        var rgba = Data(count: bytesPerRow * height)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let rendered: Bool = rgba.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }

        // Un-premultiply RGBA for Winc's straight-alpha image compositing and detect transparency.
        var transparent = false
        rgba.withUnsafeMutableBytes { buf in
            let px = buf.bindMemory(to: UInt8.self)
            var i = 0
            while i + 3 < px.count {
                let a = px[i + 3]
                if a < 255 {
                    transparent = true
                    if a > 0 {
                        px[i] = UInt8(min(255, (Int(px[i]) * 255 + Int(a) / 2) / Int(a)))
                        px[i + 1] = UInt8(min(255, (Int(px[i + 1]) * 255 + Int(a) / 2) / Int(a)))
                        px[i + 2] = UInt8(min(255, (Int(px[i + 2]) * 255 + Int(a) / 2) / Int(a)))
                    }
                }
                i += 4
            }
        }

        let density: Float = {
            if let dpi = (props?[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue, dpi >= 144 {
                return Float(dpi / 72.0)
            }
            return 1.0
        }()

        return DecodedRGBAImage(
            width: UInt32(width),
            height: UInt32(height),
            rgba: rgba,
            transparent: transparent,
            density: density,
            fileSize: fileSize
        )
    }

    func setPreviewMode(_ mode: WincEditorPreviewMode) {
        guard let handle else { return }
        winc_embed_set_preview_mode(handle, mode.cValue)
        refreshStatus()
        requestRender()
    }

    /// Jumps to and visually highlights a 1-based inclusive line range in file mode.
    /// Pass `nil` to clear any active range highlight.
    func highlightLines(_ range: FileLineRange?) {
        guard let handle else { return }
        if let range {
            winc_embed_highlight_lines(handle, UInt64(range.startLine), UInt64(range.endLine))
        } else {
            winc_embed_highlight_lines(handle, 0, 0)
        }
        refreshStatus()
        requestRender()
    }

    func setZoom(_ zoom: Float) {
        guard let handle else { return }
        winc_embed_set_zoom(handle, zoom)
        refreshStatus()
        requestRender()
    }

    func zoomBy(_ factor: Float) {
        guard let handle else { return }
        winc_embed_zoom_by(handle, factor)
        refreshStatus()
        requestRender()
    }

    func zoomFit() {
        setZoom(0)
    }

    func zoomActual() {
        setZoom(1.0)
    }

    func setActiveSheet(_ index: Int) {
        guard let handle, index >= 0 else { return }
        winc_embed_set_active_sheet(handle, UInt32(index))
        refreshStatus()
        requestRender()
    }

    func drainHostActions() {
        guard let handle else { return }
        while true {
            var kind = WINC_ACTION_NONE
            guard let ptr = winc_embed_take_action(handle, &kind) else { break }
            defer { winc_embed_string_free(ptr) }
            let payload = String(cString: ptr)
            switch kind {
            case WINC_ACTION_OPEN_URL:
                onHostAction?(.openURL(payload))
            case WINC_ACTION_OPEN_FILE:
                onHostAction?(.openFile(payload))
            case WINC_ACTION_COPIED_TEXT:
                onHostAction?(.copiedText(payload))
            case WINC_ACTION_BLAME_CLICK:
                if let info = WincBlameCommitInfo.parse(payload: payload) {
                    onBlameCommitClicked?(info)
                }
            default:
                break
            }
        }
    }

    @discardableResult
    func openDiff(
        oldBytes: Data?,
        oldMissing: Bool,
        newPath: String?,
        newBytes: Data?,
        newMissing: Bool,
        displayName: String,
        layout: DiffReviewLayout
    ) -> Bool {
        guard let handle else { return false }
        previewImageSource = nil
        let cLayout: WincDiffLayout = layout == .sideBySide
            ? WINC_DIFF_LAYOUT_SIDE_BY_SIDE
            : WINC_DIFF_LAYOUT_INLINE

        let ok = displayName.withCString { cDisplay in
            withOptionalBytes(oldBytes) { oldPtr, oldLen in
                withOptionalBytes(newBytes) { newPtr, newLen in
                    if let newPath {
                        return newPath.withCString { cNewPath in
                            winc_embed_open_diff(
                                handle,
                                oldPtr,
                                oldLen,
                                oldMissing,
                                cNewPath,
                                newPtr,
                                newLen,
                                newMissing,
                                cDisplay,
                                cLayout
                            )
                        }
                    } else {
                        return winc_embed_open_diff(
                            handle,
                            oldPtr,
                            oldLen,
                            oldMissing,
                            nil,
                            newPtr,
                            newLen,
                            newMissing,
                            cDisplay,
                            cLayout
                        )
                    }
                }
            }
        }

        refreshMetadata()
        refreshStatus()
        requestRender()
        return ok
    }

    @discardableResult
    func openMerge(
        baseBytes: Data?,
        oursBytes: Data?,
        theirsBytes: Data?,
        displayName: String,
        leftTitle: String,
        centerTitle: String,
        rightTitle: String,
        autoApplyNonConflicting: Bool = true
    ) -> Bool {
        guard let handle else { return false }
        previewImageSource = nil
        let ok = displayName.withCString { cDisplay in
            leftTitle.withCString { cLeft in
                centerTitle.withCString { cCenter in
                    rightTitle.withCString { cRight in
                        withOptionalBytes(baseBytes) { basePtr, baseLen in
                            withOptionalBytes(oursBytes) { oursPtr, oursLen in
                                withOptionalBytes(theirsBytes) { theirsPtr, theirsLen in
                                    winc_embed_open_merge(
                                        handle,
                                        basePtr,
                                        baseLen,
                                        oursPtr,
                                        oursLen,
                                        theirsPtr,
                                        theirsLen,
                                        cDisplay,
                                        cLeft,
                                        cCenter,
                                        cRight,
                                        autoApplyNonConflicting
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        refreshMetadata()
        refreshStatus()
        requestRender()
        return ok
    }

    @discardableResult
    func runMergeAction(_ action: WincMergeAction) -> Bool {
        guard let handle else { return false }
        let ok = winc_embed_merge_action(handle, action)
        refreshStatus()
        requestRender()
        return ok
    }

    @discardableResult
    func openMemoryDiff(
        oldBytes: Data,
        newBytes: Data,
        displayName: String,
        layout: DiffReviewLayout
    ) -> Bool {
        guard let handle else { return false }
        previewImageSource = nil
        let cLayout: WincDiffLayout = layout == .sideBySide
            ? WINC_DIFF_LAYOUT_SIDE_BY_SIDE
            : WINC_DIFF_LAYOUT_INLINE

        let ok = displayName.withCString { cDisplay in
            withOptionalBytes(oldBytes) { oldPtr, oldLen in
                withOptionalBytes(newBytes) { newPtr, newLen in
                    winc_embed_open_memory_diff(
                        handle,
                        oldPtr,
                        oldLen,
                        newPtr,
                        newLen,
                        cDisplay,
                        cLayout
                    )
                }
            }
        }

        refreshMetadata()
        refreshStatus()
        requestRender()
        return ok
    }

    func setLayout(_ layout: DiffReviewLayout) {
        guard let handle else { return }
        let cLayout: WincDiffLayout = layout == .sideBySide
            ? WINC_DIFF_LAYOUT_SIDE_BY_SIDE
            : WINC_DIFF_LAYOUT_INLINE
        winc_embed_set_diff_layout(handle, cLayout)
        refreshStatus()
        requestRender()
    }

    func moveHunk(by delta: Int32) {
        guard let handle else { return }
        _ = winc_embed_move_hunk(handle, delta)
        refreshStatus()
        requestRender()
    }

    func jumpToHunk(_ index: Int) {
        guard let handle, index >= 0 else { return }
        winc_embed_jump_to_hunk(handle, UInt64(index))
        refreshStatus()
        requestRender()
    }

    func setSearch(query: String, options: AgentSessionSearchOptions) {
        guard let handle else { return }
        query.withCString { cQuery in
            winc_embed_set_search(
                handle,
                cQuery,
                options.matchCase,
                options.matchWholeWord,
                options.useRegularExpression
            )
        }
        refreshStatus()
        requestRender()
    }

    func searchNext(backwards: Bool) {
        guard let handle else { return }
        winc_embed_search_next(handle, backwards)
        refreshStatus()
        requestRender()
    }

    @discardableResult
    func replaceCurrent(with replacement: String) -> Bool {
        guard let handle else { return false }
        let ok = replacement.withCString { cRep in
            winc_embed_replace_current(handle, cRep)
        }
        refreshStatus()
        requestRender()
        return ok
    }

    @discardableResult
    func replaceAll(with replacement: String) -> Int {
        guard let handle else { return 0 }
        let count = replacement.withCString { cRep in
            Int(winc_embed_replace_all(handle, cRep))
        }
        refreshStatus()
        requestRender()
        return count
    }

    func runCommand(_ cmd: WincCommand, extend: Bool = false, word: Bool = false) {
        guard let handle else { return }
        winc_embed_command(handle, cmd, extend, word)
        refreshStatus()
        requestRender()
    }

    func gotoLine(_ line: Int, column: Int = 1) {
        guard let handle else { return }
        winc_embed_goto_line(handle, UInt64(max(1, line)), UInt64(max(1, column)))
        refreshStatus()
        requestRender()
    }

    func setWordWrap(_ enabled: Bool) {
        guard let handle else { return }
        winc_embed_set_word_wrap(handle, enabled)
        refreshStatus()
        requestRender()
    }

    func setStickyScroll(_ enabled: Bool) {
        guard let handle else { return }
        winc_embed_set_sticky_scroll(handle, enabled)
        refreshStatus()
        requestRender()
    }

    func setMinimap(_ enabled: Bool) {
        guard let handle else { return }
        winc_embed_set_minimap(handle, enabled)
        refreshStatus()
        requestRender()
    }

    func setBlameGutterVisible(_ visible: Bool) {
        guard let handle else { return }
        winc_embed_set_blame_gutter_visible(handle, visible)
        refreshStatus()
        requestRender()
    }

    func setInlineBlameVisible(_ visible: Bool) {
        guard let handle else { return }
        winc_embed_set_inline_blame_visible(handle, visible)
        refreshStatus()
        requestRender()
    }

    func setBlameWire(_ wire: String?) {
        guard let handle else { return }
        if let wire, !wire.isEmpty {
            wire.withCString { cWire in
                winc_embed_set_blame_wire(handle, cWire)
            }
        } else {
            winc_embed_set_blame_wire(handle, nil)
        }
        refreshStatus()
        requestRender()
    }

    /// Runs upstream `winc_editor::git::Git::blame` off the main thread without touching any `WincEmbed` instance.
    nonisolated static func runGitBlameWire(
        root: String,
        path: String,
        contents: String
    ) -> Result<String, WincExternalFormatError> {
        var outWire: UnsafeMutablePointer<CChar>?
        var outError: UnsafeMutablePointer<CChar>?
        let ok = root.withCString { cRoot in
            path.withCString { cPath in
                contents.withCString { cContents in
                    winc_run_git_blame_wire(cRoot, cPath, cContents, &outWire, &outError)
                }
            }
        }
        defer {
            if let outWire { winc_embed_string_free(outWire) }
            if let outError { winc_embed_string_free(outError) }
        }
        if ok, let outWire {
            return .success(String(cString: outWire))
        }
        let message = outError.map { String(cString: $0) } ?? "Unable to compute git blame."
        return .failure(WincExternalFormatError(message: message))
    }

    @discardableResult
    func setLineEnding(crlf: Bool) -> Bool {
        guard let handle else { return false }
        let ok = winc_embed_set_line_ending(handle, crlf)
        if ok {
            refreshMetadata()
        }
        refreshStatus()
        requestRender()
        return ok
    }

    @discardableResult
    func reopenWithEncoding(_ label: String) -> Bool {
        guard let handle else { return false }
        let ok = label.withCString { cLabel in
            winc_embed_reopen_with_encoding(handle, cLabel)
        }
        if ok {
            refreshMetadata()
        }
        refreshStatus()
        requestRender()
        return ok
    }

    @discardableResult
    func setSaveEncoding(_ label: String) -> Bool {
        guard let handle else { return false }
        let ok = label.withCString { cLabel in
            winc_embed_set_save_encoding(handle, cLabel)
        }
        if ok {
            refreshMetadata()
        }
        refreshStatus()
        return ok
    }

    func copySymbols() -> [WincDocumentSymbol] {
        guard let handle,
              let json = takeOwnedCString(winc_embed_copy_symbols_json(handle)),
              let data = json.data(using: .utf8) else {
            return []
        }
        return (try? JSONDecoder().decode([WincDocumentSymbol].self, from: data)) ?? []
    }

    /// Runs upstream `winc_editor::format` off the main thread without touching any `WincEmbed` instance.
    nonisolated static func formatExternalText(
        path: String,
        root: String?,
        text: String,
        crlf: Bool
    ) -> Result<(text: String, tool: String), WincExternalFormatError> {
        var outFormatted: UnsafeMutablePointer<CChar>?
        var outTool: UnsafeMutablePointer<CChar>?
        var outError: UnsafeMutablePointer<CChar>?

        let ok = path.withCString { cPath in
            (root ?? "").withCString { cRoot in
                text.withCString { cText in
                    winc_format_text_external(
                        cPath,
                        cRoot,
                        cText,
                        crlf,
                        &outFormatted,
                        &outTool,
                        &outError
                    )
                }
            }
        }

        defer {
            if let outFormatted { winc_embed_string_free(outFormatted) }
            if let outTool { winc_embed_string_free(outTool) }
            if let outError { winc_embed_string_free(outError) }
        }

        if ok, let outFormatted {
            let formattedText = String(cString: outFormatted)
            let toolName = outTool.map { String(cString: $0) } ?? ""
            return .success((formattedText, toolName))
        }
        let message = outError.map { String(cString: $0) }
            ?? "Unable to format document."
        return .failure(WincExternalFormatError(message: message))
    }

    @discardableResult
    func requestSave() -> Bool {
        if let onSaveRequested {
            return onSaveRequested()
        }
        return save()
    }

    @discardableResult
    func save() -> Bool {
        guard let handle else { return false }
        let ok = winc_embed_save(handle)
        refreshStatus()
        requestRender()
        if ok {
            saveIndicatorToken &+= 1
            onSaved?()
        }
        return ok
    }

    @discardableResult
    func syncWithDisk() -> WincEditorDiskSyncResult {
        guard let handle else { return .unchanged }
        let res = WincEditorDiskSyncResult(winc_embed_sync_with_disk(handle))
        if res == .reloaded {
            refreshMetadata()
        }
        refreshStatus()
        if res == .reloaded || res == .conflict || res == .deleted {
            requestRender()
        }
        return res
    }

    func checkOverwrite() -> Bool {
        guard let handle else { return false }
        let wouldOverwrite = winc_embed_check_overwrite(handle)
        refreshStatus()
        return wouldOverwrite
    }

    @discardableResult
    func takeDiskVersion() -> Bool {
        guard let handle else { return false }
        let ok = winc_embed_take_disk_version(handle)
        if ok {
            refreshMetadata()
        }
        refreshStatus()
        requestRender()
        return ok
    }

    func keepMine() {
        guard let handle else { return }
        winc_embed_keep_mine(handle)
        refreshStatus()
    }

    func copyDiskText() -> String? {
        guard let handle else { return nil }
        return takeOwnedCString(winc_embed_copy_disk_text(handle))
    }

    func focus() {
        guard let view = attachedView else { return }
        view.window?.makeFirstResponder(view)
    }

    /// Resolves the active 1-based line range and snippet for the current selection
    /// or caret position (shared by inline popover, context menu, and inspector).
    func resolveCurrentLineRange() -> WincEditorLineRangeResolver.Result {
        refreshStatus()
        let selected = copySelection()
        let fullText = snapshot.isLargeFile ? nil : copyAllText(maxBytes: 2 * 1024 * 1024)
        return WincEditorLineRangeResolver.resolve(
            cursorLine: Int(max(1, snapshot.cursorLine)),
            selectedText: selected,
            fullText: fullText
        )
    }

    /// Builds an annotation anchor for the current selection or cursor position,
    /// positioned at `viewPoint` (right-click) or the editor caret rect (`⌘⇧C`).
    func makeAnnotationAnchor(at viewPoint: CGPoint? = nil) -> WincEditorAnnotationAnchor? {
        guard let view = attachedView else { return nil }
        let resolved = resolveCurrentLineRange()
        let anchorRect: CGRect
        if let viewPoint {
            let clampedX = min(max(viewPoint.x, 8), max(8, view.bounds.width - 8))
            let clampedY = min(max(viewPoint.y, 8), max(8, view.bounds.height - 8))
            anchorRect = CGRect(x: clampedX - 1, y: clampedY - 1, width: 2, height: 2)
        } else if let handle {
            let caret = winc_embed_caret_rect(handle)
            let x = min(max(CGFloat(caret.x), 8), max(8, view.bounds.width - 8))
            let y = min(max(CGFloat(caret.y), 8), max(8, view.bounds.height - 8))
            anchorRect = CGRect(
                x: x,
                y: y,
                width: max(CGFloat(caret.w), 2),
                height: max(CGFloat(caret.h), 16)
            )
        } else {
            anchorRect = CGRect(x: view.bounds.midX, y: min(40, view.bounds.midY), width: 2, height: 2)
        }
        return WincEditorAnnotationAnchor(
            startLine: resolved.startLine,
            endLine: resolved.endLine,
            snippet: resolved.snippet,
            anchorRectInView: anchorRect,
            sourceView: view
        )
    }

    func copySelection() -> String? {
        guard let handle else { return nil }
        return takeOwnedCString(winc_embed_copy_selection(handle))
    }

    func copyAllText(maxBytes: Int) -> String? {
        guard let handle, maxBytes > 0 else { return nil }
        return takeOwnedCString(winc_embed_copy_all_text(handle, maxBytes))
    }

    @discardableResult
    func replaceAllText(_ text: String) -> Bool {
        guard let handle else { return false }
        let ok = text.withCString { cText in
            winc_embed_replace_all_text(handle, cText)
        }
        if ok {
            refreshStatus()
            requestRender()
        }
        return ok
    }

    func requestRender() {
        attachedView?.renderNow()
    }

    func refreshMetadata() {
        guard let handle else { return }
        cachedLanguage = takeOwnedCString(winc_embed_copy_language_name(handle)) ?? ""
        cachedEncoding = takeOwnedCString(winc_embed_copy_encoding_name(handle)) ?? "UTF-8"
        cachedLineEnding = takeOwnedCString(winc_embed_copy_line_ending_name(handle)) ?? "LF"
        let status = winc_embed_status(handle)
        var sheets: [String] = []
        if status.sheet_count > 0 {
            sheets.reserveCapacity(Int(status.sheet_count))
            for idx in 0..<status.sheet_count {
                if let name = takeOwnedCString(winc_embed_copy_sheet_name(handle, idx)) {
                    sheets.append(name)
                }
            }
        }
        cachedSheetNames = sheets
    }

    func refreshStatus() {
        guard let handle else { return }
        let status = winc_embed_status(handle)
        let lastError = takeOwnedCString(winc_embed_copy_last_error(handle))
        let next = WincEditorSnapshot(
            mode: WincEditorViewMode(status.mode),
            isLargeFile: status.is_large_file,
            isDirty: status.is_dirty,
            isReadOnly: status.is_read_only,
            canSave: status.can_save,
            inConflict: status.in_conflict,
            deletedOnDisk: status.deleted_on_disk,
            hasSelection: status.has_selection,
            hasPreedit: status.has_preedit,
            diffIsIdentical: status.diff_is_identical,
            fellBackFromDiffTooLarge: status.fell_back_from_diff_too_large,
            lineCount: status.line_count,
            cursorLine: status.cursor_line,
            cursorCol: status.cursor_col,
            additions: status.additions,
            deletions: status.deletions,
            hunkCount: status.hunk_count,
            currentHunkIndex: Int(status.current_hunk_index),
            searchMatches: status.search_matches,
            searchCurrent: Int(status.search_current),
            searchTruncated: status.search_truncated,
            searchHasError: status.search_has_error,
            previewKind: WincEditorPreviewKind(status.preview_kind),
            previewMode: WincEditorPreviewMode(status.preview_mode),
            canPreview: status.can_preview,
            canEditSource: status.can_edit_source,
            cursorKind: WincEditorCursorKind(status.cursor_kind),
            previewZoom: status.preview_zoom,
            mediaWidth: status.media_width,
            mediaHeight: status.media_height,
            pageCount: status.page_count,
            currentPage: status.current_page,
            sheetCount: status.sheet_count,
            activeSheet: status.active_sheet,
            cursorCount: status.cursor_count,
            wordWrap: status.word_wrap,
            stickyScroll: status.sticky_scroll,
            minimap: status.minimap,
            hasFolds: status.has_folds,
            blameGutterVisible: status.blame_gutter_visible,
            inlineBlameVisible: status.inline_blame_visible,
            hasBlameData: status.has_blame_data,
            sheetNames: cachedSheetNames,
            languageName: cachedLanguage,
            encodingName: cachedEncoding,
            lineEndingName: cachedLineEnding,
            lastError: lastError
        )
        if next != snapshot {
            snapshot = next
        }
        let m = winc_embed_merge_status(handle)
        let nextMerge = WincMergeSnapshot(
            isActive: m.is_active,
            totalConflicts: Int(m.total_conflicts),
            unresolvedConflicts: Int(m.unresolved_conflicts),
            unappliedNonConflicting: Int(m.unapplied_non_conflicting),
            focusedConflictUnresolved: m.focused_conflict_unresolved,
            canUndo: m.can_undo,
            canRedo: m.can_redo,
            hasUnsavedChanges: m.has_unsaved_changes
        )
        if nextMerge != mergeSnapshot {
            mergeSnapshot = nextMerge
        }
    }

    func takeOwnedCString(_ ptr: UnsafeMutablePointer<CChar>?) -> String? {
        guard let ptr else { return nil }
        defer { winc_embed_string_free(ptr) }
        return String(cString: ptr)
    }

    // MARK: - Unified Conversation Mode

    @discardableResult
    func openConversation(wireData: Data) -> Bool {
        guard let handle, !wireData.isEmpty else { return false }
        previewImageSource = nil
        return wireData.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            return winc_embed_open_conversation(handle, ptr, wireData.count)
        }
    }

    @discardableResult
    func updateConversation(wireData: Data) -> Bool {
        guard let handle, !wireData.isEmpty else { return false }
        return wireData.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            return winc_embed_update_conversation(handle, ptr, wireData.count)
        }
    }

    func conversationMeasureHeight(forWidth width: CGFloat) -> CGFloat {
        guard let handle else { return 1 }
        let safeW = width.isFinite ? min(max(width, 160), 4000) : 760
        let h = winc_embed_conversation_measure_height(handle, Float(safeW))
        return h.isFinite ? max(CGFloat(h), 1) : 1
    }

    func conversationSetScrollY(_ y: CGFloat) {
        guard let handle, y.isFinite else { return }
        winc_embed_conversation_set_scroll_y(handle, Float(y))
    }

    func conversationSetSpinnerPhase(_ phase: Float) {
        guard let handle else { return }
        winc_embed_conversation_set_spinner_phase(handle, phase)
    }

    func conversationHasSpinner() -> Bool {
        guard let handle else { return false }
        return winc_embed_conversation_has_spinner(handle)
    }

    func conversationHScroll(dx: CGFloat, at point: CGPoint) -> Bool {
        guard let handle else { return false }
        return winc_embed_conversation_hscroll(handle, Float(dx), Float(point.x), Float(point.y))
    }

    func conversationHitContext(at point: CGPoint) -> String? {
        guard let handle else { return nil }
        return takeOwnedCString(
            winc_embed_conversation_hit_context(handle, Float(point.x), Float(point.y))
        )
    }

    func conversationHoveredCode() -> String? {
        guard let handle else { return nil }
        return takeOwnedCString(winc_embed_conversation_hovered_code(handle))
    }

    func conversationSearchMatchCount() -> Int {
        guard let handle else { return 0 }
        return Int(winc_embed_conversation_search_match_count(handle))
    }

    func conversationSearchMatchRect(at index: Int) -> CGRect? {
        guard let handle, index >= 0 else { return nil }
        let r = winc_embed_conversation_search_match_rect(handle, UInt64(index))
        guard r.w > 0 && r.h > 0 else { return nil }
        return CGRect(x: CGFloat(r.x), y: CGFloat(r.y), width: CGFloat(r.w), height: CGFloat(r.h))
    }

    func conversationActiveTurnIndex(atY probeY: CGFloat) -> Int? {
        guard let handle else { return nil }
        let idx = winc_embed_conversation_active_turn_index(handle, Float(probeY))
        return idx >= 0 ? Int(idx) : nil
    }

    func conversationTurnTopY(forTurnID turnID: String) -> CGFloat? {
        guard let handle, !turnID.isEmpty else { return nil }
        let y = turnID.withCString { cStr in
            winc_embed_conversation_turn_y(handle, cStr)
        }
        return y >= 0 ? CGFloat(y) : nil
    }

    func conversationTurnPromptRect(forTurnID turnID: String) -> CGRect? {
        guard let handle, !turnID.isEmpty else { return nil }
        let r = turnID.withCString { cStr in
            winc_embed_conversation_turn_prompt_rect(handle, cStr)
        }
        guard r.w > 0 && r.h > 0 else { return nil }
        return CGRect(x: CGFloat(r.x), y: CGFloat(r.y), width: CGFloat(r.w), height: CGFloat(r.h))
    }

    func drainRawActions() -> [(WincActionKind, String)] {
        guard let handle else { return [] }
        var out: [(WincActionKind, String)] = []
        while true {
            var kind = WINC_ACTION_NONE
            guard let ptr = winc_embed_take_action(handle, &kind) else { break }
            defer { winc_embed_string_free(ptr) }
            out.append((kind, String(cString: ptr)))
        }
        return out
    }

    private func withOptionalBytes<R>(
        _ data: Data?,
        _ body: (UnsafePointer<UInt8>?, Int) -> R
    ) -> R {
        guard let data, !data.isEmpty else {
            return body(nil, 0)
        }
        return data.withUnsafeBytes { rawBuffer in
            body(rawBuffer.bindMemory(to: UInt8.self).baseAddress, data.count)
        }
    }
}
