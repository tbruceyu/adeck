import Foundation

struct QPFileHit: Hashable, Sendable {
    let path: String
    let name: String
    let isDirectory: Bool
    let score: Int

    func asItem() -> ALItem {
        ALItem(
            id: "qp-file:\(path)",
            kind: .file,
            title: name,
            subtitle: (path as NSString).abbreviatingWithTildeInPath,
            systemImage: isDirectory ? "folder" : "doc",
            accentColor: isDirectory ? .blue : .gray,
            payload: path,
            relevanceScore: score
        )
    }
}

/// Thread-safe holder enabling immediate subprocess termination when a Swift Task is cancelled.
private final class QPCancellableProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var pipeHandle: FileHandle?
    private var cancelled = false

    func attach(process: Process, pipeHandle: FileHandle) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled {
            return false
        }
        self.process = process
        self.pipeHandle = pipeHandle
        return true
    }

    func detach() {
        lock.lock()
        self.process = nil
        self.pipeHandle = nil
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let proc = process
        let handle = pipeHandle
        process = nil
        pipeHandle = nil
        lock.unlock()

        if let proc, proc.isRunning {
            proc.terminate()
        }
        try? handle?.close()
    }
}

enum QPFileSearch {
    /// Noisy VCS, build-output, cache, and system-library path segments excluded
    /// from general file search results.
    static let excludedPathSegments: [String] = [
        "/.git/",
        "/node_modules/",
        "/DerivedData/",
        "/.build/",
        "/target/debug/",
        "/target/release/",
        "/target/aarch64-",
        "/target/x86_64-",
        "/.zig-cache/",
        "/zig-out/",
        "/Library/Caches/",
        "/Library/Application Support/",
        "/Library/Logs/",
        "/Library/Android/",
        "/Library/Developer/",
        "/Library/Containers/",
        "/Library/Group Containers/",
        "/.Trash/",
        "/.cargo/",
        "/.venv/",
        "/__pycache__/",
        "/Pods/",
        "/.next/",
        "/.gradle/",
        "/build/Adeck.build/",
        "/Objects-normal/",
    ]

    /// Low-signal compiled/intermediate file extensions filtered out unless the
    /// user explicitly searches for that extension.
    private static let noisyExtensions: Set<String> = [
        "o", "d", "rmeta", "rlib", "dia", "swiftdeps", "swiftconstvalues",
        "pyc", "pyo", "class", "bc", "a",
    ]

    /// Common user directories scanned quickly before broader Spotlight queries.
    private static let fastUserFolderNames: [String] = [
        "Desktop",
        "Downloads",
        "Documents",
    ]

    /// Broader user directories used for scoped Spotlight queries before falling
    /// back to the full home directory.
    private static let spotlightUserFolderNames: [String] = [
        "Desktop",
        "Downloads",
        "Documents",
        "Projects",
        "Developer",
        "Code",
        "Workspace",
        "Pictures",
        "Movies",
        "Music",
    ]

    /// Returns true when the query has enough signal to search: at least 2 characters,
    /// or 1+ character when it contains a non-ASCII (e.g. CJK) scalar.
    static func isSearchableQuery(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.count >= 2 { return true }
        return trimmed.unicodeScalars.contains { !$0.isASCII }
    }

    static func isExcludedPath(_ path: String, query: String = "") -> Bool {
        for segment in excludedPathSegments where path.contains(segment) {
            return true
        }
        let ext = (path as NSString).pathExtension.lowercased()
        if !ext.isEmpty && noisyExtensions.contains(ext) {
            let lowerQuery = query.lowercased()
            if !lowerQuery.contains(".\(ext)") && lowerQuery != ext {
                return true
            }
        }
        return false
    }

    /// Computes a deterministic relevance score that prioritizes filename match
    /// quality and boosts files inside the active workspace or primary user folders.
    static func scoreHit(
        path: String,
        name: String,
        query: String,
        workspace: String?,
        homeDirectory: String = NSHomeDirectory()
    ) -> Int? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let baseScore: Int?
        if trimmed.contains("/") {
            baseScore = QPSearch.score(query: trimmed, candidate: path)
        } else {
            baseScore = QPSearch.score(query: trimmed, candidate: name)
        }
        guard let matchedScore = baseScore else { return nil }

        var boost = 0
        if let workspace, !workspace.isEmpty {
            let normalizedWS = workspace.hasSuffix("/") ? workspace : workspace + "/"
            if path.hasPrefix(normalizedWS) || path == workspace {
                boost += 30_000
            }
        }

