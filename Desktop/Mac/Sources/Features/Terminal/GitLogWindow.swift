import AppKit
import SwiftUI

// MARK: - Repository Descriptor

struct GitLogRepository: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let path: String
}

// MARK: - Exact Winc Commit Graph Algorithm (`winc-core/src/graph.rs`)

struct GitGraphSegment: Equatable, Sendable {
    let from: Int
    let to: Int
    let color: Int
    let line: Int
}

struct GitGraphRow: Equatable, Sendable {
    let lane: Int
    let color: Int
    let line: Int
    let isMerge: Bool
    let width: Int
    let up: [GitGraphSegment]
    let down: [GitGraphSegment]
}

/// Incremental commit graph lane router ported directly from Winc's `winc-core/src/graph.rs`.
final class GitLogGraphBuilder {
    static let maxColors = 8
    static let maxLanes = 10

    private struct LaneSlot {
        let oid: String
        let color: Int
        let line: Int
    }

    private var lanes: [LaneSlot?] = []
    private var nextColor: Int = 0
    private var nextLine: Int = 0

    func reset() {
        lanes.removeAll()
        nextColor = 0
        nextLine = 0
    }

    func push(oid: String, parents: [String]) -> GitGraphRow {
        let upCount = lanes.count
        var up: [GitGraphSegment] = []
        up.reserveCapacity(upCount)

        // Find every active lane expecting this commit.
        var matchingIndices: [Int] = []
        for idx in 0..<lanes.count {
            if let slot = lanes[idx], slot.oid == oid {
                matchingIndices.append(idx)
            }
        }

        let lane: Int
        let color: Int
        let line: Int
        if let first = matchingIndices.first, let slot = lanes[first] {
            lane = first
            color = slot.color
            line = slot.line
        } else {
            // New branch tip: reuse first empty slot or append a new lane.
            let allocated = allocateSlot()
            lane = allocated
            color = takeColor()
            line = takeLine()
        }

        // Emit incoming (`up`) segments for every active lane.
        for idx in 0..<lanes.count {
            guard let slot = lanes[idx] else { continue }
            if slot.oid == oid {
                up.append(GitGraphSegment(from: idx, to: lane, color: slot.color, line: slot.line))
            } else {
                up.append(GitGraphSegment(from: idx, to: idx, color: slot.color, line: slot.line))
            }
        }

        // Collapse duplicate lanes that converged into `oid`.
        for idx in matchingIndices {
            lanes[idx] = nil
        }

        // Reserve outgoing (`down`) segments and update lanes for parents.
        var down: [GitGraphSegment] = []
        var keptPassThrough: Set<Int> = []
        for idx in 0..<lanes.count {
            if lanes[idx] != nil {
                keptPassThrough.insert(idx)
            }
        }

        if let firstParent = parents.first {
            // Check if another lane is already waiting for the first parent.
            if let existingIdx = lanes.firstIndex(where: { $0?.oid == firstParent }) {
                down.append(GitGraphSegment(from: lane, to: existingIdx, color: color, line: line))
            } else {
                ensureCapacity(for: lane)
                lanes[lane] = LaneSlot(oid: firstParent, color: color, line: line)
                down.append(GitGraphSegment(from: lane, to: lane, color: color, line: line))
            }

            // Route secondary (merged) parents.
            if parents.count > 1 {
                for parent in parents.dropFirst() {
                    if let existingIdx = lanes.firstIndex(where: { $0?.oid == parent }),
                       let existingSlot = lanes[existingIdx] {
                        down.append(GitGraphSegment(
                            from: lane,
                            to: existingIdx,
                            color: existingSlot.color,
                            line: existingSlot.line
                        ))
                    } else {
                        let targetLane = allocateSlot()
                        let pColor = takeColor()
                        let pLine = takeLine()
                        ensureCapacity(for: targetLane)
                        lanes[targetLane] = LaneSlot(oid: parent, color: pColor, line: pLine)
                        down.append(GitGraphSegment(from: lane, to: targetLane, color: pColor, line: pLine))
                    }
                }
            }
        }

        // Emit pass-through segments for all untouched lanes.
        for idx in keptPassThrough.sorted() {
            if let slot = lanes[idx] {
                down.append(GitGraphSegment(from: idx, to: idx, color: slot.color, line: slot.line))
            }
        }

        // Trim trailing empty lanes.
        while lanes.last == nil && !lanes.isEmpty {
            lanes.removeLast()
        }

        let maxSegLane = (up + down).reduce(lane) { acc, seg in
            max(acc, max(seg.from, seg.to))
        }
        let width = min(max(maxSegLane + 1, 1), Self.maxLanes)

        return GitGraphRow(
            lane: lane,
            color: color,
            line: line,
            isMerge: parents.count > 1,
            width: width,
            up: up,
            down: down
        )
    }

    private func allocateSlot() -> Int {
        if let empty = lanes.firstIndex(where: { $0 == nil }) {
            return empty
        }
        if lanes.count < Self.maxLanes {
            lanes.append(nil)
            return lanes.count - 1
        }
        return Self.maxLanes - 1
    }

    private func ensureCapacity(for index: Int) {
        while lanes.count <= index {
            lanes.append(nil)
        }
    }

    private func takeColor() -> Int {
        let c = nextColor % Self.maxColors
        nextColor += 1
        return c
    }

    private func takeLine() -> Int {
        let l = nextLine
        nextLine += 1
        return l
    }
}

// MARK: - Git Log Data Models

enum GitRefKind: Equatable, Sendable {
    case local
    case remote
    case tag
}

struct GitBranchRef: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let fullRef: String
    let kind: GitRefKind
    let oid: String
    let isHead: Bool
    let upstream: String?
}

struct GitRefBadge: Identifiable, Equatable, Sendable {
    enum Style: Equatable, Sendable {
        case head
        case local
        case remote
        case tag
    }

    let id: String
    let label: String
    let remoteSuffix: String?
    let style: Style
}

struct GitLogCommit: Identifiable, Equatable, Sendable {
    let oid: String
    let shortOid: String
    let parents: [String]
    let authorName: String
    let authorEmail: String
    let timestamp: Date
    let subject: String
    let isHead: Bool
    let badges: [GitRefBadge]
    let graph: GitGraphRow

    var id: String { oid }
}

struct GitCommitChangedFile: Identifiable, Equatable, Sendable {
    let id: String
    let path: String
    let oldPath: String?
    let status: DiffReviewFileStatus
    let additions: Int
    let deletions: Int
    let isBinary: Bool

    var fileName: String {
        (path as NSString).lastPathComponent
    }

    var parentDir: String? {
        let dir = (path as NSString).deletingLastPathComponent
        return dir.isEmpty || dir == "." ? nil : dir
    }
}

struct GitCommitDetails: Equatable, Sendable {
    let oid: String
    let shortOid: String
    let subject: String
    let body: String
    let parents: [String]
    let authorName: String
    let authorEmail: String
    let timestamp: Date
    let containingBranches: [String]
    let files: [GitCommitChangedFile]

    var totalAdditions: Int { files.reduce(0) { $0 + $1.additions } }
    var totalDeletions: Int { files.reduce(0) { $0 + $1.deletions } }
}

struct GitCompareResult: Equatable, Sendable {
    let fromCommit: GitLogCommit
    let toCommit: GitLogCommit
    let files: [GitCommitChangedFile]

    var totalAdditions: Int { files.reduce(0) { $0 + $1.additions } }
    var totalDeletions: Int { files.reduce(0) { $0 + $1.deletions } }
}

enum GitLogDateFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case last24Hours
    case last7Days
    case last30Days
    case last90Days
    case lastYear

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return String(localized: "All")
        case .last24Hours: return String(localized: "Last 24 hours")
        case .last7Days: return String(localized: "Last 7 days")
        case .last30Days: return String(localized: "Last 30 days")
        case .last90Days: return String(localized: "Last 90 days")
        case .lastYear: return String(localized: "Last year")
        }
    }

    var gitSinceArgument: String? {
        switch self {
        case .all: return nil
        case .last24Hours: return "24 hours ago"
        case .last7Days: return "7 days ago"
        case .last30Days: return "30 days ago"
        case .last90Days: return "90 days ago"
        case .lastYear: return "1 year ago"
        }
    }
}

struct GitLogFilter: Equatable, Sendable {
    var branch: String? = nil
    var query: String = ""
    var author: String? = nil
    var date: GitLogDateFilter = .all
    var path: String = ""

