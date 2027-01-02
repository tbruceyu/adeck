import Darwin
import SwiftUI
import UIKit

enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case codeBlock(language: String?, code: String)
    case table(headers: [String], rows: [[String]])
    case blockquote(lines: [String])
    case list(items: [MarkdownListItem])
    case details(summary: String, open: Bool, blocks: [MarkdownBlock])
    case divider
    case paragraph(text: String)

    /// Returns `true` when this block is a table or encloses a table inside nested blocks.
    var containsTable: Bool {
        switch self {
        case .table:
            return true
        case .details(_, _, let children):
            return children.contains(where: \.containsTable)
        case .heading, .codeBlock, .blockquote, .list, .divider, .paragraph:
            return false
        }
    }

    /// Computes whether a `<details>` block should start expanded in conversation/inline views.
    /// Tables inside `<details>` default-expand so comparison tables remain immediately visible,
    /// while users can still tap the header to collapse or re-expand them.
    static func defaultDetailsExpanded(
        initiallyOpen: Bool,
        blocks: [MarkdownBlock],
        autoExpandTableDetails: Bool = true
    ) -> Bool {
        initiallyOpen || (autoExpandTableDetails && blocks.contains(where: \.containsTable))
    }
}

struct MarkdownListItem: Equatable, Sendable {
    enum Marker: Equatable, Sendable {
        case bullet
        case numbered(Int)
        case checkbox(checked: Bool)
    }
    let marker: Marker
    let text: String
    let indent: Int
}

struct MarkdownFileReference: Identifiable, Equatable, Hashable, Sendable {
    let display: String
    let resolvedPath: String
    let isImageSyntax: Bool

    var id: String { resolvedPath }

    var filename: String {
        let name = URL(fileURLWithPath: resolvedPath).lastPathComponent
        return name.isEmpty ? resolvedPath : name
    }

    var kind: RemoteFileKind {
        RemoteFileKind.classify(name: filename, isDir: false, mimeType: nil)
    }
}

enum MarkdownDocumentParser {
    static func parse(_ source: String) -> [MarkdownBlock] {
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var i = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // Collapsible HTML <details><summary>...</summary> ... </details> block
            if let detailsStart = parseDetailsOpen(trimmed) {
                var depth = 1
                var innerLines: [String] = []
                if !detailsStart.trailing.isEmpty {
                    innerLines.append(detailsStart.trailing)
                }
                i += 1
                while i < lines.count && depth > 0 {
                    let cur = lines[i]
                    let curTrim = cur.trimmingCharacters(in: .whitespaces)
                    let curLower = curTrim.lowercased()
                    if curLower.hasPrefix("<details") && (curLower.count == 8 || curLower.dropFirst(8).first?.isWhitespace == true || curLower.dropFirst(8).first == ">") {
                        depth += 1
                        innerLines.append(cur)
                    } else if let closeRange = curLower.range(of: "</details>") {
                        depth -= 1
                        if depth == 0 {
                            let prefix = curTrim[..<closeRange.lowerBound].trimmingCharacters(in: .whitespaces)
                            if !prefix.isEmpty {
                                innerLines.append(prefix)
                            }
                            i += 1
                            break
                        } else {
                            innerLines.append(cur)
                        }
                    } else {
                        innerLines.append(cur)
                    }
                    i += 1
                }
                let parsed = extractDetailsSummaryAndBody(innerLines)
                let innerBlocks = parse(parsed.body)
                blocks.append(.details(
                    summary: parsed.summary,
                    open: detailsStart.open,
                    blocks: innerBlocks
                ))
                continue
            }

            // Fenced code block (``` or ~~~)
            if let fence = parseFenceOpen(trimmed) {
                i += 1
                var codeLines: [String] = []
                while i < lines.count {
                    let current = lines[i]
                    let currentTrimmed = current.trimmingCharacters(in: .whitespaces)
                    if isFenceClose(currentTrimmed, marker: fence.marker, minLength: fence.length) {
                        i += 1
                        break
                    }
                    codeLines.append(current)
                    i += 1
                }
                blocks.append(.codeBlock(language: fence.language, code: codeLines.joined(separator: "\n")))
                continue
            }

            // ATX Heading (# .. ######)
            if let heading = parseHeading(trimmed) {
                blocks.append(.heading(level: heading.level, text: heading.text))
                i += 1
                continue
            }

            // Horizontal rule (---, ***, ___)
            if isHorizontalRule(trimmed) {
                blocks.append(.divider)
                i += 1
                continue
            }

            // GFM Table (header row + separator row)
            if i + 1 < lines.count,
               let headers = parseTableRow(line),
               isTableSeparator(lines[i + 1], expectedColumns: headers.count) {
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rowLine = lines[i]
                    if rowLine.trimmingCharacters(in: .whitespaces).isEmpty { break }
                    guard let cells = parseTableRow(rowLine) else { break }
                    var padded = cells
                    while padded.count < headers.count { padded.append("") }
                    if padded.count > headers.count { padded = Array(padded.prefix(headers.count)) }
                    rows.append(padded)
                    i += 1
                }
                blocks.append(.table(headers: headers, rows: rows))
                continue
            }

            // Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let qTrim = lines[i].trimmingCharacters(in: .whitespaces)
                    guard qTrim.hasPrefix(">") else { break }
                    var content = String(qTrim.dropFirst())
                    if content.hasPrefix(" ") { content.removeFirst() }
                    quoteLines.append(content)
                    i += 1
                }
                blocks.append(.blockquote(lines: quoteLines))
                continue
            }

            // List (unordered, ordered, task list)
            if let firstItem = parseListItem(line) {
                var items: [MarkdownListItem] = [firstItem]
                i += 1
                while i < lines.count {
                    let nextLine = lines[i]
                    if nextLine.trimmingCharacters(in: .whitespaces).isEmpty { break }
                    if let nextItem = parseListItem(nextLine) {
                        items.append(nextItem)
                        i += 1
                    } else if nextLine.hasPrefix("  ") || nextLine.hasPrefix("\t") {
                        let last = items.removeLast()
                        let continuation = nextLine.trimmingCharacters(in: .whitespaces)
                        items.append(MarkdownListItem(
                            marker: last.marker,
                            text: last.text + " " + continuation,
                            indent: last.indent
                        ))
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.list(items: items))
                continue
            }

            // Paragraph (collect consecutive plain lines until next block boundary)
            var paragraphLines: [String] = [line]
            i += 1
            while i < lines.count {
                let next = lines[i]
                let nextTrim = next.trimmingCharacters(in: .whitespaces)
                if nextTrim.isEmpty
                    || parseDetailsOpen(nextTrim) != nil
                    || parseFenceOpen(nextTrim) != nil
                    || parseHeading(nextTrim) != nil
                    || isHorizontalRule(nextTrim)
                    || nextTrim.hasPrefix(">")
                    || parseListItem(next) != nil
                    || (i + 1 < lines.count
                        && parseTableRow(next).map({ isTableSeparator(lines[i + 1], expectedColumns: $0.count) }) == true) {
                    break
                }
                paragraphLines.append(next)
                i += 1
            }
            blocks.append(.paragraph(text: paragraphLines.joined(separator: "\n")))
        }

        return blocks
    }

    private static func parseDetailsOpen(_ trimmed: String) -> (open: Bool, trailing: String)? {
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("<details") else { return nil }
        let afterName = lower.index(lower.startIndex, offsetBy: 8)
        if afterName < lower.endIndex {
            let next = lower[afterName]
            guard next == ">" || next.isWhitespace else { return nil }
        }
        guard let closeBracket = trimmed.firstIndex(of: ">") else { return nil }
        let tagHeader = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 8)..<closeBracket])
        let isOpen = tagHeader
            .split(whereSeparator: { $0.isWhitespace || $0 == "=" || $0 == "\"" || $0 == "'" || $0 == "/" })
            .contains { $0.caseInsensitiveCompare("open") == .orderedSame }
        let trailing = String(trimmed[trimmed.index(after: closeBracket)...]).trimmingCharacters(in: .whitespaces)
        return (isOpen, trailing)
    }

    private static func extractDetailsSummaryAndBody(_ lines: [String]) -> (summary: String, body: String) {
        let joined = lines.joined(separator: "\n")
        let lower = joined.lowercased()
        if let startRange = lower.range(of: "<summary"),
           let openEnd = joined[startRange.upperBound...].firstIndex(of: ">"),
           let closeRange = lower.range(of: "</summary>", range: joined.index(after: openEnd)..<lower.endIndex) {
            let rawSummary = String(joined[joined.index(after: openEnd)..<closeRange.lowerBound])
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let before = String(joined[..<startRange.lowerBound])
            let after = String(joined[closeRange.upperBound...])
            let body = (before + "\n" + after).trimmingCharacters(in: .whitespacesAndNewlines)
            return (rawSummary.isEmpty ? String(localized: "Details") : rawSummary, body)
        }
        return (String(localized: "Details"), joined.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func parseFenceOpen(_ trimmed: String) -> (marker: Character, length: Int, language: String?)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let count = trimmed.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        let info = String(trimmed.dropFirst(count)).trimmingCharacters(in: .whitespaces)
        if first == "`" && info.contains("`") { return nil }
        let lang = info.split(whereSeparator: \.isWhitespace).first.map(String.init)
        return (first, count, lang?.isEmpty == true ? nil : lang)
    }

    private static func isFenceClose(_ trimmed: String, marker: Character, minLength: Int) -> Bool {
        let count = trimmed.prefix(while: { $0 == marker }).count
        return count >= minLength && trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        let hashes = trimmed.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes) else { return nil }
        let rest = trimmed.dropFirst(hashes)
        guard rest.first == " " || rest.first == "\t" else { return nil }
        let text = rest.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (hashes, text)
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let stripped = trimmed.filter { !$0.isWhitespace }
        guard stripped.count >= 3, let ch = stripped.first, ["-", "*", "_"].contains(ch) else {
            return false
        }
        return stripped.allSatisfy { $0 == ch }
    }

    private static func parseTableRow(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        var inner = trimmed
        if inner.hasPrefix("|") { inner.removeFirst() }
        if inner.hasSuffix("|") { inner.removeLast() }
        let cells = inner.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return cells.count >= 2 ? cells : nil
    }

    private static func isTableSeparator(_ line: String, expectedColumns: Int) -> Bool {
        guard let cells = parseTableRow(line), cells.count == expectedColumns else { return false }
        return cells.allSatisfy { cell in
            let core = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return core.count >= 3 && core.allSatisfy { $0 == "-" }
        }
    }

    private static func parseListItem(_ line: String) -> MarkdownListItem? {
        let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" })
        let indent = leadingSpaces.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) } / 2
        let rest = String(line.dropFirst(leadingSpaces.count))

        // Task list: - [x] / - [ ]
        for prefix in ["- [x] ", "- [X] ", "* [x] ", "* [X] "] where rest.hasPrefix(prefix) {
            return MarkdownListItem(
                marker: .checkbox(checked: true),
                text: String(rest.dropFirst(prefix.count)),
                indent: min(indent, 4)
            )
        }
        for prefix in ["- [ ] ", "* [ ] "] where rest.hasPrefix(prefix) {
            return MarkdownListItem(
                marker: .checkbox(checked: false),
                text: String(rest.dropFirst(prefix.count)),
                indent: min(indent, 4)
            )
        }

        // Unordered list: - / * / +
        for prefix in ["- ", "* ", "+ "] where rest.hasPrefix(prefix) {
            return MarkdownListItem(
                marker: .bullet,
                text: String(rest.dropFirst(prefix.count)),
                indent: min(indent, 4)
            )
        }

        // Ordered list: 1. / 1)
        let digits = rest.prefix(while: \.isNumber)
        if !digits.isEmpty, digits.count <= 4, let num = Int(digits) {
            let afterDigits = rest.dropFirst(digits.count)
            if afterDigits.hasPrefix(". ") || afterDigits.hasPrefix(") ") {
                return MarkdownListItem(
                    marker: .numbered(num),
                    text: String(afterDigits.dropFirst(2)),
                    indent: min(indent, 4)
                )
            }
        }
        return nil
    }
}

/// Extracts local Mac file paths referenced inside Agent Markdown responses (images, links,
/// inline code paths, and bare paths) and resolves relative paths against the session `cwd`.
enum MarkdownFileReferenceExtractor {
    private static let linkRegex = try? NSRegularExpression(
        pattern: #"(!?)\[([^\]]*)\]\(([^)\s]+)\)"#
    )
    private static let inlineCodeRegex = try? NSRegularExpression(
        pattern: #"`([^`\n]{2,320})`"#
    )
    private static let barePathRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_@:/\\.\-])((?:~|/[A-Za-z0-9._\-\p{Han}]+|[A-Za-z0-9._\-]+)(?:/[A-Za-z0-9._@+\-\p{Han}]+)+\.[A-Za-z0-9]{1,12}(?::\d+(?::\d+)?(?:-\d+)?)?)"#
    )

    static func extract(
        from markdown: String,
        workingDirectory: String?,
        limit: Int = 8
    ) -> [MarkdownFileReference] {
        guard !markdown.isEmpty else { return [] }
        // Ignore fenced code block bodies when scanning for file references.
        let proseLines = stripFencedCodeBlocks(markdown)
        let fullRange = NSRange(proseLines.startIndex..<proseLines.endIndex, in: proseLines)

        var seen: Set<String> = []
        var results: [MarkdownFileReference] = []

        func appendCandidate(_ raw: String, display: String?, isImage: Bool) {
            guard results.count < limit else { return }
            guard let resolved = resolvePath(raw, workingDirectory: workingDirectory) else { return }
            guard seen.insert(resolved).inserted else { return }
            results.append(MarkdownFileReference(
                display: (display?.isEmpty == false ? display! : URL(fileURLWithPath: resolved).lastPathComponent),
                resolvedPath: resolved,
                isImageSyntax: isImage
            ))
        }

        // 1. Explicit Markdown links & images
        if let matches = linkRegex?.matches(in: proseLines, range: fullRange) {
            for match in matches {
                guard let bangRange = Range(match.range(at: 1), in: proseLines),
                      let labelRange = Range(match.range(at: 2), in: proseLines),
                      let targetRange = Range(match.range(at: 3), in: proseLines) else { continue }
                let isImage = !proseLines[bangRange].isEmpty
                let label = String(proseLines[labelRange])
                let target = String(proseLines[targetRange])
                appendCandidate(target, display: label, isImage: isImage)
            }
        }

        // 2. Inline code paths (`path/to/file.ext:42`)
        if let matches = inlineCodeRegex?.matches(in: proseLines, range: fullRange) {
            for match in matches {
                guard let range = Range(match.range(at: 1), in: proseLines) else { continue }
                let token = String(proseLines[range]).trimmingCharacters(in: .whitespaces)
                if looksLikeFilePath(token) {
                    appendCandidate(token, display: token, isImage: false)
                }
            }
        }

        // 3. Bare paths with file extensions in prose
        if let matches = barePathRegex?.matches(in: proseLines, range: fullRange) {
            for match in matches {
                guard let range = Range(match.range(at: 1), in: proseLines) else { continue }
                let token = String(proseLines[range])
                appendCandidate(token, display: token, isImage: false)
            }
        }

        return results
    }

    static func resolvePath(_ raw: String, workingDirectory: String?) -> String? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.hasPrefix("http://") || cleaned.hasPrefix("https://")
            || cleaned.hasPrefix("mailto:") || cleaned.hasPrefix("data:")
            || cleaned.hasPrefix("#") {
            return nil
        }
        if cleaned.hasPrefix("file://"), let url = URL(string: cleaned) {
            cleaned = url.path
        }
        // Strip :line(:col)?(-endLine)? or #L42 suffixes
        cleaned = stripLocationSuffix(cleaned)
        guard !cleaned.isEmpty, !cleaned.contains("\0") else { return nil }

        // Require either a path separator and plausible extension (or explicit file://)
        guard cleaned.contains("/") else { return nil }
        let ext = URL(fileURLWithPath: cleaned).pathExtension
        guard !ext.isEmpty, ext.count <= 12 else { return nil }

        if cleaned.hasPrefix("/") {
            return URL(fileURLWithPath: cleaned).standardizedFileURL.path
        }
        if cleaned.hasPrefix("~/") {
            if let cwd = workingDirectory, cwd.hasPrefix("/Users/") {
                let parts = cwd.split(separator: "/")
                if parts.count >= 2 {
                    let home = "/Users/\(parts[1])"
                    return URL(fileURLWithPath: home + "/" + cleaned.dropFirst(2)).standardizedFileURL.path
                }
            }
            return nil
        }
        guard let cwd = workingDirectory, cwd.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: cwd, isDirectory: true)
            .appendingPathComponent(cleaned)
            .standardizedFileURL.path
    }

    private static func stripLocationSuffix(_ value: String) -> String {
        var text = value
        if let hashIdx = text.firstIndex(of: "#") {
            text = String(text[..<hashIdx])
        }
        if let range = text.range(of: #":\d+(?::\d+)?(?:-\d+)?$"#, options: .regularExpression) {
            text.removeSubrange(range)
        }
        return text
    }

    private static func looksLikeFilePath(_ token: String) -> Bool {
        guard !token.contains(" "), !token.contains("\t"), token.contains("/") else { return false }
        let stripped = stripLocationSuffix(token)
        let ext = URL(fileURLWithPath: stripped).pathExtension
        return !ext.isEmpty && ext.count <= 12
    }

    private static func stripFencedCodeBlocks(_ source: String) -> String {
        let lines = source.components(separatedBy: "\n")
        var out: [String] = []
        var fenceChar: Character?
        var fenceLength = 0
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let activeChar = fenceChar {
                let runCount = trimmed.prefix(while: { $0 == activeChar }).count
                if runCount >= fenceLength && trimmed.dropFirst(runCount).trimmingCharacters(in: .whitespaces).isEmpty {
                    fenceChar = nil
                    fenceLength = 0
                }
                continue
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let ch = trimmed.first!
                fenceChar = ch
                fenceLength = trimmed.prefix(while: { $0 == ch }).count
                continue
            }
            out.append(line)
        }
        return out.joined(separator: "\n")
    }
}

