import Foundation

/// One concrete host entry discovered from `~/.ssh/config` (never probed over the network).
public struct SSHConfigHostEntry: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { alias }
    public let alias: String
    public let hostName: String?
    public let user: String?
    public let port: Int?
    public let identityFile: String?
    public let proxyJump: String?

    public init(
        alias: String,
        hostName: String? = nil,
        user: String? = nil,
        port: Int? = nil,
        identityFile: String? = nil,
        proxyJump: String? = nil
    ) {
        self.alias = alias
        self.hostName = hostName
        self.user = user
        self.port = port
        self.identityFile = identityFile
        self.proxyJump = proxyJump
    }

    /// Display target address (`user@host[:port]` or `alias`).
    public var displayAddress: String {
        let targetHost = (hostName?.isEmpty == false ? hostName! : alias)
        let prefixed = (user?.isEmpty == false) ? "\(user!)@\(targetHost)" : targetHost
        if let port, port != 22 {
            return "\(prefixed):\(port)"
        }
        return prefixed
    }
}

/// Read-only parser for OpenSSH client configuration files (`~/.ssh/config` + `Include`).
/// Never opens network sockets or invokes `ssh` so SSH-agent biometric prompts are never triggered.
public enum SSHConfigParser {
    private static let maxIncludeDepth = 8

    /// Optional runtime backend registered by the host desktop app to delegate
    /// parsing to the cross-platform Rust `Desktop/AdeckDeskCore` library.
    public struct Backend: Sendable {
        public let loadDefault: @Sendable (URL) -> [SSHConfigHostEntry]
        public let parseFile: @Sendable (URL, URL?) -> [SSHConfigHostEntry]
        public let parseContents: @Sendable (String) -> [SSHConfigHostEntry]

        public init(
            loadDefault: @escaping @Sendable (URL) -> [SSHConfigHostEntry],
            parseFile: @escaping @Sendable (URL, URL?) -> [SSHConfigHostEntry],
            parseContents: @escaping @Sendable (String) -> [SSHConfigHostEntry]
        ) {
            self.loadDefault = loadDefault
            self.parseFile = parseFile
            self.parseContents = parseContents
        }
    }

    private static let backendLock = NSLock()
    private static var installedBackend: Backend?

    public static func registerBackend(_ backend: Backend?) {
        backendLock.lock()
        installedBackend = backend
        backendLock.unlock()
    }

    private static func currentBackend() -> Backend? {
        backendLock.lock()
        defer { backendLock.unlock() }
        return installedBackend
    }

    public static func loadDefault(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [SSHConfigHostEntry] {
        if let backend = currentBackend() {
            return backend.loadDefault(homeDirectory)
        }
        let sshDir = homeDirectory.appendingPathComponent(".ssh", isDirectory: true)
        let configURL = sshDir.appendingPathComponent("config")
        return parseFile(at: configURL, sshDirectory: sshDir)
    }

    public static func parseFile(
        at url: URL,
        sshDirectory: URL? = nil
    ) -> [SSHConfigHostEntry] {
        if let backend = currentBackend() {
            return backend.parseFile(url, sshDirectory)
        }
        let baseDir = sshDirectory ?? url.deletingLastPathComponent()
        var visited = Set<String>()
        var builders: [String: MutableHostEntry] = [:]
        var order: [String] = []
        parseFileRecursive(
            url: url,
            sshDirectory: baseDir,
            depth: 0,
            visited: &visited,
            builders: &builders,
            order: &order
        )
        return order.compactMap { alias in
            builders[alias]?.build()
        }
    }

    /// Pure text parser for unit testing without touching disk (ignores `Include` directives).
    public static func parse(contents: String) -> [SSHConfigHostEntry] {
        if let backend = currentBackend() {
            return backend.parseContents(contents)
        }
        var builders: [String: MutableHostEntry] = [:]
        var order: [String] = []
        parseLines(
            contents: contents,
            sshDirectory: nil,
            depth: 0,
            visited: nil,
            builders: &builders,
            order: &order
        )
        return order.compactMap { builders[$0]?.build() }
    }

    private struct MutableHostEntry {
        let alias: String
        var hostName: String?
        var user: String?
        var port: Int?
        var identityFile: String?
        var proxyJump: String?

        func build() -> SSHConfigHostEntry {
            SSHConfigHostEntry(
                alias: alias,
                hostName: hostName,
                user: user,
                port: port,
                identityFile: identityFile,
                proxyJump: proxyJump
            )
        }
    }

    private static func parseFileRecursive(
        url: URL,
        sshDirectory: URL,
        depth: Int,
        visited: inout Set<String>,
        builders: inout [String: MutableHostEntry],
        order: inout [String]
    ) {
        guard depth <= maxIncludeDepth else { return }
        let standardized = url.standardizedFileURL.path
        guard visited.insert(standardized).inserted else { return }
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return }

        var visitedCopy = visited
        parseLines(
            contents: contents,
            sshDirectory: sshDirectory,
            depth: depth,
            visited: &visitedCopy,
            builders: &builders,
            order: &order
        )
        visited = visitedCopy
    }