    var isActive: Bool {
        branch != nil
            || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || author != nil
            || date != .all
            || !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

// MARK: - Branch Folder Tree Builder (Groups branches by `/`)

enum GitBranchTreeNode: Identifiable {
    case folder(id: String, name: String, fullPath: String, depth: Int, children: [GitBranchTreeNode])
    case branch(id: String, displayName: String, depth: Int, ref: GitBranchRef)

    var id: String {
        switch self {
        case .folder(let id, _, _, _, _): return "bf::\(id)"
        case .branch(let id, _, _, _): return "br::\(id)"
        }
    }
}

enum GitBranchTreeBuilder {
    private final class FolderNode {
        let name: String
        let fullPath: String
        var folders: [String: FolderNode] = [:]
        var branches: [(displayName: String, ref: GitBranchRef)] = []

        init(name: String, fullPath: String) {
            self.name = name
            self.fullPath = fullPath
        }
    }

    static func build(refs: [GitBranchRef], groupPrefix: String) -> [GitBranchTreeNode] {
        let root = FolderNode(name: "", fullPath: groupPrefix)
        for ref in refs {
            let parts = ref.name.split(separator: "/").map(String.init)
            if parts.count <= 1 {
                root.branches.append((ref.name, ref))
                continue
            }
            var node = root
            var accum = groupPrefix
            for part in parts.dropLast() {
                accum += "/\(part)"
                if let existing = node.folders[part] {
                    node = existing
                } else {
                    let next = FolderNode(name: part, fullPath: accum)
                    node.folders[part] = next
                    node = next
                }
            }
            node.branches.append((parts.last ?? ref.name, ref))
        }

        func convert(_ node: FolderNode, depth: Int) -> [GitBranchTreeNode] {
            var items: [GitBranchTreeNode] = []

            // Keep HEAD branch at the very top of root level, matching Winc.
            let sortedBranches = node.branches.sorted { lhs, rhs in
                if lhs.ref.isHead != rhs.ref.isHead {
                    return lhs.ref.isHead
                }
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
            for item in sortedBranches {
                items.append(.branch(
                    id: item.ref.id,
                    displayName: item.displayName,
                    depth: depth,
                    ref: item.ref
                ))
            }

            let sortedFolders = node.folders.values.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            for folder in sortedFolders {
                items.append(.folder(
                    id: folder.fullPath,
                    name: folder.name,
                    fullPath: folder.fullPath,
                    depth: depth,
                    children: convert(folder, depth: depth + 1)
                ))
            }
            return items
        }

        return convert(root, depth: 0)
    }
}

// MARK: - Git Log Service

enum GitLogService {
    static let batchSize = 500
    static let emptyTreeHash = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

    struct GitRunResult: Sendable {
        let status: Int32
        let stdout: Data
        let stderr: Data

        var stdoutString: String {
            String(decoding: stdout, as: UTF8.self)
        }

        var stderrString: String {
            String(decoding: stderr, as: UTF8.self)
        }
    }

    static func runGit(
        repoRoot: String,
        arguments: [String],
        maxStdoutBytes: Int? = nil
    ) -> GitRunResult {
        if let remote = RemoteGitExecutionContext.activeEndpoint(forCwd: repoRoot) {
            let res = RemoteGitExecutionContext.runGit(
                arguments: arguments,
                cwd: repoRoot,
                endpoint: remote,
                maxStdoutBytes: maxStdoutBytes,
                timeout: 30
            )
            return GitRunResult(status: res.status, stdout: res.stdout, stderr: res.stderr)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", repoRoot] + arguments
        var env = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"] {
            env.removeValue(forKey: key)
        }
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        process.environment = env
        process.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            return GitRunResult(status: -1, stdout: Data(), stderr: Data(error.localizedDescription.utf8))
        }

        var outData = Data()
        var errData = Data()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let handle = outPipe.fileHandleForReading
            if let limit = maxStdoutBytes {
                var exceeded = false
                while true {
                    let chunk = handle.readData(ofLength: 65_536)
                    if chunk.isEmpty { break }
                    if outData.count + chunk.count > limit {
                        exceeded = true
                        process.terminate()
                        break
                    }
                    outData.append(chunk)
                }
                if exceeded {
                    outData.removeAll()
                }
            } else {
                outData = handle.readDataToEndOfFile()
            }
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.wait()
        process.waitUntilExit()
        return GitRunResult(status: process.terminationStatus, stdout: outData, stderr: errData)
    }

    struct BlobFetchResult: Sendable {
        let data: Data?
        let missing: Bool
        let tooLarge: Bool
        let byteSize: Int64?
    }

    /// Reads raw bytes for `<revision>:<path>` via `git show` with a safety byte cap.
    static func gitShowBlob(
        repoRoot: String,
        revision: String,
        path: String,
        maxBytes: Int
    ) -> (data: Data?, missing: Bool, tooLarge: Bool) {
        let detailed = gitShowBlobDetailed(
            repoRoot: repoRoot,
            revision: revision,
            path: path,
            maxBytes: maxBytes
        )
        return (detailed.data, detailed.missing, detailed.tooLarge)
    }

    /// Reads raw bytes for `<revision>:<path>` and also reports the blob's exact byte
    /// size when `tooLarge` is triggered so the UI can present a clear large-file notice.
    static func gitShowBlobDetailed(
        repoRoot: String,
        revision: String,
        path: String,
        maxBytes: Int
    ) -> BlobFetchResult {
        let sizeRes = runGit(repoRoot: repoRoot, arguments: ["cat-file", "-s", "\(revision):\(path)"])
        guard sizeRes.status == 0 else {
            return BlobFetchResult(data: nil, missing: true, tooLarge: false, byteSize: nil)
        }
        let sizeStr = sizeRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedSize = Int64(sizeStr)
        if let byteSize = parsedSize, byteSize > Int64(maxBytes) {
            return BlobFetchResult(data: nil, missing: false, tooLarge: true, byteSize: byteSize)
        }
        let showRes = runGit(
            repoRoot: repoRoot,
            arguments: ["show", "\(revision):\(path)"],
            maxStdoutBytes: maxBytes + 1
        )
        guard showRes.status == 0 else {
            return BlobFetchResult(data: nil, missing: true, tooLarge: false, byteSize: parsedSize)
        }
        return BlobFetchResult(data: showRes.stdout, missing: false, tooLarge: false, byteSize: parsedSize)
    }

    /// Fetches base and head blobs concurrently so switching files in a commit
    /// incurs one round-trip of git latency instead of two sequential fetches.
    static func gitShowBlobPair(
        repoRoot: String,
        baseRef: String?,
        oldPath: String?,
        headRef: String?,
        newPath: String,
        maxBytes: Int
    ) -> (old: BlobFetchResult, new: BlobFetchResult) {
        let activeRemote = RemoteGitExecutionContext.endpoint
        var oldResult = BlobFetchResult(data: nil, missing: true, tooLarge: false, byteSize: nil)
        var newResult = BlobFetchResult(data: nil, missing: true, tooLarge: false, byteSize: nil)

        let group = DispatchGroup()
        if let baseRef, let oldPath {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                oldResult = RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                    gitShowBlobDetailed(
                        repoRoot: repoRoot,
                        revision: baseRef,
                        path: oldPath,
                        maxBytes: maxBytes
                    )
                }
                group.leave()
            }
        }
        if let headRef {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                newResult = RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                    gitShowBlobDetailed(
                        repoRoot: repoRoot,
                        revision: headRef,
                        path: newPath,
                        maxBytes: maxBytes
                    )
                }
                group.leave()
            }
        }
        group.wait()
        return (oldResult, newResult)
    }

    struct RefsSnapshot: Sendable {
        let headOid: String?
        let headBranch: String?
        let locals: [GitBranchRef]
        let remotes: [GitBranchRef]
        let tags: [GitBranchRef]
    }

    static func loadRefs(repoRoot: String) -> RefsSnapshot {
        let headRes = runGit(repoRoot: repoRoot, arguments: ["rev-parse", "--verify", "HEAD"])
        let headOid = headRes.status == 0
            ? headRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil

        // Note: `git for-each-ref --format` uses `%1f` (2-digit hex), NOT `%x1f` (which is git-log syntax).
        let format = "%(refname)%1f%(refname:short)%1f%(objectname)%1f%(*objectname)%1f%(HEAD)%1f%(upstream:short)"
        let combinedRes = runGit(
            repoRoot: repoRoot,
            arguments: [
                "for-each-ref",
                "--sort=-committerdate",
                "--format=\(format)",
                "refs/heads",
                "refs/remotes",
                "refs/tags"
            ]
        )

        var rawOutput = combinedRes.status == 0 ? combinedRes.stdoutString : ""
        if combinedRes.status != 0 || rawOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Fall back to querying each ref namespace independently without `--sort=-committerdate`
            // so a single broken tag/ref never hides all repository branches.
            var chunks: [String] = []
            for namespace in ["refs/heads", "refs/remotes", "refs/tags"] {
                let res = runGit(
                    repoRoot: repoRoot,
                    arguments: ["for-each-ref", "--format=\(format)", namespace]
                )
                if res.status == 0, !res.stdoutString.isEmpty {
                    chunks.append(res.stdoutString)
                }
            }
            rawOutput = chunks.joined(separator: "\n")
        }

        var locals: [GitBranchRef] = []
        var remotes: [GitBranchRef] = []
        var tags: [GitBranchRef] = []
        var headBranch: String?

        for line in rawOutput.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = line.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 6 else { continue }
            let fullRef = fields[0]
            let shortName = fields[1]
            let objOid = fields[2]
            let peeledOid = fields[3]
            let oid = peeledOid.isEmpty ? objOid : peeledOid
            let isHead = fields[4].trimmingCharacters(in: .whitespaces) == "*"
            let upstream = fields[5].isEmpty ? nil : fields[5]

            // Skip symbolic remote HEAD pointers such as `refs/remotes/origin/HEAD`
            // (whose `%(refname:short)` is often bare `origin`).
            if fullRef.hasPrefix("refs/remotes/") && (fullRef.hasSuffix("/HEAD") || !shortName.contains("/")) {
                continue
            }

            if fullRef.hasPrefix("refs/heads/") {
                if isHead { headBranch = shortName }
                locals.append(GitBranchRef(
                    id: fullRef,
                    name: shortName,
                    fullRef: fullRef,
                    kind: .local,
                    oid: oid,
                    isHead: isHead,
                    upstream: upstream
                ))
            } else if fullRef.hasPrefix("refs/remotes/") {
                remotes.append(GitBranchRef(
                    id: fullRef,
                    name: shortName,
                    fullRef: fullRef,
                    kind: .remote,
                    oid: oid,
                    isHead: false,
                    upstream: nil
                ))
            } else if fullRef.hasPrefix("refs/tags/") {
                tags.append(GitBranchRef(
                    id: fullRef,
                    name: shortName,
                    fullRef: fullRef,
                    kind: .tag,
                    oid: oid,
                    isHead: false,
                    upstream: nil
                ))
            }
        }

        return RefsSnapshot(
            headOid: headOid,
            headBranch: headBranch,
            locals: locals,
            remotes: remotes,
            tags: tags
        )
    }

    static func loadAuthors(repoRoot: String) -> [String] {
        let res = runGit(repoRoot: repoRoot, arguments: ["shortlog", "-sn", "--all", "--no-merges"])
        guard res.status == 0 else { return [] }
        var seen = Set<String>()
        var authors: [String] = []
        for line in res.stdoutString.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let tabIdx = trimmed.firstIndex(of: "\t") else { continue }
            let name = String(trimmed[trimmed.index(after: tabIdx)...]).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty && seen.insert(name).inserted {
                authors.append(name)
            }
        }
        return authors
    }

    struct RawCommit: Sendable {
        let oid: String
        let parents: [String]
        let authorName: String
        let authorEmail: String
        let timestamp: Date
        let subject: String
    }

    static func loadCommitsBatch(
        repoRoot: String,
        filter: GitLogFilter,
        skip: Int,
        limit: Int = batchSize
    ) -> (commits: [RawCommit], hasMore: Bool) {
        let trimmedQuery = filter.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPath = filter.path.trimmingCharacters(in: .whitespacesAndNewlines)

        // Check if query looks like a git hash prefix (4..40 hex chars).
        let isHexQuery = trimmedQuery.count >= 4
            && trimmedQuery.count <= 40
            && trimmedQuery.allSatisfy { $0.isHexDigit }

        if isHexQuery && skip == 0 {
            let revRes = runGit(repoRoot: repoRoot, arguments: ["rev-parse", "--verify", "\(trimmedQuery)^{commit}"])
            if revRes.status == 0 {
                let exactOid = revRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                let singleArgs = [
                    "log",
                    "-n", "1",
                    "--format=%H\u{1f}%P\u{1f}%an\u{1f}%ae\u{1f}%at\u{1f}%s\u{1e}",
                    exactOid
                ]
                let res = runGit(repoRoot: repoRoot, arguments: singleArgs)
                if res.status == 0 {
                    let parsed = parseRawCommits(res.stdoutString)
                    if !parsed.isEmpty {
                        return (parsed, false)
                    }
                }
            }
        }

        var args = [
            "log",
            "--date-order",
            "--skip=\(skip)",
            "-n", "\(limit + 1)",
            "--format=%H\u{1f}%P\u{1f}%an\u{1f}%ae\u{1f}%at\u{1f}%s\u{1e}"
        ]

        if let branch = filter.branch, !branch.isEmpty {
            args.append(branch)
        } else {
            args.append("--all")
        }

        if !trimmedQuery.isEmpty {
            args.append("--regexp-ignore-case")
            args.append("--fixed-strings")
            args.append("--grep=\(trimmedQuery)")
        }

        if let author = filter.author, !author.isEmpty {
            args.append("--author=\(author)")
        }

        if let since = filter.date.gitSinceArgument {
            args.append("--since=\(since)")
        }

        if !trimmedPath.isEmpty {
            args.append("--")
            args.append(trimmedPath)
        }

        let res = runGit(repoRoot: repoRoot, arguments: args)
        guard res.status == 0 else { return ([], false) }
        var parsed = parseRawCommits(res.stdoutString)
        let hasMore = parsed.count > limit
        if hasMore {
            parsed.removeLast(parsed.count - limit)
        }
        return (parsed, hasMore)
    }

    private static func parseRawCommits(_ raw: String) -> [RawCommit] {
        var result: [RawCommit] = []
        for record in raw.split(separator: "\u{1e}", omittingEmptySubsequences: true) {
            let trimmedRecord = record.trimmingCharacters(in: .newlines)
            guard !trimmedRecord.isEmpty else { continue }
            let fields = trimmedRecord.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 6 else { continue }
            let oid = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard oid.count >= 7 else { continue }
            let parents = fields[1].split(separator: " ").map(String.init)
            let authorName = fields[2]
            let authorEmail = fields[3]
            let ts = TimeInterval(fields[4]) ?? 0
            let subject = fields[5]
            result.append(RawCommit(
                oid: oid,
                parents: parents,
                authorName: authorName,
                authorEmail: authorEmail,
                timestamp: Date(timeIntervalSince1970: ts),
                subject: subject
            ))
        }
        return result
    }

    /// Builds Winc-style ref badges per commit OID (merging synced local + remote into `main · origin`).
    static func buildBadgesByOid(refs: RefsSnapshot) -> [String: [GitRefBadge]] {
        var localsByOid: [String: [GitBranchRef]] = [:]
        var remotesByOid: [String: [GitBranchRef]] = [:]
        var tagsByOid: [String: [GitBranchRef]] = [:]

        for local in refs.locals { localsByOid[local.oid, default: []].append(local) }
        for remote in refs.remotes { remotesByOid[remote.oid, default: []].append(remote) }
        for tag in refs.tags { tagsByOid[tag.oid, default: []].append(tag) }

        let allOids = Set(localsByOid.keys).union(remotesByOid.keys).union(tagsByOid.keys)
        var result: [String: [GitRefBadge]] = [:]

        for oid in allOids {
            var badges: [GitRefBadge] = []
            let locals = (localsByOid[oid] ?? []).sorted { lhs, rhs in
                if lhs.isHead != rhs.isHead { return lhs.isHead }
                return lhs.name < rhs.name
            }
            let remotes = remotesByOid[oid] ?? []
            var consumedRemotes: Set<String> = []

            for local in locals {
                var syncedRemoteName: String?
                if let upstream = local.upstream,
                   remotes.contains(where: { $0.name == upstream }) {
                    consumedRemotes.insert(upstream)
                    syncedRemoteName = upstream.split(separator: "/").first.map(String.init) ?? upstream
                } else if let matchingRemote = remotes.first(where: {
                    $0.name.hasSuffix("/\(local.name)") && !consumedRemotes.contains($0.name)
                }) {
                    consumedRemotes.insert(matchingRemote.name)
                    syncedRemoteName = matchingRemote.name.split(separator: "/").first.map(String.init) ?? matchingRemote.name
                }

                badges.append(GitRefBadge(
                    id: local.id,
                    label: local.name,
                    remoteSuffix: syncedRemoteName,
                    style: local.isHead ? .head : .local
                ))
            }

            for remote in remotes where !consumedRemotes.contains(remote.name) {
                badges.append(GitRefBadge(
                    id: remote.id,
                    label: remote.name,
                    remoteSuffix: nil,
                    style: .remote
                ))
            }

            for tag in (tagsByOid[oid] ?? []) {
                badges.append(GitRefBadge(
                    id: tag.id,
                    label: tag.name,
                    remoteSuffix: nil,
                    style: .tag
                ))
            }

            if !badges.isEmpty {
                result[oid] = badges
            }
        }
        return result
    }

    static func loadCommitDetails(repoRoot: String, commit: GitLogCommit) -> GitCommitDetails {
        let activeRemote = RemoteGitExecutionContext.endpoint
        let baseRef = commit.parents.first ?? emptyTreeHash
        var msgRes = GitRunResult(status: -1, stdout: Data(), stderr: Data())
        var branchRes = GitRunResult(status: -1, stdout: Data(), stderr: Data())
        var files: [GitCommitChangedFile] = []

        // Run commit metadata, local branch containment, and single-pass changed-file
        // diff concurrently. Restrict `--contains` to local branches so giant monorepos
        // with thousands of remote refs never stall opening commit details.
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            msgRes = RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                runGit(repoRoot: repoRoot, arguments: ["show", "-s", "--format=%s%n%x1f%b", commit.oid])
            }
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            branchRes = RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                runGit(
                    repoRoot: repoRoot,
                    arguments: ["branch", "--contains", commit.oid, "--format=%(refname:short)"]
                )
            }
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            files = RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                loadChangedFiles(repoRoot: repoRoot, baseRef: baseRef, headRef: commit.oid)
            }
            group.leave()
        }
        group.wait()

        var subject = commit.subject
        var body = ""
        if msgRes.status == 0 {
            let parts = msgRes.stdoutString.components(separatedBy: "\u{1f}")
            if let s = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                subject = s
            }
            if parts.count > 1 {
                body = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        var branches: [String] = []
        if branchRes.status == 0 {
            for line in branchRes.stdoutString.split(separator: "\n", omittingEmptySubsequences: true) {
                let name = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty && !name.hasSuffix("/HEAD") && !name.hasPrefix("(") {
                    branches.append(name)
                }
            }
        }

        return GitCommitDetails(
            oid: commit.oid,
            shortOid: commit.shortOid,
            subject: subject,
            body: body,
            parents: commit.parents,
            authorName: commit.authorName,
            authorEmail: commit.authorEmail,
            timestamp: commit.timestamp,
            containingBranches: branches,
            files: files
        )
    }

    /// Resolves a commit's first parent and changed files (status + numstat) in parallel
    /// using a single `git diff-tree --raw --numstat` pass.
    static func loadCommitChangedFiles(
        repoRoot: String,
        commitOid: String,
        idPrefix: String
    ) -> (baseRef: String?, files: [GitCommitChangedFile]) {
        let activeRemote = RemoteGitExecutionContext.endpoint
        var parentRes = GitRunResult(status: -1, stdout: Data(), stderr: Data())
        var treeRes = GitRunResult(status: -1, stdout: Data(), stderr: Data())

        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            parentRes = RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                runGit(repoRoot: repoRoot, arguments: ["show", "-s", "--format=%P", commitOid])
            }
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            treeRes = RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                runGit(
                    repoRoot: repoRoot,
                    arguments: [
                        "diff-tree", "--no-commit-id", "--raw", "--numstat",
                        "-r", "-m", "--first-parent", "--root", "-M", "-z", commitOid,
                    ]
                )
            }
            group.leave()
        }
        group.wait()

        let firstParent: String? = {
            guard parentRes.status == 0 else { return nil }
            let raw = parentRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return nil }
            return raw.split(whereSeparator: \.isWhitespace).first.map(String.init)
        }()

        guard treeRes.status == 0 else {
            return (firstParent, [])
        }
        let files = parseRawAndNumstatZ(treeRes.stdoutString, idPrefix: idPrefix)
        return (firstParent, files)
    }

    static func loadChangedFiles(
        repoRoot: String,
        baseRef: String,
        headRef: String
    ) -> [GitCommitChangedFile] {
        let res = runGit(
            repoRoot: repoRoot,
            arguments: ["diff", "--raw", "--numstat", "-M", "-z", baseRef, headRef]
        )
        guard res.status == 0 else { return [] }
        return parseRawAndNumstatZ(res.stdoutString, idPrefix: "\(baseRef)::\(headRef)")
    }

    /// Parses combined NUL-delimited `--raw --numstat -z` output from `git diff`
    /// or `git diff-tree` in a single pass.
    static func parseRawAndNumstatZ(
        _ output: String,
        idPrefix: String
    ) -> [GitCommitChangedFile] {
        let tokens = output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)

        struct RawFileEntry {
            let status: DiffReviewFileStatus
            let oldPath: String?
            let newPath: String
        }

        var rawEntries: [RawFileEntry] = []
        var statsByPath: [String: (additions: Int, deletions: Int, isBinary: Bool)] = [:]

        var idx = 0
        while idx < tokens.count {
            let token = tokens[idx]
            if token.isEmpty {
                idx += 1
                continue
            }

            // `--raw -z` header: `:<oldmode> <newmode> <oldoid> <newoid> <status>`
            if token.hasPrefix(":") {
                let statusToken = token.split(separator: " ").last.map(String.init) ?? ""
                let firstChar = statusToken.first
                if (firstChar == "R" || firstChar == "C"), idx + 2 < tokens.count {
                    let oldPath = tokens[idx + 1]
                    let newPath = tokens[idx + 2]
                    rawEntries.append(RawFileEntry(
                        status: firstChar == "R" ? .renamed : .copied,
                        oldPath: oldPath,
                        newPath: newPath
                    ))
                    idx += 3
                } else if idx + 1 < tokens.count {
                    let path = tokens[idx + 1]
                    let fileStatus: DiffReviewFileStatus = switch firstChar {
                    case "A": .added
                    case "D": .deleted
                    case "M": .modified
                    case "U": .conflict
                    default: .changed
                    }
                    rawEntries.append(RawFileEntry(
                        status: fileStatus,
                        oldPath: fileStatus == .added ? nil : path,
                        newPath: path
                    ))
                    idx += 2
                } else {
                    idx += 1
                }
                continue
            }

            // `--numstat -z` entry: `<add>\t<del>\t<path>` or `<add>\t<del>\t\0<old>\0<new>`
            let cols = token.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if cols.count >= 3 {
                let isBinary = cols[0] == "-" || cols[1] == "-"
                let add = Int(cols[0]) ?? 0
                let del = Int(cols[1]) ?? 0
                let pathPart = cols[2]
                if pathPart.isEmpty && idx + 2 < tokens.count {
                    let newPath = tokens[idx + 2]
                    statsByPath[newPath] = (add, del, isBinary)
                    idx += 3
                } else {
                    statsByPath[pathPart] = (add, del, isBinary)
                    idx += 1
                }
            } else {
                idx += 1
            }
        }

        return rawEntries.map { raw in
            let st = statsByPath[raw.newPath] ?? (0, 0, false)
            return GitCommitChangedFile(
                id: "\(idPrefix)::\(raw.newPath)",
                path: raw.newPath,
                oldPath: raw.oldPath,
                status: raw.status,
                additions: st.additions,
                deletions: st.deletions,
                isBinary: st.isBinary
            )
        }
    }
}