/// Thread-safe, memory-pressure-aware `NSCache` backing Markdown AST blocks,
/// file reference extraction, and inline `AttributedString` runs so scrolling,
/// pagination pre-warming, and live status updates never stall the main thread.
final class MarkdownRenderCache: @unchecked Sendable {
    static let shared = MarkdownRenderCache()

    private final class BlockBox {
        let markdown: String
        let blocks: [MarkdownBlock]
        init(markdown: String, blocks: [MarkdownBlock]) {
            self.markdown = markdown
            self.blocks = blocks
        }
    }

    private final class RefBox {
        let markdown: String
        let workingDirectory: String?
        let refs: [MarkdownFileReference]
        init(markdown: String, workingDirectory: String?, refs: [MarkdownFileReference]) {
            self.markdown = markdown
            self.workingDirectory = workingDirectory
            self.refs = refs
        }
    }

    private final class InlineBox {
        let raw: String
        let sizeTenths: Int
        let attributed: AttributedString?
        init(raw: String, sizeTenths: Int, attributed: AttributedString?) {
            self.raw = raw
            self.sizeTenths = sizeTenths
            self.attributed = attributed
        }
    }

    private let blockCache: NSCache<NSString, BlockBox> = {
        let cache = NSCache<NSString, BlockBox>()
        cache.countLimit = 1_500
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()

    private let refCache: NSCache<NSString, RefBox> = {
        let cache = NSCache<NSString, RefBox>()
        cache.countLimit = 1_500
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private let inlineCache: NSCache<NSString, InlineBox> = {
        let cache = NSCache<NSString, InlineBox>()
        cache.countLimit = 6_000
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()

    private let diffCache: NSCache<NSString, UnifiedDiffRenderPayload> = {
        let cache = NSCache<NSString, UnifiedDiffRenderPayload>()
        cache.countLimit = 64
        cache.totalCostLimit = 6 * 1024 * 1024
        return cache
    }()

    func diffPayload(for patch: String, isDark: Bool, fontSize: CGFloat = 11.5) -> UnifiedDiffRenderPayload {
        let sizeTenths = Int((fontSize * 10).rounded())
        let salt = "\(isDark ? "d" : "l"):\(sizeTenths)"
        let key = Self.makeKey(patch, salt: salt)
        if let cached = diffCache.object(forKey: key),
           cached.patch == patch,
           cached.isDark == isDark,
           cached.fontSizeTenths == sizeTenths {
            return cached
        }
        let built = UnifiedDiffAttributedBuilder.build(patch: patch, isDark: isDark, fontSize: fontSize)
        diffCache.setObject(
            built,
            forKey: key,
            cost: max(256, patch.utf8.count * 4)
        )
        return built
    }

    private static func makeKey(_ markdown: String, salt: String = "") -> NSString {
        var hasher = Hasher()
        hasher.combine(markdown.utf8.count)
        // Sample prefix, midpoint, and suffix plus full hash via fast UTF-8 bytes.
        hasher.combine(markdown)
        if !salt.isEmpty {
            hasher.combine(salt)
        }
        return "\(markdown.utf8.count):\(hasher.finalize()):\(salt)" as NSString
    }

    /// Fast O(N) byte scan to skip expensive `AttributedString(markdown:)` parsing
    /// for plain prose and table cells containing no inline Markdown delimiters.
    static func mayContainInlineMarkdown(_ raw: String) -> Bool {
        for byte in raw.utf8 {
            switch byte {
            case UInt8(ascii: "*"),
                 UInt8(ascii: "_"),
                 UInt8(ascii: "`"),
                 UInt8(ascii: "["),
                 UInt8(ascii: "~"),
                 UInt8(ascii: "\\"),
                 UInt8(ascii: "<"):
                return true
            default:
                continue
            }
        }
        return raw.contains("http://") || raw.contains("https://")
    }

    func blocks(for markdown: String) -> [MarkdownBlock] {
        let key = Self.makeKey(markdown)
        if let box = blockCache.object(forKey: key), box.markdown == markdown {
            return box.blocks
        }
        let parsed = MarkdownDocumentParser.parse(markdown)
        blockCache.setObject(
            BlockBox(markdown: markdown, blocks: parsed),
            forKey: key,
            cost: max(64, markdown.utf8.count)
        )
        return parsed
    }

    func fileReferences(for markdown: String, workingDirectory: String?) -> [MarkdownFileReference] {
        let key = Self.makeKey(markdown, salt: workingDirectory ?? "")
        if let box = refCache.object(forKey: key),
           box.markdown == markdown,
           box.workingDirectory == workingDirectory {
            return box.refs
        }
        let extracted = MarkdownFileReferenceExtractor.extract(
            from: markdown,
            workingDirectory: workingDirectory
        )
        refCache.setObject(
            RefBox(markdown: markdown, workingDirectory: workingDirectory, refs: extracted),
            forKey: key,
            cost: max(64, extracted.count * 128)
        )
        return extracted
    }

    func inlineAttributed(_ raw: String, size: CGFloat) -> AttributedString? {
        guard !raw.isEmpty, Self.mayContainInlineMarkdown(raw) else {
            return nil
        }
        let sizeTenths = Int((size * 10).rounded())
        let key = Self.makeKey(raw, salt: String(sizeTenths))
        if let box = inlineCache.object(forKey: key),
           box.raw == raw,
           box.sizeTenths == sizeTenths {
            return box.attributed
        }
        let result = Self.parseInlineAttributedUncached(raw, size: size)
        inlineCache.setObject(
            InlineBox(raw: raw, sizeTenths: sizeTenths, attributed: result),
            forKey: key,
            cost: max(64, raw.utf8.count * 2)
        )
        return result
    }

    static func parseInlineAttributedUncached(_ raw: String, size: CGFloat) -> AttributedString? {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        guard var attributed = try? AttributedString(markdown: raw, options: options) else {
            return nil
        }
        for run in attributed.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                attributed[run.range].font = .system(size: max(11, size - 1), design: .monospaced)
                attributed[run.range].foregroundColor = Theme.textPrimary
                attributed[run.range].backgroundColor = Theme.surfaceRaised
            }
            if run.link != nil {
                attributed[run.range].foregroundColor = Theme.accent
                attributed[run.range].underlineStyle = .single
            }
        }
        return attributed
    }

    /// Pre-warms Markdown ASTs, file references, and inline `AttributedString`s
    /// off the main thread before prepending or committing a page of turns so
    /// scrolling into newly loaded history hits warm caches with zero frame drops.
    func prewarm(
        markdownTexts: [String],
        workingDirectory: String?,
        fontSize: CGFloat = 15
    ) {
        for markdown in markdownTexts where !markdown.isEmpty {
            let parsedBlocks = blocks(for: markdown)
            _ = fileReferences(for: markdown, workingDirectory: workingDirectory)
            prewarmBlocks(parsedBlocks, fontSize: fontSize)
        }
    }

    private func prewarmBlocks(_ blocks: [MarkdownBlock], fontSize: CGFloat) {
        for block in blocks {
            switch block {
            case .heading(let level, let text):
                let headingSize: CGFloat = switch level {
                case 1: fontSize + 5.5
                case 2: fontSize + 3.5
                case 3: fontSize + 2.0
                default: fontSize + 0.5
                }
                _ = inlineAttributed(text, size: headingSize)
            case .paragraph(let text):
                _ = inlineAttributed(text, size: fontSize)
            case .blockquote(let lines):
                for line in lines {
                    _ = inlineAttributed(line, size: fontSize - 0.5)
                }
            case .list(let items):
                for item in items {
                    _ = inlineAttributed(item.text, size: fontSize)
                }
            case .table(let headers, let rows):
                let tableFont = fontSize - 1
                for h in headers {
                    _ = inlineAttributed(h, size: tableFont)
                }
                for row in rows {
                    for cell in row {
                        _ = inlineAttributed(cell, size: tableFont)
                    }
                }
            case .details(_, _, let children):
                prewarmBlocks(children, fontSize: fontSize)
            case .codeBlock, .divider:
                break
            }
        }
    }

    func removeAll() {
        blockCache.removeAllObjects()
        refCache.removeAllObjects()
        inlineCache.removeAllObjects()
        diffCache.removeAllObjects()
    }
}

/// Splits a live streaming Markdown reply into an immutable closed-block prefix
/// (`committedPrefix`, 100% cache-hit in `MarkdownRenderCache`) and the small
/// actively growing trailing block (`activeTail`, parsed directly without
/// polluting the cache or running file-reference regexes).
///
/// Uses zero-allocation `UTF8` contiguous scanning + `memchr` for `\n` so a
/// 15 KB reply splits in microseconds at 30 Hz without per-line `String` churn.
enum StreamingMarkdownSplitter {
    static func split(_ markdown: String) -> (committedPrefix: String, activeTail: String) {
        let totalBytes = markdown.utf8.count
        guard totalBytes > 160 else {
            return ("", markdown)
        }
        var copy = markdown
        let cutOffset: Int? = copy.withUTF8 { buffer -> Int? in
            let count = buffer.count
            guard count > 160, let base = buffer.baseAddress else { return nil }

            var fenceChar: UInt8 = 0
            var fenceLen = 0
            var detailsDepth = 0
            var lastSafeCut = -1

            var lineStart = 0
            while lineStart < count {
                let lineEnd: Int
                if let nlPtr = Darwin.memchr(base.advanced(by: lineStart), 0x0A, count - lineStart) {
                    lineEnd = UnsafeRawPointer(nlPtr) - UnsafeRawPointer(base)
                } else {
                    lineEnd = count
                }
                let nextLineStart = lineEnd < count ? (lineEnd + 1) : count

                var s = lineStart
                while s < lineEnd {
                    let b = base[s]
                    if b == 0x20 || b == 0x09 || b == 0x0D { s += 1 } else { break }
                }
                var e = lineEnd
                while e > s {
                    let b = base[e - 1]
                    if b == 0x20 || b == 0x09 || b == 0x0D { e -= 1 } else { break }
                }

                if fenceChar != 0 {
                    if s < e && base[s] == fenceChar {
                        var run = 0
                        while s + run < e && base[s + run] == fenceChar {
                            run += 1
                        }
                        if run >= fenceLen && s + run == e {
                            fenceChar = 0
                            fenceLen = 0
                            if detailsDepth == 0 && nextLineStart < count {
                                lastSafeCut = nextLineStart
                            }
                        }
                    }
                } else if s >= e {
                    // Blank line outside fences and <details> is a safe block boundary.
                    if detailsDepth == 0 && nextLineStart < count {
                        lastSafeCut = nextLineStart
                    }
                } else {
                    let first = base[s]
                    if first == 0x60 || first == 0x7E { // '`' or '~'
                        var run = 0
                        while s + run < e && base[s + run] == first {
                            run += 1
                        }
                        if run >= 3 {
                            let restStart = s + run
                            let restLen = e - restStart
                            let invalidBacktick = first == 0x60
                                && restLen > 0
                                && Darwin.memchr(base.advanced(by: restStart), 0x60, restLen) != nil
                            if !invalidBacktick {
                                fenceChar = first
                                fenceLen = run
                            }
                        }
                    } else if first == 0x3C || detailsDepth > 0 {
                        // Only inspect HTML tags when line starts with '<' or inside <details>.
                        if Self.hasPrefixDetailsOpen(base: base, start: s, end: e) {
                            detailsDepth += 1
                        } else if detailsDepth > 0 && Self.containsDetailsClose(base: base, start: s, end: e) {
                            detailsDepth = max(0, detailsDepth - 1)
                            if detailsDepth == 0 && nextLineStart < count {
                                lastSafeCut = nextLineStart
                            }
                        }
                    }
                }

                lineStart = nextLineStart
            }

            return (lastSafeCut > 0 && lastSafeCut < count) ? lastSafeCut : nil
        }

        guard let cutOffset else {
            return ("", markdown)
        }
        let utf8 = markdown.utf8
        let cutIdx = utf8.index(utf8.startIndex, offsetBy: cutOffset)
        return (String(markdown[..<cutIdx]), String(markdown[cutIdx...]))
    }