    private static func parseLines(
        contents: String,
        sshDirectory: URL?,
        depth: Int,
        visited: UnsafeMutablePointer<Set<String>>?,
        builders: inout [String: MutableHostEntry],
        order: inout [String]
    ) {
        var activeAliases: [String] = []
        var inMatchBlock = false

        for rawLine in contents.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = stripComment(String(rawLine)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            guard let (key, value) = splitDirective(trimmed) else { continue }
            let lowerKey = key.lowercased()

            switch lowerKey {
            case "include":
                guard let sshDirectory, let visited else { continue }
                for pattern in tokenizeArguments(value) {
                    for matchedURL in resolveIncludePattern(pattern, sshDirectory: sshDirectory) {
                        var set = visited.pointee
                        parseFileRecursive(
                            url: matchedURL,
                            sshDirectory: sshDirectory,
                            depth: depth + 1,
                            visited: &set,
                            builders: &builders,
                            order: &order
                        )
                        visited.pointee = set
                    }
                }

            case "match":
                inMatchBlock = true
                activeAliases = []

            case "host":
                inMatchBlock = false
                let patterns = tokenizeArguments(value)
                var concrete: [String] = []
                for pattern in patterns {
                    guard isConcreteAlias(pattern) else { continue }
                    concrete.append(pattern)
                    if builders[pattern] == nil {
                        builders[pattern] = MutableHostEntry(alias: pattern)
                        order.append(pattern)
                    }
                }
                activeAliases = concrete

            default:
                guard !inMatchBlock, !activeAliases.isEmpty else { continue }
                // OpenSSH uses first-match-wins per option; only fill nil fields.
                for alias in activeAliases {
                    guard var entry = builders[alias] else { continue }
                    switch lowerKey {
                    case "hostname":
                        if entry.hostName == nil { entry.hostName = unquote(value) }
                    case "user":
                        if entry.user == nil { entry.user = unquote(value) }
                    case "port":
                        if entry.port == nil, let p = Int(unquote(value)), (1...65535).contains(p) {
                            entry.port = p
                        }
                    case "identityfile":
                        if entry.identityFile == nil { entry.identityFile = unquote(value) }
                    case "proxyjump":
                        let v = unquote(value)
                        if entry.proxyJump == nil, v.lowercased() != "none" {
                            entry.proxyJump = v
                        }
                    default:
                        break
                    }
                    builders[alias] = entry
                }
            }
        }
    }

    private static func isConcreteAlias(_ pattern: String) -> Bool {
        guard !pattern.isEmpty else { return false }
        if pattern.hasPrefix("!") { return false }
        if pattern.contains("*") || pattern.contains("?") { return false }
        return true
    }

    private static func stripComment(_ line: String) -> String {
        var inQuotes = false
        for (idx, ch) in line.enumerated() {
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "#", !inQuotes {
                return String(line.prefix(idx))
            }
        }
        return line
    }

    private static func splitDirective(_ line: String) -> (String, String)? {
        var idx = line.startIndex
        while idx < line.endIndex, !line[idx].isWhitespace, line[idx] != "=" {
            idx = line.index(after: idx)
        }
        guard idx > line.startIndex, idx < line.endIndex else { return nil }
        let key = String(line[..<idx])
        var rest = line[idx...].trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("=") {
            rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        guard !rest.isEmpty else { return nil }
        return (key, rest)
    }

    private static func tokenizeArguments(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        for ch in raw {
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch.isWhitespace && !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func unquote(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func resolveIncludePattern(_ pattern: String, sshDirectory: URL) -> [URL] {
        let expanded: String
        if pattern.hasPrefix("~/") || pattern == "~" {
            expanded = (pattern as NSString).expandingTildeInPath
        } else if pattern.hasPrefix("/") {
            expanded = pattern
        } else {
            expanded = sshDirectory.appendingPathComponent(pattern).path
        }

        if !expanded.contains("*") && !expanded.contains("?") {
            let url = URL(fileURLWithPath: expanded)
            return FileManager.default.fileExists(atPath: url.path) ? [url] : []
        }

        // Expand simple single-level directory globs like `config.d/*` or `conf.d/*.conf`.
        let parentPath = (expanded as NSString).deletingLastPathComponent
        let filePattern = (expanded as NSString).lastPathComponent
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: parentPath),
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries
            .filter { url in
                (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                    && fnmatch(filePattern, url.lastPathComponent, 0) == 0
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