// MARK: - Git Log ViewModel

@MainActor
final class GitLogViewModel: ObservableObject {
    @Published private(set) var repositories: [GitLogRepository] = []
    @Published var activeRepository: GitLogRepository?

    @Published var filter = GitLogFilter()
    @Published private(set) var locals: [GitBranchRef] = []
    @Published private(set) var remotes: [GitBranchRef] = []
    @Published private(set) var tags: [GitBranchRef] = []
    @Published private(set) var authors: [String] = []
    @Published private(set) var headOid: String?
    @Published private(set) var headBranch: String?

    @Published private(set) var commits: [GitLogCommit] = []
    @Published private(set) var hasMoreCommits = false
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMore = false

    @Published var selectedOid: String?
    @Published private(set) var selectedDetails: GitCommitDetails?
    @Published private(set) var isLoadingDetails = false

    @Published private(set) var compareResult: GitCompareResult?
    @Published private(set) var isLoadingCompare = false

    @Published var selectedFileID: String?
    @Published var isSidebarVisible = true
    @Published var isFileTreeMode = false
    @Published var isFileListFocused = false
    @Published var toastMessage: String?
    @Published var toastIsError = false

    private let graphBuilder = GitLogGraphBuilder()
    private var badgesByOid: [String: [GitRefBadge]] = [:]
    private var detailsCache: [String: GitCommitDetails] = [:]
    private var detailsCacheOrder: [String] = []
    private let maxDetailsCache = 64

    private var loadTask: Task<Void, Never>?
    private var refsTask: Task<Void, Never>?
    private var authorsTask: Task<Void, Never>?
    private var loadMoreTask: Task<Void, Never>?
    private var detailsTask: Task<Void, Never>?
    private var compareTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var searchDebounceTask: Task<Void, Never>?
    private var generation = UUID()
    private var metadataGeneration = UUID()

    var selectedCommit: GitLogCommit? {
        guard let selectedOid else { return nil }
        return commits.first { $0.oid == selectedOid }
    }

    var selectedGraphLine: Int? {
        selectedCommit?.graph.line
    }

    var activeFileList: [GitCommitChangedFile] {
        if let compareResult { return compareResult.files }
        return selectedDetails?.files ?? []
    }

    func configure(activeRepo: GitLogRepository, allRepos: [GitLogRepository]) {
        let deduped = allRepos.isEmpty ? [activeRepo] : allRepos
        let repoChanged = activeRepository?.path != activeRepo.path
        self.repositories = deduped
        self.activeRepository = activeRepo
        if repoChanged || commits.isEmpty {
            self.filter = GitLogFilter()
            self.compareResult = nil
            self.detailsCache.removeAll()
            self.detailsCacheOrder.removeAll()
            if repoChanged {
                clearMetadata()
            }
            reloadAll()
        } else {
            refresh()
        }
    }

    func switchRepository(_ repo: GitLogRepository) {
        guard repo.path != activeRepository?.path else { return }
        activeRepository = repo
        filter = GitLogFilter()
        compareResult = nil
        selectedOid = nil
        selectedDetails = nil
        selectedFileID = nil
        detailsCache.removeAll()
        detailsCacheOrder.removeAll()
        clearMetadata()
        reloadAll()
    }

    func releaseCaches() {
        refsTask?.cancel()
        authorsTask?.cancel()
        loadTask?.cancel()
        loadMoreTask?.cancel()
        detailsTask?.cancel()
        compareTask?.cancel()
        searchDebounceTask?.cancel()
        commits = []
        selectedDetails = nil
        compareResult = nil
        detailsCache.removeAll()
        detailsCacheOrder.removeAll()
        isLoading = false
        isLoadingMore = false
        isLoadingDetails = false
        isLoadingCompare = false
    }

    private func clearMetadata() {
        headOid = nil
        headBranch = nil
        locals = []
        remotes = []
        tags = []
        authors = []
        badgesByOid = [:]
    }

    func reloadAll() {
        guard let repoRoot = activeRepository?.path else { return }
        refsTask?.cancel()
        authorsTask?.cancel()
        loadTask?.cancel()
        loadMoreTask?.cancel()
        detailsTask?.cancel()
        compareTask?.cancel()
        searchDebounceTask?.cancel()

        metadataGeneration = UUID()
        let currentMetaGen = metadataGeneration
        generation = UUID()
        let currentGen = generation
        isLoading = true

        // Load refs independently of commits & authors so filter/search updates
        // (`reloadCommitsOnly`) can never cancel branch discovery, and slow
        // `git shortlog` on large repos never delays branches.
        refsTask = Task { [weak self] in
            let (refs, badges) = await Task.detached(priority: .userInitiated) {
                let refs = GitLogService.loadRefs(repoRoot: repoRoot)
                let badges = GitLogService.buildBadgesByOid(refs: refs)
                return (refs, badges)
            }.value

            guard !Task.isCancelled, let self, self.metadataGeneration == currentMetaGen else { return }
            self.headOid = refs.headOid
            self.headBranch = refs.headBranch
            self.locals = refs.locals
            self.remotes = refs.remotes
            self.tags = refs.tags
            self.badgesByOid = badges
            self.reapplyRefDecorationsToLoadedCommits()
        }

        authorsTask = Task { [weak self] in
            let fetchedAuthors = await Task.detached(priority: .utility) {
                GitLogService.loadAuthors(repoRoot: repoRoot)
            }.value

            guard !Task.isCancelled, let self, self.metadataGeneration == currentMetaGen else { return }
            self.authors = fetchedAuthors
        }

        let activeFilter = filter
        loadTask = Task { [weak self] in
            let batch = await Task.detached(priority: .userInitiated) {
                GitLogService.loadCommitsBatch(
                    repoRoot: repoRoot,
                    filter: activeFilter,
                    skip: 0,
                    limit: GitLogService.batchSize
                )
            }.value

            guard !Task.isCancelled, let self, self.generation == currentGen else { return }
            self.graphBuilder.reset()
            let built = batch.commits.map { self.makeCommit(from: $0) }
            self.commits = built
            self.hasMoreCommits = batch.hasMore
            self.isLoading = false

            if let existing = self.selectedOid, built.contains(where: { $0.oid == existing }) {
                self.loadDetails(for: existing, forceRefresh: true)
            } else if let first = built.first {
                self.selectCommit(first.oid)
            } else {
                self.selectedOid = nil
                self.selectedDetails = nil
                self.selectedFileID = nil
            }
        }
    }

    private func reapplyRefDecorationsToLoadedCommits() {
        guard !commits.isEmpty else { return }
        commits = commits.map { commit in
            let nextIsHead = commit.oid == headOid
            let nextBadges = badgesByOid[commit.oid] ?? []
            if commit.isHead == nextIsHead && commit.badges == nextBadges {
                return commit
            }
            return GitLogCommit(
                oid: commit.oid,
                shortOid: commit.shortOid,
                parents: commit.parents,
                authorName: commit.authorName,
                authorEmail: commit.authorEmail,
                timestamp: commit.timestamp,
                subject: commit.subject,
                isHead: nextIsHead,
                badges: nextBadges,
                graph: commit.graph
            )
        }
    }

    func refresh() {
        detailsCache.removeAll()
        detailsCacheOrder.removeAll()
        reloadAll()
    }

    func applyFilterImmediately() {
        searchDebounceTask?.cancel()
        reloadCommitsOnly()
    }