    @inline(__always)
    private static func hasPrefixDetailsOpen(base: UnsafePointer<UInt8>, start: Int, end: Int) -> Bool {
        guard end - start >= 8, base[start] == 0x3C else { return false } // '<'
        if (base[start + 1] | 0x20) != 0x64 // 'd'
            || (base[start + 2] | 0x20) != 0x65 // 'e'
            || (base[start + 3] | 0x20) != 0x74 // 't'
            || (base[start + 4] | 0x20) != 0x61 // 'a'
            || (base[start + 5] | 0x20) != 0x69 // 'i'
            || (base[start + 6] | 0x20) != 0x6C // 'l'
            || (base[start + 7] | 0x20) != 0x73 // 's'
        {
            return false
        }
        if end - start == 8 { return true }
        let next = base[start + 8]
        return next == 0x3E || next == 0x20 || next == 0x09
    }

    private static func containsDetailsClose(base: UnsafePointer<UInt8>, start: Int, end: Int) -> Bool {
        guard end - start >= 10 else { return false }
        var p = start
        while p <= end - 10 {
            guard let lt = Darwin.memchr(base.advanced(by: p), 0x3C, (end - 9) - p) else {
                return false
            }
            let pos = UnsafeRawPointer(lt) - UnsafeRawPointer(base)
            if base[pos + 1] == 0x2F // '/'
                && (base[pos + 2] | 0x20) == 0x64
                && (base[pos + 3] | 0x20) == 0x65
                && (base[pos + 4] | 0x20) == 0x74
                && (base[pos + 5] | 0x20) == 0x61
                && (base[pos + 6] | 0x20) == 0x69
                && (base[pos + 7] | 0x20) == 0x6C
                && (base[pos + 8] | 0x20) == 0x73
                && base[pos + 9] == 0x3E
            {
                return true
            }
            p = pos + 1
        }
        return false
    }
}

/// Equatable wrapper for immutable committed blocks during live streaming so
/// SwiftUI skips diffing all earlier paragraphs/tables/code blocks at 30 Hz.
private struct StreamingCommittedMarkdownBlocksView: View, Equatable {
    let blocks: [MarkdownBlock]
    let fontSize: CGFloat
    let autoExpandTableDetails: Bool
    let enableInlineTextSelection: Bool

