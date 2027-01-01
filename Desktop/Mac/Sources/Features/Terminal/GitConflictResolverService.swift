import Foundation

/// Detailed classification of a Git unmerged conflict status (`XY` porcelain code).
enum GitConflictKind: Equatable, Sendable {
    case bothModified      // UU
    case bothAdded         // AA
    case bothDeleted       // DD
    case addedByUs         // AU
    case addedByThem       // UA
    case deletedByUs       // DU
    case deletedByThem     // UD
    case generic           // fallback (e.g. lingering conflict markers)

    init(porcelainStatus: String) {
        switch porcelainStatus.trimmingCharacters(in: .whitespaces) {
        case "UU": self = .bothModified
        case "AA": self = .bothAdded
        case "DD": self = .bothDeleted
        case "AU": self = .addedByUs
        case "UA": self = .addedByThem
        case "DU": self = .deletedByUs
        case "UD": self = .deletedByThem
        default: self = .generic
        }
    }

    var isDeleteConflict: Bool {
        switch self {
        case .bothDeleted, .deletedByUs, .deletedByThem:
            return true
        default:
            return false
        }
    }

    var shortLabel: String {
        switch self {
        case .bothModified: String(localized: "Both Modified")
        case .bothAdded: String(localized: "Both Added")
        case .bothDeleted: String(localized: "Both Deleted")
        case .addedByUs: String(localized: "Added by Us")
        case .addedByThem: String(localized: "Added by Them")
        case .deletedByUs: String(localized: "Deleted by Us")
        case .deletedByThem: String(localized: "Deleted by Them")
        case .generic: String(localized: "Conflict")
        }
    }

    /// Whether Git's `:2:` (ours) stage represents a deleted file.
    var oursIsDeleted: Bool {
        self == .deletedByUs || self == .bothDeleted
    }

    /// Whether Git's `:3:` (theirs) stage represents a deleted file.
    var theirsIsDeleted: Bool {
        self == .deletedByThem || self == .bothDeleted
    }
}

/// Descriptive labels for the Left (Ours / `:2:`) and Right (Theirs / `:3:`) panes,
/// automatically accounting for Git's reversed stage semantics during rebase.
struct GitConflictSideLabels: Equatable, Sendable {
    let leftTitle: String
    let leftSubtitle: String?
    let rightTitle: String
    let rightSubtitle: String?
    let centerTitle: String
}

/// Loaded conflict payload for one file, ready to be displayed in the 3-way merge window
/// or a delete/binary/large-file resolution view.
enum GitLoadedConflictContent: Equatable, Sendable {
    case textThreeWay(
        baseBytes: Data,
        oursBytes: Data,
        theirsBytes: Data,
        labels: GitConflictSideLabels,
        workingTreeHasMarkers: Bool
    )
    case deleteConflict(
        kind: GitConflictKind,
        labels: GitConflictSideLabels,
        oursPreview: String?,
        theirsPreview: String?,
        isBinary: Bool
    )
    case binaryOrTooLarge(
        reason: BinaryOrLargeReason,
        labels: GitConflictSideLabels,
        oursBytes: Int?,
        theirsBytes: Int?,
        workingTreeBytes: Int?
    )

    enum BinaryOrLargeReason: Equatable, Sendable {
        case binary
        case tooLarge(maxBytes: Int)
    }
}

/// Stateless service for loading 3-way conflict blobs (`:1:`, `:2:`, `:3:`) and executing
/// Git conflict resolution commands on both local and SSH remote repositories.
enum GitConflictResolverService {
    /// Hard cap per side for interactive 3-way text merge to keep memory and diff latency bounded.
    static let maxTextMergeBytes = 4 * 1024 * 1024

    // MARK: - Loading