    func scheduleSearchFilter() {
        searchDebounceTask?.cancel()
        searchDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            self?.reloadCommitsOnly()
        }
    }

    func clearFilters() {
        filter = GitLogFilter()
        applyFilterImmediately()
    }

    func setBranchFilter(_ branchName: String?) {
        if filter.branch == branchName {
            filter.branch = nil
        } else {
            filter.branch = branchName
        }
        applyFilterImmediately()
    }

    private func reloadCommitsOnly() {
        guard let repoRoot = activeRepository?.path else { return }
        loadTask?.cancel()
        loadMoreTask?.cancel()
        generation = UUID()
        let currentGen = generation
        let activeFilter = filter
        isLoading = true

        loadTask = Task { [weak self] in
            let batch = await Task.detached(priority: .userInitiated) {
                GitLogService.loadCommitsBatch(
                    repoRoot: repoRoot,
                    filter: activeFilter,
                    skip: 0,
                    limit: GitLogService.batchSize
                )
            }.value

            guard !Task.isCancelled, let self, self.generation == currentGen else { return }
            self.graphBuilder.reset()
            let built = batch.commits.map { self.makeCommit(from: $0) }
            self.commits = built
            self.hasMoreCommits = batch.hasMore
            self.isLoading = false

            if let existing = self.selectedOid, built.contains(where: { $0.oid == existing }) {
                self.loadDetails(for: existing)
            } else if let first = built.first {
                self.selectCommit(first.oid)
            } else {
                self.selectedOid = nil
                self.selectedDetails = nil
                self.selectedFileID = nil
            }
        }
    }

    func loadMoreCommitsIfNeeded(currentOid: String) {
        guard hasMoreCommits, !isLoadingMore, !isLoading else { return }
        guard let idx = commits.firstIndex(where: { $0.oid == currentOid }),
              idx >= max(commits.count - 30, 0) else { return }
        loadMoreCommits()
    }

    func loadMoreCommits() {
        guard hasMoreCommits, !isLoadingMore, let repoRoot = activeRepository?.path else { return }
        let currentGen = generation
        let activeFilter = filter
        let skip = commits.count
        isLoadingMore = true

        loadMoreTask = Task { [weak self] in
            let batch = await Task.detached(priority: .utility) {
                GitLogService.loadCommitsBatch(
                    repoRoot: repoRoot,
                    filter: activeFilter,
                    skip: skip,
                    limit: GitLogService.batchSize
                )
            }.value

            guard !Task.isCancelled, let self, self.generation == currentGen else { return }
            let appended = batch.commits.map { self.makeCommit(from: $0) }
            self.commits.append(contentsOf: appended)
            self.hasMoreCommits = batch.hasMore
            self.isLoadingMore = false
        }
    }

    private func makeCommit(from raw: GitLogService.RawCommit) -> GitLogCommit {
        let row = graphBuilder.push(oid: raw.oid, parents: raw.parents)
        return GitLogCommit(
            oid: raw.oid,
            shortOid: String(raw.oid.prefix(7)),
            parents: raw.parents,
            authorName: raw.authorName,
            authorEmail: raw.authorEmail,
            timestamp: raw.timestamp,
            subject: raw.subject,
            isHead: raw.oid == headOid,
            badges: badgesByOid[raw.oid] ?? [],
            graph: row
        )
    }

    func selectCommit(_ oid: String, clearCompare: Bool = true) {
        if clearCompare {
            compareTask?.cancel()
            compareResult = nil
            isLoadingCompare = false
        }
        selectedOid = oid
        loadDetails(for: oid)
    }

    func jumpToCommit(_ oid: String) {
        if commits.contains(where: { $0.oid == oid }) {
            selectCommit(oid)
        } else {
            // If parent commit isn't in current filtered list, clear filters and find it.
            filter = GitLogFilter()
            selectedOid = oid
            reloadCommitsOnly()
        }
    }

    func handleCommitClick(_ commit: GitLogCommit, isCommandPressed: Bool) {
        isFileListFocused = false
        if isCommandPressed, let anchor = selectedCommit, anchor.oid != commit.oid {
            compareCommits(from: commit, to: anchor)
            return
        }
        selectCommit(commit.oid)
    }

    func compareCommits(from olderOrFirst: GitLogCommit, to newerOrSecond: GitLogCommit) {
        guard let repoRoot = activeRepository?.path else { return }
        // Order chronologically (`from` older -> `to` newer) for intuitive diff direction.
        let (fromC, toC) = olderOrFirst.timestamp <= newerOrSecond.timestamp
            ? (olderOrFirst, newerOrSecond)
            : (newerOrSecond, olderOrFirst)

        compareTask?.cancel()
        isLoadingCompare = true
        let currentGen = generation

        compareTask = Task { [weak self] in
            let files = await Task.detached(priority: .userInitiated) {
                GitLogService.loadChangedFiles(repoRoot: repoRoot, baseRef: fromC.oid, headRef: toC.oid)
            }.value

            guard !Task.isCancelled, let self, self.generation == currentGen else { return }
            self.compareResult = GitCompareResult(fromCommit: fromC, toCommit: toC, files: files)
            self.selectedFileID = files.first?.id
            self.isLoadingCompare = false
        }
    }

    func swapCompareDirection() {
        guard let current = compareResult else { return }
        guard let repoRoot = activeRepository?.path else { return }
        let fromC = current.toCommit
        let toC = current.fromCommit
        compareTask?.cancel()
        isLoadingCompare = true
        let currentGen = generation

        compareTask = Task { [weak self] in
            let files = await Task.detached(priority: .userInitiated) {
                GitLogService.loadChangedFiles(repoRoot: repoRoot, baseRef: fromC.oid, headRef: toC.oid)
            }.value

            guard !Task.isCancelled, let self, self.generation == currentGen else { return }
            self.compareResult = GitCompareResult(fromCommit: fromC, toCommit: toC, files: files)
            self.selectedFileID = files.first?.id
            self.isLoadingCompare = false
        }
    }

    func clearCompare() {
        compareTask?.cancel()
        compareResult = nil
        isLoadingCompare = false
        selectedFileID = selectedDetails?.files.first?.id
    }

    private func loadDetails(for oid: String, forceRefresh: Bool = false) {
        if !forceRefresh, let cached = detailsCache[oid] {
            selectedDetails = cached
            selectedFileID = cached.files.first?.id
            isLoadingDetails = false
            return
        }
        guard let repoRoot = activeRepository?.path,
              let commit = commits.first(where: { $0.oid == oid }) else { return }

        detailsTask?.cancel()
        isLoadingDetails = true
        let currentGen = generation

        detailsTask = Task { [weak self] in
            let details = await Task.detached(priority: .userInitiated) {
                GitLogService.loadCommitDetails(repoRoot: repoRoot, commit: commit)
            }.value

            guard !Task.isCancelled, let self, self.generation == currentGen else { return }
            self.cacheDetails(details)
            if self.selectedOid == oid {
                self.selectedDetails = details
                self.selectedFileID = details.files.first?.id
                self.isLoadingDetails = false
            }
        }
    }

    private func cacheDetails(_ details: GitCommitDetails) {
        if detailsCache[details.oid] == nil {
            detailsCacheOrder.append(details.oid)
            if detailsCacheOrder.count > maxDetailsCache, let evicted = detailsCacheOrder.first {
                detailsCacheOrder.removeFirst()
                detailsCache.removeValue(forKey: evicted)
            }
        }
        detailsCache[details.oid] = details
    }

    // MARK: Keyboard Navigation

    func moveCommitSelection(delta: Int) {
        guard !commits.isEmpty else { return }
        let currentIndex = selectedOid.flatMap { oid in commits.firstIndex(where: { $0.oid == oid }) } ?? 0
        let nextIndex = min(max(currentIndex + delta, 0), commits.count - 1)
        let target = commits[nextIndex]
        selectCommit(target.oid)
        loadMoreCommitsIfNeeded(currentOid: target.oid)
    }

    func moveFileSelection(delta: Int) {
        let files = activeFileList
        guard !files.isEmpty else { return }
        let currentIndex = selectedFileID.flatMap { id in files.firstIndex(where: { $0.id == id }) } ?? 0
        let nextIndex = min(max(currentIndex + delta, 0), files.count - 1)
        selectedFileID = files[nextIndex].id
    }

    // MARK: Open Diff in DiffReviewWindow

    func openFileDiff(_ file: GitCommitChangedFile, over window: NSWindow?) {
        guard let repoRoot = activeRepository?.path else { return }

        let baseRef: String?
        let headRef: String
        let title: String
        let allFiles: [GitCommitChangedFile]

        if let compare = compareResult {
            baseRef = compare.fromCommit.oid
            headRef = compare.toCommit.oid
            title = "\(compare.fromCommit.shortOid) → \(compare.toCommit.shortOid)"
            allFiles = compare.files
        } else if let details = selectedDetails {
            baseRef = details.parents.first
            headRef = details.oid
            title = "\(details.shortOid) · \(details.subject)"
            allFiles = details.files
        } else {
            return
        }

        let entries: [DiffReviewEntry] = allFiles.map { item in
            let ref = DiffReviewCommitDiffRef(
                repoRoot: repoRoot,
                baseRef: item.status == .added ? nil : baseRef,
                headRef: item.status == .deleted ? nil : headRef,
                oldPath: item.status == .added ? nil : (item.oldPath ?? item.path),
                newPath: item.path
            )
            return DiffReviewEntry(
                id: item.id,
                path: item.path,
                status: item.status,
                initialContent: nil,
                initialStats: item.isBinary ? nil : DiffReviewEntryStats(
                    additions: item.additions,
                    deletions: item.deletions
                ),
                commitDiffRef: ref
            )
        }

        DiffReviewWindowController.shared.present(
            sourceTitle: title,
            entries: entries,
            selectedID: file.id,
            over: window
        )
    }

    // MARK: Git Actions

    func copyToPasteboard(_ text: String, confirmation: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        flashToast(confirmation)
    }

    func fetchRemote() {
        guard let repoRoot = activeRepository?.path else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                GitLogService.runGit(repoRoot: repoRoot, arguments: ["fetch", "--all", "--prune"])
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(localized: "Fetched remote updates"))
                self.refresh()
            } else {
                self.flashToast(
                    res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? String(localized: "Fetch failed")
                        : res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines),
                    isError: true
                )
            }
        }
    }

    func checkoutTarget(_ refOrOid: String) {
        guard let repoRoot = activeRepository?.path else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                GitLogService.runGit(repoRoot: repoRoot, arguments: ["checkout", refOrOid])
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(format: String(localized: "Checked out %@"), refOrOid))
                self.refresh()
            } else {
                let err = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                self.flashToast(err.isEmpty ? String(localized: "Checkout failed") : err, isError: true)
            }
        }
    }

    func cherryPick(_ commit: GitLogCommit) {
        guard let repoRoot = activeRepository?.path else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                GitLogService.runGit(repoRoot: repoRoot, arguments: ["cherry-pick", commit.oid])
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(format: String(localized: "Cherry-picked %@"), commit.shortOid))
                self.refresh()
            } else {
                let err = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                self.flashToast(err.isEmpty ? String(localized: "Cherry-pick failed") : err, isError: true)
            }
        }
    }

    func createBranch(named branchName: String, at oid: String) {
        let trimmed = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let repoRoot = activeRepository?.path else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                GitLogService.runGit(repoRoot: repoRoot, arguments: ["checkout", "-b", trimmed, oid])
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(format: String(localized: "Created branch %@"), trimmed))
                self.refresh()
            } else {
                let err = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                self.flashToast(err.isEmpty ? String(localized: "Failed to create branch") : err, isError: true)
            }
        }
    }

    func flashToast(_ message: String, isError: Bool = false) {
        toastTask?.cancel()
        toastIsError = isError
        withAnimation(.easeOut(duration: 0.14)) {
            toastMessage = message
        }
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                self.toastMessage = nil
            }
        }
    }
}

// MARK: - Git Log Window Controller

@MainActor
final class GitLogWindowController: NSWindowController, NSWindowDelegate {
    static let shared = GitLogWindowController()

    private let viewModel: GitLogViewModel
    private var hasPositioned = false
    private var hasUserAdjustedFrame = false
    private var isApplyingProgrammaticFrame = false
    private var lastPositionedVisibleFrame: NSRect?
    private var keyMonitor: Any?

    static let minimumWindowSize = NSSize(width: 860, height: 520)

    private init() {
        let viewModel = GitLogViewModel()
        self.viewModel = viewModel
        let window = EscapeClosableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 780),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        window.identifier = .init(rawValue: "dev.adeck.mac.gitLog")
        window.title = String(localized: "Git Log")
        window.minSize = Self.minimumWindowSize
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        IsolatedPreviewHost.applyChrome(to: window)

