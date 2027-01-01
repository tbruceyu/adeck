#if os(macOS)
import Foundation
import UniformTypeIdentifiers

struct FileTreeSearchResult: Identifiable, Sendable {
    let id: String
    let path: String
    let name: String
    let relativePath: String
    let isDirectory: Bool
    let contentKind: FileTreeContentKind
    let projectGroupID: String?
    let projectName: String?
    let projectRootPath: String?

    var url: URL {
        URL(fileURLWithPath: path, isDirectory: isDirectory)
    }

    var projectRootURL: URL? {
        projectRootPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    var distance: Int {
        relativePath.split(separator: "/", omittingEmptySubsequences: true).count
    }

    var parentPath: String? {
        let parent = (relativePath as NSString).deletingLastPathComponent
        return parent == "." || parent.isEmpty ? nil : parent
    }
}

enum FileTreeContentKind: Int, Sendable {
    case text
    case image
    case other

    private static let knownTextExtensions: Set<String> = [
        "adoc", "asm", "astro", "bash", "bib", "c", "cc", "cfg", "clj",
        "cljs", "cmake", "conf", "config", "cpp", "cs", "css", "csv", "cxx",
        "dart", "diff", "d", "dockerfile", "editorconfig", "el", "elm", "env",
        "erl", "ex", "exs", "f", "fish", "for", "f90", "gitignore", "go",
        "gql", "gradle", "graphql", "h", "hh", "hpp", "hrl", "hs", "htm",
        "html", "hxx", "ini", "java", "jl", "js", "json", "json5", "jsonc",
        "jsx", "kt", "kts", "less", "lock", "log", "lua", "m", "make",
        "markdown", "md", "mdx", "mk", "mm", "nim", "npmrc", "objc", "odin",
        "patch", "php", "pl", "plist", "pm", "properties", "proto", "ps1",
        "py", "pyi", "qmd", "r", "rb", "rs", "rst", "sass", "scala", "scss",
        "sh", "sql", "svelte", "swift", "tcl", "tex", "text", "toml", "ts",
        "tsx", "tsv", "txt", "v", "vim", "vue", "xhtml", "xml", "yaml", "yml",
        "zig", "zsh",
    ]

    private static let knownTextNames: Set<String> = [
        ".babelrc", ".bash_profile", ".bashrc", ".editorconfig", ".env",
        ".eslintrc", ".gitattributes", ".gitconfig", ".gitignore", ".npmrc",
        ".prettierrc", ".profile", ".vimrc", ".zshenv", ".zshrc", "authors",
        "changelog", "cmakelists.txt", "contributing", "copying", "dockerfile",
        "gemfile", "justfile", "license", "licence", "makefile", "notice",
        "podfile", "readme", "rakefile", "todo",
    ]

    static func detect(name: String, isDirectory: Bool) -> FileTreeContentKind {
        guard !isDirectory else { return .other }

        let lowercaseName = name.lowercased()
        if knownTextNames.contains(lowercaseName) { return .text }

        let ext = (lowercaseName as NSString).pathExtension
        if knownTextExtensions.contains(ext) { return .text }
        guard let type = UTType(filenameExtension: ext) else { return .other }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .text) || type.conforms(to: .sourceCode) {
            return .text
        }
        return .other
    }
}

struct FileTreeSearchTarget: Sendable {
    let groupID: String?
    let projectName: String?
    let rootPath: String
}

/// High-throughput local file-tree search backed by `rg --files` (ripgrep),
/// with a short-lived bounded path cache for sub-millisecond incremental typing
/// and a pruned `FileManager` fallback when `rg` is not installed.
enum FileTreeSearch {
    static let maxResults = 500
    static let maxCachedPathsPerRoot = 200_000
    static let maxCachedRoots = 4
    static let cacheTTL: TimeInterval = 5.0

    /// Heavy build/VCS directories skipped by the fallback enumerator when `rg`
    /// is unavailable. (`rg --files` natively honors `.gitignore` / `.ignore`.)
    static let fallbackSkippedDirectories: Set<String> = [
        ".git",
        "node_modules",
        ".build",
        "target",
        "DerivedData",
        ".zig-cache",
        "zig-out",
        ".swiftpm",
        "Pods",
        "dist",
        "build",
        "__pycache__",
        ".venv",
    ]

