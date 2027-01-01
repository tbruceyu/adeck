import Foundation

/// Resolves file paths mentioned in Agent Markdown, tool inputs, or diff rows against
/// a session's working directory and rewrites verified file references into clickable
/// Markdown links so clicking them opens `FilePreviewController`.
enum AgentMarkdownFileLinker {
    private final class LinkedResultBox: NSObject {
        let value: String
        init(_ value: String) { self.value = value }
    }

    private final class ExistenceBox: NSObject {
        let resolvedPath: String?
        init(_ resolvedPath: String?) { self.resolvedPath = resolvedPath }
    }

    nonisolated(unsafe) private static let markdownCache: NSCache<NSString, LinkedResultBox> = {
        let cache = NSCache<NSString, LinkedResultBox>()
        cache.countLimit = 256
        return cache
    }()

    nonisolated(unsafe) private static let existenceCache: NSCache<NSString, ExistenceBox> = {
        let cache = NSCache<NSString, ExistenceBox>()
        cache.countLimit = 4096
        return cache
    }()

    /// Matches bare file paths in prose (must contain `/` and end in a plausible path segment).
    private static let barePathRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_@:/\\.\-])((?:~|\.\.?|/[A-Za-z0-9._\-\u{4E00}-\u{9FFF}]+|[A-Za-z0-9._\-]+)(?:/[A-Za-z0-9._@+\-\u{4E00}-\u{9FFF}]+)+(?::\d+(?::\d+)?(?:-\d+)?)?)"#
    )

    /// Fast O(1) cache lookup safe to call from the main thread without performing
    /// any regex scanning or filesystem I/O. Returns `nil` on a cache miss so callers
    /// can linkify asynchronously off the main thread.
    static func cachedLinkify(_ markdown: String, workingDirectory: String?) -> String? {
        guard !markdown.isEmpty else { return markdown }
        let base = normalizedDirectory(workingDirectory) ?? ""
        let cacheKey = "\(base)\u{0}\(markdown.count)\u{0}\(markdown.hashValue)" as NSString
        return markdownCache.object(forKey: cacheKey)?.value
    }

    /// Rewrites verified file path mentions outside fenced code blocks and existing
    /// Markdown links into clickable `[display](file://...)` links.
    static func linkify(_ markdown: String, workingDirectory: String?) -> String {
        guard !markdown.isEmpty else { return markdown }
        let base = normalizedDirectory(workingDirectory) ?? ""
        let cacheKey = "\(base)\u{0}\(markdown.count)\u{0}\(markdown.hashValue)" as NSString
        if let cached = markdownCache.object(forKey: cacheKey) {
            return cached.value
        }

        let lines = markdown.components(separatedBy: "\n")
        var output: [String] = []
        output.reserveCapacity(lines.count)

        var fenceMarker: Character?
        var fenceLength = 0

        for line in lines {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if let currentMarker = fenceMarker {
                output.append(line)
                if isClosingFence(trimmed, marker: currentMarker, minLength: fenceLength) {
                    fenceMarker = nil
                    fenceLength = 0
                }
                continue
            }

            if let opening = openingFence(trimmed) {
                fenceMarker = opening.marker
                fenceLength = opening.length
                output.append(line)
                continue
            }

            output.append(linkifyLine(line, workingDirectory: base.isEmpty ? nil : base))
        }

        let result = output.joined(separator: "\n")
        markdownCache.setObject(LinkedResultBox(result), forKey: cacheKey)
        return result
    }

    /// Resolves a raw file path (which may be relative, `~`-prefixed, `file://`, or carry
    /// a `:line(:col)?(-endLine)?` / `#L42` suffix) to an existing non-directory file URL.
    static func resolveExistingFileURL(
        _ rawPath: String,
        workingDirectory: String?
    ) -> URL? {
        guard let resolved = resolveExistingFilePath(rawPath, workingDirectory: workingDirectory) else {
            return nil
        }
        return URL(fileURLWithPath: resolved)
    }

    static func resolveExistingFilePath(
        _ rawPath: String,
        workingDirectory: String?
    ) -> String? {
        let cleaned = stripLocationSuffix(from: rawPath)
        guard !cleaned.isEmpty else { return nil }
        guard !cleaned.hasPrefix("http://"),
              !cleaned.hasPrefix("https://"),
              !cleaned.hasPrefix("mailto:"),
              !cleaned.hasPrefix("data:") else {
            return nil
        }

        let base = normalizedDirectory(workingDirectory) ?? ""
        let cacheKey = "\(base)\u{0}\(cleaned)" as NSString
        if let cached = existenceCache.object(forKey: cacheKey) {
            return cached.resolvedPath
        }

        let resolved = lookupExistingFile(cleaned, workingDirectory: base.isEmpty ? nil : base)
        existenceCache.setObject(ExistenceBox(resolved), forKey: cacheKey)
        return resolved
    }

    // MARK: - Line Rewriting

    private static func linkifyLine(_ line: String, workingDirectory: String?) -> String {
        guard !line.isEmpty else { return line }
        // Quick skip when a line cannot contain inline code or a slash-bearing path.
        guard line.contains("`") || line.contains("/") else { return line }

        let chars = Array(line)
        let n = chars.count
        var out = String()
        out.reserveCapacity(line.count + 32)
        var i = 0

        while i < n {
            // Preserve existing Markdown links/images `[...](...)` and `![...](...)` verbatim.
            if chars[i] == "[" || (chars[i] == "!" && i + 1 < n && chars[i + 1] == "[") {
                if let endIdx = matchMarkdownLink(chars, from: i) {
                    out.append(contentsOf: chars[i..<endIdx])
                    i = endIdx
                    continue
                }
            }

            // Preserve autolinks `<...>` verbatim.
            if chars[i] == "<", let closeIdx = matchAutolink(chars, from: i) {
                out.append(contentsOf: chars[i..<closeIdx])
                i = closeIdx
                continue
            }

            // Inspect inline code spans `` `...` `` (single backtick spans; multi-backtick spans left intact).
            if chars[i] == "`" {
                var tickEnd = i
                while tickEnd < n && chars[tickEnd] == "`" {
                    tickEnd += 1
                }
                let tickCount = tickEnd - i
                if let closeStart = findClosingTicks(chars, from: tickEnd, count: tickCount) {
                    let spanEnd = closeStart + tickCount
                    if tickCount == 1 {
                        let inner = String(chars[tickEnd..<closeStart])
                        if let resolved = resolveInlineCodeFile(inner, workingDirectory: workingDirectory),
                           let target = encodedFileLinkTarget(for: resolved) {
                            // Escape any closing bracket inside label defensively.
                            if !inner.contains("[") && !inner.contains("]") {
                                out.append("[`")
                                out.append(inner)
                                out.append("`](")
                                out.append(target)
                                out.append(")")
                                i = spanEnd
                                continue
                            }
                        }
                    }
                    out.append(contentsOf: chars[i..<spanEnd])
                    i = spanEnd
                    continue
                }
            }

            // Collect plain prose segment up to the next link, autolink, or backtick.
            let segStart = i
            i += 1
            while i < n && chars[i] != "`" && chars[i] != "[" && chars[i] != "<"
                    && !(chars[i] == "!" && i + 1 < n && chars[i + 1] == "[") {
                i += 1
            }
            let segment = String(chars[segStart..<i])
            out.append(linkifyPlainSegment(segment, workingDirectory: workingDirectory))
        }

        return out
    }

    private static func linkifyPlainSegment(_ segment: String, workingDirectory: String?) -> String {
        guard segment.contains("/"), let regex = barePathRegex else {
            return segment
        }

        let ns = segment as NSString
        let matches = regex.matches(in: segment, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return segment }

        var result = String()
        result.reserveCapacity(segment.count + 32)
        var cursor = 0

        for match in matches {
            let range = match.range(at: 1)
            guard range.location >= cursor else { continue }

            // Skip URLs such as `https://foo/bar` or `file:///foo/bar`.
            if isPartOfURL(ns, before: range.location) {
                continue
            }

            let rawToken = ns.substring(with: range)
            let trimmedToken = trimTrailingPunctuation(rawToken)
            guard !trimmedToken.isEmpty else { continue }

            guard let resolved = resolveExistingFilePath(trimmedToken, workingDirectory: workingDirectory),
                  let target = encodedFileLinkTarget(for: resolved) else {
                continue
            }

            let trimmedUTF16Len = (trimmedToken as NSString).length
            let beforeRange = NSRange(location: cursor, length: range.location - cursor)
            result.append(ns.substring(with: beforeRange))
            result.append("[")
            result.append(trimmedToken)
            result.append("](")
            result.append(target)
            result.append(")")
            cursor = range.location + trimmedUTF16Len
        }

        if cursor == 0 {
            return segment
        }
        if cursor < ns.length {
            result.append(ns.substring(from: cursor))
        }
        return result
    }

    private static func resolveInlineCodeFile(
        _ inner: String,
        workingDirectory: String?
    ) -> String? {
        let trimmed = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 320 else { return nil }
        // Ignore shell commands, flags, or multi-token code snippets.
        if trimmed.contains("\n") || trimmed.contains("\t") || trimmed.hasPrefix("-") {
            return nil
        }
        // Reject generic tokens with spaces unless it is an explicit existing path.
        if trimmed.contains(" ") && !trimmed.contains("/") {
            return nil
        }
        // Require either a path separator, a tilde prefix, or a filename with an extension (e.g. `Cargo.toml`).
        let looksLikePath = trimmed.contains("/")
            || trimmed.hasPrefix("~")
            || (trimmed.contains(".") && !trimmed.hasPrefix(".") && !trimmed.hasSuffix("."))
        guard looksLikePath else { return nil }
        return resolveExistingFilePath(trimmed, workingDirectory: workingDirectory)
    }

    // MARK: - Path Normalization & Filesystem Lookup

    private static func normalizedDirectory(_ dir: String?) -> String? {
        guard let dir else { return nil }
        let trimmed = dir.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return (trimmed as NSString).expandingTildeInPath
    }

    private static func stripLocationSuffix(from raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("file://"),
           let url = URL(string: value),
           url.isFileURL {
            value = url.path(percentEncoded: false)
        } else if value.hasPrefix("file://") {
            value = String(value.dropFirst("file://".count))
            if let decoded = value.removingPercentEncoding {
                value = decoded
            }
        }

        // Strip `#L42`, `#L42-L50`, or `#anchor`.
        if let hashIdx = value.firstIndex(of: "#") {
            value = String(value[..<hashIdx])
        }

        // Strip `:line`, `:line:col`, or `:line-endLine` suffix.
        if let colonRange = value.range(
            of: #":\d+(?::\d+)?(?:-\d+)?$"#,
            options: .regularExpression
        ) {
            value = String(value[..<colonRange.lowerBound])
        }

        // Strip optional wrapping quotes.
        if (value.hasPrefix("\"") && value.hasSuffix("\""))
            || (value.hasPrefix("'") && value.hasSuffix("'")),
           value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }

        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func lookupExistingFile(_ path: String, workingDirectory: String?) -> String? {
        let fm = FileManager.default
        let expanded = (path as NSString).expandingTildeInPath

        var candidates: [String] = []
        if expanded.hasPrefix("/") {
            candidates.append(expanded)
        } else if let workingDirectory {
            let joined = URL(fileURLWithPath: workingDirectory)
                .appendingPathComponent(expanded)
                .standardizedFileURL
                .path(percentEncoded: false)
            candidates.append(joined)
        }

        for candidate in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &isDir), !isDir.boolValue {
                return candidate
            }
        }
        return nil
    }

    private static func encodedFileLinkTarget(for absolutePath: String) -> String? {
        var urlString = URL(fileURLWithPath: absolutePath).absoluteString
        urlString = urlString
            .replacingOccurrences(of: "(", with: "%28")
            .replacingOccurrences(of: ")", with: "%29")
            .replacingOccurrences(of: "|", with: "%7C")
        return urlString
    }

    // MARK: - Markdown Syntax Scanners

    private static func openingFence(_ trimmed: Substring) -> (marker: Character, length: Int)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let count = trimmed.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        if first == "`" {
            let info = trimmed.dropFirst(count)
            if info.contains("`") { return nil }
        }
        return (first, count)
    }

    private static func isClosingFence(_ trimmed: Substring, marker: Character, minLength: Int) -> Bool {
        guard trimmed.first == marker else { return false }
        let count = trimmed.prefix(while: { $0 == marker }).count
        guard count >= minLength else { return false }
        return trimmed.dropFirst(count).allSatisfy { $0 == " " || $0 == "\t" }
    }

    private static func matchMarkdownLink(_ chars: [Character], from start: Int) -> Int? {
        let n = chars.count
        var i = start
        if chars[i] == "!" {
            i += 1
        }
        guard i < n && chars[i] == "[" else { return nil }
        i += 1
        var bracketDepth = 1
        while i < n && bracketDepth > 0 {
            if chars[i] == "\\" && i + 1 < n {
                i += 2
                continue
            }
            if chars[i] == "[" {
                bracketDepth += 1
            } else if chars[i] == "]" {
                bracketDepth -= 1
            }
            i += 1
        }
        guard bracketDepth == 0, i < n, chars[i] == "(" else { return nil }
        i += 1
        var parenDepth = 1
        while i < n && parenDepth > 0 {
            if chars[i] == "\\" && i + 1 < n {
                i += 2
                continue
            }
            if chars[i] == "(" {
                parenDepth += 1
            } else if chars[i] == ")" {
                parenDepth -= 1
            }
            i += 1
        }
        return parenDepth == 0 ? i : nil
    }

    private static func matchAutolink(_ chars: [Character], from start: Int) -> Int? {
        let n = chars.count
        guard start < n && chars[start] == "<" else { return nil }
        var i = start + 1
        var hasScheme = false
        while i < n {
            let c = chars[i]
            if c == " " || c == "\t" || c == "<" {
                return nil
            }
            if c == ":" {
                hasScheme = true
            }
            if c == ">" {
                return hasScheme ? (i + 1) : nil
            }
            i += 1
        }
        return nil
    }

    private static func findClosingTicks(_ chars: [Character], from start: Int, count: Int) -> Int? {
        let n = chars.count
        var i = start
        while i < n {
            if chars[i] == "`" {
                var end = i
                while end < n && chars[end] == "`" {
                    end += 1
                }
                if end - i == count {
                    return i
                }
                i = end
            } else {
                i += 1
            }
        }
        return nil
    }

    private static func isPartOfURL(_ text: NSString, before location: Int) -> Bool {
        let lookback = min(location, 16)
        guard lookback > 0 else { return false }
        let prefix = text.substring(with: NSRange(location: location - lookback, length: lookback))
        return prefix.contains("://")
            || prefix.hasSuffix("http:")
            || prefix.hasSuffix("https:")
            || prefix.hasSuffix("file:")
            || prefix.hasSuffix("mailto:")
    }

    private static func trimTrailingPunctuation(_ token: String) -> String {
        var result = token
        while let last = result.last, ".,;:!?)]}>".contains(last) {
            result.removeLast()
        }
        return result
    }
}