        let rootView = GitLogWindowRootView(
            viewModel: viewModel,
            hostingWindow: window
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.autoresizingMask = [.width, .height]
        window.contentView = hostingView
        window.delegate = self
        window.onHandleEscape = { [weak self] in
            guard let self else { return false }
            if self.viewModel.compareResult != nil {
                self.viewModel.clearCompare()
                return true
            }
            if !self.viewModel.filter.query.isEmpty {
                self.viewModel.filter.query = ""
                self.viewModel.applyFilterImmediately()
                return true
            }
            return false
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    func present(
        activeRepo: GitLogRepository,
        allRepos: [GitLogRepository],
        over anchor: NSWindow? = nil
    ) {
        if EmbeddedToolTabManager.shared.openGitLog(
            EmbeddedGitLogPayload(activeRepo: activeRepo, allRepos: allRepos),
            over: anchor
        ) {
            return
        }
        presentInFloatingWindow(activeRepo: activeRepo, allRepos: allRepos, over: anchor)
    }

    func presentInFloatingWindow(
        activeRepo: GitLogRepository,
        allRepos: [GitLogRepository],
        over anchor: NSWindow? = nil
    ) {
        guard let window else { return }
        IsolatedPreviewHost.applyChrome(to: window)
        viewModel.configure(activeRepo: activeRepo, allRepos: allRepos)
        installKeyMonitorIfNeeded()

        NSApp.activate(ignoringOtherApps: true)
        positionIfNeeded(window, over: anchor)
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }

    private func installKeyMonitorIfNeeded() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, window.isKeyWindow else {
                return event
            }
            return self.handleKeyDown(event) ? nil : event
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // ⌘F focuses the filter search field.
        if mods == .command && chars == "f" {
            NotificationCenter.default.post(name: .gitLogFocusSearch, object: nil)
            return true
        }

        // ⌘R refreshes commits and refs.
        if mods == .command && chars == "r" {
            viewModel.refresh()
            return true
        }

        // Skip bare navigation keys while editing a text field.
        if let responder = window?.firstResponder, responder is NSTextView {
            return false
        }

        // ⌘C copies selected file path or commit hash when list has focus.
        if mods == .command && chars == "c" {
            if viewModel.isFileListFocused,
               let fileID = viewModel.selectedFileID,
               let file = viewModel.activeFileList.first(where: { $0.id == fileID }) {
                viewModel.copyToPasteboard(file.path, confirmation: String(localized: "Copied path"))
                return true
            }
            if let commit = viewModel.selectedCommit {
                viewModel.copyToPasteboard(commit.oid, confirmation: String(localized: "Copied commit hash"))
                return true
            }
        }

        switch event.keyCode {
        case 48: // Tab — toggle focus between Commit List and File List
            if mods.isEmpty {
                viewModel.isFileListFocused.toggle()
                if viewModel.isFileListFocused && viewModel.selectedFileID == nil {
                    viewModel.selectedFileID = viewModel.activeFileList.first?.id
                }
                return true
            }
        case 126: // Up arrow
            if mods.isEmpty {
                if viewModel.isFileListFocused {
                    viewModel.moveFileSelection(delta: -1)
                } else {
                    viewModel.moveCommitSelection(delta: -1)
                }
                return true
            }
        case 125: // Down arrow
            if mods.isEmpty {
                if viewModel.isFileListFocused {
                    viewModel.moveFileSelection(delta: 1)
                } else {
                    viewModel.moveCommitSelection(delta: 1)
                }
                return true
            }
        case 36, 76: // Return / Enter — open diff when file list is focused
            if mods.isEmpty && viewModel.isFileListFocused,
               let fileID = viewModel.selectedFileID,
               let file = viewModel.activeFileList.first(where: { $0.id == fileID }) {
                viewModel.openFileDiff(file, over: window)
                return true
            }
        default:
            break
        }
        return false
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

extension Notification.Name {
    static let gitLogFocusSearch = Notification.Name("dev.adeck.gitLog.focusSearch")
}

// MARK: - Winc Visual Helpers (Graph Colors, Author Avatar, Diffstat Bar, Date Formatting)

private enum WincGraphTheme {
    static let laneStep: CGFloat = 12
    static let rowHeight: CGFloat = 26
    static let lineWidth: CGFloat = 1.5
    static let cornerRadius: CGFloat = 6
    static let dotRadius: CGFloat = 3.1
    static let headDotRadius: CGFloat = 3.7
    static let fadedOpacity: Double = 0.55

    static let darkLaneColors: [Color] = [
        Color(red: 0x5B / 255.0, green: 0x9B / 255.0, blue: 0xF5 / 255.0), // Blue (main)
        Color(red: 0x5F / 255.0, green: 0xBF / 255.0, blue: 0xA0 / 255.0), // Green
        Color(red: 0xEB / 255.0, green: 0x7F / 255.0, blue: 0x6C / 255.0), // Coral
        Color(red: 0xB8 / 255.0, green: 0x8C / 255.0, blue: 0xF2 / 255.0), // Purple
        Color(red: 0xF0 / 255.0, green: 0xB4 / 255.0, blue: 0x64 / 255.0), // Amber
        Color(red: 0x5A / 255.0, green: 0xC8 / 255.0, blue: 0xD8 / 255.0), // Cyan
        Color(red: 0xEA / 255.0, green: 0x7E / 255.0, blue: 0xB0 / 255.0), // Pink
        Color(red: 0xA8 / 255.0, green: 0xCE / 255.0, blue: 0x64 / 255.0), // Lime
    ]

    static let lightLaneColors: [Color] = [
        Color(red: 0x2B / 255.0, green: 0x66 / 255.0, blue: 0xD2 / 255.0),
        Color(red: 0x16 / 255.0, green: 0x80 / 255.0, blue: 0x5F / 255.0),
        Color(red: 0xC4 / 255.0, green: 0x43 / 255.0, blue: 0x2F / 255.0),
        Color(red: 0x7C / 255.0, green: 0x4D / 255.0, blue: 0xCA / 255.0),
        Color(red: 0xC0 / 255.0, green: 0x73 / 255.0, blue: 0x18 / 255.0),
        Color(red: 0x16 / 255.0, green: 0x7D / 255.0, blue: 0x92 / 255.0),
        Color(red: 0xB8 / 255.0, green: 0x3A / 255.0, blue: 0x75 / 255.0),
        Color(red: 0x5A / 255.0, green: 0x87 / 255.0, blue: 0x1E / 255.0),
    ]

    static func color(for index: Int, isDark: Bool) -> Color {
        let colors = isDark ? darkLaneColors : lightLaneColors
        return colors[abs(index) % colors.count]
    }
}

/// Deterministic circular author initial avatar matching Winc's commit list and details header.
private struct WincAuthorAvatar: View {
    let name: String
    let email: String
    let isDark: Bool
    var size: CGFloat = 17

    private static let paletteDark: [(bg: Color, fg: Color)] = [
        (Color(red: 0.24, green: 0.48, blue: 0.36), Color(red: 0.80, green: 0.96, blue: 0.86)),
        (Color(red: 0.48, green: 0.28, blue: 0.44), Color(red: 0.96, green: 0.82, blue: 0.94)),
        (Color(red: 0.24, green: 0.38, blue: 0.56), Color(red: 0.80, green: 0.90, blue: 1.00)),
        (Color(red: 0.52, green: 0.38, blue: 0.22), Color(red: 0.98, green: 0.88, blue: 0.74)),
        (Color(red: 0.22, green: 0.45, blue: 0.48), Color(red: 0.78, green: 0.95, blue: 0.96)),
        (Color(red: 0.52, green: 0.26, blue: 0.28), Color(red: 0.98, green: 0.82, blue: 0.82)),
    ]

    private static let paletteLight: [(bg: Color, fg: Color)] = [
        (Color(red: 0.77, green: 0.93, blue: 0.83), Color(red: 0.12, green: 0.38, blue: 0.22)),
        (Color(red: 0.95, green: 0.82, blue: 0.93), Color(red: 0.46, green: 0.16, blue: 0.40)),
        (Color(red: 0.78, green: 0.88, blue: 0.98), Color(red: 0.12, green: 0.30, blue: 0.52)),
        (Color(red: 0.98, green: 0.89, blue: 0.74), Color(red: 0.48, green: 0.28, blue: 0.08)),
        (Color(red: 0.76, green: 0.92, blue: 0.93), Color(red: 0.10, green: 0.36, blue: 0.39)),
        (Color(red: 0.98, green: 0.82, blue: 0.83), Color(red: 0.50, green: 0.15, blue: 0.17)),
    ]

    private var initial: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ch = trimmed.first else { return "?" }
        return String(ch).uppercased()
    }

    private var colors: (bg: Color, fg: Color) {
        let seed = email.isEmpty ? name : email
        var hash: UInt64 = 5381
        for byte in seed.utf8 {
            hash = ((hash << 5) &+ hash) &+ UInt64(byte)
        }
        let table = isDark ? Self.paletteDark : Self.paletteLight
        return table[Int(hash % UInt64(table.count))]
    }

    var body: some View {
        ZStack {
            Circle().fill(colors.bg)
            Text(initial)
                .font(.system(size: max(9, size * 0.56), weight: .semibold))
                .foregroundStyle(colors.fg)
        }
        .frame(width: size, height: size)
    }
}

/// Winc's signature 5-block proportional diffstat bar (`■■■■■`) next to each changed file.
private struct WincDiffstatBar: View {
    let additions: Int
    let deletions: Int
    let palette: WincGitPalette

    private let totalBlocks = 5

    private var blockCounts: (green: Int, red: Int, neutral: Int) {
        let total = additions + deletions
        guard total > 0 else { return (0, 0, totalBlocks) }
        var green = Int((Double(additions) / Double(total) * Double(totalBlocks)).rounded())
        var red = Int((Double(deletions) / Double(total) * Double(totalBlocks)).rounded())
        if additions > 0 && green == 0 { green = 1 }
        if deletions > 0 && red == 0 { red = 1 }
        while green + red > totalBlocks {
            if green >= red && green > 1 { green -= 1 }
            else if red > 1 { red -= 1 }
            else { break }
        }
        let neutral = max(totalBlocks - green - red, 0)
        return (green, red, neutral)
    }

    var body: some View {
        let counts = blockCounts
        HStack(spacing: 1.5) {
            ForEach(0..<counts.green, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(palette.gitAdded)
                    .frame(width: 5, height: 5)
            }
            ForEach(0..<counts.red, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(palette.gitDeleted)
                    .frame(width: 5, height: 5)
            }
            ForEach(0..<counts.neutral, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(palette.textDim.opacity(0.28))
                    .frame(width: 5, height: 5)
            }
        }
        .fixedSize()
    }
}

private enum GitLogDateFormatter {
    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        return df
    }()

    private static let monthDayTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm"
        return df
    }()

    private static let yearMonthDayFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        return df
    }()

    private static let fullDateTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()

    static func compact(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return String(format: String(localized: "Today %@"), timeFormatter.string(from: date))
        }
        if cal.isDateInYesterday(date) {
            return String(format: String(localized: "Yesterday %@"), timeFormatter.string(from: date))
        }
        if cal.component(.year, from: date) == cal.component(.year, from: Date()) {
            return monthDayTimeFormatter.string(from: date)
        }
        return yearMonthDayFormatter.string(from: date)
    }

    static func full(_ date: Date) -> String {
        fullDateTimeFormatter.string(from: date)
    }
}

// MARK: - Commit Graph Canvas (Exact Winc Curve Geometry)

private struct GitLogGraphCanvas: View {
    let row: GitGraphRow
    let isHead: Bool
    let selectedLine: Int?
    let rowBackground: Color
    let isDark: Bool
    let totalLanes: Int

    var body: some View {
        let canvasWidth = CGFloat(max(totalLanes, 1)) * WincGraphTheme.laneStep + 10
        Canvas { ctx, size in
            let midY = size.height / 2
            let step = WincGraphTheme.laneStep
            let r = WincGraphTheme.cornerRadius

            func laneX(_ lane: Int) -> CGFloat {
                8 + CGFloat(min(lane, GitLogGraphBuilder.maxLanes - 1)) * step
            }

            func strokeStyle(for seg: GitGraphSegment) -> GraphicsContext.Shading {
                let base = WincGraphTheme.color(for: seg.color, isDark: isDark)
                let opacity: Double = if let selectedLine, selectedLine != seg.line {
                    WincGraphTheme.fadedOpacity
                } else {
                    1.0
                }
                return .color(base.opacity(opacity))
            }

            let lineStyle = StrokeStyle(
                lineWidth: WincGraphTheme.lineWidth,
                lineCap: .round,
                lineJoin: .round
            )

            // Draw incoming (`up`) segments: top edge (y = 0) -> center (y = midY).
            for seg in row.up {
                var path = Path()
                let x1 = laneX(seg.from)
                let x2 = laneX(seg.to)
                path.move(to: CGPoint(x: x1, y: 0))
                if seg.from == seg.to {
                    path.addLine(to: CGPoint(x: x2, y: midY))
                } else {
                    let bendY = max(midY - r, 2)
                    path.addLine(to: CGPoint(x: x1, y: bendY - 3))
                    path.addCurve(
                        to: CGPoint(x: x2, y: midY),
                        control1: CGPoint(x: x1, y: midY),
                        control2: CGPoint(x: x1 + (x2 - x1) * 0.45, y: midY)
                    )
                }
                ctx.stroke(path, with: strokeStyle(for: seg), style: lineStyle)
            }

            // Draw outgoing (`down`) segments: center (y = midY) -> bottom edge (y = height).
            for seg in row.down {
                var path = Path()
                let x1 = laneX(seg.from)
                let x2 = laneX(seg.to)
                path.move(to: CGPoint(x: x1, y: midY))
                if seg.from == seg.to {
                    path.addLine(to: CGPoint(x: x2, y: size.height))
                } else {
                    let bendY = min(midY + r, size.height - 2)
                    path.addCurve(
                        to: CGPoint(x: x2, y: bendY + 3),
                        control1: CGPoint(x: x1 + (x2 - x1) * 0.45, y: midY),
                        control2: CGPoint(x: x2, y: midY)
                    )
                    path.addLine(to: CGPoint(x: x2, y: size.height))
                }
                ctx.stroke(path, with: strokeStyle(for: seg), style: lineStyle)
            }

            // Draw commit node dot.
            let cx = laneX(row.lane)
            let nodeColor = WincGraphTheme.color(for: row.color, isDark: isDark)
            let nodeOpacity: Double = if let selectedLine, selectedLine != row.line {
                WincGraphTheme.fadedOpacity
            } else {
                1.0
            }

            if isHead {
                let hr = WincGraphTheme.headDotRadius
                let rect = CGRect(x: cx - hr, y: midY - hr, width: hr * 2, height: hr * 2)
                ctx.fill(Path(ellipseIn: rect), with: .color(rowBackground))
                ctx.stroke(
                    Path(ellipseIn: rect),
                    with: .color(nodeColor.opacity(nodeOpacity)),
                    lineWidth: 1.8
                )
            } else if row.isMerge {
                let mr = WincGraphTheme.dotRadius
                let rect = CGRect(x: cx - mr, y: midY - mr, width: mr * 2, height: mr * 2)
                ctx.fill(Path(ellipseIn: rect), with: .color(rowBackground))
                ctx.stroke(
                    Path(ellipseIn: rect),
                    with: .color(nodeColor.opacity(nodeOpacity)),
                    lineWidth: 1.6
                )
            } else {
                let dr = WincGraphTheme.dotRadius
                let rect = CGRect(x: cx - dr, y: midY - dr, width: dr * 2, height: dr * 2)
                ctx.fill(Path(ellipseIn: rect), with: .color(nodeColor.opacity(nodeOpacity)))
            }
        }
        .frame(width: canvasWidth, height: WincGraphTheme.rowHeight)
    }
}

// MARK: - Ref Badge Pill (Matches Winc `badges.rs`)

private struct WincRefBadgeView: View {
    let badge: GitRefBadge
    let palette: WincGitPalette
    var maxLabelWidth: CGFloat? = 150

