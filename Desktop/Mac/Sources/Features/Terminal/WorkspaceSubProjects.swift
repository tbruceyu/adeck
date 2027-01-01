import Combine
import Darwin
import Foundation

extension Notification.Name {
    /// Posted whenever `.adeck/sub_projects.conf` is mutated through Adeck's UI
    /// or CLI so all open sidebars, file trees, Git views, and the left tab rail
    /// refresh immediately (including when `.adeck/` was just created).
    static let adeckWorkspaceSubProjectsDidChange = Notification.Name(
        "dev.adeck.workspaceSubProjectsDidChange"
    )
}

/// One project root in a workspace: either the current directory itself or a
/// configured sub-project from `<root>/.adeck/sub_projects.conf`.
struct WorkspaceProject: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    /// Display name shown in group headers (explicit alias or directory name).
    let name: String
    /// Standardized directory URL on disk.
    let url: URL
    /// Raw configured path from `.adeck/sub_projects.conf`, or `nil` for the primary directory.
    let configuredPath: String?
    /// True for the terminal's current working directory; false for configured sub-projects.
    let isPrimary: Bool
    /// Whether `url` currently exists as a directory on disk.
    let exists: Bool

    var path: String {
        Self.trimmedPath(for: url)
    }

    var displayPath: String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    /// Compact path relative to `rootURL` when nested inside it, otherwise `~`-abbreviated.
    func relativeDisplayPath(from rootURL: URL) -> String {
        let rootPath = Self.trimmedPath(for: rootURL)
        let currentPath = path
        if currentPath == rootPath {
            return displayPath
        }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        if currentPath.hasPrefix(prefix) {
            return String(currentPath.dropFirst(prefix.count))
        }
        return displayPath
    }

    static func trimmedPath(for url: URL) -> String {
        let raw = url.standardizedFileURL.path(percentEncoded: false)
        guard raw.count > 1, raw.hasSuffix("/") else { return raw }
        return String(raw.dropLast())
    }
}

/// Snapshot of a workspace's primary directory and any sub-projects configured
/// in `<root>/.adeck/sub_projects.conf`.
struct WorkspaceProjectConfig: Equatable, Sendable {
    static let configDirectoryName = ".adeck"
    static let configFileName = "sub_projects.conf"
    static let configRelativePath = ".adeck/sub_projects.conf"

    let rootURL: URL
    let configFileURL: URL
    let hasConfigFile: Bool
    let primaryProject: WorkspaceProject
    let subProjects: [WorkspaceProject]

    /// Ordered list of all projects: primary directory first, followed by sub-projects.
    var allProjects: [WorkspaceProject] {
        [primaryProject] + subProjects
    }

    /// True when `.adeck/sub_projects.conf` exists and defines at least one sub-project.
    var isMultiProject: Bool {
        hasConfigFile && !subProjects.isEmpty
    }

    private static let genericPathKeys: Set<String> = [
        "path",
        "dir",
        "directory",
        "project",
        "sub_project",
        "subproject",
    ]

    static func configFileURL(for rootURL: URL) -> URL {
        rootURL.standardizedFileURL
            .appendingPathComponent(configDirectoryName, isDirectory: true)
            .appendingPathComponent(configFileName, isDirectory: false)
    }