    var body: some View {
        ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
            MarkdownBlockNodeView(
                block: block,
                fontSize: fontSize,
                autoExpandTableDetails: autoExpandTableDetails,
                enableInlineTextSelection: enableInlineTextSelection
            )
            .equatable()
        }
    }
}

/// Native iOS rich Markdown renderer aligned with Desktop's WincInlineMarkdownView:
/// headings, bold/italic/code inline styling, syntax/diff code blocks with Copy, GFM tables,
/// blockquotes, task lists, and clickable local Mac file references.
struct RichMarkdownView: View, Equatable {
    let markdown: String
    var workingDirectory: String? = nil
    var fontSize: CGFloat = 13.5
    var autoExpandTableDetails: Bool = true
    var enableInlineTextSelection: Bool = true
    var isStreaming: Bool = false
    var diffLookup: RemoteAgentDiffLookup = .empty
    var suppressedFilePaths: Set<String> = []
    var onOpenFile: ((String) -> Void)? = nil
    var onOpenDiff: ((RemoteAgentCodeDiff, [RemoteAgentCodeDiff]) -> Void)? = nil

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.markdown == rhs.markdown
            && lhs.workingDirectory == rhs.workingDirectory
            && lhs.fontSize == rhs.fontSize
            && lhs.autoExpandTableDetails == rhs.autoExpandTableDetails
            && lhs.enableInlineTextSelection == rhs.enableInlineTextSelection
            && lhs.isStreaming == rhs.isStreaming
            && lhs.diffLookup == rhs.diffLookup
            && lhs.suppressedFilePaths == rhs.suppressedFilePaths
    }

    private var blocks: [MarkdownBlock] {
        MarkdownRenderCache.shared.blocks(for: markdown)
    }

    private var fileReferences: [MarkdownFileReference] {
        guard !isStreaming, onOpenFile != nil else { return [] }
        return MarkdownRenderCache.shared.fileReferences(
            for: markdown,
            workingDirectory: workingDirectory
        )
    }

    private func isSuppressed(_ ref: MarkdownFileReference) -> Bool {
        guard !suppressedFilePaths.isEmpty else { return false }
        let key = RemoteAgentCodeDiff.normalizedPathKey(for: ref.resolvedPath)
        if suppressedFilePaths.contains(key) {
            return true
        }
        if let wd = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !wd.isEmpty {
            let stdWD = (wd as NSString).standardizingPath
            let prefix = stdWD.hasSuffix("/") ? stdWD : stdWD + "/"
            if key.hasPrefix(prefix),
               suppressedFilePaths.contains(String(key.dropFirst(prefix.count))) {
                return true
            }
        }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if isStreaming {
                let split = StreamingMarkdownSplitter.split(markdown)
                if !split.committedPrefix.isEmpty {
                    let committedBlocks = MarkdownRenderCache.shared.blocks(for: split.committedPrefix)
                    StreamingCommittedMarkdownBlocksView(
                        blocks: committedBlocks,
                        fontSize: fontSize,
                        autoExpandTableDetails: autoExpandTableDetails,
                        enableInlineTextSelection: enableInlineTextSelection
                    )
                    .equatable()
                }
                if !split.activeTail.isEmpty {
                    let tailBlocks = MarkdownDocumentParser.parse(split.activeTail)
                    ForEach(Array(tailBlocks.enumerated()), id: \.offset) { _, block in
                        MarkdownBlockNodeView(
                            block: block,
                            fontSize: fontSize,
                            autoExpandTableDetails: autoExpandTableDetails,
                            enableInlineTextSelection: enableInlineTextSelection,
                            bypassInlineCache: true
                        )
                    }
                }
            } else {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    MarkdownBlockNodeView(
                        block: block,
                        fontSize: fontSize,
                        autoExpandTableDetails: autoExpandTableDetails,
                        enableInlineTextSelection: enableInlineTextSelection
                    )
                    .equatable()
                }
                if let onOpenFile, !fileReferences.isEmpty {
                    fileReferenceStrip(fileReferences, onOpenFile: onOpenFile)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.openURL, OpenURLAction { url in
            if let onOpenFile {
                if url.scheme == "file" {
                    onOpenFile(url.path)
                    return .handled
                }
                if url.scheme == nil,
                   let resolved = MarkdownFileReferenceExtractor.resolvePath(
                       url.absoluteString,
                       workingDirectory: workingDirectory
                   ) {
                    onOpenFile(resolved)
                    return .handled
                }
            }
            return .systemAction
        })
    }

    @ViewBuilder
    private func fileReferenceStrip(
        _ refs: [MarkdownFileReference],
        onOpenFile: @escaping (String) -> Void
    ) -> some View {
        let visibleRefs = refs.filter { !isSuppressed($0) }
        let partitioned = Self.partitionFileReferences(
            visibleRefs,
            diffLookup: diffLookup,
            workingDirectory: workingDirectory
        )
        if !partitioned.matchedDiffs.isEmpty || !partitioned.otherRefs.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if !partitioned.matchedDiffs.isEmpty, let onOpenDiff {
                    AgentChangedFilesCard(
                        diffs: partitioned.matchedDiffs,
                        onOpenDiff: onOpenDiff
                    )
                }

                if !partitioned.otherRefs.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(partitioned.otherRefs) { ref in
                            Button {
                                onOpenFile(ref.resolvedPath)
                            } label: {
                                HStack(spacing: 8) {
                                    RemoteFileBadgeView(filename: ref.filename)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(ref.filename)
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .foregroundStyle(Theme.textPrimary)
                                            .lineLimit(1)
                                        Text(ref.resolvedPath)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(Theme.textTertiary)
                                            .lineLimit(1)
                                            .truncationMode(.head)
                                    }
                                    Spacer(minLength: 4)
                                    Text(previewBadgeText(for: ref.kind))
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(Theme.accent)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Theme.textTertiary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(Theme.surface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .stroke(Theme.border, lineWidth: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(.top, 4)
        }
    }

    private static func partitionFileReferences(
        _ refs: [MarkdownFileReference],
        diffLookup: RemoteAgentDiffLookup,
        workingDirectory: String?
    ) -> (matchedDiffs: [RemoteAgentCodeDiff], otherRefs: [MarkdownFileReference]) {
        guard !diffLookup.isEmpty else { return ([], refs) }
        var matchedDiffs: [RemoteAgentCodeDiff] = []
        var seenDiffIDs: Set<String> = []
        var otherRefs: [MarkdownFileReference] = []
        for ref in refs {
            if let diff = diffLookup.match(path: ref.resolvedPath, workingDirectory: workingDirectory) {
                if seenDiffIDs.insert(diff.id).inserted {
                    matchedDiffs.append(diff)
                }
            } else {
                otherRefs.append(ref)
            }
        }
        return (matchedDiffs, otherRefs)
    }

    private func previewBadgeText(for kind: RemoteFileKind) -> String {
        switch kind {
        case .video, .audio: String(localized: "Play")
        default: String(localized: "Preview")
        }
    }
}

/// Concrete typed block renderer eliminating `AnyView` type erasure inside
/// recursive `<details>` blocks while preserving full SwiftUI structural identity.
private struct MarkdownBlockNodeView: View, Equatable {
    let block: MarkdownBlock
    let fontSize: CGFloat
    let autoExpandTableDetails: Bool
    var enableInlineTextSelection: Bool = true
    var bypassInlineCache: Bool = false

    var body: some View {
        switch block {
        case .heading(let level, let text):
            Self.inlineText(text, size: headingSize(level), weight: .bold, bypassCache: bypassInlineCache)
                .foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, level <= 2 ? 4 : 2)

        case .paragraph(let text):
            Self.inlineText(text, size: fontSize, bypassCache: bypassInlineCache)
                .foregroundStyle(Theme.textPrimary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)

        case .codeBlock(let language, let code):
            MarkdownCodeBlockView(
                language: language,
                code: code,
                enableInlineTextSelection: enableInlineTextSelection
            )

        case .table(let headers, let rows):
            MarkdownTableView(headers: headers, rows: rows, fontSize: fontSize - 1)

        case .blockquote(let lines):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Theme.accent.opacity(0.75))
                    .frame(width: 3)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Self.inlineText(line, size: fontSize - 0.5)
                            .foregroundStyle(Theme.textSecondary)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Theme.surfaceDeep.opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

        case .list(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        listMarker(item.marker)
                            .fixedSize()
                        Self.inlineText(item.text, size: fontSize)
                            .foregroundStyle(Theme.textPrimary)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .layoutPriority(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, CGFloat(item.indent) * 14)
                }
            }

        case .details(let summary, let initiallyOpen, let innerBlocks):
            MarkdownDetailsBlockView(
                summary: summary,
                initiallyOpen: initiallyOpen,
                autoExpandTableDetails: autoExpandTableDetails,
                enableInlineTextSelection: enableInlineTextSelection,
                blocks: innerBlocks,
                fontSize: fontSize
            )

        case .divider:
            Rectangle()
                .fill(Theme.border)
                .frame(height: 1)
                .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func listMarker(_ marker: MarkdownListItem.Marker) -> some View {
        switch marker {
        case .bullet:
            Text("•")
                .font(.system(size: fontSize, weight: .bold))
                .foregroundStyle(Theme.accent)
        case .numbered(let number):
            Text("\(number).")
                .font(.system(size: fontSize - 1, weight: .semibold, design: .monospaced))
                .foregroundStyle(Theme.textSecondary)
        case .checkbox(let checked):
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: fontSize - 1, weight: .semibold))
                .foregroundStyle(checked ? Theme.success : Theme.textTertiary)
        }
    }

    static func inlineText(
        _ raw: String,
        size: CGFloat,
        weight: Font.Weight = .regular,
        bypassCache: Bool = false
    ) -> Text {
        if bypassCache {
            if MarkdownRenderCache.mayContainInlineMarkdown(raw),
               let attributed = MarkdownRenderCache.parseInlineAttributedUncached(raw, size: size) {
                return Text(attributed)
                    .font(.system(size: size, weight: weight))
            }
            return Text(raw)
                .font(.system(size: size, weight: weight))
        }
        if let attributed = MarkdownRenderCache.shared.inlineAttributed(raw, size: size) {
            return Text(attributed)
                .font(.system(size: size, weight: weight))
        }
        return Text(raw)
            .font(.system(size: size, weight: weight))
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: fontSize + 5.5
        case 2: fontSize + 3.5
        case 3: fontSize + 2.0
        default: fontSize + 0.5
        }
    }
}