    var body: some View {
        let (bg, fg, border): (Color, Color, Color) = switch badge.style {
        case .head:
            (palette.accentFill, Color.white, Color.clear)
        case .local:
            (palette.accent.opacity(palette.isDark ? 0.18 : 0.14), palette.accent, palette.accent.opacity(0.25))
        case .remote:
            (palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06), palette.textMuted, palette.border)
        case .tag:
            (Color.orange.opacity(palette.isDark ? 0.18 : 0.14), Color.orange, Color.orange.opacity(0.28))
        }

        let iconName: String = switch badge.style {
        case .head, .local: "arrow.triangle.branch"
        case .remote: "cloud"
        case .tag: "tag"
        }

        HStack(spacing: 3.5) {
            Image(systemName: iconName)
                .font(.system(size: 9, weight: .semibold))
            Text(badge.label)
                .font(.system(size: 10.5, weight: badge.style == .head ? .semibold : .medium))
                .lineLimit(1)
                .truncationMode(.tail)
            if let remote = badge.remoteSuffix {
                Text("· \(remote)")
                    .font(.system(size: 10.5, weight: .regular))
                    .opacity(0.88)
                    .lineLimit(1)
            }
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 6)
        .frame(height: 18)
        .frame(maxWidth: maxLabelWidth)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(bg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(border, lineWidth: border == .clear ? 0 : 0.75)
        )
        .fixedSize(horizontal: maxLabelWidth == nil, vertical: true)
    }
}

// MARK: - Main Git Log Window View

struct GitLogWindowRootView: View {
    @ObservedObject var viewModel: GitLogViewModel
    weak var hostingWindow: NSWindow?

    @Environment(\.colorScheme) private var colorScheme
    @State private var searchFocusTrigger = 0
    @FocusState private var isSearchFocused: Bool
    @FocusState private var isPathFilterFocused: Bool

    @State private var sidebarWidth: CGFloat = 192
    @State private var detailsWidth: CGFloat = 368
    @State private var dragStartSidebarWidth: CGFloat?
    @State private var dragStartDetailsWidth: CGFloat?
    @State private var isHoveringLeftDivider = false
    @State private var isHoveringRightDivider = false

    @State private var isLocalExpanded = true
    @State private var isRemoteExpanded = true
    @State private var isTagsExpanded = false
    @State private var collapsedBranchFolders: Set<String> = []
    @State private var collapsedFileFolders: Set<String> = []

    @State private var isPathPopoverPresented = false
    @State private var draftPathFilter = ""
    @State private var createBranchCommit: GitLogCommit?
    @State private var newBranchName = ""
    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared

    private var palette: WincGitPalette {
        WincGitPalette.forScheme(colorScheme)
    }

    private var visibleGraphLanes: Int {
        let maxW = viewModel.commits.prefix(200).reduce(1) { max($0, $1.graph.width) }
        return min(max(maxW, 1), 6)
    }

    var body: some View {
        VStack(spacing: 0) {
            topFilterToolbar
            Rectangle().fill(palette.border).frame(height: 1)

            if let toast = viewModel.toastMessage {
                toastBar(message: toast, isError: viewModel.toastIsError)
                Rectangle().fill(palette.border).frame(height: 1)
            }

            GeometryReader { proxy in
                let totalW = proxy.size.width
                let clampedSidebar = min(max(sidebarWidth, 145), min(320, totalW * 0.28))
                let clampedDetails = min(max(detailsWidth, 280), min(560, totalW * 0.45))

                HStack(spacing: 0) {
                    if viewModel.isSidebarVisible {
                        branchesSidebar
                            .frame(width: clampedSidebar)
                        verticalResizableDivider(
                            isHovering: $isHoveringLeftDivider,
                            onDoubleClick: { sidebarWidth = 192 },
                            onDragChanged: { delta in
                                if dragStartSidebarWidth == nil {
                                    dragStartSidebarWidth = clampedSidebar
                                }
                                sidebarWidth = min(max((dragStartSidebarWidth ?? clampedSidebar) + delta, 145), 320)
                            },
                            onDragEnded: { dragStartSidebarWidth = nil }
                        )
                    }

                    commitListPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    verticalResizableDivider(
                        isHovering: $isHoveringRightDivider,
                        onDoubleClick: { detailsWidth = 368 },
                        onDragChanged: { delta in
                            if dragStartDetailsWidth == nil {
                                dragStartDetailsWidth = clampedDetails
                            }
                            detailsWidth = min(max((dragStartDetailsWidth ?? clampedDetails) - delta, 280), 560)
                        },
                        onDragEnded: { dragStartDetailsWidth = nil }
                    )

                    rightDetailsPane
                        .frame(width: clampedDetails)
                }
            }
        }
        .background(palette.sidebarBg)
        .onReceive(NotificationCenter.default.publisher(for: .gitLogFocusSearch)) { _ in
            searchFocusTrigger &+= 1
        }
        .sheet(item: $createBranchCommit) { commit in
            createBranchSheet(for: commit)
        }
    }

    // MARK: Top Filter Toolbar