    static func load(
        for rootURL: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> WorkspaceProjectConfig {
        let normalizedRoot = rootURL.standardizedFileURL
        let rootPath = normalizedRoot.path(percentEncoded: false)
        let rootName = normalizedRoot.lastPathComponent.isEmpty
            ? rootPath
            : normalizedRoot.lastPathComponent
        let primary = WorkspaceProject(
            id: "primary",
            name: rootName,
            url: normalizedRoot,
            configuredPath: nil,
            isPrimary: true,
            exists: directoryExists(at: normalizedRoot)
        )

        let configURL = configFileURL(for: normalizedRoot)
        var isDir: ObjCBool = false
        let fileExists = FileManager.default.fileExists(
            atPath: configURL.path(percentEncoded: false),
            isDirectory: &isDir
        ) && !isDir.boolValue

        guard fileExists,
              let contents = try? String(contentsOf: configURL, encoding: .utf8) else {
            return WorkspaceProjectConfig(
                rootURL: normalizedRoot,
                configFileURL: configURL,
                hasConfigFile: fileExists,
                primaryProject: primary,
                subProjects: []
            )
        }

        let subProjects = parse(
            contents,
            relativeTo: normalizedRoot,
            homeDirectory: homeDirectory
        )

        return WorkspaceProjectConfig(
            rootURL: normalizedRoot,
            configFileURL: configURL,
            hasConfigFile: true,
            primaryProject: primary,
            subProjects: subProjects
        )
    }

    static func parse(
        _ contents: String,
        relativeTo rootURL: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [WorkspaceProject] {
        let normalizedRoot = rootURL.standardizedFileURL
        var seenCanonicalPaths: Set<String> = [canonicalKey(for: normalizedRoot)]
        var projects: [WorkspaceProject] = []

        for rawLine in contents.components(separatedBy: .newlines) {
            guard let parsed = parseLine(rawLine) else { continue }
            guard let resolvedURL = resolvePath(
                parsed.rawPath,
                relativeTo: normalizedRoot,
                homeDirectory: homeDirectory
            ) else { continue }

            let key = canonicalKey(for: resolvedURL)
            guard seenCanonicalPaths.insert(key).inserted else { continue }

            let resolvedPath = WorkspaceProject.trimmedPath(for: resolvedURL)
            let fallbackName = resolvedURL.lastPathComponent.isEmpty
                ? resolvedPath
                : resolvedURL.lastPathComponent
            let name = parsed.explicitName ?? fallbackName

            projects.append(WorkspaceProject(
                id: "sub:\(resolvedPath)",
                name: name,
                url: resolvedURL.standardizedFileURL,
                configuredPath: parsed.rawPath,
                isPrimary: false,
                exists: directoryExists(at: resolvedURL)
            ))
        }

        return projects
    }

    private struct ParsedLine {
        let explicitName: String?
        let rawPath: String
    }

    private static func parseLine(_ rawLine: String) -> ParsedLine? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("#") || trimmed.hasPrefix("//") { return nil }

        // If the entire line is quoted, treat it as a literal path without key=value parsing.
        if let unquoted = stripMatchingQuotes(trimmed) {
            let path = unquoted.trimmingCharacters(in: .whitespacesAndNewlines)
            return path.isEmpty ? nil : ParsedLine(explicitName: nil, rawPath: path)
        }

        // Support optional `name = path` (or generic keys like `path = ...`).
        if let equalsIndex = trimmed.firstIndex(of: "=") {
            let lhs = trimmed[..<equalsIndex].trimmingCharacters(in: .whitespaces)
            let rhsRaw = trimmed[trimmed.index(after: equalsIndex)...]
                .trimmingCharacters(in: .whitespaces)
            if !lhs.isEmpty, !lhs.contains("/"), !rhsRaw.isEmpty {
                let rhs = (stripMatchingQuotes(rhsRaw) ?? rhsRaw)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rhs.isEmpty else { return nil }
                let alias = genericPathKeys.contains(lhs.lowercased()) ? nil : lhs
                return ParsedLine(explicitName: alias, rawPath: rhs)
            }
        }

        return ParsedLine(explicitName: nil, rawPath: trimmed)
    }

    private static func stripMatchingQuotes(_ value: String) -> String? {
        guard value.count >= 2 else { return nil }
        if (value.hasPrefix("\"") && value.hasSuffix("\""))
            || (value.hasPrefix("'") && value.hasSuffix("'")) {
            return String(value.dropFirst().dropLast())
        }
        return nil
    }

    private static func resolvePath(
        _ rawPath: String,
        relativeTo rootURL: URL,
        homeDirectory: URL
    ) -> URL? {
        let expanded: String
        if rawPath == "~" {
            expanded = homeDirectory.path(percentEncoded: false)
        } else if rawPath.hasPrefix("~/") {
            let suffix = String(rawPath.dropFirst(2))
            expanded = homeDirectory.appendingPathComponent(suffix).path(percentEncoded: false)
        } else {
            expanded = rawPath
        }

        guard !expanded.isEmpty else { return nil }
        let url: URL
        if expanded.hasPrefix("/") {
            url = URL(fileURLWithPath: expanded, isDirectory: true)
        } else {
            url = rootURL.appendingPathComponent(expanded, isDirectory: true)
        }
        return url.standardizedFileURL
    }

    private static func canonicalKey(for url: URL) -> String {
        let standardized = url.standardizedFileURL
        if FileManager.default.fileExists(atPath: standardized.path(percentEncoded: false)) {
            return standardized.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
        }
        return standardized.path(percentEncoded: false)
    }

    private static func directoryExists(at url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(
            atPath: url.standardizedFileURL.path(percentEncoded: false),
            isDirectory: &isDirectory
        ) && isDirectory.boolValue
    }

    enum SubProjectMutationError: LocalizedError, Equatable, Sendable {
        case emptyPath
        case directoryNotFound(String)
        case primaryRootNotAllowed
        case alreadyExists
        case ambiguousTarget(String)
        case containsSlash
        case containsEquals
        case invalidPrefix
        case reservedName
        case entryNotFound
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .emptyPath:
                return String(localized: "Sub project path cannot be empty.")
            case .directoryNotFound(let path):
                return String(
                    format: String(localized: "Directory does not exist: %@"),
                    path
                )
            case .primaryRootNotAllowed:
                return String(localized: "The current workspace folder cannot be added as its own sub project.")
            case .alreadyExists:
                return String(localized: "That folder is already configured as a sub project.")
            case .ambiguousTarget(let query):
                return String(
                    format: String(localized: "Multiple sub projects match \"%@\". Specify a path instead."),
                    query
                )
            case .containsSlash:
                return String(localized: "Sub project names cannot contain \"/\".")
            case .containsEquals:
                return String(localized: "Sub project names cannot contain \"=\".")
            case .invalidPrefix:
                return String(localized: "Sub project names cannot start with \"#\", \"//\", or quotes.")
            case .reservedName:
                return String(localized: "That name is reserved by sub_projects.conf.")
            case .entryNotFound:
                return String(localized: "The sub-project entry could not be found in sub_projects.conf.")
            case .writeFailed(let detail):
                return detail
            }
        }
    }

    typealias SubProjectRenameError = SubProjectMutationError

    /// Computes a clean, portable path token for storing `targetURL` inside
    /// `<rootURL>/.adeck/sub_projects.conf` (relative when nested under `rootURL`,
    /// `~`-abbreviated when under `homeDirectory`, otherwise trimmed absolute path).
    static func preferredConfigPath(
        for targetURL: URL,
        relativeTo rootURL: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        func trimTrailingSlash(_ path: String) -> String {
            guard path.count > 1, path.hasSuffix("/") else { return path }
            return String(path.dropLast())
        }

        let normalizedRoot = rootURL.standardizedFileURL
        let normalizedTarget = targetURL.standardizedFileURL
        let rootCanonical = trimTrailingSlash(canonicalKey(for: normalizedRoot))
        let targetCanonical = trimTrailingSlash(canonicalKey(for: normalizedTarget))

        let rootPrefix = rootCanonical.hasSuffix("/") ? rootCanonical : rootCanonical + "/"
        if targetCanonical.hasPrefix(rootPrefix) {
            let relative = trimTrailingSlash(String(targetCanonical.dropFirst(rootPrefix.count)))
            if !relative.isEmpty {
                return relative
            }
        }

        let homeCanonical = trimTrailingSlash(canonicalKey(for: homeDirectory))
        let homePrefix = homeCanonical.hasSuffix("/") ? homeCanonical : homeCanonical + "/"
        if targetCanonical == homeCanonical {
            return "~"
        }
        if targetCanonical.hasPrefix(homePrefix) {
            let suffix = trimTrailingSlash(String(targetCanonical.dropFirst(homePrefix.count)))
            if !suffix.isEmpty {
                return "~/" + suffix
            }
        }

        return WorkspaceProject.trimmedPath(for: normalizedTarget)
    }

    /// Resolves a user/CLI query (project ID, path, configured path, or name/alias)
    /// to a single configured sub-project in `config`.
    static func resolveSubProject(
        matching rawQuery: String,
        in config: WorkspaceProjectConfig,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Result<WorkspaceProject, SubProjectMutationError> {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return .failure(.entryNotFound) }

        if let byID = config.subProjects.first(where: { $0.id == query }) {
            return .success(byID)
        }

        if let resolvedQueryURL = resolvePath(
            query,
            relativeTo: config.rootURL,
            homeDirectory: homeDirectory
        ) {
            let queryKey = canonicalKey(for: resolvedQueryURL)
            if let byCanonicalPath = config.subProjects.first(where: {
                canonicalKey(for: $0.url) == queryKey
            }) {
                return .success(byCanonicalPath)
            }
        }

        if let byConfigured = config.subProjects.first(where: { $0.configuredPath == query }) {
            return .success(byConfigured)
        }

        let exactNameMatches = config.subProjects.filter { $0.name == query }
        if exactNameMatches.count == 1 {
            return .success(exactNameMatches[0])
        }
        if exactNameMatches.count > 1 {
            return .failure(.ambiguousTarget(query))
        }

        let foldedNameMatches = config.subProjects.filter {
            $0.name.localizedCaseInsensitiveCompare(query) == .orderedSame
        }
        if foldedNameMatches.count == 1 {
            return .success(foldedNameMatches[0])
        }
        if foldedNameMatches.count > 1 {
            return .failure(.ambiguousTarget(query))
        }

        return .failure(.entryNotFound)
    }

    /// Appends a sub-project entry to `<rootURL>/.adeck/sub_projects.conf`
    /// (creating `.adeck/sub_projects.conf` if needed), preserving existing
    /// comments and formatting.
    @discardableResult
    static func addSubProject(
        path rawPath: String,
        alias rawAlias: String? = nil,
        in rootURL: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        requireDirectoryExists: Bool = false
    ) -> Result<WorkspaceProject, SubProjectMutationError> {
        let trimmedInput = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return .failure(.emptyPath) }

        let alias: String?
        if let rawAlias {
            switch validateSubProjectAlias(rawAlias) {
            case .success(let value):
                alias = value
            case .failure(let error):
                return .failure(error)
            }
        } else {
            alias = nil
        }

        let normalizedRoot = rootURL.standardizedFileURL
        guard let resolvedURL = resolvePath(
            trimmedInput,
            relativeTo: normalizedRoot,
            homeDirectory: homeDirectory
        ) else {
            return .failure(.emptyPath)
        }

        if requireDirectoryExists && !directoryExists(at: resolvedURL) {
            return .failure(.directoryNotFound(WorkspaceProject.trimmedPath(for: resolvedURL)))
        }

        let rootKey = canonicalKey(for: normalizedRoot)
        let targetKey = canonicalKey(for: resolvedURL)
        guard targetKey != rootKey else {
            return .failure(.primaryRootNotAllowed)
        }

        let configURL = configFileURL(for: normalizedRoot)
        let existingContents = (try? String(contentsOf: configURL, encoding: .utf8)) ?? ""
        let existingProjects = parse(
            existingContents,
            relativeTo: normalizedRoot,
            homeDirectory: homeDirectory
        )
        if existingProjects.contains(where: { canonicalKey(for: $0.url) == targetKey }) {
            return .failure(.alreadyExists)
        }

        // Preserve explicit relative paths typed by the user; normalize absolute
        // paths (such as NSOpenPanel selections) to clean relative or `~/` tokens.
        let storedPath: String
        if trimmedInput.hasPrefix("/") || trimmedInput == "~" || trimmedInput.hasPrefix("~/") {
            storedPath = preferredConfigPath(
                for: resolvedURL,
                relativeTo: normalizedRoot,
                homeDirectory: homeDirectory
            )
        } else {
            storedPath = trimmedInput
        }

        let formattedLine: String
        if let alias {
            formattedLine = "\(alias) = \(formatPathToken(storedPath, standalone: false))"
        } else {
            formattedLine = formatPathToken(storedPath, standalone: true)
        }

        guard let roundTripped = parseLine(formattedLine),
              roundTripped.explicitName == alias,
              roundTripped.rawPath == storedPath else {
            return .failure(.writeFailed(
                String(localized: "Unable to format sub-project entry safely.")
            ))
        }

        let updatedContents: String
        if existingContents.isEmpty {
            updatedContents = "# Adeck Sub Projects — one path (or `name = path`) per line\n\(formattedLine)\n"
        } else if existingContents.hasSuffix("\n") || existingContents.hasSuffix("\r") {
            updatedContents = existingContents + formattedLine + "\n"
        } else {
            updatedContents = existingContents + "\n" + formattedLine + "\n"
        }

        do {
            let configDir = configURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: configDir,
                withIntermediateDirectories: true
            )
            try Data(updatedContents.utf8).write(to: configURL, options: .atomic)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        notifySubProjectsDidChange(for: normalizedRoot)

        let reloaded = load(for: normalizedRoot, homeDirectory: homeDirectory)
        if let added = reloaded.subProjects.first(where: { canonicalKey(for: $0.url) == targetKey }) {
            return .success(added)
        }

        let resolvedPath = WorkspaceProject.trimmedPath(for: resolvedURL)
        let fallbackName = resolvedURL.lastPathComponent.isEmpty
            ? resolvedPath
            : resolvedURL.lastPathComponent
        return .success(WorkspaceProject(
            id: "sub:\(resolvedPath)",
            name: alias ?? fallbackName,
            url: resolvedURL.standardizedFileURL,
            configuredPath: storedPath,
            isPrimary: false,
            exists: directoryExists(at: resolvedURL)
        ))
    }

    /// Removes the active entry matching `targetURL` from `<rootURL>/.adeck/sub_projects.conf`
    /// without touching the underlying directory on disk.
    static func rewriteRemovingSubProject(
        in contents: String,
        matching targetURL: URL,
        relativeTo rootURL: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Result<String, SubProjectMutationError> {
        let normalizedRoot = rootURL.standardizedFileURL
        let targetKey = canonicalKey(for: targetURL)
        let segments = splitLinesPreservingLineEndings(contents)

        var removedAny = false
        var kept: [(line: String, ending: String)] = []
        kept.reserveCapacity(segments.count)

        for segment in segments {
            if let parsed = parseLine(segment.line),
               let resolvedURL = resolvePath(
                parsed.rawPath,
                relativeTo: normalizedRoot,
                homeDirectory: homeDirectory
               ),
               canonicalKey(for: resolvedURL) == targetKey {
                removedAny = true
                continue
            }
            kept.append(segment)
        }

        guard removedAny else {
            return .failure(.entryNotFound)
        }
        return .success(kept.map { $0.line + $0.ending }.joined())
    }

    /// Removes a configured sub-project from `<rootURL>/.adeck/sub_projects.conf`
    /// without deleting any files on disk, and notifies all open views.
    @discardableResult
    static func removeSubProject(
        _ project: WorkspaceProject,
        in rootURL: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Result<WorkspaceProject, SubProjectMutationError> {
        removeSubProject(
            matching: project.url,
            in: rootURL,
            homeDirectory: homeDirectory
        )
    }

    @discardableResult
    static func removeSubProject(
        matching targetURL: URL,
        in rootURL: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Result<WorkspaceProject, SubProjectMutationError> {
        let normalizedRoot = rootURL.standardizedFileURL
        let configURL = configFileURL(for: normalizedRoot)
        let contents: String
        do {
            contents = try String(contentsOf: configURL, encoding: .utf8)
        } catch {
            return .failure(.entryNotFound)
        }

        let targetKey = canonicalKey(for: targetURL)
        let existing = parse(contents, relativeTo: normalizedRoot, homeDirectory: homeDirectory)
        guard let matchedProject = existing.first(where: { canonicalKey(for: $0.url) == targetKey }) else {
            return .failure(.entryNotFound)
        }

        let updated: String
        switch rewriteRemovingSubProject(
            in: contents,
            matching: targetURL,
            relativeTo: normalizedRoot,
            homeDirectory: homeDirectory
        ) {
        case .success(let text):
            updated = text
        case .failure(let error):
            return .failure(error)
        }

        do {
            try Data(updated.utf8).write(to: configURL, options: .atomic)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        notifySubProjectsDidChange(for: normalizedRoot)
        return .success(matchedProject)
    }

    private static func notifySubProjectsDidChange(for rootURL: URL) {
        let trimmedRoot = WorkspaceProject.trimmedPath(for: rootURL)
        WorkspaceProjectConfigCache.shared.invalidate(rootPath: trimmedRoot)
        let post = {
            NotificationCenter.default.post(
                name: .adeckWorkspaceSubProjectsDidChange,
                object: nil,
                userInfo: ["rootPath": trimmedRoot]
            )
        }
        if Thread.isMainThread {
            post()
        } else {
            DispatchQueue.main.async(execute: post)
        }
    }

    /// Validates and normalizes a sub-project display alias for `sub_projects.conf`.
    /// Blank input returns `.success(nil)`, meaning clear the alias and fall back
    /// to the directory name.
    static func validateSubProjectAlias(_ rawName: String) -> Result<String?, SubProjectRenameError> {
        let normalized = rawName
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !normalized.isEmpty else { return .success(nil) }
        if normalized.hasPrefix("#")
            || normalized.hasPrefix("//")
            || normalized.hasPrefix("\"")
            || normalized.hasPrefix("'") {
            return .failure(.invalidPrefix)
        }
        if normalized.contains("/") {
            return .failure(.containsSlash)
        }
        if normalized.contains("=") {
            return .failure(.containsEquals)
        }
        if genericPathKeys.contains(normalized.lowercased()) {
            return .failure(.reservedName)
        }
        return .success(normalized)
    }

    /// Rewrites the first active entry matching `targetURL` inside `sub_projects.conf`
    /// contents with a new alias (or removes the alias when `rawName` is blank),
    /// preserving all comments, unrelated entries, and line endings.
    static func rewriteSubProjectAlias(
        in contents: String,
        matching targetURL: URL,
        to rawName: String,
        relativeTo rootURL: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Result<String, SubProjectRenameError> {
        let alias: String?
        switch validateSubProjectAlias(rawName) {
        case .success(let value):
            alias = value
        case .failure(let error):
            return .failure(error)
        }

        let normalizedRoot = rootURL.standardizedFileURL
        let targetKey = canonicalKey(for: targetURL)
        var seenCanonicalPaths: Set<String> = [canonicalKey(for: normalizedRoot)]
        var segments = splitLinesPreservingLineEndings(contents)

        for index in segments.indices {
            let line = segments[index].line
            guard let parsed = parseLine(line),
                  let resolvedURL = resolvePath(
                    parsed.rawPath,
                    relativeTo: normalizedRoot,
                    homeDirectory: homeDirectory
                  ) else { continue }

            let key = canonicalKey(for: resolvedURL)
            guard seenCanonicalPaths.insert(key).inserted else { continue }
            guard key == targetKey else { continue }

            let leadingIndent = String(line.prefix { $0 == " " || $0 == "\t" })
            let replacement: String
            if let alias {
                let pathToken = formatPathToken(parsed.rawPath, standalone: false)
                replacement = "\(leadingIndent)\(alias) = \(pathToken)"
            } else {
                let pathToken = formatPathToken(parsed.rawPath, standalone: true)
                replacement = "\(leadingIndent)\(pathToken)"
            }

            guard let roundTripped = parseLine(replacement),
                  roundTripped.explicitName == alias,
                  roundTripped.rawPath == parsed.rawPath else {
                return .failure(.writeFailed(
                    String(localized: "Unable to format sub-project entry safely.")
                ))
            }

            segments[index].line = replacement
            return .success(segments.map { $0.line + $0.ending }.joined())
        }

        return .failure(.entryNotFound)
    }

    /// Updates a sub-project's display alias in `<rootURL>/.adeck/sub_projects.conf`
    /// without touching the underlying directory on disk, and invalidates the
    /// workspace config cache.
    @discardableResult
    static func renameSubProject(
        _ project: WorkspaceProject,
        to rawName: String,
        in rootURL: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Result<Void, SubProjectRenameError> {
        let normalizedRoot = rootURL.standardizedFileURL
        let configURL = configFileURL(for: normalizedRoot)
        let contents: String
        do {
            contents = try String(contentsOf: configURL, encoding: .utf8)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        let updated: String
        switch rewriteSubProjectAlias(
            in: contents,
            matching: project.url,
            to: rawName,
            relativeTo: normalizedRoot,
            homeDirectory: homeDirectory
        ) {
        case .success(let text):
            updated = text
        case .failure(let error):
            return .failure(error)
        }

        do {
            try Data(updated.utf8).write(to: configURL, options: .atomic)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        notifySubProjectsDidChange(for: normalizedRoot)
        return .success(())
    }

    private static func splitLinesPreservingLineEndings(
        _ text: String
    ) -> [(line: String, ending: String)] {
        var result: [(line: String, ending: String)] = []
        var current = ""
        for ch in text {
            if ch == "\r\n" || ch == "\n" || ch == "\r" {
                result.append((current, String(ch)))
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            result.append((current, ""))
        }
        return result
    }

    private static func formatPathToken(_ rawPath: String, standalone: Bool) -> String {
        let needsQuotes: Bool = if standalone {
            rawPath.contains("=")
                || rawPath.contains(" ")
                || rawPath.hasPrefix("#")
                || rawPath.hasPrefix("//")
                || rawPath.hasPrefix("\"")
                || rawPath.hasPrefix("'")
        } else {
            rawPath.contains(" ")
                || rawPath.hasPrefix("\"")
                || rawPath.hasPrefix("'")
                || rawPath.hasSuffix("\"")
                || rawPath.hasSuffix("'")
        }

        guard needsQuotes else { return rawPath }
        if !rawPath.contains("\"") {
            return "\"\(rawPath)\""
        }
        if !rawPath.contains("'") {
            return "'\(rawPath)'"
        }
        return rawPath
    }
}

/// Non-recursive filesystem watcher focused solely on `<root>/.adeck/sub_projects.conf`.
/// Uses at most 3 `O_EVTONLY` descriptors (`root`, `.adeck`, `sub_projects.conf`) so
/// deep repositories do not incur recursive event overhead.
@MainActor
final class WorkspaceSubProjectsWatcher {
    private let rootURL: URL
    private let onChange: () -> Void
    private var sources: [DispatchSourceFileSystemObject] = []
    private var notificationObserver: NSObjectProtocol?
    private var debounceTask: Task<Void, Never>?
    private var isStopped = false

    init(rootURL: URL, onChange: @escaping () -> Void) {
        self.rootURL = rootURL.standardizedFileURL
        self.onChange = onChange
        let expectedPath = WorkspaceProject.trimmedPath(for: self.rootURL)
        notificationObserver = NotificationCenter.default.addObserver(
            forName: .adeckWorkspaceSubProjectsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let changedPath = notification.userInfo?["rootPath"] as? String else { return }
            let changedCanonical = WorkspaceCanonicalPathCache.shared.canonicalPath(for: changedPath)
            let expectedCanonical = WorkspaceCanonicalPathCache.shared.canonicalPath(for: expectedPath)
            guard changedCanonical == expectedCanonical else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.isStopped else { return }
                self.rearm()
                self.onChange()
            }
        }
        rearm()
    }

    deinit {
        debounceTask?.cancel()
        if let notificationObserver {
            NotificationCenter.default.removeObserver(notificationObserver)
        }
        for source in sources {
            source.cancel()
        }
    }

    func stop() {
        isStopped = true
        debounceTask?.cancel()
        debounceTask = nil
        if let notificationObserver {
            NotificationCenter.default.removeObserver(notificationObserver)
            self.notificationObserver = nil
        }
        tearDownSources()
    }

    private func tearDownSources() {
        for source in sources {
            source.cancel()
        }
        sources.removeAll()
    }

    private func rearm() {
        guard !isStopped else { return }
        tearDownSources()

        let configDirURL = rootURL.appendingPathComponent(
            WorkspaceProjectConfig.configDirectoryName,
            isDirectory: true
        )
        let configFileURL = WorkspaceProjectConfig.configFileURL(for: rootURL)

        let targets: [(URL, DispatchSource.FileSystemEvent)] = [
            (rootURL, [.write, .delete, .rename]),
            (configDirURL, [.write, .delete, .rename]),
            (configFileURL, [.write, .delete, .rename, .extend, .attrib]),
        ]

        for (url, mask) in targets {
            let fd = open(url.path(percentEncoded: false), O_EVTONLY)
            guard fd >= 0 else { continue }

            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: mask,
                queue: .main
            )
            source.setEventHandler { [weak self] in
                self?.scheduleReload()
            }
            source.setCancelHandler {
                close(fd)
            }
            source.resume()
            sources.append(source)
        }
    }

    private func scheduleReload() {
        guard !isStopped else { return }
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self, !self.isStopped else { return }
            self.rearm()
            self.onChange()
        }
    }
}

/// Resolved left-rail grouping assignment for one local tab directory.
struct WorkspaceGroupAssignment: Equatable, Sendable {
    /// Directory path owning the visual group (either the parent workspace directory
    /// when `subProject != nil`, or the tab's own directory path).
    let groupPath: String
    /// Non-nil when the tab's directory belongs to a configured Sub Project of `groupPath`.
    let subProject: WorkspaceProject?
}

/// Short-lived in-memory cache of `WorkspaceProjectConfig` lookups so frequent
/// SwiftUI rail redraws (hover, drag, focus changes) avoid repeated filesystem hits.
final class WorkspaceProjectConfigCache: @unchecked Sendable {
    static let shared = WorkspaceProjectConfigCache()

    private struct Entry {
        let config: WorkspaceProjectConfig
        let expiresAt: ContinuousClock.Instant
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let ttl: Duration = .seconds(2)

    func config(for rootURL: URL) -> WorkspaceProjectConfig {
        let key = WorkspaceProject.trimmedPath(for: rootURL)
        let now = ContinuousClock.now

        lock.lock()
        if let entry = entries[key], now < entry.expiresAt {
            let cached = entry.config
            lock.unlock()
            return cached
        }
        lock.unlock()

        let loaded = WorkspaceProjectConfig.load(for: rootURL)
        let expiresAt = now.advanced(by: ttl)

        lock.lock()
        entries[key] = Entry(config: loaded, expiresAt: expiresAt)
        lock.unlock()
        return loaded
    }

    func invalidate(rootPath: String) {
        let key = WorkspaceProject.trimmedPath(for: URL(fileURLWithPath: rootPath, isDirectory: true))
        lock.lock()
        entries.removeValue(forKey: key)
        lock.unlock()
        WorkspaceCanonicalPathCache.shared.invalidate(path: key)
    }

    func invalidateAll() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
        WorkspaceCanonicalPathCache.shared.invalidateAll()
    }
}

/// Short-lived bounded cache of symlink-resolved directory paths so frequent
/// SwiftUI left-rail updates avoid synchronous `fileExists` + `realpath`
/// syscalls on the main thread for every tab.
final class WorkspaceCanonicalPathCache: @unchecked Sendable {
    static let shared = WorkspaceCanonicalPathCache()

    private struct Entry {
        let canonicalPath: String
        let expiresAt: ContinuousClock.Instant
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let ttl: Duration = .seconds(5)
    private let maxEntries = 512

    func canonicalPath(for path: String) -> String {
        let now = ContinuousClock.now
        lock.lock()
        if let entry = entries[path], now < entry.expiresAt {
            let cached = entry.canonicalPath
            lock.unlock()
            return cached
        }
        lock.unlock()

        let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let resolved: String
        if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            resolved = WorkspaceProject.trimmedPath(for: url.resolvingSymlinksInPath())
        } else {
            resolved = WorkspaceProject.trimmedPath(for: url)
        }

        let expiresAt = now.advanced(by: ttl)
        lock.lock()
        if entries.count >= maxEntries {
            entries = entries.filter { now < $0.value.expiresAt }
            if entries.count >= maxEntries {
                entries.removeAll(keepingCapacity: true)
            }
        }
        entries[path] = Entry(canonicalPath: resolved, expiresAt: expiresAt)
        lock.unlock()
        return resolved
    }

    func invalidate(path: String) {
        lock.lock()
        entries.removeValue(forKey: path)
        lock.unlock()
    }

    func invalidateAll() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}

/// Resolves how local tab directories fold into parent workspace groups when
/// `.adeck/sub_projects.conf` defines sub-projects.
enum WorkspaceSubProjectGrouping {
    private struct ParentRecord {
        let parentPath: String
        let canonicalParentPath: String
        let subProjects: [(project: WorkspaceProject, canonicalPath: String)]
    }

    /// Resolves the visual group path and optional sub-project match for each
    /// local tab path in `paths`, preserving index correspondence.
    static func resolveAssignments(
        for paths: [String],
        configLoader: (URL) -> WorkspaceProjectConfig = { WorkspaceProjectConfigCache.shared.config(for: $0) }
    ) -> [WorkspaceGroupAssignment] {
        var openParents: [ParentRecord] = []
        var openParentCanonicalPaths = Set<String>()
        var seenOpenPaths = Set<String>()

        // Pass 1: Discover all open directories that themselves define sub-projects.
        for rawPath in paths {
            guard rawPath.hasPrefix("/") else { continue }
            let trimmed = trimmedLocalPath(rawPath)
            guard seenOpenPaths.insert(trimmed).inserted else { continue }
            let url = URL(fileURLWithPath: trimmed, isDirectory: true)
            let config = configLoader(url)
            guard config.isMultiProject else { continue }
            let record = makeParentRecord(parentPath: trimmed, config: config)
            openParents.append(record)
            openParentCanonicalPaths.insert(record.canonicalParentPath)
        }

        // Memoize ancestor config lookups across tabs in this pass.
        var ancestorRecordCache: [String: ParentRecord?] = [:]

        func ancestorRecord(for directoryURL: URL) -> ParentRecord? {
            let path = WorkspaceProject.trimmedPath(for: directoryURL)
            if let cached = ancestorRecordCache[path] {
                return cached
            }
            let config = configLoader(directoryURL)
            let record = config.isMultiProject
                ? makeParentRecord(parentPath: path, config: config)
                : nil
            ancestorRecordCache[path] = record
            return record
        }

        // Pass 2: Map each tab to its parent workspace group if it belongs to a
        // configured sub-project (preferring open parent tabs, then ancestor configs).
        return paths.map { rawPath in
            guard rawPath.hasPrefix("/") else {
                return WorkspaceGroupAssignment(groupPath: rawPath, subProject: nil)
            }
            let trimmed = trimmedLocalPath(rawPath)
            let canonical = canonicalPath(for: trimmed)

            // A directory that is itself an open multi-project parent stays primary.
            if openParentCanonicalPaths.contains(canonical) {
                return WorkspaceGroupAssignment(groupPath: trimmed, subProject: nil)
            }

            // Prefer matching against an already-open parent workspace (handles both
            // nested sub-projects and external sibling/absolute sub-projects).
            for parent in openParents {
                if let subProject = matchSubProject(canonicalTabPath: canonical, in: parent) {
                    return WorkspaceGroupAssignment(
                        groupPath: parent.parentPath,
                        subProject: subProject
                    )
                }
            }

            // Fall back to walking ancestors so nested sub-projects still group under
            // their parent workspace even when no parent tab is currently open.
            var cursor = URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL
            while true {
                let parentURL = cursor.deletingLastPathComponent().standardizedFileURL
                let parentPath = WorkspaceProject.trimmedPath(for: parentURL)
                let cursorPath = WorkspaceProject.trimmedPath(for: cursor)
                if parentPath == cursorPath { break }

                if let record = ancestorRecord(for: parentURL),
                   let subProject = matchSubProject(canonicalTabPath: canonical, in: record) {
                    return WorkspaceGroupAssignment(
                        groupPath: record.parentPath,
                        subProject: subProject
                    )
                }

                if parentPath == "/" { break }
                cursor = parentURL
            }

            return WorkspaceGroupAssignment(groupPath: trimmed, subProject: nil)
        }
    }

    /// Directories whose `.adeck/sub_projects.conf` should be watched so edits
    /// immediately re-group the left rail.
    static func watchedDirectories(for localPaths: [String]) -> [String] {
        var directories = Set<String>()
        for rawPath in localPaths where rawPath.hasPrefix("/") {
            let trimmed = trimmedLocalPath(rawPath)
            directories.insert(trimmed)

            // Also watch any existing ancestor that already contains `.adeck/sub_projects.conf`.
            var cursor = URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL
            while true {
                let parentURL = cursor.deletingLastPathComponent().standardizedFileURL
                let parentPath = WorkspaceProject.trimmedPath(for: parentURL)
                let cursorPath = WorkspaceProject.trimmedPath(for: cursor)
                if parentPath == cursorPath { break }

                let configURL = WorkspaceProjectConfig.configFileURL(for: parentURL)
                if FileManager.default.fileExists(atPath: configURL.path(percentEncoded: false)) {
                    directories.insert(parentPath)
                }

                if parentPath == "/" { break }
                cursor = parentURL
            }
        }
        return directories.sorted()
    }

    private static func makeParentRecord(
        parentPath: String,
        config: WorkspaceProjectConfig
    ) -> ParentRecord {
        let canonicalParent = canonicalPath(for: parentPath)
        let subPairs = config.subProjects
            .map { (project: $0, canonicalPath: canonicalPath(for: $0.path)) }
            .sorted { $0.canonicalPath.count > $1.canonicalPath.count }
        return ParentRecord(
            parentPath: parentPath,
            canonicalParentPath: canonicalParent,
            subProjects: subPairs
        )
    }

    private static func matchSubProject(
        canonicalTabPath: String,
        in parent: ParentRecord
    ) -> WorkspaceProject? {
        guard canonicalTabPath != parent.canonicalParentPath else { return nil }
        for entry in parent.subProjects {
            if canonicalTabPath == entry.canonicalPath
                || canonicalTabPath.hasPrefix(entry.canonicalPath + "/") {
                return entry.project
            }
        }
        return nil
    }

    private static func trimmedLocalPath(_ path: String) -> String {
        WorkspaceProject.trimmedPath(for: URL(fileURLWithPath: path, isDirectory: true))
    }

    private static func canonicalPath(for path: String) -> String {
        WorkspaceCanonicalPathCache.shared.canonicalPath(for: path)
    }
}

/// Watches `.adeck/sub_projects.conf` across local directories shown in the
/// vertical tab rail so adding/editing/removing sub-projects re-groups tabs live.
@MainActor
final class WorkspaceSubProjectsRailObserver: ObservableObject {
    @Published private(set) var revision: Int = 0

    private var watchers: [String: WorkspaceSubProjectsWatcher] = [:]
    private var trackedPaths: [String] = []
    private var notificationObserver: NSObjectProtocol?

    init() {
        notificationObserver = NotificationCenter.default.addObserver(
            forName: .adeckWorkspaceSubProjectsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let changedPath = notification.userInfo?["rootPath"] as? String
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let changedPath {
                    WorkspaceProjectConfigCache.shared.invalidate(rootPath: changedPath)
                } else {
                    WorkspaceProjectConfigCache.shared.invalidateAll()
                }
                if !self.trackedPaths.isEmpty {
                    self.syncWatchers(for: self.trackedPaths)
                }
                self.revision &+= 1
            }
        }
    }

    deinit {
        if let notificationObserver {
            NotificationCenter.default.removeObserver(notificationObserver)
        }
        let activeWatchers = Array(watchers.values)
        Task { @MainActor in
            for watcher in activeWatchers {
                watcher.stop()
            }
        }
    }

    func setPaths(_ paths: [String]) {
        trackedPaths = paths
        syncWatchers(for: paths)
    }

    private func syncWatchers(for paths: [String]) {
        let desired = Set(WorkspaceSubProjectGrouping.watchedDirectories(for: paths))
        for stale in Set(watchers.keys).subtracting(desired) {
            watchers.removeValue(forKey: stale)?.stop()
        }
        for path in desired where watchers[path] == nil {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            watchers[path] = WorkspaceSubProjectsWatcher(rootURL: url) { [weak self] in
                WorkspaceProjectConfigCache.shared.invalidate(rootPath: path)
                self?.revision &+= 1
            }
        }
    }
}
