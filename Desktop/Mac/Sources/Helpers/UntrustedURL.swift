import Foundation

/// A 1-based inclusive line range inside a local text file, parsed from URL
/// fragments (e.g. `#L77`, `#L77-L231`, `#L77-231`, `#L77C5-L231C10`) or
/// path suffixes (e.g. `:77`, `:77:12`, `:77-231`, `:L77-L231`).
struct FileLineRange: Codable, Equatable, Hashable, Sendable {
    let startLine: Int
    let endLine: Int

    private static let maxLineNumber = 10_000_000

    init?(startLine: Int, endLine: Int? = nil) {
        let resolvedEnd = endLine ?? startLine
        guard startLine >= 1, resolvedEnd >= startLine, resolvedEnd <= Self.maxLineNumber else {
            return nil
        }
        self.startLine = startLine
        self.endLine = resolvedEnd
    }

    /// Parses a URL fragment (without leading `#`), such as `L77`, `L77-L231`,
    /// `L77-231`, `L77C5`, `L77C5-L231C10`, `l77`, `77`, or `77-231`.
    static func parse(fragment: String) -> FileLineRange? {
        guard !fragment.isEmpty else { return nil }
        let parts = fragment.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        guard let start = parseEndpoint(parts[0]) else {
            return nil
        }
        if parts.count == 1 {
            return FileLineRange(startLine: start, endLine: start)
        }
        guard let end = parseEndpoint(parts[1]) else {
            return nil
        }
        return FileLineRange(startLine: start, endLine: end)
    }

    /// Extracts a trailing `#L...`, `:line`, `:line:col`, `:start-end`, or
    /// `:Lstart-Lend` suffix from a filesystem path string.
    static func extractFromPath(_ rawPath: String) -> (path: String, lineRange: FileLineRange)? {
        guard !rawPath.isEmpty else { return nil }

        if let hashIndex = rawPath.lastIndex(of: "#") {
            let pathPart = String(rawPath[..<hashIndex])
            let fragmentPart = String(rawPath[rawPath.index(after: hashIndex)...])
            if !pathPart.isEmpty, let range = parse(fragment: fragmentPart) {
                return (pathPart, range)
            }
        }

        guard let lastColon = rawPath.lastIndex(of: ":") else { return nil }
        let tail = rawPath[rawPath.index(after: lastColon)...]

        // Match `path:line:col` before `path:line` so column numbers are ignored cleanly.
        if let secondLastColon = rawPath[..<lastColon].lastIndex(of: ":") {
            let middle = rawPath[rawPath.index(after: secondLastColon)..<lastColon]
            if isPureDigits(tail),
               let line = parseEndpoint(middle),
               let range = FileLineRange(startLine: line, endLine: line) {
                let pathPart = String(rawPath[..<secondLastColon])
                if !pathPart.isEmpty {
                    return (pathPart, range)
                }
            }
        }

        if let range = parse(fragment: String(tail)) {
            let pathPart = String(rawPath[..<lastColon])
            if !pathPart.isEmpty {
                return (pathPart, range)
            }
        }

        return nil
    }

    private static func parseEndpoint(_ slice: Substring) -> Int? {
        guard !slice.isEmpty else { return nil }
        var rest = slice
        if let first = rest.first, first == "L" || first == "l" {
            rest = rest.dropFirst()
        }
        guard !rest.isEmpty else { return nil }

        // Optional column suffix `C<digits>` / `c<digits>` (e.g. `L77C5`).
        if let cIndex = rest.firstIndex(where: { $0 == "C" || $0 == "c" }) {
            let colPart = rest[rest.index(after: cIndex)...]
            guard isPureDigits(colPart) else { return nil }
            rest = rest[..<cIndex]
        }

        guard isPureDigits(rest),
              let value = Int(rest),
              value >= 1,
              value <= maxLineNumber else {
            return nil
        }
        return value
    }

    private static func isPureDigits(_ slice: Substring) -> Bool {
        guard !slice.isEmpty, slice.count <= 9 else { return false }
        return slice.allSatisfy { $0.isASCII && $0.isNumber }
    }
}

/// A URL supplied by a source that should not be allowed to dispatch directly
/// to the operating system, such as terminal output.
struct UntrustedURL: Equatable {
    enum DenialReason: Equatable {
        case malformedURL
        case unsafeCharacters
        case invalidWebURL
        case fileNotFound
        case inaccessibleFile