    nonisolated static func loadConflict(
        worktreeRoot: String,
        repoRelativePath: String,
        porcelainStatus: String,
        branch: String?,
        operation: GitOperationState?,
        remoteEndpoint: RemoteWorkspaceEndpoint?
    ) -> GitLoadedConflictContent {
        RemoteGitExecutionContext.$endpoint.withValue(remoteEndpoint) {
            let kind = GitConflictKind(porcelainStatus: porcelainStatus)
            let labels = resolveSideLabels(
                worktreeRoot: worktreeRoot,
                branch: branch,
                operation: operation
            )

            // Inspect blob sizes first so we never read huge binary files into memory.
            let baseSize = blobSize(spec: ":1:\(repoRelativePath)", cwd: worktreeRoot)
            let oursSize = blobSize(spec: ":2:\(repoRelativePath)", cwd: worktreeRoot)
            let theirsSize = blobSize(spec: ":3:\(repoRelativePath)", cwd: worktreeRoot)
            let workingData = readWorkingTreeFile(
                worktreeRoot: worktreeRoot,
                repoRelativePath: repoRelativePath,
                remoteEndpoint: remoteEndpoint,
                maxBytes: maxTextMergeBytes + 1
            )
            let workingSize = workingData?.count

            let oversized = [baseSize, oursSize, theirsSize, workingSize]
                .compactMap { $0 }
                .contains { $0 > maxTextMergeBytes }
            if oversized {
                return .binaryOrTooLarge(
                    reason: .tooLarge(maxBytes: maxTextMergeBytes),
                    labels: labels,
                    oursBytes: oursSize,
                    theirsBytes: theirsSize,
                    workingTreeBytes: workingSize
                )
            }

            let baseData = baseSize != nil ? ChangesSidebarModel.runData(["show", ":1:\(repoRelativePath)"], cwd: worktreeRoot) : nil
            let oursData = oursSize != nil ? ChangesSidebarModel.runData(["show", ":2:\(repoRelativePath)"], cwd: worktreeRoot) : nil
            let theirsData = theirsSize != nil ? ChangesSidebarModel.runData(["show", ":3:\(repoRelativePath)"], cwd: worktreeRoot) : nil

            let anyBinary = [baseData, oursData, theirsData, workingData]
                .compactMap { $0 }
                .contains(where: Self.looksBinary)

            if kind.isDeleteConflict {
                let oursPreview = (!anyBinary && oursData != nil)
                    ? decodeTextPreview(oursData!, limit: 128 * 1024)
                    : nil
                let theirsPreview = (!anyBinary && theirsData != nil)
                    ? decodeTextPreview(theirsData!, limit: 128 * 1024)
                    : nil
                return .deleteConflict(
                    kind: kind,
                    labels: labels,
                    oursPreview: oursPreview,
                    theirsPreview: theirsPreview,
                    isBinary: anyBinary
                )
            }

            if anyBinary {
                return .binaryOrTooLarge(
                    reason: .binary,
                    labels: labels,
                    oursBytes: oursData?.count ?? oursSize,
                    theirsBytes: theirsData?.count ?? theirsSize,
                    workingTreeBytes: workingData?.count ?? workingSize
                )
            }

            let workingText = workingData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let workingHasMarkers = workingText.contains("<<<<<<<")

            if oursData != nil || theirsData != nil {
                return .textThreeWay(
                    baseBytes: baseData ?? Data(),
                    oursBytes: oursData ?? Data(),
                    theirsBytes: theirsData ?? Data(),
                    labels: labels,
                    workingTreeHasMarkers: workingHasMarkers
                )
            }

            // Fallback: reconstruct 3 sides from working tree conflict markers.
            let extracted = ThreeWayMergeDocument.extractSidesFromConflictMarkers(workingText)
            return .textThreeWay(
                baseBytes: Data(extracted.base.utf8),
                oursBytes: Data(extracted.ours.utf8),
                theirsBytes: Data(extracted.theirs.utf8),
                labels: labels,
                workingTreeHasMarkers: workingHasMarkers
            )
        }
    }

    // MARK: - Resolution Actions