    private var topFilterToolbar: some View {
        HStack(spacing: 7) {
            // Left sidebar toggle (`sidebar.left`)
            WincHeaderIconButton(
                systemName: "sidebar.left",
                active: viewModel.isSidebarVisible,
                spinning: false,
                help: viewModel.isSidebarVisible
                    ? String(localized: "Hide Branches")
                    : String(localized: "Show Branches"),
                palette: palette
            ) {
                withAnimation(.easeOut(duration: 0.14)) {
                    viewModel.isSidebarVisible.toggle()
                }
            }

            // Optional repo switcher when workspace has multiple repositories
            if viewModel.repositories.count > 1, let active = viewModel.activeRepository {
                Menu {
                    ForEach(viewModel.repositories) { repo in
                        Button {
                            viewModel.switchRepository(repo)
                        } label: {
                            HStack {
                                Text(repo.name)
                                if repo.path == active.path {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(active.name)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.text)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(palette.cardBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.border, lineWidth: 1)
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }

            // Filter search box (`Filter by message or hash (⌘F)`)
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textDim)

                TextField(
                    String(localized: "Filter by message or hash (⌘F)"),
                    text: Binding(
                        get: { viewModel.filter.query },
                        set: { newValue in
                            guard newValue != viewModel.filter.query else { return }
                            viewModel.filter.query = newValue
                            viewModel.scheduleSearchFilter()
                        }
                    )
                )
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.text)
                .focused($isSearchFocused)
                .autoFocusOnAppear(
                    $isSearchFocused,
                    enabled: false,
                    trigger: searchFocusTrigger
                )
                .onSubmit {
                    viewModel.applyFilterImmediately()
                }

                if !viewModel.filter.query.isEmpty {
                    Button {
                        viewModel.filter.query = ""
                        viewModel.applyFilterImmediately()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textDim)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .frame(width: 225, height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(palette.isDark ? Color.black.opacity(0.22) : Color.black.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isSearchFocused ? palette.accent.opacity(0.65) : palette.border, lineWidth: 1)
            )

            // Branch filter pill
            branchFilterMenu

            // Author filter pill
            authorFilterMenu

            // Date filter pill
            dateFilterMenu

            // Path filter pill
            pathFilterButton

            // Blue Clear Filter button when any filter is active
            if viewModel.filter.isActive {
                Button {
                    viewModel.clearFilters()
                } label: {
                    Text(String(localized: "Clear Filter"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.accent)
                }
                .buttonStyle(.plain)
                .padding(.leading, 2)
            }

            Spacer(minLength: 8)

            // Commit count
            let countText: String = {
                if viewModel.hasMoreCommits {
                    return String(format: String(localized: "%lld+ commits"), viewModel.commits.count)
                }
                return String(format: String(localized: "%lld commits"), viewModel.commits.count)
            }()
            Text(countText)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(palette.textMuted)

            // Overflow menu (`...`)
            Menu {
                Button(String(localized: "Fetch Remote")) {
                    viewModel.fetchRemote()
                }
                if let selected = viewModel.selectedCommit {
                    Divider()
                    Button(String(localized: "Copy Selected Commit Hash")) {
                        viewModel.copyToPasteboard(selected.oid, confirmation: String(localized: "Copied commit hash"))
                    }
                    Button(String(localized: "Copy Selected Commit Message")) {
                        viewModel.copyToPasteboard(
                            viewModel.selectedDetails?.subject ?? selected.subject,
                            confirmation: String(localized: "Copied commit message")
                        )
                    }
                }
                Divider()
                Button(viewModel.isFileTreeMode
                    ? String(localized: "Show Flat File List")
                    : String(localized: "Show File Tree")
                ) {
                    viewModel.isFileTreeMode.toggle()
                }
                if let path = viewModel.activeRepository?.path {
                    Divider()
                    Button(String(localized: "Reveal Repository in Finder")) {
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textMuted)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 24, height: 24)
            .help(String(localized: "More Actions"))

            // Refresh button
            WincHeaderIconButton(
                systemName: "arrow.clockwise",
                active: false,
                spinning: viewModel.isLoading,
                help: String(localized: "Refresh (⌘R)"),
                palette: palette
            ) {
                viewModel.refresh()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
        .background(palette.headerBg)
    }

    private var branchFilterMenu: some View {
        let value = viewModel.filter.branch ?? String(localized: "All")
        let isActive = viewModel.filter.branch != nil
        return Menu {
            Button {
                viewModel.filter.branch = nil
                viewModel.applyFilterImmediately()
            } label: {
                HStack {
                    Text(String(localized: "All Branches"))
                    if viewModel.filter.branch == nil { Image(systemName: "checkmark") }
                }
            }
            if !viewModel.locals.isEmpty {
                Section(String(localized: "Local")) {
                    ForEach(viewModel.locals) { ref in
                        Button {
                            viewModel.filter.branch = ref.name
                            viewModel.applyFilterImmediately()
                        } label: {
                            HStack {
                                Text(ref.name)
                                if viewModel.filter.branch == ref.name { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
            }
            if !viewModel.remotes.isEmpty {
                Section(String(localized: "Remote")) {
                    ForEach(viewModel.remotes) { ref in
                        Button {
                            viewModel.filter.branch = ref.name
                            viewModel.applyFilterImmediately()
                        } label: {
                            HStack {
                                Text(ref.name)
                                if viewModel.filter.branch == ref.name { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
            }
        } label: {
            filterPillLabel(title: String(localized: "Branch"), value: value, isActive: isActive)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private var authorFilterMenu: some View {
        let value = viewModel.filter.author ?? String(localized: "All")
        let isActive = viewModel.filter.author != nil
        return Menu {
            Button {
                viewModel.filter.author = nil
                viewModel.applyFilterImmediately()
            } label: {
                HStack {
                    Text(String(localized: "All"))
                    if viewModel.filter.author == nil { Image(systemName: "checkmark") }
                }
            }
            if !viewModel.authors.isEmpty {
                Divider()
                ForEach(viewModel.authors.prefix(40), id: \.self) { author in
                    Button {
                        viewModel.filter.author = author
                        viewModel.applyFilterImmediately()
                    } label: {
                        HStack {
                            Text(author)
                            if viewModel.filter.author == author { Image(systemName: "checkmark") }
                        }
                    }
                }
            }
        } label: {
            filterPillLabel(title: String(localized: "Author"), value: value, isActive: isActive)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private var dateFilterMenu: some View {
        let isActive = viewModel.filter.date != .all
        return Menu {
            ForEach(GitLogDateFilter.allCases) { option in
                Button {
                    viewModel.filter.date = option
                    viewModel.applyFilterImmediately()
                } label: {
                    HStack {
                        Text(option.label)
                        if viewModel.filter.date == option { Image(systemName: "checkmark") }
                    }
                }
            }
        } label: {
            filterPillLabel(
                title: String(localized: "Date"),
                value: viewModel.filter.date.label,
                isActive: isActive
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private var pathFilterButton: some View {
        let trimmed = viewModel.filter.path.trimmingCharacters(in: .whitespacesAndNewlines)
        let isActive = !trimmed.isEmpty
        return Button {
            draftPathFilter = viewModel.filter.path
            isPathPopoverPresented = true
        } label: {
            filterPillLabel(
                title: String(localized: "Path"),
                value: isActive ? trimmed : String(localized: "All"),
                isActive: isActive
            )
        }
        .buttonStyle(.plain)
        .popover(isPresented: $isPathPopoverPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "Filter by Path"))
                    .font(.system(size: 12, weight: .semibold))
                TextField(String(localized: "e.g. Desktop/Mac/Sources"), text: $draftPathFilter)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .frame(width: 240)
                    .focused($isPathFilterFocused)
                    .autoFocusOnAppear($isPathFilterFocused)
                    .onSubmit {
                        viewModel.filter.path = draftPathFilter.trimmingCharacters(in: .whitespacesAndNewlines)
                        viewModel.applyFilterImmediately()
                        isPathPopoverPresented = false
                    }
                HStack {
                    Button(String(localized: "Clear")) {
                        draftPathFilter = ""
                        viewModel.filter.path = ""
                        viewModel.applyFilterImmediately()
                        isPathPopoverPresented = false
                    }
                    Spacer()
                    Button(String(localized: "Apply")) {
                        viewModel.filter.path = draftPathFilter.trimmingCharacters(in: .whitespacesAndNewlines)
                        viewModel.applyFilterImmediately()
                        isPathPopoverPresented = false
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(12)
        }
    }

    private func filterPillLabel(title: String, value: String, isActive: Bool) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(isActive ? palette.accent : palette.textMuted)
            Text(value)
                .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                .foregroundStyle(isActive ? palette.accent : palette.text)
                .lineLimit(1)
                .frame(maxWidth: 110, alignment: .leading)
            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(isActive ? palette.accent.opacity(0.85) : palette.textDim)
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isActive ? palette.accent.opacity(palette.isDark ? 0.18 : 0.12) : palette.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(isActive ? palette.accent.opacity(0.35) : palette.border, lineWidth: 1)
        )
    }

    // MARK: Left Pane — Branches Tree

    private var branchesSidebar: some View {
        let localTree = GitBranchTreeBuilder.build(refs: viewModel.locals, groupPrefix: "local")
        let remoteTree = GitBranchTreeBuilder.build(refs: viewModel.remotes, groupPrefix: "remote")

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                // `All Branches` row
                BranchSidebarRow(
                    isSelected: viewModel.filter.branch == nil,
                    palette: palette,
                    action: {
                        guard viewModel.filter.branch != nil else { return }
                        viewModel.filter.branch = nil
                        viewModel.applyFilterImmediately()
                    }
                ) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11))
                            .foregroundStyle(viewModel.filter.branch == nil ? palette.accent : palette.textMuted)
                        Text(String(localized: "All Branches"))
                            .font(.system(size: 12, weight: viewModel.filter.branch == nil ? .semibold : .regular))
                            .foregroundStyle(palette.text)
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 8)
                }
                .padding(.top, 4)

                // `Local` section
                branchSectionHeader(
                    title: String(localized: "Local"),
                    count: viewModel.locals.count,
                    isExpanded: isLocalExpanded
                ) {
                    isLocalExpanded.toggle()
                }
                if isLocalExpanded {
                    renderBranchTree(localTree)
                }

                // `Remote` section
                branchSectionHeader(
                    title: String(localized: "Remote"),
                    count: viewModel.remotes.count,
                    isExpanded: isRemoteExpanded
                ) {
                    isRemoteExpanded.toggle()
                }
                if isRemoteExpanded {
                    renderBranchTree(remoteTree)
                }

                // `Tags` section (only when repository has tags)
                if !viewModel.tags.isEmpty {
                    branchSectionHeader(
                        title: String(localized: "Tags"),
                        count: viewModel.tags.count,
                        isExpanded: isTagsExpanded
                    ) {
                        isTagsExpanded.toggle()
                    }
                    if isTagsExpanded {
                        ForEach(viewModel.tags) { tag in
                            BranchSidebarRow(
                                isSelected: viewModel.filter.branch == tag.name,
                                palette: palette,
                                action: { viewModel.setBranchFilter(tag.name) }
                            ) {
                                HStack(spacing: 6) {
                                    Image(systemName: "tag")
                                        .font(.system(size: 10))
                                        .foregroundStyle(Color.orange.opacity(0.85))
                                    Text(tag.name)
                                        .font(.system(size: 12))
                                        .foregroundStyle(palette.text)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 4)
                                }
                                .padding(.leading, 18)
                                .padding(.trailing, 8)
                            }
                            .contextMenu {
                                Button(String(localized: "Filter by Tag")) {
                                    viewModel.setBranchFilter(tag.name)
                                }
                                Button(String(format: String(localized: "Checkout %@"), tag.name)) {
                                    viewModel.checkoutTarget(tag.name)
                                }
                                Divider()
                                Button(String(localized: "Copy Tag Name")) {
                                    viewModel.copyToPasteboard(
                                        tag.name,
                                        confirmation: String(localized: "Copied tag name")
                                    )
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 10)
        }
        .background(palette.sidebarBg)
    }

    private func branchSectionHeader(
        title: String,
        count: Int,
        isExpanded: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.textDim)
                    .frame(width: 10)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.textMuted)
                Spacer(minLength: 4)
                Text("\(count)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(palette.textDim)
            }
            .padding(.horizontal, 6)
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 6)
    }

    private func renderBranchTree(_ nodes: [GitBranchTreeNode]) -> AnyView {
        AnyView(
            ForEach(nodes) { node in
                switch node {
                case .folder(let id, let name, _, let depth, let children):
                    let isOpen = !collapsedBranchFolders.contains(id)
                    BranchSidebarRow(
                        isSelected: false,
                        palette: palette,
                        action: {
                            if isOpen {
                                collapsedBranchFolders.insert(id)
                            } else {
                                collapsedBranchFolders.remove(id)
                            }
                        }
                    ) {
                        HStack(spacing: 5) {
                            Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(palette.textDim)
                                .frame(width: 10)
                            Image(systemName: isOpen ? "folder.fill" : "folder")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.textMuted)
                            Text(name)
                                .font(.system(size: 12))
                                .foregroundStyle(palette.text)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                        }
                        .padding(.leading, CGFloat(depth) * 14 + 14)
                        .padding(.trailing, 8)
                    }
                    if isOpen {
                        renderBranchTree(children)
                    }

                case .branch(_, let displayName, let depth, let ref):
                    let isFiltered = viewModel.filter.branch == ref.name
                    BranchSidebarRow(
                        isSelected: isFiltered,
                        palette: palette,
                        action: { viewModel.setBranchFilter(ref.name) }
                    ) {
                        HStack(spacing: 5) {
                            if ref.isHead {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(palette.accent)
                                    .frame(width: 12)
                            } else if depth == 0 {
                                Image(systemName: ref.kind == .remote ? "cloud" : "arrow.triangle.branch")
                                    .font(.system(size: 10))
                                    .foregroundStyle(palette.textDim)
                                    .frame(width: 12)
                            } else {
                                Color.clear.frame(width: 12)
                            }
                            Text(displayName)
                                .font(.system(size: 12, weight: ref.isHead || isFiltered ? .semibold : .regular))
                                .foregroundStyle(isFiltered ? palette.accent : palette.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                        }
                        .padding(.leading, CGFloat(depth) * 14 + 14)
                        .padding(.trailing, 8)
                    }
                    .contextMenu {
                        Button(String(format: String(localized: "Filter by %@"), ref.name)) {
                            viewModel.filter.branch = ref.name
                            viewModel.applyFilterImmediately()
                        }
                        if ref.kind == .local && !ref.isHead {
                            Button(String(format: String(localized: "Checkout %@"), ref.name)) {
                                viewModel.checkoutTarget(ref.name)
                            }
                        }
                        Button(String(localized: "Copy Branch Name")) {
                            viewModel.copyToPasteboard(ref.name, confirmation: String(localized: "Copied branch name"))
                        }
                    }
                }
            }
        )
    }

    // MARK: Center Pane — Commit Graph & List

    private var commitListPane: some View {
        ZStack {
            if viewModel.isLoading && viewModel.commits.isEmpty {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "Loading commits..."))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.textMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.commits.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 24))
                        .foregroundStyle(palette.textDim)
                    Text(String(localized: "No commits found"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.textMuted)
                    if viewModel.filter.isActive {
                        Button(String(localized: "Clear Filter")) {
                            viewModel.clearFilters()
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 12))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scrollProxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            LazyVStack(spacing: 0) {
                                ForEach(viewModel.commits) { commit in
                                    let isSelected = viewModel.selectedOid == commit.oid
                                    let isCompared = viewModel.compareResult?.fromCommit.oid == commit.oid
                                        || viewModel.compareResult?.toCommit.oid == commit.oid

                                    GitLogCommitRowView(
                                        commit: commit,
                                        isSelected: isSelected,
                                        isCompared: isCompared,
                                        isCommitListFocused: !viewModel.isFileListFocused,
                                        selectedLine: viewModel.selectedGraphLine,
                                        totalLanes: visibleGraphLanes,
                                        palette: palette,
                                        onClick: { isCmd in
                                            viewModel.handleCommitClick(commit, isCommandPressed: isCmd)
                                        }
                                    )
                                    .id(commit.oid)
                                    .onAppear {
                                        viewModel.loadMoreCommitsIfNeeded(currentOid: commit.oid)
                                    }
                                    .contextMenu {
                                        commitContextMenu(for: commit)
                                    }
                                }
                            }

                            // Keep ProgressView outside LazyVStack to avoid macOS 26
                            // LazyLayoutViewCache infinite update loops.
                            if viewModel.hasMoreCommits {
                                HStack(spacing: 8) {
                                    if viewModel.isLoadingMore {
                                        ProgressView().controlSize(.mini)
                                        Text(String(localized: "Loading more commits..."))
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(palette.textMuted)
                                    } else {
                                        Button(String(localized: "Load More Commits")) {
                                            viewModel.loadMoreCommits()
                                        }
                                        .buttonStyle(.link)
                                        .font(.system(size: 11.5))
                                    }
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                            }
                        }
                    }
                    .onChange(of: viewModel.selectedOid) { _, newOid in
                        if let newOid {
                            scrollProxy.scrollTo(newOid)
                        }
                    }
                }
            }
        }
        .background(palette.isDark
            ? Color(red: 0x17 / 255.0, green: 0x1A / 255.0, blue: 0x20 / 255.0)
            : Color.white)
    }

    @ViewBuilder
    private func commitContextMenu(for commit: GitLogCommit) -> some View {
        Button(String(localized: "Copy Commit Hash")) {
            viewModel.copyToPasteboard(commit.oid, confirmation: String(localized: "Copied commit hash"))
        }
        Button(String(localized: "Copy Short Hash")) {
            viewModel.copyToPasteboard(commit.shortOid, confirmation: String(localized: "Copied short hash"))
        }
        Button(String(localized: "Copy Commit Subject")) {
            viewModel.copyToPasteboard(commit.subject, confirmation: String(localized: "Copied commit message"))
        }
        if let detail = viewModel.selectedDetails,
           detail.oid == commit.oid,
           !detail.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Button(String(localized: "Copy Full Commit Message")) {
                let full = "\(commit.subject)\n\n\(detail.body)"
                viewModel.copyToPasteboard(full, confirmation: String(localized: "Copied commit message"))
            }
        }
        if let selected = viewModel.selectedCommit, selected.oid != commit.oid {
            Divider()
            Button(String(format: String(localized: "Compare with %@"), selected.shortOid)) {
                viewModel.compareCommits(from: commit, to: selected)
            }
        }
        Divider()
        Button(String(localized: "Create Branch Here...")) {
            newBranchName = ""
            createBranchCommit = commit
        }
        Button(String(format: String(localized: "Checkout %@"), commit.shortOid)) {
            viewModel.checkoutTarget(commit.oid)
        }
        Button(String(format: String(localized: "Cherry-pick %@"), commit.shortOid)) {
            viewModel.cherryPick(commit)
        }
    }

    // MARK: Right Pane — Commit Details & Changed Files + Bottom Hint Footer

    private var rightDetailsPane: some View {
        VStack(spacing: 0) {
            if let compare = viewModel.compareResult {
                compareDetailsHeader(compare)
                Rectangle().fill(palette.border).frame(height: 1)
                changedFilesSection(
                    files: compare.files,
                    totalAdditions: compare.totalAdditions,
                    totalDeletions: compare.totalDeletions,
                    isLoading: viewModel.isLoadingCompare
                )
            } else if let commit = viewModel.selectedCommit {
                commitDetailsHeader(commit: commit, details: viewModel.selectedDetails)
                Rectangle().fill(palette.border).frame(height: 1)
                changedFilesSection(
                    files: viewModel.selectedDetails?.files ?? [],
                    totalAdditions: viewModel.selectedDetails?.totalAdditions ?? 0,
                    totalDeletions: viewModel.selectedDetails?.totalDeletions ?? 0,
                    isLoading: viewModel.isLoadingDetails && viewModel.selectedDetails == nil
                )
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 22))
                        .foregroundStyle(palette.textDim)
                    Text(String(localized: "Select a commit"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.textMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Rectangle().fill(palette.border).frame(height: 1)
            shortcutHintFooter
        }
        .background(palette.sidebarBg)
    }

    private func compareDetailsHeader(_ compare: GitCompareResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accent)
                Text(String(localized: "Comparing Commits"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.text)
                Spacer()
                Button {
                    viewModel.swapCompareDirection()
                } label: {
                    Image(systemName: "arrow.2.squarepath")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Swap Compare Direction"))

                Button {
                    viewModel.clearCompare()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.textMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Exit Compare"))
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(String(localized: "Base"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textDim)
                        .frame(width: 34, alignment: .leading)
                    Text(compare.fromCommit.shortOid)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.accent)
                    Text(compare.fromCommit.subject)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                HStack(spacing: 6) {
                    Text(String(localized: "Head"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textDim)
                        .frame(width: 34, alignment: .leading)
                    Text(compare.toCommit.shortOid)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.accent)
                    Text(compare.toCommit.subject)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .padding(14)
    }

    private func commitDetailsHeader(commit: GitLogCommit, details: GitCommitDetails?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                // Subject + body (selectable text for ⌘C copy)
                VStack(alignment: .leading, spacing: 5) {
                    Text(details?.subject ?? commit.subject)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(palette.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                    if let body = details?.body, !body.isEmpty {
                        Text(body)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textMuted)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                // Ref badges
                if !commit.badges.isEmpty {
                    WincWrappingFlowLayout(spacing: 5) {
                        ForEach(commit.badges) { badge in
                            WincRefBadgeView(badge: badge, palette: palette, maxLabelWidth: nil)
                        }
                    }
                }

                // Author & email
                HStack(spacing: 8) {
                    WincAuthorAvatar(
                        name: commit.authorName,
                        email: commit.authorEmail,
                        isDark: palette.isDark,
                        size: 20
                    )
                    HStack(spacing: 5) {
                        Text(commit.authorName)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.text)
                        if !commit.authorEmail.isEmpty {
                            Text(commit.authorEmail)
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textDim)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .textSelection(.enabled)
                }

                // Full date + compact relative date
                HStack(spacing: 8) {
                    Text(GitLogDateFormatter.full(commit.timestamp))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(palette.textMuted)
                    Text(GitLogDateFormatter.compact(commit.timestamp))
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textDim)
                }

                // Commit hash (copyable) + Parent hashes (clickable to jump!)
                HStack(spacing: 12) {
                    HStack(spacing: 5) {
                        Text(String(localized: "Commit"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.textDim)
                        Button {
                            viewModel.copyToPasteboard(
                                commit.oid,
                                confirmation: String(localized: "Copied commit hash")
                            )
                        } label: {
                            HStack(spacing: 3) {
                                Text(commit.shortOid)
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(palette.text)
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(palette.textDim)
                            }
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(palette.cardBg)
                            )
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Copy full commit hash"))
                    }

                    if !commit.parents.isEmpty {
                        HStack(spacing: 5) {
                            Text(String(localized: "Parent"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textDim)
                            ForEach(commit.parents, id: \.self) { parentOid in
                                Button {
                                    viewModel.jumpToCommit(parentOid)
                                } label: {
                                    Text(String(parentOid.prefix(7)))
                                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                        .foregroundStyle(palette.accent)
                                }
                                .buttonStyle(.plain)
                                .help(String(localized: "Jump to parent commit"))
                            }
                        }
                    }
                }

                // Branches containing this commit
                if let branches = details?.containingBranches, !branches.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Text(String(localized: "Branches"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.textDim)
                        Text(branches.prefix(6).joined(separator: ", "))
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(2)
                            .truncationMode(.tail)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 230)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func changedFilesSection(
        files: [GitCommitChangedFile],
        totalAdditions: Int,
        totalDeletions: Int,
        isLoading: Bool
    ) -> some View {
        VStack(spacing: 0) {
            // Header: `33 files changed  +4855  -47` + Flat/Tree toggle button
            HStack(spacing: 8) {
                Text(String(format: String(localized: "%lld files changed"), files.count))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.text)

                if totalAdditions > 0 {
                    Text("+\(totalAdditions)")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.gitAdded)
                }
                if totalDeletions > 0 {
                    Text("-\(totalDeletions)")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.gitDeleted)
                }

                Spacer(minLength: 4)

                WincHeaderIconButton(
                    systemName: viewModel.isFileTreeMode ? "list.bullet" : "list.bullet.indent",
                    active: viewModel.isFileTreeMode,
                    spinning: false,
                    help: viewModel.isFileTreeMode
                        ? String(localized: "Switch to Flat List")
                        : String(localized: "Switch to Directory Tree"),
                    palette: palette
                ) {
                    viewModel.isFileTreeMode.toggle()
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 32)

            Rectangle().fill(palette.border).frame(height: 1)

            if isLoading {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "Loading changed files..."))
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if files.isEmpty {
                VStack(spacing: 6) {
                    Text(String(localized: "No changed files"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.textDim)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if viewModel.isFileTreeMode {
                            let flatRows = WincFileTreeBuilder.flatten(
                                items: files.map { (id: $0.id, path: $0.path, payload: $0) },
                                collapsedKeys: collapsedFileFolders
                            )
                            ForEach(flatRows) { row in
                                switch row {
                                case .folder(_, let collapseKey, let name, let fullPath, let depth, let isOpen, _):
                                    WincTreeFolderRow(
                                        name: name,
                                        depth: depth,
                                        isExpanded: isOpen,
                                        checkState: nil,
                                        palette: palette,
                                        onToggleExpand: {
                                            if isOpen {
                                                collapsedFileFolders.insert(collapseKey)
                                            } else {
                                                collapsedFileFolders.remove(collapseKey)
                                            }
                                        },
                                        onToggleCheck: nil
                                    )
                                    .help(fullPath)
                                case .file(_, let depth, let file):
                                    changedFileRow(file, depth: depth, showParentDir: false)
                                }
                            }
                        } else {
                            ForEach(files) { file in
                                changedFileRow(file, depth: 0, showParentDir: true)
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func changedFileRow(
        _ file: GitCommitChangedFile,
        depth: Int,
        showParentDir: Bool
    ) -> some View {
        let isSelected = viewModel.selectedFileID == file.id
        return GitCommitChangedFileRowView(
            file: file,
            depth: depth,
            showParentDir: showParentDir,
            isSelected: isSelected,
            isFileListFocused: viewModel.isFileListFocused,
            palette: palette,
            onSelect: {
                viewModel.isFileListFocused = true
                viewModel.selectedFileID = file.id
            },
            onOpenDiff: {
                viewModel.isFileListFocused = true
                viewModel.selectedFileID = file.id
                viewModel.openFileDiff(file, over: hostingWindow)
            }
        )
        .contextMenu {
            Button(String(localized: "Open Diff")) {
                viewModel.openFileDiff(file, over: hostingWindow)
            }
            let absURL = viewModel.activeRepository.map {
                URL(fileURLWithPath: $0.path).appendingPathComponent(file.path)
            }
            if let absURL, FileManager.default.fileExists(atPath: absURL.path) {
                Button(String(localized: "Open in Preview")) {
                    FilePreviewController.shared.present(
                        url: absURL,
                        over: hostingWindow,
                        fallbackToSystemOpen: true
                    )
                }
                Button(String(localized: "Reveal in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([absURL])
                }
            }
            Divider()
            if let absURL {
                Button(String(localized: "Copy Path")) {
                    viewModel.copyToPasteboard(
                        absURL.path(percentEncoded: false),
                        confirmation: String(localized: "Copied path")
                    )
                }
            }
            Button(String(localized: "Copy Relative Path")) {
                viewModel.copyToPasteboard(file.path, confirmation: String(localized: "Copied path"))
            }
            Divider()
            Button(String(localized: "Filter Log by This File")) {
                viewModel.filter.path = file.path
                viewModel.applyFilterImmediately()
            }
        }
    }

    private var shortcutHintFooter: some View {
        HStack(spacing: 12) {
            shortcutHintItem(key: "Tab", label: String(localized: "File List"))
            shortcutHintItem(key: String(localized: "Double-Click"), label: String(localized: "Open Diff"))
            shortcutHintItem(key: "⌘-Click", label: String(localized: "Compare"))
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(palette.headerBg)
    }

    private func shortcutHintItem(key: String, label: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.textMuted)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(palette.isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(palette.border, lineWidth: 0.75)
                )
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(palette.textDim)
                .lineLimit(1)
        }
    }

    private func toastBar(message: String, isError: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(isError ? palette.gitDeleted : palette.gitAdded)
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
        }
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background((isError ? palette.gitDeleted : palette.gitAdded).opacity(0.12))
    }

    private func createBranchSheet(for commit: GitLogCommit) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(format: String(localized: "Create Branch at %@"), commit.shortOid))
                .font(.system(size: 14, weight: .semibold))
            Text(commit.subject)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            TextField(String(localized: "Branch name"), text: $newBranchName)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    guard !newBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    viewModel.createBranch(named: newBranchName, at: commit.oid)
                    createBranchCommit = nil
                }
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) {
                    createBranchCommit = nil
                }
                .keyboardShortcut(.cancelAction)
                Button(String(localized: "Create Branch")) {
                    viewModel.createBranch(named: newBranchName, at: commit.oid)
                    createBranchCommit = nil
                }
                .keyboardShortcut(.defaultAction)
                .disabled(newBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 360)
    }

    private func verticalResizableDivider(
        isHovering: Binding<Bool>,
        onDoubleClick: @escaping () -> Void,
        onDragChanged: @escaping (CGFloat) -> Void,
        onDragEnded: @escaping () -> Void
    ) -> some View {
        Rectangle()
            .fill(palette.border)
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 7)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        guard hovering != isHovering.wrappedValue else { return }
                        isHovering.wrappedValue = hovering
                        if hovering {
                            NSCursor.resizeLeftRight.push()
                        } else {
                            NSCursor.pop()
                        }
                    }
                    .onTapGesture(count: 2, perform: onDoubleClick)
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                onDragChanged(value.translation.width)
                            }
                            .onEnded { _ in
                                onDragEnded()
                            }
                    )
            }
            .onDisappear {
                if isHovering.wrappedValue {
                    isHovering.wrappedValue = false
                    NSCursor.pop()
                }
            }
    }
}

// MARK: - Supporting Row Views

private struct BranchSidebarRow<Content: View>: View {
    let isSelected: Bool
    let palette: WincGitPalette
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            content()
                .frame(height: 24)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(
                            isSelected
                                ? palette.selectedBg
                                : (isHovered ? palette.hoverBg : Color.clear)
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct GitLogCommitRowView: View {
    let commit: GitLogCommit
    let isSelected: Bool
    let isCompared: Bool
    let isCommitListFocused: Bool
    let selectedLine: Int?
    let totalLanes: Int
    let palette: WincGitPalette
    let onClick: (_ isCommandPressed: Bool) -> Void

    @State private var isHovered = false

    private var rowBg: Color {
        if isSelected {
            return isCommitListFocused
                ? palette.selectedBg
                : palette.selectedBg.opacity(0.65)
        }
        if isCompared {
            return palette.accent.opacity(palette.isDark ? 0.16 : 0.12)
        }
        if isHovered {
            return palette.hoverBg
        }
        return palette.isDark
            ? Color(red: 0x17 / 255.0, green: 0x1A / 255.0, blue: 0x20 / 255.0)
            : Color.white
    }

    var body: some View {
        let visibleBadges = Array(commit.badges.prefix(2))
        let overflowCount = max(commit.badges.count - visibleBadges.count, 0)

        HStack(spacing: 6) {
            // Graph canvas
            GitLogGraphCanvas(
                row: commit.graph,
                isHead: commit.isHead,
                selectedLine: selectedLine,
                rowBackground: rowBg,
                isDark: palette.isDark,
                totalLanes: totalLanes
            )

            // Subject
            Text(commit.subject)
                .font(.system(size: 12.5, weight: commit.isHead ? .medium : .regular))
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            // Ref badges (right-aligned before author, matching Winc screenshot!)
            if !visibleBadges.isEmpty {
                HStack(spacing: 4) {
                    ForEach(visibleBadges) { badge in
                        WincRefBadgeView(badge: badge, palette: palette, maxLabelWidth: 148)
                    }
                    if overflowCount > 0 {
                        Text("+\(overflowCount)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.textMuted)
                            .padding(.horizontal, 5)
                            .frame(height: 18)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(palette.cardBg)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(palette.border, lineWidth: 0.75)
                            )
                    }
                }
                .fixedSize()
            }

            // Author avatar + name
            HStack(spacing: 5) {
                WincAuthorAvatar(
                    name: commit.authorName,
                    email: commit.authorEmail,
                    isDark: palette.isDark,
                    size: 16
                )
                Text(commit.authorName)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(width: 116, alignment: .leading)

            // Compact relative/short date
            Text(GitLogDateFormatter.compact(commit.timestamp))
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(palette.textDim)
                .lineLimit(1)
                .frame(width: 96, alignment: .trailing)
        }
        .padding(.trailing, 10)
        .frame(height: WincGraphTheme.rowHeight)
        .background(rowBg)
        .contentShape(Rectangle())
        .onTapGesture {
            let cmd = NSEvent.modifierFlags.contains(.command)
            onClick(cmd)
        }
        .onHover { isHovered = $0 }
    }
}

private struct GitCommitChangedFileRowView: View {
    let file: GitCommitChangedFile
    let depth: Int
    let showParentDir: Bool
    let isSelected: Bool
    let isFileListFocused: Bool
    let palette: WincGitPalette
    let onSelect: () -> Void
    let onOpenDiff: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 0) {
            if depth > 0 {
                HStack(spacing: 0) {
                    ForEach(0..<depth, id: \.self) { _ in
                        ZStack(alignment: .leading) {
                            Color.clear.frame(width: 14)
                            Rectangle()
                                .fill(palette.indentGuide)
                                .frame(width: 1)
                                .padding(.leading, 5)
                        }
                    }
                }
                .padding(.leading, 6)
            }

            HStack(spacing: 6) {
                WincFileTypeIcon(fileName: file.fileName, isDark: palette.isDark)

                HStack(spacing: 5) {
                    Text(file.fileName)
                        .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(palette.statusColor(for: file.status))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if showParentDir, let dir = file.parentDir {
                        Text(dir)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textDim)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if file.isBinary {
                    Text(String(localized: "BIN"))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.textDim)
                } else {
                    HStack(spacing: 4) {
                        if file.additions > 0 {
                            Text("+\(file.additions)")
                                .foregroundStyle(palette.gitAdded)
                        }
                        if file.deletions > 0 {
                            Text("-\(file.deletions)")
                                .foregroundStyle(palette.gitDeleted)
                        }
                    }
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .fixedSize()

                    WincDiffstatBar(
                        additions: file.additions,
                        deletions: file.deletions,
                        palette: palette
                    )
                }
            }
            .padding(.leading, depth > 0 ? 4 : 8)
            .padding(.trailing, 8)
        }
        .frame(height: 25)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(
                    isSelected
                        ? (isFileListFocused ? palette.selectedBg : palette.selectedBg.opacity(0.65))
                        : (isHovered ? palette.hoverBg : Color.clear)
                )
        )
        .contentShape(Rectangle())
        .gesture(
            TapGesture(count: 2)
                .onEnded { onOpenDiff() }
                .exclusively(before: TapGesture(count: 1).onEnded { onSelect() })
        )
        .onHover { isHovered = $0 }
        .help(file.oldPath.map { "\($0) → \(file.path)" } ?? file.path)
    }
}

/// Simple wrapping flow layout for ref badges in the commit details header.
private struct WincWrappingFlowLayout: Layout {
    var spacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineH: CGFloat = 0
        var usedW: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > maxW {
                x = 0
                y += lineH + spacing
                lineH = 0
            }
            x += sz.width + spacing
            usedW = max(usedW, x - spacing)
            lineH = max(lineH, sz.height)
        }
        return CGSize(width: min(usedW, maxW), height: y + lineH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineH: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if x > bounds.minX && x + sz.width > bounds.maxX {
                x = bounds.minX
                y += lineH + spacing
                lineH = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing
            lineH = max(lineH, sz.height)
        }
    }
}