        let homePrefix = homeDirectory.hasSuffix("/") ? homeDirectory : homeDirectory + "/"
        if path.hasPrefix(homePrefix) {
            let relative = String(path.dropFirst(homePrefix.count))
            if fastUserFolderNames.contains(where: { relative == $0 || relative.hasPrefix($0 + "/") }) {
                boost += 20_000
            } else if ["Projects", "Developer", "Code", "Workspace"]
                .contains(where: { relative == $0 || relative.hasPrefix($0 + "/") }) {
                boost += 10_000
            }
        }

        return matchedScore + boost
    }

    static func mergeAndRank(
        _ batches: [[QPFileHit]],
        limit: Int
    ) -> [QPFileHit] {
        var bestByPath: [String: QPFileHit] = [:]
        for batch in batches {
            for hit in batch {
                if let existing = bestByPath[hit.path] {
                    if hit.score > existing.score {
                        bestByPath[hit.path] = hit
                    }
                } else {
                    bestByPath[hit.path] = hit
                }
            }
        }
        var sorted = Array(bestByPath.values)
        sorted.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.name.count != $1.name.count { return $0.name.count < $1.name.count }
            return $0.path.count < $1.path.count
        }
        return Array(sorted.prefix(limit))
    }

    /// Two-phase progressive search with NO hard timeout:
    /// 1. Instant local search in the active workspace + Desktop/Downloads/Documents (<30ms).
    /// 2. Cancellable Spotlight (`mdfind`) streaming search (scoped prefix first, then substring)
    ///    that runs until completion or until the user cancels/stops it.
    static func searchProgressive(
        _ query: String,
        workspace: String? = nil,
        limit: Int = 30,
        onUpdate: @escaping @Sendable ([QPFileHit]) async -> Void
    ) async {
        guard QPKeys.fileSearchEnabled else {
            await onUpdate([])
            return
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSearchableQuery(trimmed) else {
            await onUpdate([])
            return
        }

        let home = NSHomeDirectory()
        var accumulated: [String: QPFileHit] = [:]

        func publishSnapshot() async {
            guard !Task.isCancelled else { return }
            let ranked = mergeAndRank([Array(accumulated.values)], limit: limit)
            await onUpdate(ranked)
        }

        // Phase 1: Instant local hits from active workspace + primary user folders.
        let localHits = await searchLocalFast(
            query: trimmed,
            workspace: workspace,
            homeDirectory: home,
            limit: limit * 2
        )
        if Task.isCancelled { return }
        for hit in localHits {
            accumulated[hit.path] = hit
        }
        if !accumulated.isEmpty {
            await publishSnapshot()
        }

        // Phase 2a: Scoped Spotlight prefix query (uses Spotlight's fast prefix index).
        let scopedRoots = spotlightSearchRoots(workspace: workspace, homeDirectory: home)
        let escaped = escapeSpotlightQuery(trimmed)
        let prefixPredicate = "(kMDItemFSName == '\(escaped)*'cd || kMDItemDisplayName == '\(escaped)*'cd)"

        await runStreamingMdfind(
            roots: scopedRoots,
            predicate: prefixPredicate,
            query: trimmed,
            workspace: workspace,
            homeDirectory: home,
            maxValidHits: max(limit * 4, 120)
        ) { batch in
            var changed = false
            for hit in batch {
                if let existing = accumulated[hit.path] {
                    if hit.score > existing.score {
                        accumulated[hit.path] = hit
                        changed = true
                    }
                } else {
                    accumulated[hit.path] = hit
                    changed = true
                }
            }
            if changed {
                await publishSnapshot()
            }
        }
        if Task.isCancelled { return }

        // Phase 2b: Substring Spotlight query in scoped user directories (catches middle-of-name matches).
        let substringPredicate = "(kMDItemFSName == '*\(escaped)*'cd || kMDItemDisplayName == '*\(escaped)*'cd)"
        await runStreamingMdfind(
            roots: scopedRoots,
            predicate: substringPredicate,
            query: trimmed,
            workspace: workspace,
            homeDirectory: home,
            maxValidHits: max(limit * 4, 120)
        ) { batch in
            var changed = false
            for hit in batch {
                if let existing = accumulated[hit.path] {
                    if hit.score > existing.score {
                        accumulated[hit.path] = hit
                        changed = true
                    }
                } else {
                    accumulated[hit.path] = hit
                    changed = true
                }
            }
            if changed {
                await publishSnapshot()
            }
        }
        if Task.isCancelled { return }

        // Phase 2c: If scoped directories still yielded fewer than `limit` hits, broaden to `~`.
        if accumulated.count < limit {
            await runStreamingMdfind(
                roots: [home],
                predicate: substringPredicate,
                query: trimmed,
                workspace: workspace,
                homeDirectory: home,
                maxValidHits: max(limit * 3, 90)
            ) { batch in
                var changed = false
                for hit in batch {
                    if let existing = accumulated[hit.path] {
                        if hit.score > existing.score {
                            accumulated[hit.path] = hit
                            changed = true
                        }
                    } else {
                        accumulated[hit.path] = hit
                        changed = true
                    }
                }
                if changed {
                    await publishSnapshot()
                }
            }
        }

        if !Task.isCancelled {
            await publishSnapshot()
        }
    }

    /// Synchronous convenience wrapper used by tests and one-shot callers.
    static func search(_ query: String, workspace: String? = nil, limit: Int = 20) -> [QPFileHit] {
        guard QPKeys.fileSearchEnabled else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSearchableQuery(trimmed) else { return [] }
        let home = NSHomeDirectory()
        let fastRoots = existingFastUserRoots(workspace: workspace, homeDirectory: home)
        let local = scanLocalDirectories(
            roots: fastRoots,
            query: trimmed,
            workspace: workspace,
            homeDirectory: home,
            maxDepth: 3,
            maxEntriesPerRoot: 2_000
        )
        return mergeAndRank([local], limit: limit)
    }

    // MARK: - Local Fast Path

    private static func searchLocalFast(
        query: String,
        workspace: String?,
        homeDirectory: String,
        limit: Int
    ) async -> [QPFileHit] {
        var batches: [[QPFileHit]] = []

        if let workspace, !workspace.isEmpty {
            let relPaths = await AgentWorkspaceFileIndex.shared.files(for: workspace)
            if Task.isCancelled { return [] }
            let base = workspace.hasSuffix("/") ? workspace : workspace + "/"
            var wsHits: [QPFileHit] = []
            for rel in relPaths {
                let full = base + rel
                let name = (rel as NSString).lastPathComponent
                guard !isExcludedPath(full, query: query),
                      let score = scoreHit(
                        path: full,
                        name: name,
                        query: query,
                        workspace: workspace,
                        homeDirectory: homeDirectory
                      ) else {
                    continue
                }
                wsHits.append(QPFileHit(path: full, name: name, isDirectory: false, score: score))
            }
            batches.append(wsHits)
        }

        if Task.isCancelled { return [] }
        let fastRoots = existingFastUserRoots(workspace: nil, homeDirectory: homeDirectory)
        let userHits = scanLocalDirectories(
            roots: fastRoots,
            query: query,
            workspace: workspace,
            homeDirectory: homeDirectory,
            maxDepth: 3,
            maxEntriesPerRoot: 2_000
        )
        batches.append(userHits)
        return mergeAndRank(batches, limit: limit)
    }

    static func scanLocalDirectories(
        roots: [String],
        query: String,
        workspace: String?,
        homeDirectory: String,
        maxDepth: Int,
        maxEntriesPerRoot: Int
    ) -> [QPFileHit] {
        let fm = FileManager.default
        var hits: [QPFileHit] = []
        let keys: [URLResourceKey] = [.isDirectoryKey, .isHiddenKey]

        for root in roots {
            if Task.isCancelled { break }
            let rootURL = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL
            let rootComponents = rootURL.pathComponents.count
            guard let enumerator = fm.enumerator(
                at: rootURL,
                includingPropertiesForKeys: keys,
                options: [.skipsPackageDescendants]
            ) else { continue }

            var visited = 0
            while let url = enumerator.nextObject() as? URL {
                if Task.isCancelled { break }
                visited += 1
                if visited > maxEntriesPerRoot { break }

                let values = try? url.resourceValues(forKeys: Set(keys))
                let isDir = values?.isDirectory ?? false
                let name = url.lastPathComponent
                let path = url.path(percentEncoded: false)
                let depth = url.pathComponents.count - rootComponents

                if isDir {
                    if name.hasPrefix(".") || isExcludedPath(path + "/", query: query) {
                        enumerator.skipDescendants()
                        continue
                    }
                    if depth >= maxDepth {
                        enumerator.skipDescendants()
                    }
                } else if name.hasPrefix(".") && !query.hasPrefix(".") {
                    continue
                }

                guard !isExcludedPath(path, query: query),
                      let score = scoreHit(
                        path: path,
                        name: name,
                        query: query,
                        workspace: workspace,
                        homeDirectory: homeDirectory
                      ) else {
                    continue
                }
                hits.append(QPFileHit(path: path, name: name, isDirectory: isDir, score: score))
            }
        }
        return hits
    }

    // MARK: - Streaming Cancellable Spotlight (`mdfind`)

    private static func escapeSpotlightQuery(_ query: String) -> String {
        query
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "*", with: "\\*")
            .replacingOccurrences(of: "?", with: "\\?")
    }

    private static func existingFastUserRoots(workspace: String?, homeDirectory: String) -> [String] {
        let fm = FileManager.default
        var roots: [String] = []
        if let workspace, !workspace.isEmpty, fm.fileExists(atPath: workspace) {
            roots.append(workspace)
        }
        for folder in fastUserFolderNames {
            let path = (homeDirectory as NSString).appendingPathComponent(folder)
            if fm.fileExists(atPath: path) && !roots.contains(path) {
                roots.append(path)
            }
        }
        return roots
    }

    private static func spotlightSearchRoots(workspace: String?, homeDirectory: String) -> [String] {
        let fm = FileManager.default
        var roots: [String] = []
        for folder in spotlightUserFolderNames {
            let path = (homeDirectory as NSString).appendingPathComponent(folder)
            if fm.fileExists(atPath: path) {
                roots.append(path)
            }
        }
        if let workspace, !workspace.isEmpty, fm.fileExists(atPath: workspace) {
            let alreadyCovered = roots.contains { root in
                let prefix = root.hasSuffix("/") ? root : root + "/"
                return workspace == root || workspace.hasPrefix(prefix)
            }
            if !alreadyCovered {
                roots.insert(workspace, at: 0)
            }
        }
        return roots.isEmpty ? [homeDirectory] : roots
    }

    private static func runStreamingMdfind(
        roots: [String],
        predicate: String,
        query: String,
        workspace: String?,
        homeDirectory: String,
        maxValidHits: Int,
        onBatch: @escaping @Sendable ([QPFileHit]) async -> Void
    ) async {
        guard !Task.isCancelled, !roots.isEmpty else { return }

        let procBox = QPCancellableProcess()
        await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
                var args: [String] = []
                for root in roots {
                    args.append("-onlyin")
                    args.append(root)
                }
                args.append(predicate)
                task.arguments = args

                let pipe = Pipe()
                task.standardOutput = pipe
                task.standardError = FileHandle.nullDevice

                guard procBox.attach(process: task, pipeHandle: pipe.fileHandleForReading) else {
                    return
                }
                defer {
                    if task.isRunning {
                        task.terminate()
                    }
                    try? pipe.fileHandleForReading.close()
                    procBox.detach()
                    task.waitUntilExit()
                }

                do {
                    try task.run()
                } catch {
                    return
                }

                let fm = FileManager.default
                let handle = pipe.fileHandleForReading
                var buffer = Data()
                var pendingBatch: [QPFileHit] = []
                var validCount = 0
                var lastPublish = ContinuousClock.now
                let maxScannedBytes = 2 * 1024 * 1024
                var totalBytes = 0

                func processLine(_ path: String) {
                    guard !path.isEmpty,
                          !isExcludedPath(path, query: query) else {
                        return
                    }
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return }
                    let name = (path as NSString).lastPathComponent
                    guard let score = scoreHit(
                        path: path,
                        name: name,
                        query: query,
                        workspace: workspace,
                        homeDirectory: homeDirectory
                    ) else {
                        return
                    }
                    pendingBatch.append(QPFileHit(
                        path: path,
                        name: name,
                        isDirectory: isDir.boolValue,
                        score: score
                    ))
                    validCount += 1
                }

                while !Task.isCancelled && validCount < maxValidHits && totalBytes < maxScannedBytes {
                    let chunk = (try? handle.read(upToCount: 16_384)) ?? nil
                    guard let chunk, !chunk.isEmpty else { break }
                    totalBytes += chunk.count
                    buffer.append(chunk)

                    while let nlIndex = buffer.firstIndex(of: 0x0A) {
                        let lineData = buffer[buffer.startIndex..<nlIndex]
                        buffer.removeSubrange(buffer.startIndex...nlIndex)
                        if let line = String(data: lineData, encoding: .utf8) {
                            processLine(line)
                        }
                        if validCount >= maxValidHits || Task.isCancelled {
                            break
                        }
                    }

                    let now = ContinuousClock.now
                    if !pendingBatch.isEmpty && (pendingBatch.count >= 12 || now - lastPublish >= .milliseconds(180)) {
                        let batch = pendingBatch
                        pendingBatch = []
                        lastPublish = now
                        await onBatch(batch)
                    }
                }

                if !Task.isCancelled && !buffer.isEmpty && validCount < maxValidHits {
                    if let line = String(data: buffer, encoding: .utf8) {
                        processLine(line.trimmingCharacters(in: .newlines))
                    }
                }
                if !Task.isCancelled && !pendingBatch.isEmpty {
                    await onBatch(pendingBatch)
                }
            }.value
        } onCancel: {
            procBox.cancel()
        }
    }
}