    /// Writes resolved UTF-8 content to the working tree (local or remote SSH) and runs `git add`.
    nonisolated static func applyMergedText(
        _ text: String,
        worktreeRoot: String,
        repoRelativePath: String,
        remoteEndpoint: RemoteWorkspaceEndpoint?
    ) -> Result<Void, GitConflictActionError> {
        RemoteGitExecutionContext.$endpoint.withValue(remoteEndpoint) {
            let data = Data(text.utf8)
            if let remote = remoteEndpoint {
                let targetPath = URL(fileURLWithPath: worktreeRoot, isDirectory: true)
                    .appendingPathComponent(repoRelativePath)
                    .path(percentEncoded: false)
                let writeResult = RemoteWorkspaceFS.writeFileAtomic(
                    path: targetPath,
                    data: data,
                    endpoint: remote,
                    expectedMtime: nil
                )
                switch writeResult {
                case .saved:
                    break
                case .conflict:
                    return .failure(GitConflictActionError(
                        message: String(localized: "Remote file changed while saving")
                    ))
                case .failed(let msg):
                    return .failure(GitConflictActionError(message: msg))
                }
            } else {
                let url = URL(fileURLWithPath: worktreeRoot, isDirectory: true)
                    .appendingPathComponent(repoRelativePath)
                do {
                    try FileManager.default.createDirectory(
                        at: url.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try data.write(to: url, options: .atomic)
                } catch {
                    return .failure(GitConflictActionError(message: error.localizedDescription))
                }
            }

            let stage = ChangesSidebarModel.runWithStderr(["add", "--", repoRelativePath], cwd: worktreeRoot)
            if stage.status != 0 {
                return .failure(GitConflictActionError(
                    message: stage.stderr.isEmpty ? String(localized: "Failed to stage resolved file") : stage.stderr
                ))
            }
            return .success(())
        }
    }

    /// Accepts Ours (`:2:`) for the entire file and stages the resolution.
    /// For `DU` / `DD` where Ours deleted the file, removes it with `git rm`.
    nonisolated static func acceptOurs(
        worktreeRoot: String,
        repoRelativePath: String,
        porcelainStatus: String,
        remoteEndpoint: RemoteWorkspaceEndpoint?
    ) -> Result<Void, GitConflictActionError> {
        let kind = GitConflictKind(porcelainStatus: porcelainStatus)
        if kind.oursIsDeleted {
            return deleteConflictedFile(
                worktreeRoot: worktreeRoot,
                repoRelativePath: repoRelativePath,
                remoteEndpoint: remoteEndpoint
            )
        }
        return RemoteGitExecutionContext.$endpoint.withValue(remoteEndpoint) {
            let checkout = ChangesSidebarModel.runWithStderr(
                ["checkout", "--ours", "--", repoRelativePath],
                cwd: worktreeRoot
            )
            if checkout.status != 0 {
                return .failure(GitConflictActionError(
                    message: checkout.stderr.isEmpty ? String(localized: "Failed to accept yours") : checkout.stderr
                ))
            }
            let add = ChangesSidebarModel.runWithStderr(["add", "--", repoRelativePath], cwd: worktreeRoot)
            if add.status != 0 {
                return .failure(GitConflictActionError(
                    message: add.stderr.isEmpty ? String(localized: "Failed to stage resolved file") : add.stderr
                ))
            }
            return .success(())
        }
    }

    /// Accepts Theirs (`:3:`) for the entire file and stages the resolution.
    /// For `UD` / `DD` where Theirs deleted the file, removes it with `git rm`.
    nonisolated static func acceptTheirs(
        worktreeRoot: String,
        repoRelativePath: String,
        porcelainStatus: String,
        remoteEndpoint: RemoteWorkspaceEndpoint?
    ) -> Result<Void, GitConflictActionError> {
        let kind = GitConflictKind(porcelainStatus: porcelainStatus)
        if kind.theirsIsDeleted {
            return deleteConflictedFile(
                worktreeRoot: worktreeRoot,
                repoRelativePath: repoRelativePath,
                remoteEndpoint: remoteEndpoint
            )
        }
        return RemoteGitExecutionContext.$endpoint.withValue(remoteEndpoint) {
            let checkout = ChangesSidebarModel.runWithStderr(
                ["checkout", "--theirs", "--", repoRelativePath],
                cwd: worktreeRoot
            )
            if checkout.status != 0 {
                return .failure(GitConflictActionError(
                    message: checkout.stderr.isEmpty ? String(localized: "Failed to accept theirs") : checkout.stderr
                ))
            }
            let add = ChangesSidebarModel.runWithStderr(["add", "--", repoRelativePath], cwd: worktreeRoot)
            if add.status != 0 {
                return .failure(GitConflictActionError(
                    message: add.stderr.isEmpty ? String(localized: "Failed to stage resolved file") : add.stderr
                ))
            }
            return .success(())
        }
    }

    /// Removes a conflicted file (used for delete conflicts such as `DU`, `UD`, `DD`).
    nonisolated static func deleteConflictedFile(
        worktreeRoot: String,
        repoRelativePath: String,
        remoteEndpoint: RemoteWorkspaceEndpoint?
    ) -> Result<Void, GitConflictActionError> {
        RemoteGitExecutionContext.$endpoint.withValue(remoteEndpoint) {
            let rm = ChangesSidebarModel.runWithStderr(["rm", "-f", "--", repoRelativePath], cwd: worktreeRoot)
            if rm.status != 0 {
                return .failure(GitConflictActionError(
                    message: rm.stderr.isEmpty ? String(localized: "Failed to remove conflicted file") : rm.stderr
                ))
            }
            return .success(())
        }
    }

    /// Stages the current working tree version as resolved (`git add`, or `git rm` if deleted on disk).
    nonisolated static func markAsResolved(
        worktreeRoot: String,
        repoRelativePath: String,
        porcelainStatus: String,
        remoteEndpoint: RemoteWorkspaceEndpoint?
    ) -> Result<Void, GitConflictActionError> {
        let kind = GitConflictKind(porcelainStatus: porcelainStatus)
        if kind == .bothDeleted {
            return deleteConflictedFile(
                worktreeRoot: worktreeRoot,
                repoRelativePath: repoRelativePath,
                remoteEndpoint: remoteEndpoint
            )
        }
        return RemoteGitExecutionContext.$endpoint.withValue(remoteEndpoint) {
            let add = ChangesSidebarModel.runWithStderr(["add", "--", repoRelativePath], cwd: worktreeRoot)
            if add.status != 0 {
                return .failure(GitConflictActionError(
                    message: add.stderr.isEmpty ? String(localized: "Failed to mark file as resolved") : add.stderr
                ))
            }
            return .success(())
        }
    }

    // MARK: - Private Helpers

    nonisolated private static func resolveSideLabels(
        worktreeRoot: String,
        branch: String?,
        operation: GitOperationState?
    ) -> GitConflictSideLabels {
        let headName = branch?.isEmpty == false ? branch : describeRef("HEAD", cwd: worktreeRoot)
        switch operation {
        case .rebase:
            // During rebase, Git's `:2:` (ours) is the upstream/onto branch and `:3:` (theirs)
            // is the local commit being replayed. Label explicitly so users never confuse them.
            let incoming = describeRef("REBASE_HEAD", cwd: worktreeRoot)
            return GitConflictSideLabels(
                leftTitle: String(localized: "Onto / Upstream (Ours)"),
                leftSubtitle: headName,
                rightTitle: String(localized: "Replaying Commit (Theirs)"),
                rightSubtitle: incoming,
                centerTitle: String(localized: "Merge Result")
            )
        case .cherryPick:
            let incoming = describeRef("CHERRY_PICK_HEAD", cwd: worktreeRoot)
            return GitConflictSideLabels(
                leftTitle: String(localized: "Local Changes (Yours)"),
                leftSubtitle: headName,
                rightTitle: String(localized: "Cherry-Pick (Theirs)"),
                rightSubtitle: incoming,
                centerTitle: String(localized: "Merge Result")
            )
        case .revert:
            let incoming = describeRef("REVERT_HEAD", cwd: worktreeRoot)
            return GitConflictSideLabels(
                leftTitle: String(localized: "Local Changes (Yours)"),
                leftSubtitle: headName,
                rightTitle: String(localized: "Revert (Theirs)"),
                rightSubtitle: incoming,
                centerTitle: String(localized: "Merge Result")
            )
        case .merge, .none:
            let incoming = describeRef("MERGE_HEAD", cwd: worktreeRoot)
            return GitConflictSideLabels(
                leftTitle: String(localized: "Local Changes (Yours)"),
                leftSubtitle: headName,
                rightTitle: String(localized: "Incoming Changes (Theirs)"),
                rightSubtitle: incoming,
                centerTitle: String(localized: "Merge Result")
            )
        }
    }

    nonisolated private static func describeRef(_ ref: String, cwd: String) -> String? {
        if let name = ChangesSidebarModel.run(["name-rev", "--name-only", "--no-undefined", ref], cwd: cwd)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        if let short = ChangesSidebarModel.run(["rev-parse", "--short", ref], cwd: cwd)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !short.isEmpty {
            return short
        }
        return nil
    }

    nonisolated private static func blobSize(spec: String, cwd: String) -> Int? {
        guard let raw = ChangesSidebarModel.run(["cat-file", "-s", spec], cwd: cwd)?
            .trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        return Int(raw)
    }

    nonisolated private static func readWorkingTreeFile(
        worktreeRoot: String,
        repoRelativePath: String,
        remoteEndpoint: RemoteWorkspaceEndpoint?,
        maxBytes: Int
    ) -> Data? {
        if let remote = remoteEndpoint {
            let path = URL(fileURLWithPath: worktreeRoot, isDirectory: true)
                .appendingPathComponent(repoRelativePath)
                .path(percentEncoded: false)
            return RemoteWorkspaceFS.readFile(path: path, endpoint: remote, maxBytes: maxBytes)
        }
        let url = URL(fileURLWithPath: worktreeRoot, isDirectory: true)
            .appendingPathComponent(repoRelativePath)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: maxBytes)
    }

    nonisolated private static func looksBinary(_ data: Data) -> Bool {
        let sampleLen = min(data.count, 8192)
        guard sampleLen > 0 else { return false }
        return data.prefix(sampleLen).contains(0)
    }

    nonisolated private static func decodeTextPreview(_ data: Data, limit: Int) -> String {
        let slice = data.count > limit ? Data(data.prefix(limit)) : data
        let text = String(data: slice, encoding: .utf8) ?? String(bytes: slice, encoding: .isoLatin1) ?? ""
        if data.count > limit {
            return text + "\n…"
        }
        return text
    }
}

struct GitConflictActionError: Error, LocalizedError, Equatable, Sendable {
    let message: String
    var errorDescription: String? { message }
}