        var alertTitle: String {
            switch self {
            case .fileNotFound:
                String(localized: "File Not Found")
            case .inaccessibleFile:
                String(localized: "Unable to Open File")
            case .malformedURL, .invalidWebURL:
                String(localized: "Unable to Open Link")
            case .unsafeCharacters:
                String(localized: "Adeck Blocked This Link")
            }
        }

        var message: String {
            switch self {
            case .malformedURL:
                String(localized: "The target is not an absolute URL with a scheme.")
            case .unsafeCharacters:
                String(localized: "The target contains invisible or line-breaking characters.")
            case .invalidWebURL:
                String(localized: "The web target does not contain a valid host.")
            case .fileNotFound:
                String(localized: "This file or folder does not exist.")
            case .inaccessibleFile:
                String(localized: "This local target cannot be accessed or is not a regular file or folder.")
            }
        }

        var copyButtonTitle: String {
            switch self {
            case .fileNotFound, .inaccessibleFile:
                String(localized: "Copy Path")
            case .malformedURL, .unsafeCharacters, .invalidWebURL:
                String(localized: "Copy Link")
            }
        }
    }

    enum Decision: Equatable {
        /// Open schemes with non-executing, well-understood behavior directly.
        case allow(URL)

        /// Ask before dispatching a custom scheme to its registered handler.
        case confirm(URL)

        /// Never dispatch malformed or inaccessible targets.
        case deny(DenialReason)
    }

    let string: String

    init(_ string: String) {
        self.string = string
    }

    var decision: Decision {
        guard !string.isEmpty else { return .deny(.malformedURL) }

        // Foundation accepts many Unicode control and formatting characters in
        // a URL. UI frameworks can render those same characters as line breaks,
        // zero-width text, or bidirectional overrides, so reject them before
        // parsing changes their representation.
        guard !Self.containsUnsafeCharacters(string) else {
            return .deny(.unsafeCharacters)
        }

        // URL(string:) also accepts relative references. An untrusted target
        // must include an explicit scheme so it cannot be reinterpreted as a
        // local path by a later layer.
        guard
            let url = URL(string: string),
            let scheme = url.scheme?.lowercased(),
            !scheme.isEmpty
        else {
            return .deny(.malformedURL)
        }

        switch scheme {
        case "http", "https":
            // Reject values such as "https:relative". They have a scheme, but
            // no authority, and different consumers may resolve them against a
            // base URL differently.
            guard let host = url.host, !host.isEmpty else {
                return .deny(.invalidWebURL)
            }
            return .allow(url)

        case "mailto":
            // URLComponents places the address portion of a mailto URL in the
            // path. Require one so a bare "mailto:" cannot dispatch an empty
            // request to the user's mail application.
            guard
                let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                !components.path.isEmpty
            else {
                return .deny(.malformedURL)
            }
            return .allow(url)

        case "file":
            return fileDecision(for: url)

        default:
            // A custom scheme can invoke any application registered with
            // Launch Services. The caller must show the target and handler
            // before allowing that dispatch.
            return .confirm(url)
        }
    }

    /// Optional 1-based line range parsed from a valid line fragment on a
    /// local `file://` URL (e.g. `file:///path/to/file.swift#L77-L231`).
    var lineRange: FileLineRange? {
        guard !string.isEmpty,
              !Self.containsUnsafeCharacters(string),
              let url = URL(string: string),
              url.isFileURL,
              url.query == nil,
              let fragment = url.fragment else {
            return nil
        }
        return FileLineRange.parse(fragment: fragment)
    }