private struct MarkdownDetailsBlockView: View {
    let summary: String
    let initiallyOpen: Bool
    let autoExpandTableDetails: Bool
    let enableInlineTextSelection: Bool
    let blocks: [MarkdownBlock]
    let fontSize: CGFloat

    @State private var isExpanded: Bool
    @State private var hasUserToggled = false

    private var shouldDefaultExpand: Bool {
        MarkdownBlock.defaultDetailsExpanded(
            initiallyOpen: initiallyOpen,
            blocks: blocks,
            autoExpandTableDetails: autoExpandTableDetails
        )
    }

    init(
        summary: String,
        initiallyOpen: Bool,
        autoExpandTableDetails: Bool,
        enableInlineTextSelection: Bool = true,
        blocks: [MarkdownBlock],
        fontSize: CGFloat
    ) {
        self.summary = summary
        self.initiallyOpen = initiallyOpen
        self.autoExpandTableDetails = autoExpandTableDetails
        self.enableInlineTextSelection = enableInlineTextSelection
        self.blocks = blocks
        self.fontSize = fontSize
        _isExpanded = State(initialValue: MarkdownBlock.defaultDetailsExpanded(
            initiallyOpen: initiallyOpen,
            blocks: blocks,
            autoExpandTableDetails: autoExpandTableDetails
        ))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                hasUserToggled = true
                withAnimation(.easeOut(duration: 0.16)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.accentForeground)
                        .frame(width: 12)
                    Text(summary)
                        .font(.system(size: fontSize, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 10)
                .background(Theme.surfaceDeep.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Theme.border, lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, child in
                        MarkdownBlockNodeView(
                            block: child,
                            fontSize: fontSize,
                            autoExpandTableDetails: autoExpandTableDetails,
                            enableInlineTextSelection: enableInlineTextSelection
                        )
                    }
                }
                .padding(.leading, 8)
                .transition(.opacity)
            }
        }
        .onChange(of: shouldDefaultExpand) { _, newValue in
            if newValue && !hasUserToggled {
                isExpanded = true
            }
        }
    }
}

private struct MarkdownCodeBlockView: View {
    let language: String?
    let code: String
    var enableInlineTextSelection: Bool = true
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    private var isDiff: Bool {
        let lower = language?.lowercased() ?? ""
        return lower == "diff" || lower == "patch"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language?.isEmpty == false ? language!.uppercased() : String(localized: "CODE"))
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(Theme.textTertiary)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    MobileHaptics.success()
                    copied = true
                    copyResetTask?.cancel()
                    copyResetTask = Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        guard !Task.isCancelled else { return }
                        copied = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        Text(copied ? "Copied" : "Copy")
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(copied ? Theme.success : Theme.textSecondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(Theme.surfaceRaised.opacity(0.7))

            Rectangle().fill(Theme.border).frame(height: 1)

            ScrollView(.horizontal, showsIndicators: true) {
                if isDiff {
                    UnifiedDiffCodeView(
                        patch: code,
                        enableInlineTextSelection: enableInlineTextSelection
                    )
                    .padding(10)
                } else if enableInlineTextSelection {
                    Text(code)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Theme.codeText)
                        .textSelection(.enabled)
                        .padding(10)
                } else {
                    Text(code)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Theme.codeText)
                        .padding(10)
                }
            }
        }
        .background(Theme.codeBg)
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(Theme.border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}