    private struct CachedFileList {
        let paths: [String]
        let capturedAt: TimeInterval
    }

    private final class CacheState: @unchecked Sendable {
        let lock = NSLock()
        var entries: [String: CachedFileList] = [:]
        var resolvedRipgrepPath: String??
    }

    private final class ProcessCancellationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false

        func attach(_ proc: Process) {
            lock.lock()
            let shouldTerminate = cancelled
            process = proc
            lock.unlock()
            if shouldTerminate, proc.isRunning {
                proc.terminate()
            }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let proc = process
            lock.unlock()
            if let proc, proc.isRunning {
                proc.terminate()
            }
        }
    }

    private static let cache = CacheState()

    static func invalidateCache(forRootPath rootPath: String? = nil) {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        if let rootPath {
            let normalized = URL(fileURLWithPath: rootPath).standardizedFileURL.path(percentEncoded: false)
            cache.entries.removeValue(forKey: normalized)
        } else {
            cache.entries.removeAll()
        }
    }

    static func resolveRipgrepPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        let fm = FileManager.default
        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(dir))
                    .appendingPathComponent("rg")
                    .path(percentEncoded: false)
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }

        let home = fm.homeDirectoryForCurrentUser.path(percentEncoded: false)
        let standardCandidates = [
            "/opt/homebrew/bin/rg",
            "/usr/local/bin/rg",
            "\(home)/.cargo/bin/rg",
            "/opt/local/bin/rg",
            "/usr/bin/rg",
        ]
        for candidate in standardCandidates where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }

    private static func cachedRipgrepPath() -> String? {
        cache.lock.lock()
        if let cached = cache.resolvedRipgrepPath {
            cache.lock.unlock()
            return cached
        }
        cache.lock.unlock()

        let resolved = resolveRipgrepPath()
        cache.lock.lock()
        cache.resolvedRipgrepPath = .some(resolved)
        cache.lock.unlock()
        return resolved
    }

    static func find(
        targets: [FileTreeSearchTarget],
        query: String,
        options: AgentSessionSearchOptions,
        ripgrepPathOverride: String?? = nil
    ) async -> [FileTreeSearchResult]? {
        guard let pattern = try? AgentSessionSearchPattern(
            query: query,
            options: options
        ) else { return nil }

        let matchRelativePath = !options.useRegularExpression && query.contains("/")
        let rgPath: String? = {
            if let override = ripgrepPathOverride {
                return override
            }
            return cachedRipgrepPath()
        }()
        let useCache = ripgrepPathOverride == nil

        var allResults: [FileTreeSearchResult] = []
        for target in targets {
            guard !Task.isCancelled else { return nil }
            guard let targetResults = await findInRoot(
                target: target,
                pattern: pattern,
                matchRelativePath: matchRelativePath,
                rgPath: rgPath,
                useCache: useCache
            ) else { return nil }
            allResults.append(contentsOf: targetResults)
        }

        let sorted = sortResults(allResults)
        if sorted.count > maxResults {
            return Array(sorted.prefix(maxResults))
        }
        return sorted
    }

    private static func findInRoot(
        target: FileTreeSearchTarget,
        pattern: AgentSessionSearchPattern,
        matchRelativePath: Bool,
        rgPath: String?,
        useCache: Bool
    ) async -> [FileTreeSearchResult]? {
        let normalizedRoot = URL(fileURLWithPath: target.rootPath, isDirectory: true)
            .standardizedFileURL
            .path(percentEncoded: false)

        if let rgPath,
           let relativeFiles = await listFilesWithRipgrep(
               rootPath: normalizedRoot,
               rgPath: rgPath,
               useCache: useCache
           ) {
            return filterRelativeFiles(
                relativeFiles,
                target: target,
                normalizedRoot: normalizedRoot,
                pattern: pattern,
                matchRelativePath: matchRelativePath
            )
        }

        guard !Task.isCancelled else { return nil }
        return findInRootWithFileManagerFallback(
            target: target,
            normalizedRoot: normalizedRoot,
            pattern: pattern,
            matchRelativePath: matchRelativePath
        )
    }

    private static func listFilesWithRipgrep(
        rootPath: String,
        rgPath: String,
        useCache: Bool
    ) async -> [String]? {
        let now = Date().timeIntervalSinceReferenceDate
        if useCache {
            cache.lock.lock()
            if let hit = cache.entries[rootPath], now - hit.capturedAt <= cacheTTL {
                cache.lock.unlock()
                return hit.paths
            }
            cache.lock.unlock()
        }

        guard !Task.isCancelled else { return nil }
        let cancelBox = ProcessCancellationBox()

        let paths: [String]? = await withTaskCancellationHandler {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: rgPath)
            proc.currentDirectoryURL = URL(fileURLWithPath: rootPath, isDirectory: true)
            proc.arguments = [
                "--files",
                "--hidden",
                "--no-messages",
                "--null",
                "--glob", "!.git",
                "--glob", "!.git/**",
            ]

            let stdoutPipe = Pipe()
            proc.standardOutput = stdoutPipe
            proc.standardError = FileHandle.nullDevice
            proc.standardInput = FileHandle.nullDevice

            do {
                try proc.run()
            } catch {
                return nil
            }
            cancelBox.attach(proc)

            let reader = stdoutPipe.fileHandleForReading
            var raw = Data()
            raw.reserveCapacity(64 * 1024)
            var hitCap = false

            while true {
                if Task.isCancelled {
                    cancelBox.cancel()
                    return nil
                }
                guard let chunk = try? reader.read(upToCount: 65_536), !chunk.isEmpty else {
                    break
                }
                raw.append(chunk)
                if raw.count >= 32 * 1024 * 1024 {
                    hitCap = true
                    cancelBox.cancel()
                    break
                }
            }

            if !hitCap {
                proc.waitUntilExit()
                guard !Task.isCancelled else { return nil }
                // rg exits 0 when files are found, 1 when 0 files match, 2 on errors.
                if proc.terminationStatus != 0 && proc.terminationStatus != 1 {
                    return nil
                }
            }

            return parseNullDelimitedPaths(raw, limit: maxCachedPathsPerRoot)
        } onCancel: {
            cancelBox.cancel()
        }

        guard let paths, !Task.isCancelled else { return nil }

        if useCache {
            cache.lock.lock()
            if cache.entries.count >= maxCachedRoots, cache.entries[rootPath] == nil {
                if let oldestKey = cache.entries.min(by: { $0.value.capturedAt < $1.value.capturedAt })?.key {
                    cache.entries.removeValue(forKey: oldestKey)
                }
            }
            cache.entries[rootPath] = CachedFileList(paths: paths, capturedAt: Date().timeIntervalSinceReferenceDate)
            cache.lock.unlock()
        }
        return paths
    }

    static func parseNullDelimitedPaths(_ data: Data, limit: Int) -> [String] {
        guard !data.isEmpty else { return [] }
        var result: [String] = []
        result.reserveCapacity(min(limit, max(64, data.count / 32)))
        var start = data.startIndex
        for idx in data.indices {
            if data[idx] == 0 {
                if idx > start,
                   let path = String(data: data[start..<idx], encoding: .utf8),
                   !path.isEmpty {
                    let cleaned = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
                    if !cleaned.isEmpty {
                        result.append(cleaned)
                        if result.count >= limit {
                            return result
                        }
                    }
                }
                start = data.index(after: idx)
            }
        }
        if start < data.endIndex,
           let tail = String(data: data[start..<data.endIndex], encoding: .utf8),
           !tail.isEmpty {
            let cleaned = tail.hasPrefix("./") ? String(tail.dropFirst(2)) : tail
            if !cleaned.isEmpty {
                result.append(cleaned)
            }
        }
        return result
    }

    private static func filterRelativeFiles(
        _ relativeFiles: [String],
        target: FileTreeSearchTarget,
        normalizedRoot: String,
        pattern: AgentSessionSearchPattern,
        matchRelativePath: Bool
    ) -> [FileTreeSearchResult]? {
        let rootPrefix = normalizedRoot.hasSuffix("/") ? normalizedRoot : normalizedRoot + "/"
        var results: [FileTreeSearchResult] = []
        var seenDirectories = Set<String>()

        for (index, relativePath) in relativeFiles.enumerated() {
            if (index & 0x3FF) == 0, Task.isCancelled {
                return nil
            }

            // Extract and test ancestor directory components so searching a folder
            // name matches directories with zero extra filesystem syscalls.
            if let lastSlash = relativePath.lastIndex(of: "/") {
                var dirSlice = relativePath[..<lastSlash]
                while !dirSlice.isEmpty {
                    let dirRel = String(dirSlice)
                    if !seenDirectories.insert(dirRel).inserted {
                        // Ancestors of an already-visited directory are also visited.
                        break
                    }
                    let dirName: String
                    if let prevSlash = dirSlice.lastIndex(of: "/") {
                        dirName = String(dirSlice[dirSlice.index(after: prevSlash)...])
                        dirSlice = dirSlice[..<prevSlash]
                    } else {
                        dirName = dirRel
                        dirSlice = dirSlice[dirSlice.startIndex..<dirSlice.startIndex]
                    }
                    let candidate = matchRelativePath ? dirRel : dirName
                    if pattern.matches(candidate) {
                        let fullPath = rootPrefix + dirRel
                        let resultID = target.groupID.map { "\($0)::\(fullPath)" } ?? fullPath
                        results.append(FileTreeSearchResult(
                            id: resultID,
                            path: fullPath,
                            name: dirName,
                            relativePath: dirRel,
                            isDirectory: true,
                            contentKind: .other,
                            projectGroupID: target.groupID,
                            projectName: target.projectName,
                            projectRootPath: normalizedRoot
                        ))
                    }
                }
            }

            let name: String
            if let lastSlash = relativePath.lastIndex(of: "/") {
                name = String(relativePath[relativePath.index(after: lastSlash)...])
            } else {
                name = relativePath
            }

            let candidate = matchRelativePath ? relativePath : name
            guard pattern.matches(candidate) else { continue }

            let fullPath = rootPrefix + relativePath
            let resultID = target.groupID.map { "\($0)::\(fullPath)" } ?? fullPath
            results.append(FileTreeSearchResult(
                id: resultID,
                path: fullPath,
                name: name,
                relativePath: relativePath,
                isDirectory: false,
                contentKind: FileTreeContentKind.detect(name: name, isDirectory: false),
                projectGroupID: target.groupID,
                projectName: target.projectName,
                projectRootPath: normalizedRoot
            ))
        }

        return results
    }

    private static func findInRootWithFileManagerFallback(
        target: FileTreeSearchTarget,
        normalizedRoot: String,
        pattern: AgentSessionSearchPattern,
        matchRelativePath: Bool
    ) -> [FileTreeSearchResult]? {
        guard let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: normalizedRoot, isDirectory: true),
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else { return [] }

        let rootPrefix = normalizedRoot.hasSuffix("/") ? normalizedRoot : normalizedRoot + "/"
        var results: [FileTreeSearchResult] = []
        var visited = 0

        while let url = enumerator.nextObject() as? URL {
            visited += 1
            if (visited & 0xFF) == 0, Task.isCancelled { return nil }
            if visited > maxCachedPathsPerRoot { break }

            let name = url.lastPathComponent
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isDirectory = values?.isDirectory == true && values?.isSymbolicLink != true
            if isDirectory && fallbackSkippedDirectories.contains(name) {
                enumerator.skipDescendants()
                continue
            }

            let path = url.standardizedFileURL.path(percentEncoded: false)
            guard path.hasPrefix(rootPrefix) else { continue }

            let relativePath = String(path.dropFirst(rootPrefix.count))
            let candidate = matchRelativePath ? relativePath : name
            guard pattern.matches(candidate) else { continue }

            let resultID = target.groupID.map { "\($0)::\(path)" } ?? path
            results.append(FileTreeSearchResult(
                id: resultID,
                path: path,
                name: name,
                relativePath: relativePath,
                isDirectory: isDirectory,
                contentKind: FileTreeContentKind.detect(name: name, isDirectory: isDirectory),
                projectGroupID: target.groupID,
                projectName: target.projectName,
                projectRootPath: normalizedRoot
            ))
        }

        return results
    }

    private static func sortResults(_ results: [FileTreeSearchResult]) -> [FileTreeSearchResult] {
        results.sorted {
            if $0.distance != $1.distance {
                return $0.distance < $1.distance
            }
            if $0.contentKind != $1.contentKind {
                return $0.contentKind.rawValue < $1.contentKind.rawValue
            }
            return $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
        }
    }
}
#endif