    /// Whether `value` contains control, invisible, or text-reversing
    /// characters. Use this to check a value before converting it to a URL,
    /// since conversion can percent-encode these characters.
    static func containsUnsafeCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains(where: isUnsafeCharacter)
    }

    /// Attempts to infer an `http://` or `https://` URL from a scheme-less web
    /// address matched in terminal output (for example `github.com/org/repo`,
    /// `www.example.com`, `localhost:3000/api`, or `127.0.0.1:8080`).
    ///
    /// Returns `nil` for explicit schemes, filesystem paths (`/`, `~`, `.`, `$`),
    /// bare code filenames (`README.md`, `script.sh`), macOS `.app/Contents/...`
    /// bundle paths, or any string containing whitespace or unsafe characters.
    static func inferWebURL(from raw: String) -> URL? {
        guard !raw.isEmpty,
              !containsUnsafeCharacters(raw),
              !raw.contains(where: \.isWhitespace) else {
            return nil
        }

        // Reject explicit schemes (`https://...`, `mailto:...`, `file:...`, etc.)
        // while still allowing `host:port` authorities such as `localhost:3000`.
        if raw.contains("://") {
            return nil
        }
        let lowerRaw = raw.lowercased()
        for prefix in ["mailto:", "file:", "tel:", "magnet:", "news:", "ssh:", "data:", "javascript:", "about:"] {
            if lowerRaw.hasPrefix(prefix) {
                return nil
            }
        }

        // Reject explicit filesystem path prefixes.
        if let first = raw.first, first == "/" || first == "~" || first == "." || first == "$" {
            return nil
        }

        let delimiterIndex = raw.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" })
        let authority = delimiterIndex.map { String(raw[..<$0]) } ?? raw
        let remainder = delimiterIndex.map { String(raw[$0...]) } ?? ""
        let hasPathOrQuery = delimiterIndex != nil

        guard !authority.isEmpty, !authority.contains("@") else {
            return nil
        }

        // Parse optional `:port` on the authority. Reject multiple colons (e.g. `file:10:5`).
        let hostPart: String
        let hasPort: Bool
        if let colonIndex = authority.firstIndex(of: ":") {
            let afterColon = authority[authority.index(after: colonIndex)...]
            guard !afterColon.isEmpty,
                  !afterColon.contains(":"),
                  afterColon.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let portValue = Int(afterColon),
                  (1...65535).contains(portValue) else {
                return nil
            }
            hostPart = String(authority[..<colonIndex])
            hasPort = true
        } else {
            hostPart = authority
            hasPort = false
        }

        let lowerHost = hostPart.lowercased()
        guard !lowerHost.isEmpty, lowerHost.count <= 253 else {
            return nil
        }

        // Localhost or IPv4 addresses default to `http://` and require either an
        // explicit port or a path/query delimiter so plain words/version numbers
        // never trigger web resolution.
        if lowerHost == "localhost" || isValidIPv4(lowerHost) {
            guard hasPort || hasPathOrQuery else { return nil }
            return validatedWebURL("http://\(raw)")
        }

        // Standard DNS hostname: require at least two labels, valid label syntax,
        // and a known web TLD so relative paths like `src/config/url.zig` or
        // `foo.local/share` are never misclassified as websites.
        let labels = lowerHost.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return nil }
        for label in labels {
            guard !label.isEmpty,
                  label.count <= 63,
                  label.first != "-",
                  label.last != "-",
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
                return nil
            }
        }

        let tld = String(labels.last!)
        guard tld.allSatisfy({ $0.isASCII && $0.isLetter }),
              recognizedWebTLDs.contains(tld) else {
            return nil
        }

        // Do not hijack macOS bundle paths such as `Adeck.app/Contents/MacOS/adeck`.
        if tld == "app", remainder.lowercased().hasPrefix("/contents") {
            return nil
        }

        // Require a path/query, explicit port, or `www.` prefix so bare filenames
        // (e.g. `script.sh`, `main.rs`, `README.md`, `Adeck.app`) are never
        // opened as websites.
        let startsWithWWW = labels.first == "www" && labels.count >= 3
        guard hasPathOrQuery || hasPort || startsWithWWW else {
            return nil
        }

        return validatedWebURL("https://\(raw)")
    }

    private static func validatedWebURL(_ candidate: String) -> URL? {
        guard case .allow(let url) = UntrustedURL(candidate).decision else {
            return nil
        }
        return url
    }

    private static func isValidIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty
                && part.count <= 3
                && part.allSatisfy({ $0.isASCII && $0.isNumber })
                && (Int(part).map { (0...255).contains($0) } ?? false)
        }
    }

    private static let recognizedWebTLDs: Set<String> = [
        // Common generic TLDs
        "com", "org", "net", "edu", "gov", "mil", "int",
        "io", "ai", "dev", "app", "co", "me", "gg", "fm", "tv", "so", "sh", "rs", "to", "ly", "im",
        "info", "biz", "name", "pro", "xyz", "top", "site", "online", "tech", "store",
        "blog", "wiki", "docs", "page", "link", "live", "news", "world", "today",
        "cloud", "space", "codes", "tools", "works", "design", "studio", "digital",
        "network", "systems", "software", "solutions", "services", "support",
        "academy", "agency", "media", "press", "pub", "run", "fun", "one", "vip", "icu", "moe", "lol",
        // Major country-code TLDs
        "cn", "uk", "de", "jp", "fr", "kr", "ca", "au", "in", "ru", "br", "nl", "se", "ch",
        "eu", "tw", "hk", "sg", "es", "it", "cz", "fi", "no", "dk", "nz", "za", "mx", "ar",
        "id", "vn", "th", "my", "ph", "il", "tr", "ua", "gr", "pt", "at", "ie", "ro", "hu",
        "sk", "bg", "hr", "si", "lt", "lv", "ee", "is", "lu", "mt", "cy", "cl", "pe", "be",
        "gl", "st", "vc", "bz", "cx", "la", "ws", "cc",
    ]

    /// A single-line representation of the effective target. Paths are
    /// standardized before display so traversal and repeated separators cannot
    /// cause the visible and opened targets to differ.
    var displayString: String {
        let normalized: String
        if let url = URL(string: string), url.scheme != nil {
            // File URLs are standardized exactly as they are before opening,
            // including symlink resolution. Keep non-file URLs byte-for-byte
            // equivalent because repeated separators can be meaningful to a
            // web or custom-scheme handler.
            normalized = url.isFileURL
                ? url.standardizedFileURL.resolvingSymlinksInPath().path
                : string
        } else if string.hasPrefix("/") {
            // Absolute scheme-less paths are standardized so slash padding and
            // dot traversal cannot disguise the effective path.
            normalized = URL(filePath: string).standardizedFileURL.path
        } else {
            // Keep relative scheme-less strings relative instead of anchoring
            // them against the GUI app's `/` process working directory.
            normalized = NSString(string: string).standardizingPath
        }

        // Escaping happens after normalization so any unsafe scalar that
        // remains is visible as text and cannot create a second display line.
        var result = String()
        result.reserveCapacity(normalized.count)
        for scalar in normalized.unicodeScalars {
            if Self.isUnsafeCharacter(scalar) {
                result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }

        return result
    }
}