private struct MarkdownTableView: View {
    let headers: [String]
    let rows: [[String]]
    let fontSize: CGFloat

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { idx, header in
                        cellText(header, bold: true)
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .frame(minWidth: 84, alignment: .leading)
                            .background(Theme.surfaceRaised.opacity(0.75))
                            .overlay(alignment: .trailing) {
                                if idx < headers.count - 1 {
                                    Rectangle().fill(Theme.border).frame(width: 1)
                                }
                            }
                    }
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { colIdx, cell in
                            cellText(cell, bold: false)
                                .foregroundStyle(Theme.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .frame(minWidth: 84, alignment: .leading)
                                .background(rowIdx.isMultiple(of: 2) ? Theme.surfaceDeep : Theme.surface.opacity(0.65))
                                .overlay(alignment: .top) {
                                    Rectangle().fill(Theme.border.opacity(0.7)).frame(height: 1)
                                }
                                .overlay(alignment: .trailing) {
                                    if colIdx < row.count - 1 {
                                        Rectangle().fill(Theme.border.opacity(0.7)).frame(width: 1)
                                    }
                                }
                        }
                    }
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Theme.border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func cellText(_ raw: String, bold: Bool) -> Text {
        if let attr = MarkdownRenderCache.shared.inlineAttributed(raw, size: fontSize) {
            return Text(attr).font(.system(size: fontSize, weight: bold ? .semibold : .regular))
        }
        return Text(raw).font(.system(size: fontSize, weight: bold ? .semibold : .regular))
    }
}

extension String {
    /// Zero-allocation O(1)-typical check for whether a string contains any
    /// non-whitespace character, avoiding `trimmingCharacters(in:)` allocations
    /// on multi-kilobyte transcripts and tool outputs inside SwiftUI `body`.
    var hasNonWhitespaceContent: Bool {
        for byte in utf8 {
            if byte < 0x80 {
                if byte != 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D && byte != 0x0C && byte != 0x0B {
                    return true
                }
            } else {
                // Non-ASCII byte: check Unicode scalars cleanly.
                for scalar in unicodeScalars {
                    if !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                        return true
                    }
                }
                return false
            }
        }
        return false
    }
}

/// Immutable cached render payload for a unified diff chunk rendered via native
/// TextKit (`UnifiedDiffTextView`) instead of per-line SwiftUI `VStack` nodes.
final class UnifiedDiffRenderPayload: @unchecked Sendable {
    static let lineKindContext: UInt8 = 0
    static let lineKindMeta: UInt8 = 1
    static let lineKindHunk: UInt8 = 2
    static let lineKindAdded: UInt8 = 3
    static let lineKindRemoved: UInt8 = 4

    let patch: String
    let isDark: Bool
    let fontSizeTenths: Int
    let lineHeight: CGFloat
    let charAdvance: CGFloat
    let attributedText: NSAttributedString
    let lineKinds: [UInt8]
    let maxLineColumns: Int

    var lineCount: Int { lineKinds.count }

    init(
        patch: String,
        isDark: Bool,
        fontSizeTenths: Int,
        lineHeight: CGFloat,
        charAdvance: CGFloat,
        attributedText: NSAttributedString,
        lineKinds: [UInt8],
        maxLineColumns: Int
    ) {
        self.patch = patch
        self.isDark = isDark
        self.fontSizeTenths = fontSizeTenths
        self.lineHeight = lineHeight
        self.charAdvance = charAdvance
        self.attributedText = attributedText
        self.lineKinds = lineKinds
        self.maxLineColumns = maxLineColumns
    }
}

enum UnifiedDiffAttributedBuilder {
    static let defaultFontSize: CGFloat = 11.5
    static let verticalInset: CGFloat = 2
    static let horizontalInset: CGFloat = 6

    static func lineHeight(for fontSize: CGFloat) -> CGFloat {
        ceil(fontSize * 1.48)
    }

    /// Splits a large unified diff into fixed line-count chunks so `RemoteCodeDiffSheet`
    /// can render giant patches lazily with uniform full-width alignment across chunks.
    static func chunks(
        for patch: String,
        linesPerChunk: Int = 80
    ) -> (chunks: [String], maxColumns: Int, totalLines: Int) {
        guard !patch.isEmpty else { return ([""], 0, 1) }
        let safeChunkSize = max(1, linesPerChunk)
        var chunks: [String] = []
        var maxColumns = 0
        var totalLines = 0
        var currentChunkLines: [Substring] = []
        currentChunkLines.reserveCapacity(safeChunkSize)

        var cursor = patch.startIndex
        while cursor <= patch.endIndex {
            let lineEnd = patch[cursor...].firstIndex(of: "\n") ?? patch.endIndex
            let line = patch[cursor..<lineEnd]
            let cols = estimatedColumns(of: line)
            if cols > maxColumns { maxColumns = cols }
            currentChunkLines.append(line)
            totalLines += 1
            if currentChunkLines.count >= safeChunkSize {
                chunks.append(currentChunkLines.joined(separator: "\n"))
                currentChunkLines.removeAll(keepingCapacity: true)
            }
            if lineEnd == patch.endIndex {
                break
            }
            cursor = patch.index(after: lineEnd)
        }
        if !currentChunkLines.isEmpty {
            chunks.append(currentChunkLines.joined(separator: "\n"))
        }
        if chunks.isEmpty {
            chunks = [""]
        }
        return (chunks, maxColumns, max(1, totalLines))
    }

    static func estimatedCharAdvance(fontSize: CGFloat = defaultFontSize) -> CGFloat {
        let font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let sample = NSAttributedString(string: "MMMMMMMMMM", attributes: [.font: font])
        return ceil(sample.size().width / 10.0 * 100.0) / 100.0
    }

    static func build(
        patch: String,
        isDark: Bool,
        fontSize: CGFloat = defaultFontSize
    ) -> UnifiedDiffRenderPayload {
        let traits = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)
        let font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let lineH = lineHeight(for: fontSize)
        let charAdvance = estimatedCharAdvance(fontSize: fontSize)

        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineH
        paragraph.maximumLineHeight = lineH
        paragraph.lineBreakMode = .byClipping

        let colorMeta = UIColor(Theme.textTertiary).resolvedColor(with: traits)
        let colorHunk = UIColor(Theme.linkBlue).resolvedColor(with: traits)
        let colorAdded = UIColor(Theme.diffAdded).resolvedColor(with: traits)
        let colorRemoved = UIColor(Theme.diffRemoved).resolvedColor(with: traits)
        let colorContext = UIColor(Theme.codeText).resolvedColor(with: traits)