private extension UntrustedURL {
    func fileDecision(for url: URL) -> Decision {
        // Only local file URLs are meaningful here. Queries and arbitrary
        // fragments do not identify part of a filesystem object and may be
        // interpreted inconsistently by Launch Services handlers. Valid line
        // range fragments (e.g. `#L77-L231`) are accepted for in-app preview
        // navigation and stripped from the canonical URL before dispatch.
        guard url.isFileURL, url.query == nil else {
            return .deny(.malformedURL)
        }

        let fileURL: URL
        if let fragment = url.fragment {
            guard FileLineRange.parse(fragment: fragment) != nil,
                  var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return .deny(.malformedURL)
            }
            components.fragment = nil
            guard let stripped = components.url, stripped.isFileURL else {
                return .deny(.malformedURL)
            }
            fileURL = stripped
        } else {
            fileURL = url
        }

        // An empty host and localhost both refer to this machine. Do not allow
        // file URLs that name a remote host and could trigger network access.
        if let host = fileURL.host,
           !host.isEmpty,
           host.caseInsensitiveCompare("localhost") != .orderedSame {
            return .deny(.malformedURL)
        }

        // Open the effective object rather than the spelling supplied by
        // terminal output. This collapses dot traversal and resolves symlinks so
        // the displayed target and the object dispatched to Launch Services are
        // identical.
        let canonicalURL = fileURL.standardizedFileURL.resolvingSymlinksInPath()
        let resourceValues: URLResourceValues
        do {
            resourceValues = try canonicalURL.resourceValues(forKeys: [
                .isDirectoryKey,
                .isRegularFileKey,
            ])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .deny(.fileNotFound)
        } catch let error as POSIXError where error.code == .ENOENT {
            return .deny(.fileNotFound)
        } catch {
            if !FileManager.default.fileExists(atPath: canonicalURL.path) {
                return .deny(.fileNotFound)
            }
            return .deny(.inaccessibleFile)
        }

        // Exclude devices, sockets, and other special filesystem objects, but
        // intentionally allow executable files, scripts, packages, and apps.
        guard resourceValues.isDirectory == true || resourceValues.isRegularFile == true else {
            return .deny(.inaccessibleFile)
        }

        return .allow(canonicalURL)
    }

    static func isUnsafeCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        // C0/C1 controls include CR, LF, NEL, and other non-printing bytes.
        case 0x00...0x1F, 0x7F...0x9F:
            return true

        // Directional marks and zero-width characters can reorder or conceal
        // portions of the target without changing what the handler receives.
        case 0x061C, 0x200B...0x200F, 0x202A...0x202E, 0x2066...0x2069:
            return true

        // Unicode line/paragraph separators create additional visual lines in
        // SwiftUI and AppKit text even though OSC accepts their UTF-8 bytes.
        case 0x2028...0x2029:
            return true

        // Word Joiner and BOM are invisible formatting characters that can be
        // used as padding or to disguise otherwise identical-looking targets.
        case 0x2060, 0xFEFF:
            return true

        default:
            return false
        }
    }
}