        let metaAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: colorMeta, .paragraphStyle: paragraph]
        let hunkAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: colorHunk, .paragraphStyle: paragraph]
        let addedAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: colorAdded, .paragraphStyle: paragraph]
        let removedAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: colorRemoved, .paragraphStyle: paragraph]
        let contextAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: colorContext, .paragraphStyle: paragraph]

        let result = NSMutableAttributedString()
        var lineKinds: [UInt8] = []
        var maxColumns = 0

        let estimatedLines = max(1, patch.utf8.count / 36)
        lineKinds.reserveCapacity(estimatedLines)

        var cursor = patch.startIndex
        var isFirstLine = true
        while cursor <= patch.endIndex {
            let lineEnd = patch[cursor...].firstIndex(of: "\n") ?? patch.endIndex
            let slice = patch[cursor..<lineEnd]
            let kind = classifyLine(slice)
            lineKinds.append(kind)
            let cols = estimatedColumns(of: slice)
            if cols > maxColumns { maxColumns = cols }

            let attrs: [NSAttributedString.Key: Any] = switch kind {
            case UnifiedDiffRenderPayload.lineKindMeta: metaAttrs
            case UnifiedDiffRenderPayload.lineKindHunk: hunkAttrs
            case UnifiedDiffRenderPayload.lineKindAdded: addedAttrs
            case UnifiedDiffRenderPayload.lineKindRemoved: removedAttrs
            default: contextAttrs
            }

            if !isFirstLine {
                result.append(NSAttributedString(string: "\n", attributes: contextAttrs))
            }
            isFirstLine = false
            let lineString = slice.isEmpty ? " " : String(slice)
            result.append(NSAttributedString(string: lineString, attributes: attrs))

            if lineEnd == patch.endIndex {
                break
            }
            cursor = patch.index(after: lineEnd)
        }

        if lineKinds.isEmpty {
            lineKinds.append(UnifiedDiffRenderPayload.lineKindContext)
            result.append(NSAttributedString(string: " ", attributes: contextAttrs))
        }

        return UnifiedDiffRenderPayload(
            patch: patch,
            isDark: isDark,
            fontSizeTenths: Int((fontSize * 10).rounded()),
            lineHeight: lineH,
            charAdvance: charAdvance,
            attributedText: result,
            lineKinds: lineKinds,
            maxLineColumns: maxColumns
        )
    }

    private static func classifyLine(_ line: Substring) -> UInt8 {
        if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff ") || line.hasPrefix("index ") {
            return UnifiedDiffRenderPayload.lineKindMeta
        }
        if line.hasPrefix("@@") {
            return UnifiedDiffRenderPayload.lineKindHunk
        }
        if line.hasPrefix("+") {
            return UnifiedDiffRenderPayload.lineKindAdded
        }
        if line.hasPrefix("-") {
            return UnifiedDiffRenderPayload.lineKindRemoved
        }
        return UnifiedDiffRenderPayload.lineKindContext
    }

    private static func estimatedColumns(of line: Substring) -> Int {
        var cols = 0
        for scalar in line.unicodeScalars {
            if scalar == "\t" {
                cols += 4
            } else if scalar.value >= 0x1100 {
                cols += 2
            } else {
                cols += 1
            }
        }
        return cols
    }
}

/// Native TextKit diff view drawing full-width per-line tint bands directly in
/// `draw(_:)` clipped to the dirty rect — rendering 1,000-line patches in a single
/// UIView instead of ~7,000 SwiftUI nodes.
final class UnifiedDiffTextView: UITextView {
    private var lineKinds: [UInt8] = []
    private var diffLineHeight: CGFloat = UnifiedDiffAttributedBuilder.lineHeight(for: UnifiedDiffAttributedBuilder.defaultFontSize)
    private var isDarkAppearance = false
    private var addedBgColor: UIColor = .clear
    private var removedBgColor: UIColor = .clear
    private var hunkBgColor: UIColor = .clear
    private var lastAppliedSignature: String = ""

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        backgroundColor = .clear
        isOpaque = false
        isEditable = false
        isScrollEnabled = false
        dataDetectorTypes = []
        adjustsFontForContentSizeCategory = false
        textContainerInset = UIEdgeInsets(
            top: UnifiedDiffAttributedBuilder.verticalInset,
            left: UnifiedDiffAttributedBuilder.horizontalInset,
            bottom: UnifiedDiffAttributedBuilder.verticalInset,
            right: UnifiedDiffAttributedBuilder.horizontalInset
        )
        self.textContainer.lineFragmentPadding = 0
        self.textContainer.widthTracksTextView = false
        self.textContainer.size = CGSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(payload: UnifiedDiffRenderPayload, enableSelection: Bool) {
        if isSelectable != enableSelection {
            isSelectable = enableSelection
        }
        isUserInteractionEnabled = enableSelection
        let sig = "\(ObjectIdentifier(payload).hashValue):\(payload.isDark)"
        guard sig != lastAppliedSignature else { return }
        lastAppliedSignature = sig
        lineKinds = payload.lineKinds
        diffLineHeight = payload.lineHeight
        isDarkAppearance = payload.isDark

        let traits = UITraitCollection(userInterfaceStyle: payload.isDark ? .dark : .light)
        addedBgColor = UIColor(Theme.diffAddedBg).resolvedColor(with: traits)
        removedBgColor = UIColor(Theme.diffRemovedBg).resolvedColor(with: traits)
        hunkBgColor = UIColor(Theme.diffHunkBg).resolvedColor(with: traits)

        attributedText = payload.attributedText
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard !lineKinds.isEmpty, let ctx = UIGraphicsGetCurrentContext() else {
            super.draw(rect)
            return
        }
        let topInset = textContainerInset.top
        let lineH = max(1, diffLineHeight)
        let firstLine = max(0, Int(floor((rect.minY - topInset) / lineH)))
        let lastLine = min(lineKinds.count - 1, Int(ceil((rect.maxY - topInset) / lineH)))
        if firstLine <= lastLine {
            let fullWidth = bounds.width
            for index in firstLine...lastLine {
                let color: UIColor? = switch lineKinds[index] {
                case UnifiedDiffRenderPayload.lineKindAdded: addedBgColor
                case UnifiedDiffRenderPayload.lineKindRemoved: removedBgColor
                case UnifiedDiffRenderPayload.lineKindHunk: hunkBgColor
                default: nil
                }
                if let color {
                    ctx.setFillColor(color.cgColor)
                    ctx.fill(CGRect(
                        x: 0,
                        y: topInset + CGFloat(index) * lineH,
                        width: fullWidth,
                        height: lineH
                    ))
                }
            }
        }
        super.draw(rect)
    }
}

private struct UnifiedDiffTextViewRepresentable: UIViewRepresentable {
    let payload: UnifiedDiffRenderPayload
    let enableInlineTextSelection: Bool
    let minContentWidth: CGFloat

    func makeUIView(context: Context) -> UnifiedDiffTextView {
        let view = UnifiedDiffTextView(frame: .zero, textContainer: nil)
        view.apply(payload: payload, enableSelection: enableInlineTextSelection)
        return view
    }

    func updateUIView(_ uiView: UnifiedDiffTextView, context: Context) {
        uiView.apply(payload: payload, enableSelection: enableInlineTextSelection)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: UnifiedDiffTextView,
        context: Context
    ) -> CGSize? {
        let textWidth = ceil(CGFloat(payload.maxLineColumns) * payload.charAdvance)
            + UnifiedDiffAttributedBuilder.horizontalInset * 2 + 8
        let proposedW = proposal.width ?? 0
        let width = max(max(textWidth, minContentWidth), proposedW.isFinite ? proposedW : 0)
        let height = ceil(CGFloat(max(1, payload.lineCount)) * payload.lineHeight)
            + UnifiedDiffAttributedBuilder.verticalInset * 2
        return CGSize(width: max(1, width), height: max(payload.lineHeight, height))
    }
}

/// Color-coded unified diff renderer shared by Markdown `diff` blocks and the Changed Files viewer.
/// Backed by a single cached native `UITextView` + TextKit payload instead of per-line SwiftUI rows.
struct UnifiedDiffCodeView: View, Equatable {
    let patch: String
    var enableInlineTextSelection: Bool = true
    var minContentWidth: CGFloat = 0

    @Environment(\.colorScheme) private var colorScheme

    nonisolated static func == (lhs: UnifiedDiffCodeView, rhs: UnifiedDiffCodeView) -> Bool {
        lhs.patch == rhs.patch
            && lhs.enableInlineTextSelection == rhs.enableInlineTextSelection
            && lhs.minContentWidth == rhs.minContentWidth
    }

    var body: some View {
        let payload = MarkdownRenderCache.shared.diffPayload(
            for: patch,
            isDark: colorScheme == .dark
        )
        UnifiedDiffTextViewRepresentable(
            payload: payload,
            enableInlineTextSelection: enableInlineTextSelection,
            minContentWidth: minContentWidth
        )
    }
}
