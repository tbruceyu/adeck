import AdeckCore
import AppKit
import CoreServices
import SwiftUI

/// One changed path reported by `git status --porcelain=v1`.
struct GitChangedFile: Identifiable, Equatable, Sendable {
    /// Path displayed inside the project section (relative to the project root).
    let path: String
    /// Two-letter XY status (e.g. " M", "A ", "??").
    let status: String
    /// Path relative to the git worktree root, used when running `git diff`.
    let repoRelativePath: String
    /// Per-file line additions from `git diff --numstat`.
    let additions: Int
    /// Per-file line deletions from `git diff --numstat`.
    let deletions: Int

    init(
        path: String,
        status: String,
        repoRelativePath: String? = nil,
        additions: Int = 0,
        deletions: Int = 0
    ) {
        self.path = path
        self.status = status
        self.repoRelativePath = repoRelativePath ?? path
        self.additions = additions
        self.deletions = deletions
    }

    var id: String { path }

    var fileName: String {
        (path as NSString).lastPathComponent
    }

    var parentDirectory: String? {
        let dir = (path as NSString).deletingLastPathComponent
        return (dir.isEmpty || dir == ".") ? nil : dir
    }

    /// Compact Winc-style parent directory (e.g. `.../main/res/values` or `.../live`)
    /// so deep paths stay readable right next to the filename.
    var compactParentDirectory: String? {
        guard let dir = parentDirectory else { return nil }
        let components = dir.split(separator: "/")
        if components.count <= 2 {
            return dir
        }
        let tail = components.suffix(3).joined(separator: "/")
        if tail.count > 26 && components.count > 1 {
            return ".../" + components.suffix(2).joined(separator: "/")
        }
        return ".../" + tail
    }

    /// First porcelain column (index / staging area).
    var indexStatus: Character {
        status.first ?? " "
    }

    /// Second porcelain column (working tree).
    var worktreeStatus: Character {
        status.count > 1 ? status[status.index(after: status.startIndex)] : " "
    }

    var isUntracked: Bool {
        status == "??"
    }

    var isConflict: Bool {
        diffReviewStatus == .conflict
    }

    /// Whether the file has staged changes in the git index.
    var isStaged: Bool {
        !isUntracked && indexStatus != " " && indexStatus != "?"
    }

    /// Whether the file has unstaged changes in the working tree.
    var hasUnstaged: Bool {
        isUntracked || (worktreeStatus != " " && worktreeStatus != "?")
    }

    /// Single-letter Winc status badge (`M`, `A`, `D`, `R`, `C`, `U`, `!`).
    var wincStatusLetter: String {
        if isUntracked { return "U" }
        switch diffReviewStatus {
        case .modified, .changed: return "M"
        case .added: return "A"
        case .new: return "U"
        case .deleted: return "D"
        case .renamed: return "R"
        case .copied: return "C"
        case .conflict: return "!"
        }
    }

    var diffReviewStatus: DiffReviewFileStatus {
        switch status.trimmingCharacters(in: .whitespaces) {
        case "??": .new
        case "M", "MM", "AM": .modified
        case "A": .added
        case "D": .deleted
        case "R": .renamed
        case "C": .copied
        case "U", "UU", "AA", "DD", "AU", "UA", "DU", "UD": .conflict
        default: .changed
        }
    }

    var tint: Color { diffReviewStatus.tint }
}

/// One stash entry returned by `git stash list`.
struct GitStashItem: Identifiable, Equatable, Sendable {
    let index: Int
    let oid: String
    let message: String
    let branch: String?
    let relativeTime: String

    var id: String { "\(index)::\(oid)" }
    var ref: String { "stash@{\(index)}" }
}

/// One commit summary entry returned by `git log`.
struct GitCommitLogItem: Identifiable, Equatable, Sendable {
    let oid: String
    let shortOid: String
    let subject: String
    let author: String
    let relativeTime: String

    var id: String { oid }
}

/// One local or remote branch entry displayed in the Winc-style branch picker.
struct GitPickerBranchItem: Identifiable, Equatable, Hashable, Sendable {
    let name: String
    let isRemote: Bool
    let isCurrent: Bool
    let upstream: String?
    let ahead: Int
    let behind: Int
    let commitTimestamp: TimeInterval

    var id: String { "\(isRemote ? "remote" : "local")::\(name)" }

    /// Short local branch name (strips the leading `<remote>/` prefix for remote refs).
    var localName: String {
        guard isRemote, let slash = name.firstIndex(of: "/") else { return name }
        return String(name[name.index(after: slash)...])
    }
}

/// Snapshot of local branches, remote branches, and tags for the branch picker.
struct GitBranchPickerSnapshot: Equatable, Sendable {
    let locals: [GitPickerBranchItem]
    let remotes: [GitPickerBranchItem]
    let tags: [String]
    let hasRemote: Bool

    static let empty = GitBranchPickerSnapshot(locals: [], remotes: [], tags: [], hasRemote: false)
}

/// Describes the next remote sync action for a repository, matching Winc's `SyncState`.
enum GitSyncActionState: Equatable, Sendable {
    case push(Int)
    case pull(Int)
    case both(ahead: Int, behind: Int)
    case publish
    case inSync
    case noRemote
}

/// Active multi-step Git operation detected from `.git` metadata markers,
/// matching Winc's `Operation` enum.
enum GitOperationState: Equatable, Sendable {
    case merge
    case rebase(current: Int?, total: Int?)
    case cherryPick
    case revert

    var label: String {
        switch self {
        case .merge:
            return String(localized: "Merge in progress")
        case .rebase(let current, let total):
            if let current, let total, total > 0 {
                return String(format: String(localized: "Rebase %lld/%lld"), current, total)
            }
            return String(localized: "Rebase in progress")
        case .cherryPick:
            return String(localized: "Cherry-pick in progress")
        case .revert:
            return String(localized: "Revert in progress")
        }
    }

    var canSkip: Bool {
        switch self {
        case .merge: false
        case .rebase, .cherryPick, .revert: true
        }
    }

    var gitSubcommand: String {
        switch self {
        case .merge: "merge"
        case .rebase: "rebase"
        case .cherryPick: "cherry-pick"
        case .revert: "revert"
        }
    }

    var continueButtonTitle: String {
        switch self {
        case .merge: String(localized: "Continue Merge")
        case .rebase: String(localized: "Continue Rebase")
        case .cherryPick: String(localized: "Continue Cherry-Pick")
        case .revert: String(localized: "Continue Revert")
        }
    }
}

/// Precomputed Git status lookup table for the File Tree sidebar (O(1) per visible row).
struct FileTreeGitState: Equatable, Sendable {
    let statusByAbsolutePath: [String: GitChangedFile]
    let dirtyDirectoryAbsolutePaths: Set<String>
    let ignoredAbsolutePaths: Set<String>

    static let empty = FileTreeGitState(
        statusByAbsolutePath: [:],
        dirtyDirectoryAbsolutePaths: [],
        ignoredAbsolutePaths: []
    )

    func status(forAbsolutePath path: String) -> GitChangedFile? {
        statusByAbsolutePath[path]
    }

    func isDirectoryDirty(absolutePath path: String) -> Bool {
        dirtyDirectoryAbsolutePaths.contains(path)
    }

    func isIgnored(absolutePath path: String) -> Bool {
        if ignoredAbsolutePaths.contains(path) { return true }
        // Check ancestor directories (since `--ignored=matching` reports ignored folders directly).
        var current = (path as NSString).deletingLastPathComponent
        while !current.isEmpty && current != "/" {
            if ignoredAbsolutePaths.contains(current) { return true }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { break }
            current = parent
        }
        return false
    }
}

/// Git working-tree scan for one workspace project (current directory or sub-project).
struct GitRemoteItem: Identifiable, Equatable, Hashable, Sendable {
    let name: String
    let url: String

    var id: String { name }
}

struct GitWorktreeItem: Identifiable, Equatable, Hashable, Sendable {
    let path: String
    let name: String
    let headOid: String?
    let branch: String?
    let isCurrent: Bool
    let isLocked: Bool
    let isMissing: Bool
    let isBare: Bool
    let isMain: Bool
    let isDaemonManaged: Bool

    init(
        path: String,
        name: String,
        headOid: String?,
        branch: String?,
        isCurrent: Bool,
        isLocked: Bool,
        isMissing: Bool,
        isBare: Bool,
        isMain: Bool = false,
        isDaemonManaged: Bool = false
    ) {
        self.path = path
        self.name = name
        self.headOid = headOid
        self.branch = branch
        self.isCurrent = isCurrent
        self.isLocked = isLocked
        self.isMissing = isMissing
        self.isBare = isBare
        self.isMain = isMain
        self.isDaemonManaged = isDaemonManaged
    }

    var id: String { path }
}

struct GitLastCommitInfo: Equatable, Sendable {
    let oid: String
    let shortOid: String
    let subject: String
    let fullMessage: String
    let relativeTime: String
    let isUnpushed: Bool
}

enum GitIgnorePatternKind: Sendable {
    case exactFile
    case fileExtension(String)
    case parentDirectory(String)
}

struct WincGitOutputEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let timestamp: Date
    let cwd: String
    let command: String
    let exitCode: Int32
    let stdout: String
    let stderr: String

    var repoName: String {
        URL(fileURLWithPath: cwd).lastPathComponent
    }
}

@MainActor
final class WincGitOutputLog: ObservableObject {
    static let shared = WincGitOutputLog()
    @Published private(set) var entries: [WincGitOutputEntry] = []

    private let maxEntries = 200

    func record(
        cwd: String,
        arguments: [String],
        exitCode: Int32,
        stdout: String,
        stderr: String
    ) {
        let cmd = "git " + arguments.map { arg in
            arg.contains(" ") ? "\"\(arg)\"" : arg
        }.joined(separator: " ")
        let entry = WincGitOutputEntry(
            timestamp: Date(),
            cwd: cwd,
            command: cmd,
            exitCode: exitCode,
            stdout: stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            stderr: stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
    }

    func clear() {
        entries.removeAll()
    }
}

struct ProjectChangesScan: Identifiable, Equatable, Sendable {
    let project: WorkspaceProject
    let relativeDisplayPath: String
    let isRepo: Bool
    let branch: String?
    let files: [GitChangedFile]
    let worktreeRoot: String?
    let gitDirectory: String?
    let ahead: Int
    let behind: Int
    let hasUpstream: Bool
    let upstreamName: String?
    let hasRemote: Bool
    let stashes: [GitStashItem]
    let isTruncated: Bool
    let operation: GitOperationState?
    let ignoredPaths: Set<String>
    let unresolvedConflictPaths: Set<String>
    let remotes: [GitRemoteItem]
    let worktrees: [GitWorktreeItem]
    let tags: [String]
    let lastCommit: GitLastCommitInfo?
    let recentCommits: [GitCommitLogItem]

    init(
        project: WorkspaceProject,
        relativeDisplayPath: String,
        isRepo: Bool,
        branch: String?,
        files: [GitChangedFile],
        worktreeRoot: String?,
        gitDirectory: String?,
        ahead: Int = 0,
        behind: Int = 0,
        hasUpstream: Bool = false,
        upstreamName: String? = nil,
        hasRemote: Bool = false,
        stashes: [GitStashItem] = [],
        isTruncated: Bool = false,
        operation: GitOperationState? = nil,
        ignoredPaths: Set<String> = [],
        unresolvedConflictPaths: Set<String> = [],
        remotes: [GitRemoteItem] = [],
        worktrees: [GitWorktreeItem] = [],
        tags: [String] = [],
        lastCommit: GitLastCommitInfo? = nil,
        recentCommits: [GitCommitLogItem] = []
    ) {
        self.project = project
        self.relativeDisplayPath = relativeDisplayPath
        self.isRepo = isRepo
        self.branch = branch
        self.files = files
        self.worktreeRoot = worktreeRoot
        self.gitDirectory = gitDirectory
        self.ahead = ahead
        self.behind = behind
        self.hasUpstream = hasUpstream
        self.upstreamName = upstreamName
        self.hasRemote = hasRemote
        self.stashes = stashes
        self.isTruncated = isTruncated
        self.operation = operation
        self.ignoredPaths = ignoredPaths
        self.unresolvedConflictPaths = unresolvedConflictPaths
        self.remotes = remotes
        self.worktrees = worktrees
        self.tags = tags
        self.lastCommit = lastCommit
        self.recentCommits = recentCommits
    }

    var id: String { project.id }

    var trackedChanges: [GitChangedFile] {
        files.filter { !$0.isUntracked }
    }

    var untrackedFiles: [GitChangedFile] {
        files.filter(\.isUntracked)
    }

    var totalAdditions: Int {
        files.reduce(0) { $0 + $1.additions }
    }

    var totalDeletions: Int {
        files.reduce(0) { $0 + $1.deletions }
    }

    var syncState: GitSyncActionState {
        guard isRepo else { return .noRemote }
        if !hasRemote { return .noRemote }
        if !hasUpstream {
            guard let branch, !branch.isEmpty, branch != "HEAD" else { return .inSync }
            return .publish
        }
        if ahead > 0 && behind > 0 { return .both(ahead: ahead, behind: behind) }
        if behind > 0 { return .pull(behind) }
        if ahead > 0 { return .push(ahead) }
        return .inSync
    }
}

/// Backs the "Changes" tab and live-syncs with `DiffReviewWindow`: git working-tree
/// changes, staging checkboxes, branch switching, remote sync, stashes, and history
/// for the focused terminal's directory and any configured `.adeck/sub_projects.conf`
/// sub-projects.
@MainActor
final class ChangesSidebarModel: ObservableObject {
    @Published private(set) var isGitRepository = true
    @Published private(set) var branch: String?
    @Published private(set) var files: [GitChangedFile] = []
    @Published private(set) var didScan = false
    @Published private(set) var isMultiProject = false
    @Published private(set) var projectScans: [ProjectChangesScan] = []
    @Published private(set) var fileTreeGitState: FileTreeGitState = .empty
    @Published private(set) var isRefreshing = false
    @Published private(set) var syncingRepoIDs: Set<String> = []
    @Published private(set) var syncSucceededRepoIDs: Set<String> = []
    @Published var selectedEntryID: String?
    @Published var toastMessage: String?
    @Published var toastIsError = false
    @Published var focusedProjectID: String?

    /// Hard cap on changed/ignored entries parsed from `git status`, matching Winc's `STATUS_LIMIT`.
    nonisolated static let statusLimit = 10_000
    /// Per-command timeout for `git status`, matching Winc's `STATUS_TIMEOUT`.
    nonisolated static let statusTimeoutSeconds: TimeInterval = 30.0

    private var directoryURL: URL?
    private var worktreeRoot: String?
    private var scanTask: Task<Void, Never>?
    private var activeScanToken: GitScanCancellationToken?
    private var deferredScanTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var openCommitDiffTask: Task<Void, Never>?
    private var watcher: ChangesDirectoryWatcher?
    private var configWatcher: WorkspaceSubProjectsWatcher?
    private var watchedPaths: [String] = []
    private let eventCoalescer = BoundedEventCoalescer(
        delay: .milliseconds(350), maximumDelay: .milliseconds(1500))
    private var scanGeneration = 0
    private var scanInFlight = false
    private var scanPending = false
    private var scanPendingForce = false
    private var lastScanDuration: TimeInterval = 0
    private var activeObservers: Set<String> = []
    var isVisible: Bool { !activeObservers.isEmpty }
    var isObserving: Bool { isVisible }
    private var recentBranchesByRepo: [String: [String]] = [:]
    private var worktreeChangeObserver: NSObjectProtocol?

    init() {
        worktreeChangeObserver = NotificationCenter.default.addObserver(
            forName: .adeckGitWorktreesDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible else { return }
                self.requestScan(force: true)
            }
        }
    }

    func recentBranches(for section: ProjectChangesScan) -> [String] {
        recentBranchesByRepo[section.worktreeRoot ?? section.id] ?? []
    }

    private func recordRecentBranch(_ branchName: String, for section: ProjectChangesScan) {
        let key = section.worktreeRoot ?? section.id
        var list = recentBranchesByRepo[key] ?? []
        list.removeAll { $0 == branchName }
        list.insert(branchName, at: 0)
        if list.count > 12 {
            list = Array(list.prefix(12))
        }
        recentBranchesByRepo[key] = list
    }

    var totalChangedFiles: Int {
        if isMultiProject {
            return projectScans.reduce(0) { $0 + $1.files.count }
        }
        return files.count
    }

    var primaryScan: ProjectChangesScan? {
        projectScans.first
    }

    /// Returns the currently focused repository scan (single repo or selected subrepo).
    var activeScan: ProjectChangesScan? {
        if let focusedProjectID,
           let matched = projectScans.first(where: { $0.id == focusedProjectID }) {
            return matched
        }
        return projectScans.first
    }

    deinit {
        activeScanToken?.cancel()
        scanTask?.cancel()
        deferredScanTask?.cancel()
        toastTask?.cancel()
        remotePollTask?.cancel()
        for obs in remoteObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        if let worktreeChangeObserver {
            NotificationCenter.default.removeObserver(worktreeChangeObserver)
        }
        let coalescer = eventCoalescer
        let watcher = watcher
        let configWatcher = configWatcher
        Task { @MainActor in
            coalescer.cancel()
            watcher?.invalidate()
            configWatcher?.stop()
        }
    }

    /// Updates the SSH transport socket when another tab shares the same remote
    /// `(hostKey, port, remotePath)` without discarding loaded Git state.
    func refreshRemoteEndpointIfNeeded(_ endpoint: RemoteWorkspaceEndpoint) {
        guard let current = remoteEndpoint else {
            setTarget(.remote(endpoint))
            return
        }
        let sameProject = current.hostKey == endpoint.hostKey
            && current.port == endpoint.port
            && WorkspaceTargetResolver.normalizeRemotePath(current.remotePath)
                == WorkspaceTargetResolver.normalizeRemotePath(endpoint.remotePath)
        guard sameProject else {
            setTarget(.remote(endpoint))
            return
        }
        guard current != endpoint else { return }
        if !current.hasLiveControlSocket || endpoint.hasLiveControlSocket {
            remoteEndpoint = endpoint
            if isVisible && !didScan {
                startRemotePolling()
                requestScan()
            }
        }
    }

    @Published private(set) var remoteEndpoint: RemoteWorkspaceEndpoint?
    private var remotePollTask: Task<Void, Never>?
    private var remoteObservers: [NSObjectProtocol] = []

    func setTarget(_ target: WorkspaceTarget?) {
        switch target {
        case .remote(let endpoint):
            if remoteEndpoint == endpoint,
               directoryURL?.path(percentEncoded: false) == endpoint.remotePath {
                return
            }
            tearDownScanning()
            remoteEndpoint = endpoint
            directoryURL = URL(fileURLWithPath: endpoint.remotePath, isDirectory: true)
            worktreeRoot = nil
            focusedProjectID = nil
            selectedEntryID = nil
            if didScan { didScan = false }
            if branch != nil { branch = nil }
            if !files.isEmpty { files = [] }
            if !isGitRepository { isGitRepository = true }
            if isMultiProject { isMultiProject = false }
            if !projectScans.isEmpty { projectScans = [] }
            if fileTreeGitState != .empty { fileTreeGitState = .empty }
            if isVisible {
                startRemotePolling()
                requestScan()
            }
        case .local(let url):
            let wasRemote = remoteEndpoint != nil
            remoteEndpoint = nil
            if wasRemote {
                directoryURL = nil
            }
            setDirectory(url)
        case nil:
            let wasRemote = remoteEndpoint != nil
            remoteEndpoint = nil
            if wasRemote {
                directoryURL = nil
            }
            setDirectory(nil)
        }
    }

    private func startRemotePolling() {
        remotePollTask?.cancel()
        for obs in remoteObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        if let worktreeChangeObserver {
            NotificationCenter.default.removeObserver(worktreeChangeObserver)
        }
        remoteObservers = []
        guard remoteEndpoint != nil else { return }
        let center = NotificationCenter.default
        let channelObs = center.addObserver(
            forName: RemoteSSHChannelBroker.channelStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let sid = note.userInfo?["surfaceId"] as? String
            let connected = (note.userInfo?["connected"] as? Bool) ?? false
            guard connected else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isVisible, let endpoint = self.remoteEndpoint else { return }
                if let sid, sid != endpoint.surfaceId { return }
                self.requestScan()
            }
        }
        let stabilizeObs = center.addObserver(
            forName: RemoteSSHNetworkGuard.networkDidStabilizeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible, self.remoteEndpoint != nil, NSApp.isActive else { return }
                self.requestScan()
            }
        }
        let activeObs = center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible, self.remoteEndpoint != nil,
                      !RemoteSSHNetworkGuard.shared.shouldPauseRemotePolling else { return }
                self.requestScan()
            }
        }
        remoteObservers = [channelObs, stabilizeObs, activeObs]
        remotePollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let self, self.isVisible, self.remoteEndpoint != nil else { break }
                // Pause background SSH polling while VPN/network routes are transitioning
                // or while the app is inactive (e.g. toggling VPN in the menu bar) to avoid
                // sending packets into a churned routing table and triggering TCP RST.
                if RemoteSSHNetworkGuard.shared.shouldPauseRemotePolling || !NSApp.isActive {
                    continue
                }
                self.requestScan()
            }
        }
    }

    func setDirectory(_ url: URL?) {
        if url?.standardizedFileURL.path == directoryURL?.standardizedFileURL.path { return }
        tearDownScanning()
        directoryURL = url
        worktreeRoot = nil
        focusedProjectID = nil
        selectedEntryID = nil
        if didScan { didScan = false }
        if branch != nil { branch = nil }
        if !files.isEmpty { files = [] }
        if !isGitRepository { isGitRepository = true }
        if isMultiProject { isMultiProject = false }
        if !projectScans.isEmpty { projectScans = [] }
        if fileTreeGitState != .empty { fileTreeGitState = .empty }
        if isVisible {
            installConfigWatcher()
            requestScan()
        }
    }

    func startObserving(owner: String = "changes") {
        let wasVisible = isVisible
        activeObservers.insert(owner)
        guard !wasVisible else { return }
        if remoteEndpoint != nil {
            startRemotePolling()
        } else {
            installConfigWatcher()
        }
        requestScan()
    }

    func stopObserving(owner: String = "changes") {
        activeObservers.remove(owner)
        guard !isVisible else { return }
        tearDownScanning()
    }

    func openDiff(for file: GitChangedFile, over anchor: NSWindow?) {
        if isMultiProject,
           let section = projectScans.first(where: { $0.files.contains(file) }) {
            openDiff(for: file, in: section, over: anchor)
            return
        }
        guard let directoryURL else { return }
        let diffRoot = worktreeRoot ?? directoryURL.path
        let files = files
        let activeRemote = remoteEndpoint
        selectedEntryID = file.id
        let sourceTitle = branch.map {
            String(format: String(localized: "Git changes on %@"), $0)
        } ?? String(localized: "Git working tree")
        DiffReviewWindowController.shared.present(
            sourceTitle: sourceTitle,
            entries: files.map {
                DiffReviewEntry(
                    id: $0.id,
                    path: $0.path,
                    status: $0.diffReviewStatus,
                    initialContent: nil,
                    sourceLocation: DiffReviewSourceLocation(
                        diffRoot: diffRoot,
                        repoRelativePath: $0.repoRelativePath,
                        remoteEndpoint: activeRemote
                    )
                )
            },
            selectedID: file.id,
            loader: { entry in
                let root = entry.sourceLocation?.diffRoot ?? diffRoot
                let path = entry.sourceLocation?.repoRelativePath ?? entry.path
                let remote = entry.sourceLocation?.remoteEndpoint ?? activeRemote
                let patch = await Task.detached(priority: .utility) {
                    RemoteGitExecutionContext.$endpoint.withValue(remote) {
                        Self.diff(cwd: root, path: path, status: entry.status)
                    }
                }.value
                return DiffReviewContent(patch: patch)
            },
            onFileSaved: { [weak self] in
                self?.refresh()
            },
            liveChangesModel: self,
            over: anchor)
    }

    func openDiff(
        for file: GitChangedFile,
        in section: ProjectChangesScan,
        over anchor: NSWindow?
    ) {
        guard isMultiProject else {
            openDiff(for: file, over: anchor)
            return
        }
        let entries = Self.diffReviewEntries(from: projectScans)
        guard !entries.isEmpty else { return }

        let selectedID = Self.diffEntryID(sectionID: section.id, file: file)
        selectedEntryID = selectedID
        let fallbackRoot = section.worktreeRoot ?? section.project.path
        let changedProjectsCount = projectScans.count(where: { !$0.files.isEmpty })
        let sourceTitle = String(
            format: String(localized: "Git changes across %lld projects"),
            max(changedProjectsCount, 1)
        )

        DiffReviewWindowController.shared.present(
            sourceTitle: sourceTitle,
            entries: entries,
            selectedID: selectedID,
            loader: { entry in
                let root = entry.sourceLocation?.diffRoot ?? fallbackRoot
                let path = entry.sourceLocation?.repoRelativePath ?? entry.path
                let patch = await Task.detached(priority: .utility) {
                    Self.diff(cwd: root, path: path, status: entry.status)
                }.value
                return DiffReviewContent(patch: patch)
            },
            onFileSaved: { [weak self] in
                self?.refresh()
            },
            liveChangesModel: self,
            over: anchor
        )
    }

    /// Returns the diff-review entry ID for a file in a given project scan.
    func entryID(for file: GitChangedFile, in section: ProjectChangesScan) -> String {
        isMultiProject ? Self.diffEntryID(sectionID: section.id, file: file) : file.id
    }

    /// Builds up-to-date `DiffReviewEntry` list matching the current workspace state.
    func currentDiffReviewEntries() -> [DiffReviewEntry] {
        if isMultiProject {
            return Self.diffReviewEntries(from: projectScans)
        }
        guard let diffRoot = worktreeRoot ?? directoryURL?.path else { return [] }
        return files.map {
            DiffReviewEntry(
                id: $0.id,
                path: $0.path,
                status: $0.diffReviewStatus,
                initialContent: nil,
                sourceLocation: DiffReviewSourceLocation(
                    diffRoot: diffRoot,
                    repoRelativePath: $0.repoRelativePath
                )
            )
        }
    }

    /// Builds a clean source title for `DiffReviewWindow`.
    func currentDiffSourceTitle() -> String {
        if isMultiProject {
            let changedProjectsCount = projectScans.count(where: { !$0.files.isEmpty })
            return String(
                format: String(localized: "Git changes across %lld projects"),
                max(changedProjectsCount, 1)
            )
        }
        return branch.map {
            String(format: String(localized: "Git changes on %@"), $0)
        } ?? String(localized: "Git working tree")
    }

    nonisolated static func diffEntryID(sectionID: String, file: GitChangedFile) -> String {
        "\(sectionID)::\(file.repoRelativePath)"
    }

    nonisolated static func diffReviewEntries(
        from projectScans: [ProjectChangesScan]
    ) -> [DiffReviewEntry] {
        projectScans.flatMap { section -> [DiffReviewEntry] in
            guard !section.files.isEmpty else { return [] }
            let diffRoot = section.worktreeRoot ?? section.project.path
            let groupInfo = DiffReviewEntryGroupInfo(
                id: section.id,
                title: section.project.name,
                subtitle: section.branch,
                detailPath: section.relativeDisplayPath
            )
            return section.files.map { file in
                DiffReviewEntry(
                    id: diffEntryID(sectionID: section.id, file: file),
                    path: file.path,
                    status: file.diffReviewStatus,
                    initialContent: nil,
                    group: groupInfo,
                    sourceLocation: DiffReviewSourceLocation(
                        diffRoot: diffRoot,
                        repoRelativePath: file.repoRelativePath
                    )
                )
            }
        }
    }

    func refresh() {
        isRefreshing = true
        requestScan(force: true)
    }

    func flashToast(_ message: String, isError: Bool = false) {
        toastTask?.cancel()
        toastMessage = message
        toastIsError = isError
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(isError ? 4.0 : 2.2))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }

    // MARK: Interactive Git Operations (Stage / Unstage / Revert / Branch / Sync / Stash / History / Commit)

    func openFileInPreview(_ file: GitChangedFile, in section: ProjectChangesScan, over anchor: NSWindow?) {
        let root = section.worktreeRoot ?? section.project.path
        if let endpoint = remoteEndpoint {
            let remotePath = URL(fileURLWithPath: root)
                .appendingPathComponent(file.repoRelativePath)
                .path(percentEncoded: false)
            Task { @MainActor [weak self] in
                let result = await RemoteFileCache.shared.materialize(
                    remotePath: remotePath,
                    endpoint: endpoint
                )
                switch result {
                case .success(let materialized):
                    FilePreviewController.shared.present(
                        url: materialized.url,
                        over: anchor,
                        fallbackToSystemOpen: false
                    )
                case .failure(let error):
                    self?.flashToast(error.localizedDescription, isError: true)
                }
            }
            return
        }
        let url = URL(fileURLWithPath: root).appendingPathComponent(file.repoRelativePath)
        FilePreviewController.shared.present(url: url, over: anchor, fallbackToSystemOpen: true)
    }

    func revealInFinder(_ file: GitChangedFile, in section: ProjectChangesScan) {
        let root = section.worktreeRoot ?? section.project.path
        let url = URL(fileURLWithPath: root).appendingPathComponent(file.repoRelativePath)
        if remoteEndpoint != nil {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.path(percentEncoded: false), forType: .string)
            flashToast(String(localized: "Copied remote path"), isError: false)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func toggleStage(file: GitChangedFile, in section: ProjectChangesScan) {
        let shouldStage = !file.isStaged || file.hasUnstaged
        setStaged(shouldStage, files: [file], in: section)
    }

    func setStaged(_ stage: Bool, files: [GitChangedFile], in section: ProjectChangesScan) {
        guard !files.isEmpty, let root = section.worktreeRoot else { return }
        let paths = files.map(\.repoRelativePath)
        Task { [weak self] in
            let err = await Task.detached(priority: .userInitiated) { () -> String? in
                if stage {
                    let res = Self.runWithStderr(["add", "--"] + paths, cwd: root)
                    return res.status == 0 ? nil : res.stderr
                } else {
                    let res = Self.runWithStderr(["restore", "--staged", "--"] + paths, cwd: root)
                    if res.status == 0 { return nil }
                    // Fallback for unborn HEAD (initial commit before first HEAD exists).
                    let rmRes = Self.runWithStderr(["rm", "--cached", "-q", "--"] + paths, cwd: root)
                    return rmRes.status == 0 ? nil : res.stderr
                }
            }.value
            guard let self else { return }
            if let err, !err.isEmpty {
                self.flashToast(err, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func revertFiles(_ files: [GitChangedFile], in section: ProjectChangesScan) {
        guard !files.isEmpty, let root = section.worktreeRoot else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if files.count == 1, let single = files.first {
            alert.messageText = String(
                format: String(localized: "Discard changes to \"%@\"?"),
                single.fileName
            )
            alert.informativeText = single.isUntracked
                ? String(localized: "The untracked file will be moved to the Trash.")
                : String(localized: "Uncommitted changes in this file will be permanently lost.")
        } else {
            alert.messageText = String(
                format: String(localized: "Discard changes in %lld files?"),
                files.count
            )
            alert.informativeText = String(
                localized: "Uncommitted changes will be lost and untracked files will be moved to the Trash."
            )
        }
        alert.addButton(withTitle: String(localized: "Discard"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let activeRemote = remoteEndpoint
        Task { [weak self] in
            let err = await Task.detached(priority: .userInitiated) { () -> String? in
                RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                    let tracked = files.filter { !$0.isUntracked }.map(\.repoRelativePath)
                    let untracked = files.filter(\.isUntracked).map(\.repoRelativePath)
                    if !tracked.isEmpty {
                        let restore = Self.runWithStderr(
                            ["restore", "--staged", "--worktree", "--"] + tracked,
                            cwd: root
                        )
                        if restore.status != 0 {
                            let fallback = Self.runWithStderr(["checkout", "HEAD", "--"] + tracked, cwd: root)
                            if fallback.status != 0 {
                                return restore.stderr.isEmpty ? fallback.stderr : restore.stderr
                            }
                        }
                    }
                    for rel in untracked {
                        let url = URL(fileURLWithPath: root).appendingPathComponent(rel)
                        if let activeRemote {
                            let targetPath = url.path(percentEncoded: false)
                            if RemoteWorkspaceFS.statFile(path: "\(targetPath)/.git", endpoint: activeRemote)?.exists == true {
                                continue
                            }
                            _ = RemoteWorkspaceFS.removeItem(path: targetPath, endpoint: activeRemote)
                        } else {
                            // Never trash a nested git repository (matches Winc's nested_repositories guard).
                            if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) {
                                continue
                            }
                            try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
                        }
                    }
                    return nil
                }
            }.value
            guard let self else { return }
            if let err, !err.isEmpty {
                self.flashToast(err, isError: true)
            } else {
                self.flashToast(String(localized: "Changes discarded"))
            }
            self.requestScan(force: true)
        }
    }

    // MARK: Active Git Operation Actions (Merge / Rebase / Cherry-Pick / Revert)

    func continueOperation(in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot, let op = section.operation else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(
                    [op.gitSubcommand, "--continue"],
                    cwd: root,
                    extraEnv: ["GIT_EDITOR": "true"]
                )
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(localized: "Operation continued"))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Continue failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func skipOperation(in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot, let op = section.operation, op.canSkip else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr([op.gitSubcommand, "--skip"], cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(localized: "Commit skipped"))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Skip failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func abortOperation(in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot, let op = section.operation else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(format: String(localized: "Abort %@?"), op.label)
        alert.informativeText = String(localized: "In-progress conflict resolutions will be discarded and the repository will return to its pre-operation state.")
        alert.addButton(withTitle: String(localized: "Abort"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr([op.gitSubcommand, "--abort"], cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(localized: "Operation aborted"))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Abort failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    // MARK: Conflict Resolution Actions

    func openConflictResolver(
        for file: GitChangedFile? = nil,
        in section: ProjectChangesScan,
        over anchor: NSWindow?
    ) {
        guard section.files.contains(where: \.isConflict) else { return }
        GitConflictResolverWindowController.shared.present(
            section: section,
            initialFilePath: file?.repoRelativePath,
            remoteEndpoint: remoteEndpoint,
            onDidMutateRepo: { [weak self] in
                self?.requestScan(force: true)
            },
            onContinueOperation: section.operation != nil ? { [weak self] in
                guard let self else { return }
                let latestSection = self.projectScans.first(where: { $0.id == section.id }) ?? section
                self.continueOperation(in: latestSection)
            } : nil,
            over: anchor
        )
    }

    func acceptConflictOurs(file: GitChangedFile, in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot else { return }
        let remote = remoteEndpoint
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                GitConflictResolverService.acceptOurs(
                    worktreeRoot: root,
                    repoRelativePath: file.repoRelativePath,
                    porcelainStatus: file.status,
                    remoteEndpoint: remote
                )
            }.value
            guard let self else { return }
            switch result {
            case .success:
                self.flashToast(String(format: String(localized: "Accepted yours for %@"), file.fileName))
            case .failure(let err):
                self.flashToast(err.message, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func acceptConflictTheirs(file: GitChangedFile, in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot else { return }
        let remote = remoteEndpoint
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                GitConflictResolverService.acceptTheirs(
                    worktreeRoot: root,
                    repoRelativePath: file.repoRelativePath,
                    porcelainStatus: file.status,
                    remoteEndpoint: remote
                )
            }.value
            guard let self else { return }
            switch result {
            case .success:
                self.flashToast(String(format: String(localized: "Accepted theirs for %@"), file.fileName))
            case .failure(let err):
                self.flashToast(err.message, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func markConflictResolved(file: GitChangedFile, in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot else { return }
        let remote = remoteEndpoint
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                GitConflictResolverService.markAsResolved(
                    worktreeRoot: root,
                    repoRelativePath: file.repoRelativePath,
                    porcelainStatus: file.status,
                    remoteEndpoint: remote
                )
            }.value
            guard let self else { return }
            switch result {
            case .success:
                self.flashToast(String(format: String(localized: "Marked %@ as resolved"), file.fileName))
            case .failure(let err):
                self.flashToast(err.message, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func sync(section: ProjectChangesScan) {
        guard let root = section.worktreeRoot, !syncingRepoIDs.contains(section.id) else { return }
        let state = section.syncState
        let branchName = section.branch
        syncingRepoIDs.insert(section.id)
        syncSucceededRepoIDs.remove(section.id)

        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> (ok: Bool, message: String) in
                switch state {
                case .pull:
                    let r = Self.runWithStderr(["pull", "--ff-only"], cwd: root)
                    if r.status == 0 {
                        return (true, String(localized: "Pulled latest changes"))
                    }
                    return (false, r.stderr.isEmpty ? String(localized: "Pull failed") : r.stderr)
                case .push:
                    let r = Self.runWithStderr(["push"], cwd: root)
                    if r.status == 0 {
                        return (true, String(localized: "Pushed commits"))
                    }
                    return (false, r.stderr.isEmpty ? String(localized: "Push failed") : r.stderr)
                case .both:
                    let pull = Self.runWithStderr(["pull", "--rebase"], cwd: root)
                    if pull.status != 0 {
                        return (false, pull.stderr.isEmpty ? String(localized: "Sync failed") : pull.stderr)
                    }
                    let push = Self.runWithStderr(["push"], cwd: root)
                    if push.status == 0 {
                        return (true, String(localized: "Synced with remote"))
                    }
                    return (false, push.stderr.isEmpty ? String(localized: "Push failed") : push.stderr)
                case .publish:
                    guard let branchName, !branchName.isEmpty else {
                        return (false, String(localized: "Detached HEAD cannot be published"))
                    }
                    let r = Self.runWithStderr(["push", "-u", "origin", branchName], cwd: root)
                    if r.status == 0 {
                        return (true, String(localized: "Branch published"))
                    }
                    return (false, r.stderr.isEmpty ? String(localized: "Publish failed") : r.stderr)
                case .inSync, .noRemote:
                    let r = Self.runWithStderr(["fetch", "--prune"], cwd: root)
                    if r.status == 0 {
                        return (true, String(localized: "Fetched remote updates"))
                    }
                    return (false, r.stderr.isEmpty ? String(localized: "Fetch failed") : r.stderr)
                }
            }.value
            guard let self else { return }
            self.syncingRepoIDs.remove(section.id)
            if result.ok {
                self.syncSucceededRepoIDs.insert(section.id)
                self.flashToast(result.message)
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1.5))
                    self?.syncSucceededRepoIDs.remove(section.id)
                }
            } else {
                self.flashToast(result.message, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func fetch(section: ProjectChangesScan) {
        guard let root = section.worktreeRoot, !syncingRepoIDs.contains(section.id) else { return }
        syncingRepoIDs.insert(section.id)
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(["fetch", "--prune"], cwd: root)
            }.value
            guard let self else { return }
            self.syncingRepoIDs.remove(section.id)
            if res.status == 0 {
                self.flashToast(String(localized: "Fetched remote updates"))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Fetch failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func pull(section: ProjectChangesScan, rebase: Bool = false) {
        guard let root = section.worktreeRoot, !syncingRepoIDs.contains(section.id) else { return }
        syncingRepoIDs.insert(section.id)
        syncSucceededRepoIDs.remove(section.id)
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(rebase ? ["pull", "--rebase"] : ["pull", "--ff-only"], cwd: root)
            }.value
            guard let self else { return }
            self.syncingRepoIDs.remove(section.id)
            if res.status == 0 {
                self.syncSucceededRepoIDs.insert(section.id)
                self.flashToast(String(localized: "Pulled latest changes"))
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1.5))
                    self?.syncSucceededRepoIDs.remove(section.id)
                }
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Pull failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func push(section: ProjectChangesScan) {
        guard let root = section.worktreeRoot, !syncingRepoIDs.contains(section.id) else { return }
        let hasUpstream = section.hasUpstream
        let branchName = section.branch
        syncingRepoIDs.insert(section.id)
        syncSucceededRepoIDs.remove(section.id)
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) { () -> (status: Int32, stdout: String, stderr: String) in
                if !hasUpstream, let branchName, !branchName.isEmpty, branchName != "HEAD" {
                    return Self.runWithStderr(["push", "-u", "origin", branchName], cwd: root)
                }
                return Self.runWithStderr(["push"], cwd: root)
            }.value
            guard let self else { return }
            self.syncingRepoIDs.remove(section.id)
            if res.status == 0 {
                self.syncSucceededRepoIDs.insert(section.id)
                self.flashToast(hasUpstream ? String(localized: "Pushed commits") : String(localized: "Branch published"))
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1.5))
                    self?.syncSucceededRepoIDs.remove(section.id)
                }
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Push failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func listBranches(for section: ProjectChangesScan) async -> [String] {
        guard let root = section.worktreeRoot else { return [] }
        return await Task.detached(priority: .userInitiated) {
            let output = Self.run(
                ["for-each-ref", "--sort=-committerdate", "--format=%(refname:short)", "refs/heads"],
                cwd: root
            ) ?? ""
            return output
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map(String.init)
        }.value
    }

    func loadBranchPickerSnapshot(for section: ProjectChangesScan) async -> GitBranchPickerSnapshot {
        guard let root = section.worktreeRoot else { return .empty }
        let sectionHasRemote = section.hasRemote
        return await Task.detached(priority: .userInitiated) {
            // Note: `git for-each-ref --format` uses `%1f` (2-digit hex), NOT `%x1f` (which is git-log syntax).
            let output = Self.run(
                [
                    "for-each-ref",
                    "--sort=-committerdate",
                    "--format=%(refname)%1f%(refname:short)%1f%(HEAD)%1f%(upstream:short)%1f%(upstream:track)%1f%(committerdate:unix)",
                    "refs/heads",
                    "refs/remotes",
                    "refs/tags",
                ],
                cwd: root
            ) ?? ""
            var locals: [GitPickerBranchItem] = []
            var remotes: [GitPickerBranchItem] = []
            var tags: [String] = []
            for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
                let parts = rawLine.split(separator: "\u{1F}", omittingEmptySubsequences: false)
                guard parts.count >= 6 else { continue }
                let fullRef = String(parts[0])
                let shortName = String(parts[1])
                let isCurrent = String(parts[2]).trimmingCharacters(in: .whitespaces) == "*"
                let upstreamRaw = String(parts[3]).trimmingCharacters(in: .whitespaces)
                let trackRaw = String(parts[4])
                let timestamp = TimeInterval(parts[5]) ?? 0

                if fullRef.hasPrefix("refs/heads/") {
                    let (ahead, behind) = Self.parseUpstreamTrack(trackRaw)
                    locals.append(GitPickerBranchItem(
                        name: shortName,
                        isRemote: false,
                        isCurrent: isCurrent,
                        upstream: upstreamRaw.isEmpty ? nil : upstreamRaw,
                        ahead: ahead,
                        behind: behind,
                        commitTimestamp: timestamp
                    ))
                } else if fullRef.hasPrefix("refs/remotes/") {
                    // Skip symbolic remote HEAD pointers (e.g. origin/HEAD) and bare remote names.
                    if fullRef.hasSuffix("/HEAD") || !shortName.contains("/") {
                        continue
                    }
                    remotes.append(GitPickerBranchItem(
                        name: shortName,
                        isRemote: true,
                        isCurrent: false,
                        upstream: nil,
                        ahead: 0,
                        behind: 0,
                        commitTimestamp: timestamp
                    ))
                } else if fullRef.hasPrefix("refs/tags/") {
                    tags.append(shortName)
                }
            }
            let hasRemote = sectionHasRemote || !remotes.isEmpty
            return GitBranchPickerSnapshot(
                locals: locals,
                remotes: remotes,
                tags: tags,
                hasRemote: hasRemote
            )
        }.value
    }

    nonisolated static func parseUpstreamTrack(_ track: String) -> (ahead: Int, behind: Int) {
        guard !track.isEmpty else { return (0, 0) }
        var ahead = 0
        var behind = 0
        let trimmed = track.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        for segment in trimmed.split(separator: ",") {
            let tokens = segment.trimmingCharacters(in: .whitespaces).split(separator: " ")
            guard tokens.count == 2, let count = Int(tokens[1]) else { continue }
            if tokens[0] == "ahead" {
                ahead = count
            } else if tokens[0] == "behind" {
                behind = count
            }
        }
        return (ahead, behind)
    }

    func switchBranch(_ branchName: String, in section: ProjectChangesScan) {
        switchToBranch(
            GitPickerBranchItem(
                name: branchName,
                isRemote: false,
                isCurrent: false,
                upstream: nil,
                ahead: 0,
                behind: 0,
                commitTimestamp: 0
            ),
            stashFirst: false,
            in: section
        )
    }

    func switchToBranch(
        _ branch: GitPickerBranchItem,
        stashFirst: Bool = false,
        in section: ProjectChangesScan
    ) {
        guard let root = section.worktreeRoot else { return }
        let targetDisplay = branch.localName
        let previousBranch = section.branch
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) { () -> (ok: Bool, message: String) in
                if stashFirst {
                    let stashRes = Self.runWithStderr(["stash", "push", "-u"], cwd: root)
                    if stashRes.status != 0 {
                        return (false, stashRes.stderr.isEmpty ? String(localized: "Stash failed") : stashRes.stderr)
                    }
                }
                let switchRes: (status: Int32, stdout: String, stderr: String)
                if branch.isRemote {
                    let localName = branch.localName
                    let existsLocal = Self.run(["show-ref", "--verify", "--quiet", "refs/heads/\(localName)"], cwd: root) != nil
                    if existsLocal {
                        switchRes = Self.runWithStderr(["switch", localName], cwd: root)
                    } else {
                        switchRes = Self.runWithStderr(["switch", "--track", branch.name], cwd: root)
                    }
                } else {
                    switchRes = Self.runWithStderr(["switch", branch.name], cwd: root)
                }
                if switchRes.status == 0 {
                    return (true, String(format: String(localized: "Switched to %@"), targetDisplay))
                }
                return (false, switchRes.stderr.isEmpty ? String(localized: "Branch switch failed") : switchRes.stderr)
            }.value
            guard let self else { return }
            if res.ok {
                if let previousBranch, !previousBranch.isEmpty, previousBranch != "HEAD", previousBranch != targetDisplay {
                    self.recordRecentBranch(previousBranch, for: section)
                }
                self.recordRecentBranch(targetDisplay, for: section)
                self.flashToast(res.message)
            } else {
                self.flashToast(res.message, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func createBranch(
        _ branchName: String,
        from baseRef: String? = nil,
        checkout: Bool = true,
        in section: ProjectChangesScan
    ) {
        let trimmed = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let root = section.worktreeRoot else { return }
        let trimmedBase = baseRef?.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) { () -> (status: Int32, stdout: String, stderr: String) in
                if checkout {
                    var args = ["switch", "-c", trimmed]
                    if let trimmedBase, !trimmedBase.isEmpty {
                        args.append(trimmedBase)
                    }
                    return Self.runWithStderr(args, cwd: root)
                } else {
                    var args = ["branch", trimmed]
                    if let trimmedBase, !trimmedBase.isEmpty {
                        args.append(trimmedBase)
                    }
                    return Self.runWithStderr(args, cwd: root)
                }
            }.value
            guard let self else { return }
            if res.status == 0 {
                if checkout {
                    self.recordRecentBranch(trimmed, for: section)
                }
                self.flashToast(String(format: String(localized: "Created branch %@"), trimmed))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Could not create branch") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func createWorktree(
        branchName: String,
        from baseRef: String? = nil,
        directoryPath: String,
        in section: ProjectChangesScan,
        onCreated: (@MainActor (String) -> Void)? = nil
    ) {
        let trimmedBranch = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeRemote = remoteEndpoint
        let trimmedDir = directoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedPath = activeRemote != nil
            ? trimmedDir
            : (trimmedDir as NSString).expandingTildeInPath
        guard !trimmedBranch.isEmpty, !resolvedPath.isEmpty, let root = section.worktreeRoot else { return }
        let trimmedBase = baseRef?.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) { () -> (status: Int32, stdout: String, stderr: String) in
                RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                    let existsLocal = Self.run(["show-ref", "--verify", "--quiet", "refs/heads/\(trimmedBranch)"], cwd: root) != nil
                    if existsLocal {
                        return Self.runWithStderr(["worktree", "add", resolvedPath, trimmedBranch], cwd: root)
                    }
                    var args = ["worktree", "add", "-b", trimmedBranch, resolvedPath]
                    if let trimmedBase, !trimmedBase.isEmpty {
                        args.append(trimmedBase)
                    }
                    return Self.runWithStderr(args, cwd: root)
                }
            }.value
            guard let self else { return }
            if res.status == 0 {
                let displayPath = activeRemote != nil
                    ? resolvedPath
                    : (resolvedPath as NSString).abbreviatingWithTildeInPath
                self.flashToast(String(format: String(localized: "Created worktree at %@"), displayPath))
                NotificationCenter.default.post(name: .adeckGitWorktreesDidChange, object: nil)
                onCreated?(resolvedPath)
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Could not create worktree") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func mergeBranch(_ branchName: String, in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(["merge", branchName], cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(format: String(localized: "Merged %@"), branchName))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Merge failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func rebaseOntoBranch(_ branchName: String, in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(["rebase", branchName], cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(format: String(localized: "Rebased onto %@"), branchName))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Rebase failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func renameBranch(_ oldName: String, to newName: String, in section: ProjectChangesScan) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != oldName, let root = section.worktreeRoot else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(["branch", "-m", oldName, trimmed], cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(format: String(localized: "Renamed branch to %@"), trimmed))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Rename failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func deleteBranch(_ branchName: String, force: Bool = false, in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) { () -> (status: Int32, stdout: String, stderr: String) in
                var args = ["branch", force ? "-D" : "-d", "--", branchName]
                // Force English stderr so unmerged detection is locale-independent.
                return Self.runWithStderr(args, cwd: root, extraEnv: ["LC_ALL": "C"])
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(format: String(localized: "Deleted branch %@"), branchName))
                self.requestScan(force: true)
                return
            }
            if !force && res.stderr.contains("is not fully merged") {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(format: String(localized: "Force delete \"%@\"?"), branchName)
                alert.informativeText = String(localized: "This branch has unmerged commits that may be lost if deleted.")
                alert.addButton(withTitle: String(localized: "Force Delete"))
                alert.addButton(withTitle: String(localized: "Cancel"))
                if alert.runModal() == .alertFirstButtonReturn {
                    self.deleteBranch(branchName, force: true, in: section)
                }
                return
            }
            self.flashToast(res.stderr.isEmpty ? String(localized: "Delete branch failed") : res.stderr, isError: true)
        }
    }

    func checkoutTag(_ tagName: String, in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(["switch", "--detach", "refs/tags/\(tagName)"], cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(format: String(localized: "Checked out tag %@"), tagName))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Checkout tag failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func loadRecentCommits(for section: ProjectChangesScan, limit: Int = 25) async -> [GitCommitLogItem] {
        guard let root = section.worktreeRoot else { return [] }
        return await Task.detached(priority: .userInitiated) {
            let output = Self.run(
                ["log", "-n", "\(limit)", "--format=%H%x1f%h%x1f%s%x1f%an%x1f%cr"],
                cwd: root
            ) ?? ""
            return output
                .split(separator: "\n", omittingEmptySubsequences: true)
                .compactMap { line -> GitCommitLogItem? in
                    let parts = line.split(separator: "\u{1F}", omittingEmptySubsequences: false)
                    guard parts.count >= 5 else { return nil }
                    return GitCommitLogItem(
                        oid: String(parts[0]),
                        shortOid: String(parts[1]),
                        subject: String(parts[2]),
                        author: String(parts[3]),
                        relativeTime: String(parts[4])
                    )
                }
        }.value
    }

    func openCommitDiff(_ commit: GitCommitLogItem, in section: ProjectChangesScan, over anchor: NSWindow?) {
        guard let root = section.worktreeRoot else { return }
        openCommitDiffTask?.cancel()
        let oid = commit.oid
        let shortOid = commit.shortOid
        let subject = commit.subject
        let activeRemote = remoteEndpoint

        openCommitDiffTask = Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) {
                RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                    GitLogService.loadCommitChangedFiles(
                        repoRoot: root,
                        commitOid: oid,
                        idPrefix: shortOid
                    )
                }
            }.value

            guard !Task.isCancelled, self != nil else { return }

            let baseRef = loaded.baseRef
            let entries: [DiffReviewEntry] = loaded.files.map { item in
                let ref = DiffReviewCommitDiffRef(
                    repoRoot: root,
                    baseRef: item.status == .added ? nil : baseRef,
                    headRef: item.status == .deleted ? nil : oid,
                    oldPath: item.status == .added ? nil : (item.oldPath ?? item.path),
                    newPath: item.path,
                    remoteEndpoint: activeRemote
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
            guard let first = entries.first else { return }
            DiffReviewWindowController.shared.present(
                sourceTitle: "\(shortOid) · \(subject)",
                entries: entries,
                selectedID: first.id,
                over: anchor
            )
        }
    }

    func stashAll(message: String? = nil, in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                var args = ["stash", "push", "-u"]
                if let msg = message?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
                    args.append(contentsOf: ["-m", msg])
                }
                return Self.runWithStderr(args, cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(localized: "Changes stashed"))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Stash failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func applyStash(_ stash: GitStashItem, in section: ProjectChangesScan, pop: Bool) {
        guard let root = section.worktreeRoot else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(["stash", pop ? "pop" : "apply", stash.ref], cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(pop ? String(localized: "Stash popped") : String(localized: "Stash applied"))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Stash operation failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func dropStash(_ stash: GitStashItem, in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(format: String(localized: "Drop stash \"%@\"?"), stash.message)
        alert.informativeText = String(localized: "This stash entry will be permanently deleted.")
        alert.addButton(withTitle: String(localized: "Drop"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(["stash", "drop", stash.ref], cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(localized: "Stash dropped"))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Drop stash failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func openStashDiff(_ stash: GitStashItem, in section: ProjectChangesScan, over anchor: NSWindow?) {
        guard let root = section.worktreeRoot else { return }
        openCommitDiffTask?.cancel()
        let ref = stash.ref
        let message = stash.message
        let activeRemote = remoteEndpoint

        openCommitDiffTask = Task { [weak self] in
            let entries = await Task.detached(priority: .userInitiated) { () -> [DiffReviewEntry] in
                RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                    let res = GitLogService.runGit(
                        repoRoot: root,
                        arguments: ["stash", "show", "--raw", "--numstat", "--include-untracked", "-z", ref]
                    )
                    if res.status == 0 {
                        let parsed = GitLogService.parseRawAndNumstatZ(res.stdoutString, idPrefix: ref)
                        if !parsed.isEmpty {
                            return parsed.map { item in
                                DiffReviewEntry(
                                    id: item.id,
                                    path: item.path,
                                    status: item.status,
                                    initialContent: nil,
                                    initialStats: item.isBinary ? nil : DiffReviewEntryStats(
                                        additions: item.additions,
                                        deletions: item.deletions
                                    )
                                )
                            }
                        }
                    }

                    let output = Self.run(
                        ["stash", "show", "--name-status", "--include-untracked", ref],
                        cwd: root
                    ) ?? ""
                    return output
                        .split(separator: "\n", omittingEmptySubsequences: true)
                        .compactMap { line -> DiffReviewEntry? in
                            let parts = line.split(separator: "\t")
                            guard parts.count >= 2 else { return nil }
                            let code = String(parts[0].prefix(1))
                            let path = Self.unquoteGitPath(String(parts.last!))
                            let status: DiffReviewFileStatus = switch code {
                            case "A": .added
                            case "D": .deleted
                            case "R": .renamed
                            default: .modified
                            }
                            return DiffReviewEntry(
                                id: "\(ref)::\(path)",
                                path: path,
                                status: status,
                                initialContent: nil
                            )
                        }
                }
            }.value
            guard !Task.isCancelled, self != nil, let first = entries.first else { return }
            DiffReviewWindowController.shared.present(
                sourceTitle: "\(ref) · \(message)",
                entries: entries,
                selectedID: first.id,
                loader: { entry in
                    await Task.detached(priority: .userInitiated) {
                        let res = RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                            GitLogService.runGit(
                                repoRoot: root,
                                arguments: ["stash", "show", "-p", "--no-color", "--include-untracked", ref, "--", entry.path],
                                maxStdoutBytes: 4 * 1024 * 1024
                            )
                        }
                        let patch = res.status == 0 ? res.stdoutString : ""
                        return DiffReviewContent(patch: patch)
                    }.value
                },
                over: anchor
            )
        }
    }

    func commit(
        message: String,
        amend: Bool,
        push: Bool,
        syncAfter: Bool = false,
        signOff: Bool = false,
        noVerify: Bool = false,
        in section: ProjectChangesScan
    ) async -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let root = section.worktreeRoot else { return false }
        let hasStaged = section.files.contains(where: \.isStaged)
        let result = await Task.detached(priority: .userInitiated) { () -> (ok: Bool, message: String) in
            // If nothing is staged yet and not amending, stage all changes automatically.
            if !hasStaged && !amend {
                let addRes = Self.runWithStderr(["add", "-A"], cwd: root)
                if addRes.status != 0 {
                    return (false, addRes.stderr.isEmpty ? String(localized: "Stage failed") : addRes.stderr)
                }
            }
            var args = ["commit", "-m", trimmed]
            if amend { args.append("--amend") }
            if signOff { args.append("--signoff") }
            if noVerify { args.append("--no-verify") }
            let commitRes = Self.runWithStderr(args, cwd: root)
            if commitRes.status != 0 {
                return (false, commitRes.stderr.isEmpty ? String(localized: "Commit failed") : commitRes.stderr)
            }
            if syncAfter {
                let pullRes = Self.runWithStderr(["pull", "--rebase"], cwd: root)
                if pullRes.status != 0 {
                    return (false, pullRes.stderr.isEmpty ? String(localized: "Committed, but pull failed") : pullRes.stderr)
                }
                let pushRes = Self.runWithStderr(["push"], cwd: root)
                if pushRes.status != 0 {
                    return (false, pushRes.stderr.isEmpty ? String(localized: "Committed, but push failed") : pushRes.stderr)
                }
                return (true, String(localized: "Committed & synced"))
            }
            if push {
                let pushRes = Self.runWithStderr(["push"], cwd: root)
                if pushRes.status != 0 {
                    return (false, pushRes.stderr.isEmpty ? String(localized: "Committed, but push failed") : pushRes.stderr)
                }
                return (true, String(localized: "Committed & pushed"))
            }
            return (true, String(localized: "Committed"))
        }.value
        flashToast(result.message, isError: !result.ok)
        requestScan(force: true)
        return result.ok
    }

    func undoLastCommit(in section: ProjectChangesScan) async -> String? {
        guard let root = section.worktreeRoot, let last = section.lastCommit else { return nil }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Undo the last commit?")
        alert.informativeText = String(
            format: String(localized: "The changes in \"%@\" stay staged, and its message returns to the commit box."),
            last.subject
        )
        alert.addButton(withTitle: String(localized: "Undo Commit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }

        let res = await Task.detached(priority: .userInitiated) {
            Self.runWithStderr(["reset", "--soft", "HEAD~1"], cwd: root)
        }.value
        if res.status == 0 {
            flashToast(String(format: String(localized: "Undid commit %@"), last.shortOid))
            requestScan(force: true)
            return last.fullMessage
        } else {
            flashToast(res.stderr.isEmpty ? String(localized: "Couldn't undo the commit") : res.stderr, isError: true)
            return nil
        }
    }

    func editLastCommitMessage(_ newMessage: String, in section: ProjectChangesScan) {
        let trimmed = newMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let root = section.worktreeRoot else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(["commit", "--amend", "--only", "-m", trimmed], cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(localized: "Updated commit message"))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Failed to update commit message") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    private func markSyncSuccess(repoID: String) {
        syncSucceededRepoIDs.insert(repoID)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.syncSucceededRepoIDs.remove(repoID)
        }
    }

    func pullFrom(remote: String, branch: String, rebase: Bool, in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot else { return }
        let repoID = section.id
        syncingRepoIDs.insert(repoID)
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                var args = ["pull"]
                if rebase { args.append("--rebase") }
                args.append(remote)
                let trimmedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedBranch.isEmpty { args.append(trimmedBranch) }
                return Self.runWithStderr(args, cwd: root)
            }.value
            guard let self else { return }
            self.syncingRepoIDs.remove(repoID)
            if res.status == 0 {
                self.markSyncSuccess(repoID: repoID)
                self.flashToast(String(localized: "Pulled changes"))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Pull failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func pushTo(
        remote: String,
        branch: String,
        forceWithLease: Bool,
        pushTags: Bool,
        in section: ProjectChangesScan
    ) {
        guard let root = section.worktreeRoot else { return }
        let repoID = section.id
        syncingRepoIDs.insert(repoID)
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                var args = ["push"]
                if forceWithLease { args.append("--force-with-lease") }
                if pushTags { args.append("--tags") }
                args.append(remote)
                let trimmedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedBranch.isEmpty { args.append("HEAD:\(trimmedBranch)") }
                return Self.runWithStderr(args, cwd: root)
            }.value
            guard let self else { return }
            self.syncingRepoIDs.remove(repoID)
            if res.status == 0 {
                self.markSyncSuccess(repoID: repoID)
                self.flashToast(String(localized: "Pushed commits"))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Push failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func addRemote(name: String, url: String, in section: ProjectChangesScan) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedURL.isEmpty, let root = section.worktreeRoot else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(["remote", "add", trimmedName, trimmedURL], cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(format: String(localized: "Added remote \"%@\""), trimmedName))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Add remote failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func editRemote(name: String, url: String, in section: ProjectChangesScan) {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, let root = section.worktreeRoot else { return }
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(["remote", "set-url", name, trimmedURL], cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(format: String(localized: "Updated remote \"%@\""), name))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Update remote failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func removeRemote(name: String, in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(format: String(localized: "Remove remote \"%@\"?"), name)
        alert.informativeText = String(localized: "This remote's configuration and remote-tracking branches are deleted. Content on the server isn't affected.")
        alert.addButton(withTitle: String(localized: "Remove"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(["remote", "remove", name], cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(format: String(localized: "Removed remote \"%@\""), name))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Remove remote failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func stashFiles(
        _ files: [GitChangedFile],
        message: String? = nil,
        includeUntracked: Bool = true,
        in section: ProjectChangesScan
    ) {
        guard let root = section.worktreeRoot else { return }
        let paths = files.map(\.repoRelativePath)
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                var args = ["stash", "push"]
                if includeUntracked { args.append("-u") }
                if let msg = message?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
                    args.append(contentsOf: ["-m", msg])
                }
                if !paths.isEmpty {
                    args.append("--")
                    args.append(contentsOf: paths)
                }
                return Self.runWithStderr(args, cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(localized: "Changes stashed"))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Stash failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func addToGitIgnore(file: GitChangedFile, kind: GitIgnorePatternKind, in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot else { return }
        let pattern: String = switch kind {
        case .exactFile:
            file.repoRelativePath
        case .fileExtension(let ext):
            "*.\(ext)"
        case .parentDirectory(let dir):
            dir.hasSuffix("/") ? dir : "\(dir)/"
        }
        guard !pattern.isEmpty else { return }
        if let endpoint = remoteEndpoint {
            let remoteGitignore = URL(fileURLWithPath: root).appendingPathComponent(".gitignore").path(percentEncoded: false)
            Task { [weak self] in
                let result = await Task.detached(priority: .userInitiated) { () -> RemoteWorkspaceFS.WriteResult in
                    let existingData = RemoteWorkspaceFS.readFile(path: remoteGitignore, endpoint: endpoint) ?? Data()
                    var content = String(data: existingData, encoding: .utf8) ?? ""
                    let existing = Set(content.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                    if !existing.contains(pattern) {
                        if !content.isEmpty && !content.hasSuffix("\n") {
                            content.append("\n")
                        }
                        content.append("\(pattern)\n")
                    }
                    return RemoteWorkspaceFS.writeFileAtomic(
                        path: remoteGitignore,
                        data: Data(content.utf8),
                        endpoint: endpoint,
                        expectedMtime: nil
                    )
                }.value
                guard let self else { return }
                switch result {
                case .saved:
                    self.flashToast(String(format: String(localized: "Added to .gitignore: %@"), pattern))
                    self.requestScan(force: true)
                case .conflict, .failed:
                    self.flashToast(String(localized: "Failed to update remote .gitignore"), isError: true)
                }
            }
            return
        }
        let gitignoreURL = URL(fileURLWithPath: root).appendingPathComponent(".gitignore")
        do {
            var content = (try? String(contentsOf: gitignoreURL, encoding: .utf8)) ?? ""
            let existing = Set(content.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            if !existing.contains(pattern) {
                if !content.isEmpty && !content.hasSuffix("\n") {
                    content.append("\n")
                }
                content.append("\(pattern)\n")
                try content.write(to: gitignoreURL, atomically: true, encoding: .utf8)
            }
            flashToast(String(format: String(localized: "Added to .gitignore: %@"), pattern))
            requestScan(force: true)
        } catch {
            flashToast(error.localizedDescription, isError: true)
        }
    }

    func createTag(name: String, message: String?, in section: ProjectChangesScan) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, let root = section.worktreeRoot else { return }
        let trimmedMsg = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                if let trimmedMsg, !trimmedMsg.isEmpty {
                    return Self.runWithStderr(["tag", "-a", trimmedName, "-m", trimmedMsg], cwd: root)
                }
                return Self.runWithStderr(["tag", trimmedName], cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(format: String(localized: "Created tag \"%@\""), trimmedName))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Create tag failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func pushTag(_ tagName: String, in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot else { return }
        let remote = section.remotes.first?.name ?? "origin"
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(["push", remote, "refs/tags/\(tagName)"], cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(format: String(localized: "Pushed tag \"%@\""), tagName))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Push tag failed") : res.stderr, isError: true)
            }
        }
    }

    func deleteTag(_ tagName: String, remote: Bool, in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = remote
            ? String(format: String(localized: "Delete tag \"%@\" from remote?"), tagName)
            : String(format: String(localized: "Delete tag \"%@\"?"), tagName)
        alert.informativeText = remote
            ? String(localized: "Collaborators can no longer fetch this tag from the remote. The local tag isn't affected.")
            : String(localized: "Only the local tag is deleted. The remote tag isn't affected.")
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let remoteName = section.remotes.first?.name ?? "origin"
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                if remote {
                    return Self.runWithStderr(["push", remoteName, ":refs/tags/\(tagName)"], cwd: root)
                }
                return Self.runWithStderr(["tag", "-d", tagName], cwd: root)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(format: String(localized: "Deleted tag \"%@\""), tagName))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Delete tag failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func pruneWorktrees(in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot else { return }
        let activeRemote = remoteEndpoint
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                    Self.runWithStderr(["worktree", "prune"], cwd: root)
                }
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(localized: "Pruned stale worktrees"))
                NotificationCenter.default.post(name: .adeckGitWorktreesDidChange, object: nil)
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Prune worktrees failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func removeWorktree(_ worktree: GitWorktreeItem, force: Bool = false, in section: ProjectChangesScan) {
        guard let root = section.worktreeRoot, !worktree.isCurrent, !worktree.isMain else { return }
        let activeRemote = remoteEndpoint
        let openTabs = WincWorktreeTabLocator.openTabs(
            matching: worktree.path,
            remoteEndpoint: activeRemote
        )
        let decision = WincWorktreeDialogs.confirmRemoveWorktree(
            worktree: worktree,
            openTabs: openTabs
        )
        guard case let .remove(closeTabs, deleteMergedBranch) = decision else { return }

        if closeTabs {
            WincWorktreeTabLocator.closeTabs(openTabs)
        }

        performRemoveWorktree(
            worktree,
            root: root,
            force: force,
            deleteMergedBranch: deleteMergedBranch,
            activeRemote: activeRemote
        )
    }

    private func performRemoveWorktree(
        _ worktree: GitWorktreeItem,
        root: String,
        force: Bool,
        deleteMergedBranch: Bool,
        activeRemote: RemoteWorkspaceEndpoint?
    ) {
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                    var args = ["worktree", "remove"]
                    if force { args.append("--force") }
                    args.append(worktree.path)
                    return Self.runWithStderr(args, cwd: root)
                }
            }.value
            guard let self else { return }
            if res.status == 0 {
                if deleteMergedBranch, let branch = worktree.branch, !branch.isEmpty {
                    let branchRes = await Task.detached(priority: .userInitiated) {
                        RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                            Self.runWithStderr(["branch", "-d", branch], cwd: root)
                        }
                    }.value
                    if branchRes.status == 0 {
                        self.flashToast(String(
                            format: String(localized: "Removed worktree \"%@\" and branch \"%@\""),
                            worktree.name,
                            branch
                        ))
                    } else {
                        self.flashToast(String(
                            format: String(localized: "Removed worktree \"%@\" (branch \"%@\" kept: not fully merged)"),
                            worktree.name,
                            branch
                        ))
                    }
                } else {
                    self.flashToast(String(format: String(localized: "Removed worktree \"%@\""), worktree.name))
                }
                NotificationCenter.default.post(name: .adeckGitWorktreesDidChange, object: nil)
                self.requestScan(force: true)
            } else if !force && WincWorktreePathResolver.isDirtyRemovalError(res.stderr) {
                if WincWorktreeDialogs.confirmForceRemoveDirtyWorktree(worktree: worktree, stderr: res.stderr) {
                    self.performRemoveWorktree(
                        worktree,
                        root: root,
                        force: true,
                        deleteMergedBranch: deleteMergedBranch,
                        activeRemote: activeRemote
                    )
                }
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Remove worktree failed") : res.stderr, isError: true)
                self.requestScan(force: true)
            }
        }
    }

    func initRepository(at path: String) {
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(["init"], cwd: path)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(localized: "Initialized Git repository"))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Initialize repository failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    func cloneRepository(url: String, destinationParent: String) {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return }
        flashToast(String(localized: "Cloning repository..."))
        Task { [weak self] in
            let res = await Task.detached(priority: .userInitiated) {
                Self.runWithStderr(["clone", trimmedURL], cwd: destinationParent)
            }.value
            guard let self else { return }
            if res.status == 0 {
                self.flashToast(String(localized: "Cloned repository"))
            } else {
                self.flashToast(res.stderr.isEmpty ? String(localized: "Clone failed") : res.stderr, isError: true)
            }
            self.requestScan(force: true)
        }
    }

    var displayPath: String {
        guard let url = directoryURL else { return "—" }
        return (url.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath
    }

    private func installConfigWatcher() {
        configWatcher?.stop()
        configWatcher = nil
        guard isVisible, let directoryURL else { return }
        configWatcher = WorkspaceSubProjectsWatcher(rootURL: directoryURL) { [weak self] in
            guard let self, self.isVisible else { return }
            self.requestScan()
        }
    }

    private func requestScan(force: Bool = false) {
        guard isVisible || force else { return }
        if force {
            deferredScanTask?.cancel()
            deferredScanTask = nil
        }
        if scanInFlight {
            scanPending = true
            if force { scanPendingForce = true }
            return
        }

        let cwd = directoryURL?.path
        let activeRemote = remoteEndpoint
        let generation = scanGeneration
        let scanToken = GitScanCancellationToken()
        let startedAt = CFAbsoluteTimeGetCurrent()
        activeScanToken = scanToken
        scanInFlight = true
        scanTask = Task { [weak self] in
            let workspaceScan = await Task.detached(priority: .utility) { () -> MultiProjectScan? in
                guard let cwd, !cwd.isEmpty else { return nil }
                if let activeRemote, !activeRemote.hasLiveControlSocket {
                    return nil
                }
                return GitScanExecutionContext.$cancellationToken.withValue(scanToken) {
                    GitScanExecutionContext.$bypassRepoCache.withValue(force) {
                        RemoteGitExecutionContext.$endpoint.withValue(activeRemote) {
                            if let activeRemote {
                                RemoteGitExecutionContext.register(rootPath: cwd, endpoint: activeRemote)
                            }
                            let scan = Self.scanWorkspace(cwd: cwd)
                            if let activeRemote, let wt = scan.projects.first?.worktreeRoot, !wt.isEmpty {
                                RemoteGitExecutionContext.register(rootPath: wt, endpoint: activeRemote)
                            }
                            return scan
                        }
                    }
                }
            }.value
            guard let self, !Task.isCancelled, !scanToken.isCancelled, generation == self.scanGeneration else { return }
            self.lastScanDuration = max(0, CFAbsoluteTimeGetCurrent() - startedAt)
            self.activeScanToken = nil
            self.scanInFlight = false
            self.isRefreshing = false
            self.scanTask = nil
            self.publish(workspaceScan)
            if self.remoteEndpoint == nil {
                self.installWatcher(for: workspaceScan)
            }
            if self.scanPending {
                let pendingForce = self.scanPendingForce
                self.scanPending = false
                self.scanPendingForce = false
                if pendingForce {
                    self.requestScan(force: true)
                } else if self.isVisible {
                    let cooldown = Self.adaptiveFollowUpCooldown(lastScanDuration: self.lastScanDuration)
                    self.deferredScanTask?.cancel()
                    self.deferredScanTask = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(cooldown))
                        guard let self, !Task.isCancelled, self.scanGeneration == generation, self.isVisible else { return }
                        self.deferredScanTask = nil
                        self.requestScan(force: false)
                    }
                }
            }
        }
    }

    nonisolated static func adaptiveFollowUpCooldown(lastScanDuration: TimeInterval) -> TimeInterval {
        max(0.5, min(lastScanDuration * 2.0, 5.0))
    }

    private func publish(_ workspaceScan: MultiProjectScan?) {
        guard let workspaceScan else {
            worktreeRoot = nil
            if isGitRepository { isGitRepository = false }
            if branch != nil { branch = nil }
            if !files.isEmpty { files = [] }
            if isMultiProject { isMultiProject = false }
            if !projectScans.isEmpty { projectScans = [] }
            if fileTreeGitState != .empty { fileTreeGitState = .empty }
            if !didScan { didScan = true }
            return
        }

        if isMultiProject != workspaceScan.isMultiProject {
            isMultiProject = workspaceScan.isMultiProject
        }
        if projectScans != workspaceScan.projects {
            projectScans = workspaceScan.projects
        }

        let nextGitState = Self.buildFileTreeGitState(from: workspaceScan.projects)
        if fileTreeGitState != nextGitState {
            fileTreeGitState = nextGitState
        }

        let primary = workspaceScan.projects.first
        worktreeRoot = primary?.worktreeRoot
        let hasRepo = workspaceScan.isMultiProject
            ? workspaceScan.hasAnyGitRepository
            : (primary?.isRepo ?? false)
        if isGitRepository != hasRepo { isGitRepository = hasRepo }

        let nextBranch = primary?.branch
        if branch != nextBranch { branch = nextBranch }

        let nextFiles = primary?.files ?? []
        if files != nextFiles { files = nextFiles }

        if !didScan { didScan = true }
    }

    nonisolated static func buildFileTreeGitState(from scans: [ProjectChangesScan]) -> FileTreeGitState {
        var statusByAbs: [String: GitChangedFile] = [:]
        var dirtyDirs = Set<String>()
        var ignoredAbs = Set<String>()

        for scan in scans {
            guard scan.isRepo, let root = scan.worktreeRoot else { continue }
            let canonicalRoot = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL.path
            let rootWithSlash = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

            for file in scan.files {
                let absPath = URL(fileURLWithPath: rootWithSlash + file.repoRelativePath).standardizedFileURL.path
                statusByAbs[absPath] = file
                var parent = (absPath as NSString).deletingLastPathComponent
                while parent.count >= canonicalRoot.count && parent.hasPrefix(canonicalRoot) {
                    if !dirtyDirs.insert(parent).inserted { break }
                    if parent == canonicalRoot { break }
                    let next = (parent as NSString).deletingLastPathComponent
                    if next == parent { break }
                    parent = next
                }
            }

            for ignored in scan.ignoredPaths {
                let absPath = URL(fileURLWithPath: rootWithSlash + ignored).standardizedFileURL.path
                ignoredAbs.insert(absPath)
            }
        }

        return FileTreeGitState(
            statusByAbsolutePath: statusByAbs,
            dirtyDirectoryAbsolutePaths: dirtyDirs,
            ignoredAbsolutePaths: ignoredAbs
        )
    }

    private func installWatcher(for workspaceScan: MultiProjectScan?) {
        guard isVisible, let workspaceScan else {
            watcher?.invalidate()
            watcher = nil
            watchedPaths = []
            return
        }
        var uniquePaths = Set<String>()
        for scan in workspaceScan.projects {
            var normalizedRoot: String?
            if let root = scan.worktreeRoot {
                let rootPath = WorkspaceProject.trimmedPath(for: URL(fileURLWithPath: root, isDirectory: true))
                normalizedRoot = rootPath
                uniquePaths.insert(rootPath)
            }
            if let gitDir = scan.gitDirectory {
                let gitPath = WorkspaceProject.trimmedPath(for: URL(fileURLWithPath: gitDir, isDirectory: true))
                // FSEvents watches subdirectories recursively, so skip `.git` when it already
                // lives inside the watched worktree root (keep external worktree git dirs).
                let isInsideWorktree: Bool = {
                    guard let normalizedRoot else { return false }
                    if gitPath == normalizedRoot { return true }
                    let prefix = normalizedRoot.hasSuffix("/") ? normalizedRoot : normalizedRoot + "/"
                    return gitPath.hasPrefix(prefix)
                }()
                if !isInsideWorktree {
                    uniquePaths.insert(gitPath)
                }
            }
        }
        let paths = uniquePaths.sorted()
        guard !paths.isEmpty else {
            watcher?.invalidate()
            watcher = nil
            watchedPaths = []
            return
        }
        guard paths != watchedPaths else { return }
        watcher?.invalidate()
        watchedPaths = paths
        watcher = ChangesDirectoryWatcher(paths: paths) { [weak self] in
            guard let self, self.isVisible else { return }
            self.eventCoalescer.submit { [weak self] in self?.requestScan() }
        }
    }

    private func tearDownScanning() {
        scanGeneration &+= 1
        activeScanToken?.cancel()
        activeScanToken = nil
        scanTask?.cancel()
        scanTask = nil
        deferredScanTask?.cancel()
        deferredScanTask = nil
        remotePollTask?.cancel()
        remotePollTask = nil
        for obs in remoteObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        if let worktreeChangeObserver {
            NotificationCenter.default.removeObserver(worktreeChangeObserver)
        }
        remoteObservers = []
        scanInFlight = false
        scanPending = false
        scanPendingForce = false
        if isRefreshing {
            isRefreshing = false
        }
        eventCoalescer.cancel()
        watcher?.invalidate()
        watcher = nil
        configWatcher?.stop()
        configWatcher = nil
        watchedPaths = []
    }

    struct Scan: Sendable {
        let isRepo: Bool
        let branch: String?
        let files: [GitChangedFile]
        let worktreeRoot: String?
        let gitDirectory: String?
        let ahead: Int
        let behind: Int
        let hasUpstream: Bool
        let upstreamName: String?
        let hasRemote: Bool
        let stashes: [GitStashItem]
        let isTruncated: Bool
        let operation: GitOperationState?
        let ignoredPaths: Set<String>
        let unresolvedConflictPaths: Set<String>
        let remotes: [GitRemoteItem]
        let worktrees: [GitWorktreeItem]
        let tags: [String]
        let lastCommit: GitLastCommitInfo?
        let recentCommits: [GitCommitLogItem]

        init(
            isRepo: Bool,
            branch: String?,
            files: [GitChangedFile],
            worktreeRoot: String?,
            gitDirectory: String?,
            ahead: Int = 0,
            behind: Int = 0,
            hasUpstream: Bool = false,
            upstreamName: String? = nil,
            hasRemote: Bool = false,
            stashes: [GitStashItem] = [],
            isTruncated: Bool = false,
            operation: GitOperationState? = nil,
            ignoredPaths: Set<String> = [],
            unresolvedConflictPaths: Set<String> = [],
            remotes: [GitRemoteItem] = [],
            worktrees: [GitWorktreeItem] = [],
            tags: [String] = [],
            lastCommit: GitLastCommitInfo? = nil,
            recentCommits: [GitCommitLogItem] = []
        ) {
            self.isRepo = isRepo
            self.branch = branch
            self.files = files
            self.worktreeRoot = worktreeRoot
            self.gitDirectory = gitDirectory
            self.ahead = ahead
            self.behind = behind
            self.hasUpstream = hasUpstream
            self.upstreamName = upstreamName
            self.hasRemote = hasRemote
            self.stashes = stashes
            self.isTruncated = isTruncated
            self.operation = operation
            self.ignoredPaths = ignoredPaths
            self.unresolvedConflictPaths = unresolvedConflictPaths
            self.remotes = remotes
            self.worktrees = worktrees
            self.tags = tags
            self.lastCommit = lastCommit
            self.recentCommits = recentCommits
        }

        static let notRepository = Scan(
            isRepo: false, branch: nil, files: [], worktreeRoot: nil, gitDirectory: nil)
    }

    struct MultiProjectScan: Equatable, Sendable {
        let config: WorkspaceProjectConfig
        let projects: [ProjectChangesScan]

        var isMultiProject: Bool { config.isMultiProject }
        var totalChangedFiles: Int { projects.reduce(0) { $0 + $1.files.count } }
        var hasAnyGitRepository: Bool { projects.contains(where: \.isRepo) }
    }

    struct PorcelainV2Status: Sendable {
        var branch: String?
        var upstreamName: String?
        var ahead: Int = 0
        var behind: Int = 0
        var files: [GitChangedFile] = []
        var ignoredPaths: Set<String> = []
        var isTruncated: Bool = false
    }

    fileprivate struct GitRepoMetadata: Sendable {
        let worktreeRoot: String
        let canonicalWorktreeRoot: String
        let gitDirectory: String
        let branch: String?
        let ahead: Int
        let behind: Int
        let hasUpstream: Bool
        let upstreamName: String?
        let hasRemote: Bool
        let stashes: [GitStashItem]
        let operation: GitOperationState?
        let status: PorcelainV2Status
        let unresolvedConflictPaths: Set<String>
        let remotes: [GitRemoteItem]
        let worktrees: [GitWorktreeItem]
        let tags: [String]
        let lastCommit: GitLastCommitInfo?
        let recentCommits: [GitCommitLogItem]
    }

    nonisolated static func scanWorkspace(cwd: String) -> MultiProjectScan {
        if let remote = RemoteGitExecutionContext.activeEndpoint(forCwd: cwd) {
            let resolvedPath = RemoteWorkspaceFS.resolveAbsolutePath(cwd, endpoint: remote) ?? cwd
            let rootURL = URL(fileURLWithPath: resolvedPath, isDirectory: true)
            let primary = WorkspaceProject(
                id: resolvedPath,
                name: rootURL.lastPathComponent.isEmpty ? resolvedPath : rootURL.lastPathComponent,
                url: rootURL,
                configuredPath: nil,
                isPrimary: true,
                exists: true
            )
            let config = WorkspaceProjectConfig(
                rootURL: rootURL,
                configFileURL: rootURL.appendingPathComponent(WorkspaceProjectConfig.configRelativePath),
                hasConfigFile: false,
                primaryProject: primary,
                subProjects: []
            )
            let single = scan(cwd: resolvedPath)
            let projectScan = ProjectChangesScan(
                project: primary,
                relativeDisplayPath: primary.displayPath,
                isRepo: single.isRepo,
                branch: single.branch,
                files: single.files,
                worktreeRoot: single.worktreeRoot,
                gitDirectory: single.gitDirectory,
                ahead: single.ahead,
                behind: single.behind,
                hasUpstream: single.hasUpstream,
                upstreamName: single.upstreamName,
                hasRemote: single.hasRemote,
                stashes: single.stashes,
                isTruncated: single.isTruncated,
                operation: single.operation,
                ignoredPaths: single.ignoredPaths,
                unresolvedConflictPaths: single.unresolvedConflictPaths,
                remotes: single.remotes,
                worktrees: single.worktrees,
                tags: single.tags,
                lastCommit: single.lastCommit,
                recentCommits: single.recentCommits
            )
            return MultiProjectScan(config: config, projects: [projectScan])
        }

        let rootURL = URL(fileURLWithPath: cwd, isDirectory: true).standardizedFileURL
        let config = WorkspaceProjectConfig.load(for: rootURL)

        if !config.isMultiProject {
            let single = scan(cwd: cwd)
            let projectScan = ProjectChangesScan(
                project: config.primaryProject,
                relativeDisplayPath: config.primaryProject.displayPath,
                isRepo: single.isRepo,
                branch: single.branch,
                files: single.files,
                worktreeRoot: single.worktreeRoot,
                gitDirectory: single.gitDirectory,
                ahead: single.ahead,
                behind: single.behind,
                hasUpstream: single.hasUpstream,
                upstreamName: single.upstreamName,
                hasRemote: single.hasRemote,
                stashes: single.stashes,
                isTruncated: single.isTruncated,
                operation: single.operation,
                ignoredPaths: single.ignoredPaths,
                unresolvedConflictPaths: single.unresolvedConflictPaths,
                remotes: single.remotes,
                worktrees: single.worktrees,
                tags: single.tags,
                lastCommit: single.lastCommit,
                recentCommits: single.recentCommits
            )
            return MultiProjectScan(config: config, projects: [projectScan])
        }

        let allProjects = config.allProjects
        var metadataByProjectID: [String: GitRepoMetadata] = [:]
        var metadataByCanonicalRoot: [String: GitRepoMetadata] = [:]
        var scopePrefixByProjectID: [String: String] = [:]
        var projectIndicesByWorktree: [String: [Int]] = [:]

        for (index, project) in allProjects.enumerated() {
            guard project.exists else { continue }
            guard let meta = probeGitRepo(cwd: project.path, cache: &metadataByCanonicalRoot) else { continue }
            metadataByProjectID[project.id] = meta
            scopePrefixByProjectID[project.id] = scopePrefix(
                forProjectPath: project.path,
                canonicalWorktreeRoot: meta.canonicalWorktreeRoot
            )
            projectIndicesByWorktree[meta.canonicalWorktreeRoot, default: []].append(index)
        }

        var filesByProjectID: [String: [GitChangedFile]] = [:]
        for (_, indices) in projectIndicesByWorktree {
            guard let firstIndex = indices.first,
                  let meta = metadataByProjectID[allProjects[firstIndex].id] else { continue }
            let rawFiles = meta.status.files

            // Partition files belonging to a shared worktree (monorepo) so the most specific
            // configured project owns each changed path without duplicating rows.
            let sortedIndices = indices.sorted { lhs, rhs in
                let lhsPrefix = scopePrefixByProjectID[allProjects[lhs].id] ?? ""
                let rhsPrefix = scopePrefixByProjectID[allProjects[rhs].id] ?? ""
                if lhsPrefix.count != rhsPrefix.count {
                    return lhsPrefix.count > rhsPrefix.count
                }
                return lhs < rhs
            }

            for file in rawFiles {
                for index in sortedIndices {
                    let project = allProjects[index]
                    let prefix = scopePrefixByProjectID[project.id] ?? ""
                    if prefix.isEmpty {
                        filesByProjectID[project.id, default: []].append(file)
                        break
                    } else if file.repoRelativePath.hasPrefix(prefix) {
                        let stripped = String(file.repoRelativePath.dropFirst(prefix.count))
                        let displayPath = stripped.isEmpty ? file.repoRelativePath : stripped
                        filesByProjectID[project.id, default: []].append(GitChangedFile(
                            path: displayPath,
                            status: file.status,
                            repoRelativePath: file.repoRelativePath,
                            additions: file.additions,
                            deletions: file.deletions
                        ))
                        break
                    }
                }
            }
        }

        // Only show a worktree's stashes on the first project owning that worktree
        // to avoid duplicating stashes across monorepo sub-projects.
        var seenStashRoots = Set<String>()
        let projectScans = allProjects.map { project in
            let meta = metadataByProjectID[project.id]
            let stashes: [GitStashItem]
            if let meta, seenStashRoots.insert(meta.canonicalWorktreeRoot).inserted {
                stashes = meta.stashes
            } else {
                stashes = []
            }
            return ProjectChangesScan(
                project: project,
                relativeDisplayPath: project.relativeDisplayPath(from: rootURL),
                isRepo: meta != nil,
                branch: meta?.branch,
                files: filesByProjectID[project.id] ?? [],
                worktreeRoot: meta?.worktreeRoot,
                gitDirectory: meta?.gitDirectory,
                ahead: meta?.ahead ?? 0,
                behind: meta?.behind ?? 0,
                hasUpstream: meta?.hasUpstream ?? false,
                upstreamName: meta?.upstreamName,
                hasRemote: meta?.hasRemote ?? false,
                stashes: stashes,
                isTruncated: meta?.status.isTruncated ?? false,
                operation: meta?.operation,
                ignoredPaths: meta?.status.ignoredPaths ?? [],
                unresolvedConflictPaths: meta?.unresolvedConflictPaths ?? [],
                remotes: meta?.remotes ?? [],
                worktrees: meta?.worktrees ?? [],
                tags: meta?.tags ?? [],
                lastCommit: meta?.lastCommit,
                recentCommits: meta?.recentCommits ?? []
            )
        }

        return MultiProjectScan(config: config, projects: projectScans)
    }

    nonisolated static func scan(cwd: String) -> Scan {
        var cache: [String: GitRepoMetadata] = [:]
        guard let meta = probeGitRepo(cwd: cwd, cache: &cache) else {
            return .notRepository
        }
        return Scan(
            isRepo: true,
            branch: meta.branch,
            files: meta.status.files,
            worktreeRoot: meta.worktreeRoot,
            gitDirectory: meta.gitDirectory,
            ahead: meta.ahead,
            behind: meta.behind,
            hasUpstream: meta.hasUpstream,
            upstreamName: meta.upstreamName,
            hasRemote: meta.hasRemote,
            stashes: meta.stashes,
            isTruncated: meta.status.isTruncated,
            operation: meta.operation,
            ignoredPaths: meta.status.ignoredPaths,
            unresolvedConflictPaths: meta.unresolvedConflictPaths,
            remotes: meta.remotes,
            worktrees: meta.worktrees,
            tags: meta.tags,
            lastCommit: meta.lastCommit,
            recentCommits: meta.recentCommits
        )
    }

    nonisolated private static func probeGitRepo(
        cwd: String,
        cache: inout [String: GitRepoMetadata]
    ) -> GitRepoMetadata? {
        if GitScanExecutionContext.cancellationToken?.isCancelled == true {
            return nil
        }
        guard let revParseOutput = run(
            ["rev-parse", "--is-inside-work-tree", "--show-toplevel", "--absolute-git-dir"],
            cwd: cwd
        ) else {
            return nil
        }
        let revParseLines = revParseOutput
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard revParseLines.count >= 3,
              revParseLines[0] == "true",
              !revParseLines[1].isEmpty,
              !revParseLines[2].isEmpty else {
            return nil
        }
        let worktreeRoot = revParseLines[1]
        let gitDirectory = revParseLines[2]
        let activeRemote = RemoteGitExecutionContext.activeEndpoint(forCwd: cwd)
        let canonicalRoot: String
        if activeRemote != nil {
            canonicalRoot = WorkspaceProject.trimmedPath(for: URL(fileURLWithPath: worktreeRoot, isDirectory: true))
        } else {
            canonicalRoot = WorkspaceProject.trimmedPath(
                for: URL(fileURLWithPath: worktreeRoot, isDirectory: true).resolvingSymlinksInPath()
            )
        }
        if let cached = cache[canonicalRoot] {
            return cached
        }

        let coordinatorKey: String
        if let activeRemote {
            coordinatorKey = "remote:\(activeRemote.hostKey):\(activeRemote.port ?? 0):\(canonicalRoot)"
        } else {
            coordinatorKey = "local:\(canonicalRoot)"
        }

        let coordinatedMeta = GitRepoScanCoordinator.shared.scan(
            canonicalRoot: coordinatorKey,
            bypassCache: GitScanExecutionContext.bypassRepoCache || activeRemote != nil
        ) {
            let status = probePorcelainV2Status(cwd: worktreeRoot)
            let hasUpstream = status.upstreamName != nil && !(status.upstreamName?.isEmpty ?? true)
            let remotes = probeRemotes(cwd: worktreeRoot)
            let hasRemote = hasUpstream || !remotes.isEmpty
            let stashes = probeStashes(cwd: worktreeRoot)
            let worktrees = probeWorktrees(cwd: worktreeRoot, currentCanonicalRoot: canonicalRoot)
            let tags = probeRecentTags(cwd: worktreeRoot)
            let operation = detectGitOperation(gitDirectory: gitDirectory)
            let unresolved = detectUnresolvedConflicts(files: status.files, worktreeRoot: worktreeRoot)
            let isUnpushed = (status.ahead > 0 || !hasUpstream) && operation == nil && (status.branch != nil && status.branch != "HEAD")
            let lastCommit = probeLastCommit(cwd: worktreeRoot, isUnpushed: isUnpushed)
            let recentCommits = probeRecentCommits(cwd: worktreeRoot, limit: 15)

            return GitRepoMetadata(
                worktreeRoot: worktreeRoot,
                canonicalWorktreeRoot: canonicalRoot,
                gitDirectory: gitDirectory,
                branch: status.branch ?? "HEAD",
                ahead: status.ahead,
                behind: status.behind,
                hasUpstream: hasUpstream,
                upstreamName: status.upstreamName,
                hasRemote: hasRemote,
                stashes: stashes,
                operation: operation,
                status: status,
                unresolvedConflictPaths: unresolved,
                remotes: remotes,
                worktrees: worktrees,
                tags: tags,
                lastCommit: lastCommit,
                recentCommits: recentCommits
            )
        }
        guard let meta = coordinatedMeta else {
            return nil
        }

        cache[canonicalRoot] = meta
        return meta
    }

    /// Detects active Merge / Rebase / Cherry-Pick / Revert operations from `.git` markers,
    /// matching Winc's `discover::detect_operation`.
    nonisolated static func detectGitOperation(gitDirectory: String) -> GitOperationState? {
        if let remote = RemoteGitExecutionContext.activeEndpoint(forCwd: gitDirectory) {
            if let channel = RemoteSSHChannelBroker.shared.channel(forSurfaceId: remote.surfaceId) {
                if let op = channel.detectGitOperationSync(gitDirectory: gitDirectory) {
                    switch op.kind {
                    case "rebase-merge", "rebase-apply":
                        return .rebase(current: op.current, total: op.total)
                    case "merge":
                        return .merge
                    case "cherry-pick":
                        return .cherryPick
                    case "revert":
                        return .revert
                    default:
                        return nil
                    }
                }
                return nil
            }
            guard let sock = remote.controlSocketPath else { return nil }
            let quotedDir = RemoteSSHExecutor.shellQuote(gitDirectory)
            let cmd = """
            d=\(quotedDir); if [ -d "$d/rebase-merge" ]; then printf 'rebase-merge\\t%s\\t%s\\n' "$(cat "$d/rebase-merge/msgnum" 2>/dev/null)" "$(cat "$d/rebase-merge/end" 2>/dev/null)"; elif [ -d "$d/rebase-apply" ]; then printf 'rebase-apply\\t%s\\t%s\\n' "$(cat "$d/rebase-apply/next" 2>/dev/null)" "$(cat "$d/rebase-apply/last" 2>/dev/null)"; elif [ -e "$d/MERGE_HEAD" ]; then printf 'merge\\n'; elif [ -e "$d/CHERRY_PICK_HEAD" ]; then printf 'cherry-pick\\n'; elif [ -e "$d/REVERT_HEAD" ]; then printf 'revert\\n'; fi
            """
            let res = RemoteSSHExecutor.runSync(
                controlSocketPath: sock,
                target: remote.sshTarget,
                port: remote.port,
                remoteCommand: cmd,
                timeout: 6
            )
            let line = res.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("rebase-merge") || line.hasPrefix("rebase-apply") {
                let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
                let cur = parts.count > 1 ? Int(parts[1].trimmingCharacters(in: .whitespaces)) : nil
                let tot = parts.count > 2 ? Int(parts[2].trimmingCharacters(in: .whitespaces)) : nil
                return .rebase(current: cur, total: tot)
            }
            if line == "merge" { return .merge }
            if line == "cherry-pick" { return .cherryPick }
            if line == "revert" { return .revert }
            return nil
        }

        let fm = FileManager.default
        let gitURL = URL(fileURLWithPath: gitDirectory, isDirectory: true)

        func readInt(_ relative: String) -> Int? {
            let url = gitURL.appendingPathComponent(relative)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let rebaseMerge = gitURL.appendingPathComponent("rebase-merge").path
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: rebaseMerge, isDirectory: &isDir), isDir.boolValue {
            return .rebase(
                current: readInt("rebase-merge/msgnum"),
                total: readInt("rebase-merge/end")
            )
        }
        let rebaseApply = gitURL.appendingPathComponent("rebase-apply").path
        isDir = false
        if fm.fileExists(atPath: rebaseApply, isDirectory: &isDir), isDir.boolValue {
            return .rebase(
                current: readInt("rebase-apply/next"),
                total: readInt("rebase-apply/last")
            )
        }
        if fm.fileExists(atPath: gitURL.appendingPathComponent("MERGE_HEAD").path) {
            return .merge
        }
        if fm.fileExists(atPath: gitURL.appendingPathComponent("CHERRY_PICK_HEAD").path) {
            return .cherryPick
        }
        if fm.fileExists(atPath: gitURL.appendingPathComponent("REVERT_HEAD").path) {
            return .revert
        }
        return nil
    }

    /// Returns every unmerged conflict path reported by Git status. Every unmerged
    /// index entry (including delete/modify and binary conflicts) remains unresolved
    /// until staged with `git add` or removed with `git rm`.
    nonisolated private static func detectUnresolvedConflicts(
        files: [GitChangedFile],
        worktreeRoot: String
    ) -> Set<String> {
        Set(files.filter(\.isConflict).map(\.repoRelativePath))
    }

    nonisolated private static func probePorcelainV2Status(cwd: String) -> PorcelainV2Status {
        // Omit `--ignored=matching` so Git keeps fsmonitor and untracked-cache
        // enabled instead of recursively stat()-ing every ignored build directory.
        guard let data = runData(
            [
                "-c", "core.quotepath=false",
                "status",
                "--porcelain=v2",
                "-z",
                "--branch",
                "--untracked-files=all",
                "--ignore-submodules=dirty",
            ],
            cwd: cwd,
            timeout: statusTimeoutSeconds
        ) else {
            return PorcelainV2Status()
        }
        var parsed = parsePorcelainV2(data, worktreeRoot: cwd, limit: statusLimit)
        // Skip numstat if truncated or empty to avoid unnecessary work on huge repos.
        if !parsed.files.isEmpty && !parsed.isTruncated {
            let stats = numstatByPath(cwd: cwd)
            if !stats.isEmpty {
                parsed.files = parsed.files.map { file in
                    guard let pair = stats[file.repoRelativePath] else { return file }
                    return GitChangedFile(
                        path: file.path,
                        status: file.status,
                        repoRelativePath: file.repoRelativePath,
                        additions: pair.additions,
                        deletions: pair.deletions
                    )
                }
            }
        }
        return parsed
    }

    /// Parses NUL-delimited `git status --porcelain=v2 -z --branch --ignored=matching` output
    /// with Winc's `STATUS_LIMIT = 10_000` cap and nested `.git` repository exclusion.
    nonisolated static func parsePorcelainV2(
        _ data: Data,
        worktreeRoot: String?,
        limit: Int = statusLimit
    ) -> PorcelainV2Status {
        var result = PorcelainV2Status()
        guard !data.isEmpty else { return result }

        let records = data.split(separator: 0, omittingEmptySubsequences: false)
        var index = 0
        while index < records.count {
            let raw = records[index]
            index += 1
            guard !raw.isEmpty, let line = String(data: raw, encoding: .utf8) else { continue }

            if line.hasPrefix("# ") {
                if line.hasPrefix("# branch.head ") {
                    let head = String(line.dropFirst("# branch.head ".count))
                    result.branch = (head == "(detached)" || head.isEmpty) ? "HEAD" : head
                } else if line.hasPrefix("# branch.upstream ") {
                    let upstream = String(line.dropFirst("# branch.upstream ".count))
                    if !upstream.isEmpty {
                        result.upstreamName = upstream
                    }
                } else if line.hasPrefix("# branch.ab ") {
                    let ab = String(line.dropFirst("# branch.ab ".count))
                    let parts = ab.split(separator: " ")
                    if parts.count == 2 {
                        result.ahead = abs(Int(parts[0]) ?? 0)
                        result.behind = abs(Int(parts[1]) ?? 0)
                    }
                }
                continue
            }

            guard let first = line.first else { continue }
            switch first {
            case "1":
                // `1 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <path>` (8 space-separated fields before path)
                let fields = line.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false)
                guard fields.count == 9 else { continue }
                if result.files.count >= limit {
                    result.isTruncated = true
                    continue
                }
                let xy = normalizePorcelainV2XY(String(fields[1]))
                let path = String(fields[8])
                result.files.append(GitChangedFile(path: path, status: xy))

            case "2":
                // `2 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <Xscore> <path>\0<origPath>`
                // Always consume the trailing origPath NUL record.
                if index < records.count {
                    index += 1
                }
                let fields = line.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: false)
                guard fields.count == 10 else { continue }
                if result.files.count >= limit {
                    result.isTruncated = true
                    continue
                }
                let xy = normalizePorcelainV2XY(String(fields[1]))
                let path = String(fields[9])
                result.files.append(GitChangedFile(path: path, status: xy))

            case "u":
                // `u <XY> <sub> <m1> <m2> <m3> <mW> <h1> <h2> <h3> <path>`
                let fields = line.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false)
                guard fields.count == 11 else { continue }
                if result.files.count >= limit {
                    result.isTruncated = true
                    continue
                }
                let xy = normalizePorcelainV2XY(String(fields[1]))
                let path = String(fields[10])
                result.files.append(GitChangedFile(path: path, status: xy))

            case "?":
                guard line.count > 2 else { continue }
                var path = String(line.dropFirst(2))
                // Trailing slash in untracked output indicates a nested repository or submodule directory.
                if path.hasSuffix("/") {
                    continue
                }
                if let worktreeRoot, RemoteGitExecutionContext.activeEndpoint(forCwd: worktreeRoot) == nil {
                    let candidateGit = URL(fileURLWithPath: worktreeRoot)
                        .appendingPathComponent(path)
                        .appendingPathComponent(".git")
                        .path
                    if FileManager.default.fileExists(atPath: candidateGit) {
                        continue
                    }
                }
                if result.files.count >= limit {
                    result.isTruncated = true
                    continue
                }
                if path.hasSuffix("/") {
                    path.removeLast()
                }
                result.files.append(GitChangedFile(path: path, status: "??"))

            case "!":
                guard line.count > 2 else { continue }
                if result.ignoredPaths.count >= limit {
                    result.isTruncated = true
                    continue
                }
                var path = String(line.dropFirst(2))
                while path.hasSuffix("/") {
                    path.removeLast()
                }
                if !path.isEmpty {
                    result.ignoredPaths.insert(path)
                }

            default:
                break
            }
        }

        return result
    }

    nonisolated private static func normalizePorcelainV2XY(_ xy: String) -> String {
        guard xy.count == 2 else { return xy }
        return String(xy.map { $0 == "." ? " " : $0 })
    }

    nonisolated private static func probeRemotes(cwd: String) -> [GitRemoteItem] {
        guard let output = run(["remote", "-v"], cwd: cwd), !output.isEmpty else { return [] }
        var seen = Set<String>()
        var items: [GitRemoteItem] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let tab = line.firstIndex(of: "\t") else { continue }
            let name = String(line[..<tab]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, seen.insert(name).inserted else { continue }
            let rest = String(line[line.index(after: tab)...]).trimmingCharacters(in: .whitespaces)
            let url = rest.split(separator: " ").first.map(String.init) ?? rest
            items.append(GitRemoteItem(name: name, url: url))
        }
        return items
    }

    nonisolated static func probeWorktrees(
        cwd: String,
        currentCanonicalRoot: String
    ) -> [GitWorktreeItem] {
        guard let output = run(["worktree", "list", "--porcelain"], cwd: cwd), !output.isEmpty else {
            return []
        }
        let isRemoteContext = RemoteGitExecutionContext.activeEndpoint(forCwd: cwd) != nil
        return parseWorktreesPorcelain(
            output,
            currentCanonicalRoot: currentCanonicalRoot,
            isRemoteContext: isRemoteContext
        )
    }

    /// Parses `git worktree list --porcelain` output into typed worktree items,
    /// marking the first entry as `isMain` and tagging AdeckDaemon-managed directories.
    nonisolated static func parseWorktreesPorcelain(
        _ output: String,
        currentCanonicalRoot: String,
        isRemoteContext: Bool,
        homeDirectory: String = NSHomeDirectory(),
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> [GitWorktreeItem] {
        var items: [GitWorktreeItem] = []
        var path: String?
        var head: String?
        var branch: String?
        var isLocked = false
        var isBare = false

        func flush() {
            guard let wtPath = path, !wtPath.isEmpty else { return }
            let canonical = isRemoteContext
                ? WorkspaceProject.trimmedPath(for: URL(fileURLWithPath: wtPath, isDirectory: true))
                : WorkspaceProject.trimmedPath(
                    for: URL(fileURLWithPath: wtPath, isDirectory: true).resolvingSymlinksInPath()
                )
            let isMissing = isRemoteContext ? false : !fileExists(wtPath)
            let name = URL(fileURLWithPath: wtPath).lastPathComponent
            let isMain = items.isEmpty
            let isDaemonManaged = !isRemoteContext && WincWorktreePathResolver.isDaemonManagedWorktree(
                path: wtPath,
                homeDirectory: homeDirectory
            )
            items.append(GitWorktreeItem(
                path: wtPath,
                name: name.isEmpty ? wtPath : name,
                headOid: head,
                branch: branch,
                isCurrent: canonical == currentCanonicalRoot,
                isLocked: isLocked,
                isMissing: isMissing,
                isBare: isBare,
                isMain: isMain,
                isDaemonManaged: isDaemonManaged
            ))
            path = nil
            head = nil
            branch = nil
            isLocked = false
            isBare = false
        }

        for rawLine in output.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty {
                flush()
                continue
            }
            if line.hasPrefix("worktree ") {
                flush()
                path = String(line.dropFirst("worktree ".count))
            } else if line.hasPrefix("HEAD ") {
                head = String(line.dropFirst("HEAD ".count))
            } else if line.hasPrefix("branch ") {
                let rawRef = String(line.dropFirst("branch ".count))
                branch = rawRef.hasPrefix("refs/heads/")
                    ? String(rawRef.dropFirst("refs/heads/".count))
                    : rawRef
            } else if line == "locked" || line.hasPrefix("locked ") {
                isLocked = true
            } else if line == "bare" {
                isBare = true
            }
        }
        flush()
        return items
    }

    nonisolated private static func probeRecentTags(cwd: String, limit: Int = 20) -> [String] {
        guard let output = run(
            ["for-each-ref", "--sort=-creatordate", "--count=\(limit)", "--format=%(refname:short)", "refs/tags"],
            cwd: cwd
        ), !output.isEmpty else {
            return []
        }
        return output.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    nonisolated private static func probeLastCommit(cwd: String, isUnpushed: Bool) -> GitLastCommitInfo? {
        guard let output = run(
            ["log", "-1", "--format=%H%x1f%h%x1f%s%x1f%cr%x1f%B"],
            cwd: cwd
        ), !output.isEmpty else {
            return nil
        }
        let parts = output.split(separator: "\u{1F}", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count >= 5 else { return nil }
        return GitLastCommitInfo(
            oid: String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines),
            shortOid: String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines),
            subject: String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines),
            fullMessage: String(parts[4]).trimmingCharacters(in: .whitespacesAndNewlines),
            relativeTime: String(parts[3]).trimmingCharacters(in: .whitespacesAndNewlines),
            isUnpushed: isUnpushed
        )
    }

    nonisolated private static func probeRecentCommits(cwd: String, limit: Int) -> [GitCommitLogItem] {
        guard let output = run(
            ["log", "-n", "\(limit)", "--format=%H%x1f%h%x1f%s%x1f%an%x1f%cr"],
            cwd: cwd
        ), !output.isEmpty else {
            return []
        }
        return output.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            let parts = line.split(separator: "\u{1F}", omittingEmptySubsequences: false)
            guard parts.count >= 5 else { return nil }
            return GitCommitLogItem(
                oid: String(parts[0]),
                shortOid: String(parts[1]),
                subject: String(parts[2]),
                author: String(parts[3]),
                relativeTime: String(parts[4])
            )
        }
    }

    nonisolated private static func probeStashes(cwd: String) -> [GitStashItem] {
        guard let output = run(
            ["stash", "list", "--format=%H%x1f%gs%x1f%cr"],
            cwd: cwd
        ), !output.isEmpty else {
            return []
        }
        var items: [GitStashItem] = []
        for (idx, rawLine) in output.split(separator: "\n", omittingEmptySubsequences: true).enumerated() {
            let parts = rawLine.split(separator: "\u{1F}", omittingEmptySubsequences: false)
            guard parts.count >= 3 else { continue }
            let oid = String(parts[0])
            let rawMsg = String(parts[1])
            let relTime = String(parts[2])
            let (branch, message) = parseStashSummary(rawMsg)
            items.append(GitStashItem(
                index: idx,
                oid: oid,
                message: message,
                branch: branch,
                relativeTime: relTime
            ))
        }
        return items
    }

    nonisolated private static func parseStashSummary(_ raw: String) -> (branch: String?, message: String) {
        // Formats: "WIP on main: abc1234 subject" or "On feature/x: custom message"
        for prefix in ["WIP on ", "On "] {
            if raw.hasPrefix(prefix), let colon = raw.range(of: ": ") {
                let branch = String(raw[raw.index(raw.startIndex, offsetBy: prefix.count)..<colon.lowerBound])
                let message = String(raw[colon.upperBound...])
                return (branch.isEmpty ? nil : branch, message.isEmpty ? raw : message)
            }
        }
        return (nil, raw)
    }

    nonisolated private static func unquoteGitPath(_ path: String) -> String {
        guard path.count >= 2, path.hasPrefix("\""), path.hasSuffix("\"") else {
            return path
        }
        return String(path.dropFirst().dropLast())
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    nonisolated private static func scopePrefix(
        forProjectPath projectPath: String,
        canonicalWorktreeRoot: String
    ) -> String {
        let canonicalProject = WorkspaceProject.trimmedPath(
            for: URL(fileURLWithPath: projectPath, isDirectory: true).resolvingSymlinksInPath()
        )
        let normalizedRoot = WorkspaceProject.trimmedPath(
            for: URL(fileURLWithPath: canonicalWorktreeRoot, isDirectory: true)
        )
        if canonicalProject == normalizedRoot {
            return ""
        }
        let rootPrefix = normalizedRoot.hasSuffix("/")
            ? normalizedRoot
            : normalizedRoot + "/"
        guard canonicalProject.hasPrefix(rootPrefix) else { return "" }
        let relative = String(canonicalProject.dropFirst(rootPrefix.count))
        return relative.hasSuffix("/") ? relative : relative + "/"
    }

    nonisolated static func diff(
        cwd: String,
        path: String,
        status: DiffReviewFileStatus = .changed
    ) -> String {
        if status == .conflict {
            return conflictDiff(cwd: cwd, path: path)
        }
        let unstaged = run(["diff", "--no-color", "--", path], cwd: cwd) ?? ""
        if !unstaged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return unstaged }
        let staged = run(["diff", "--no-color", "--cached", "--", path], cwd: cwd) ?? ""
        if !staged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return staged }
        return run(
            ["diff", "--no-color", "--no-index", "--", "/dev/null", path],
            cwd: cwd,
            acceptedExitStatuses: [0, 1]
        ) ?? ""
    }

    nonisolated private static func conflictDiff(cwd: String, path: String) -> String {
        // Prefer standard two-way diffs for unmerged files so side-by-side and inline views
        // align HEAD/base against the working tree; fall back to combined diff and --no-index
        // for add/delete conflict shapes where earlier stages are absent.
        let candidates: [(arguments: [String], acceptedExitStatuses: Set<Int32>)] = [
            (["diff", "--no-color", "HEAD", "--", path], [0]),
            (["diff", "--no-color", "--base", "--", path], [0]),
            (["diff", "--no-color", "--theirs", "--", path], [0]),
            (["diff", "--no-color", "--", path], [0]),
            (["diff", "--no-color", "--no-index", "--", "/dev/null", path], [0, 1]),
        ]
        var fallback = ""
        for candidate in candidates {
            guard let output = run(
                candidate.arguments,
                cwd: cwd,
                acceptedExitStatuses: candidate.acceptedExitStatuses
            ) else { continue }
            if !DiffReviewDocument(patch: output).hunks.isEmpty {
                return output
            }
            if fallback.isEmpty,
               !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fallback = output
            }
        }
        return fallback
    }

    /// Lightweight per-path `+/-` line counts from `git diff --numstat` without reading
    /// full patches or scanning untracked files into memory.
    nonisolated static func numstatByPath(cwd: String) -> [String: (additions: Int, deletions: Int)] {
        var totals: [String: (additions: Int, deletions: Int)] = [:]

        func parse(_ output: String) {
            for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
                let parts = rawLine.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count == 3 else { continue }
                let add = Int(parts[0]) ?? 0
                let del = Int(parts[1]) ?? 0
                let rawPath = String(parts[2])
                let normalizedPath = unquoteGitPath(rawPath)
                let prev = totals[normalizedPath] ?? (0, 0)
                totals[normalizedPath] = (prev.additions + add, prev.deletions + del)
            }
        }

        if let headDiff = run(["diff", "--numstat", "-M", "HEAD"], cwd: cwd) {
            parse(headDiff)
            return totals
        }

        // Unborn HEAD (brand-new git repo without commits yet): combine cached + working tree.
        if let cached = run(["diff", "--numstat", "-M", "--cached"], cwd: cwd) {
            parse(cached)
        }
        if let unstaged = run(["diff", "--numstat", "-M"], cwd: cwd) {
            parse(unstaged)
        }
        return totals
    }

    /// Reads the baseline bytes (`HEAD:<path>`, or conflict stage) without exceeding `maxBytes`.
    /// Untracked and newly added files return `(nil, true, false)` without spawning git.
    nonisolated static func baseFileBytes(
        cwd: String,
        path: String,
        status: DiffReviewFileStatus,
        maxBytes: Int = 16 * 1024 * 1024
    ) -> (data: Data?, missing: Bool, tooLarge: Bool) {
        switch status {
        case .new, .added:
            return (nil, true, false)
        default:
            break
        }

        let candidates: [String] = status == .conflict
            ? ["HEAD:\(path)", ":1:\(path)", ":2:\(path)"]
            : ["HEAD:\(path)", ":0:\(path)"]

        for spec in candidates {
            guard let sizeText = run(["cat-file", "-s", spec], cwd: cwd)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  let blobSize = Int(sizeText) else {
                continue
            }
            if blobSize > maxBytes {
                return (nil, false, true)
            }
            if let data = runData(["show", spec], cwd: cwd) {
                return (data, false, false)
            }
        }

        return (nil, true, false)
    }

    nonisolated static func runWithStderr(
        _ arguments: [String],
        cwd: String,
        extraEnv: [String: String] = [:]
    ) -> (status: Int32, stdout: String, stderr: String) {
        if let remote = RemoteGitExecutionContext.activeEndpoint(forCwd: cwd) {
            let res = RemoteGitExecutionContext.runGit(
                arguments: arguments,
                cwd: cwd,
                endpoint: remote,
                extraEnv: extraEnv,
                timeout: 120.0
            )
            let stdout = res.stdoutString
            let stderr = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            Task { @MainActor in
                WincGitOutputLog.shared.record(
                    cwd: "\(remote.formattedHostLabel):\(cwd)",
                    arguments: arguments,
                    exitCode: res.status,
                    stdout: stdout,
                    stderr: stderr
                )
            }
            return (res.status, stdout, stderr)
        }
        let process = Process()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        var env = ProcessInfo.processInfo.environment.merging(
            ["GIT_OPTIONAL_LOCKS": "0"], uniquingKeysWith: { _, new in new })
        for (key, value) in extraEnv {
            env[key] = value
        }
        process.environment = env
        process.standardOutput = outPipe
        process.standardError = errPipe
        do { try process.run() } catch {
            return (-1, "", error.localizedDescription)
        }

        // Drain stdout and stderr concurrently to avoid a 64KB POSIX pipe buffer deadlock
        // when git hooks or push/pull progress emit large stderr before closing stdout.
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 120.0)
        timer.setEventHandler {
            if process.isRunning {
                process.terminate()
            }
        }
        timer.resume()
        defer { timer.cancel() }

        let group = DispatchGroup()
        var outData = Data()
        var errData = Data()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.wait()
        process.waitUntilExit()
        let stdout = String(decoding: outData, as: UTF8.self)
        let stderr = String(decoding: errData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let status = process.terminationStatus
        Task { @MainActor in
            WincGitOutputLog.shared.record(
                cwd: cwd,
                arguments: arguments,
                exitCode: status,
                stdout: stdout,
                stderr: stderr
            )
        }
        return (status, stdout, stderr)
    }

    nonisolated static func run(
        _ arguments: [String],
        cwd: String,
        acceptedExitStatuses: Set<Int32> = [0]
    ) -> String? {
        guard let data = runData(
            arguments,
            cwd: cwd,
            acceptedExitStatuses: acceptedExitStatuses
        ) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    nonisolated static func runData(
        _ arguments: [String],
        cwd: String,
        acceptedExitStatuses: Set<Int32> = [0],
        timeout: TimeInterval = statusTimeoutSeconds
    ) -> Data? {
        let token = GitScanExecutionContext.cancellationToken
        if token?.isCancelled == true {
            return nil
        }
        if let remote = RemoteGitExecutionContext.activeEndpoint(forCwd: cwd) {
            let res = RemoteGitExecutionContext.runGit(
                arguments: arguments,
                cwd: cwd,
                endpoint: remote,
                timeout: timeout
            )
            return acceptedExitStatuses.contains(res.status) ? res.stdout : nil
        }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["GIT_OPTIONAL_LOCKS": "0"], uniquingKeysWith: { _, new in new })
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }

        if let token, !token.register(process) {
            if process.isRunning {
                process.terminate()
            }
            return nil
        }
        defer { token?.unregister(process) }

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler {
            if process.isRunning {
                process.terminate()
            }
        }
        timer.resume()
        defer { timer.cancel() }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if token?.isCancelled == true {
            return nil
        }
        guard acceptedExitStatuses.contains(process.terminationStatus) else { return nil }
        return data
    }
}

/// Cooperative cancellation token that immediately terminates any in-flight
/// local `git` subprocess when a scan is torn down or superseded.
final class GitScanCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var runningProcesses: [ObjectIdentifier: Process] = [:]

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func register(_ process: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        runningProcesses[ObjectIdentifier(process)] = process
        return true
    }

    func unregister(_ process: Process) {
        lock.lock()
        defer { lock.unlock() }
        runningProcesses.removeValue(forKey: ObjectIdentifier(process))
    }

    func cancel() {
        let toTerminate: [Process]
        lock.lock()
        cancelled = true
        toTerminate = Array(runningProcesses.values)
        runningProcesses.removeAll()
        lock.unlock()
        for process in toTerminate where process.isRunning {
            process.terminate()
        }
    }
}

enum GitScanExecutionContext {
    @TaskLocal static var cancellationToken: GitScanCancellationToken?
    /// Defaults to `true` so direct static scans (tests, explicit probes) always read fresh state;
    /// background/FSEvent scans set this to `false` to coalesce across subdirectories of the same repo.
    @TaskLocal static var bypassRepoCache: Bool = true
}

/// Serializes scans for the same canonical git worktree root and briefly
/// reuses fresh results when multiple workspace directories probe the same
/// repository concurrently.
private final class GitRepoScanCoordinator: @unchecked Sendable {
    static let shared = GitRepoScanCoordinator()

    private struct CachedMetadata {
        let metadata: ChangesSidebarModel.GitRepoMetadata
        let timestamp: CFAbsoluteTime
    }

    private let registryLock = NSLock()
    private var repoLocks: [String: NSLock] = [:]
    private var recentCache: [String: CachedMetadata] = [:]
    private let cacheTTL: CFAbsoluteTime = 1.5

    func scan(
        canonicalRoot: String,
        bypassCache: Bool,
        perform: () -> ChangesSidebarModel.GitRepoMetadata
    ) -> ChangesSidebarModel.GitRepoMetadata? {
        let repoLock = lock(for: canonicalRoot)
        repoLock.lock()
        defer { repoLock.unlock() }

        if GitScanExecutionContext.cancellationToken?.isCancelled == true {
            return nil
        }

        let now = CFAbsoluteTimeGetCurrent()
        if !bypassCache,
           let cached = cachedMetadata(for: canonicalRoot, now: now) {
            return cached
        }

        let fresh = perform()
        if GitScanExecutionContext.cancellationToken?.isCancelled == true {
            return nil
        }
        store(fresh, for: canonicalRoot, now: CFAbsoluteTimeGetCurrent())
        return fresh
    }

    private func lock(for root: String) -> NSLock {
        registryLock.lock()
        defer { registryLock.unlock() }
        if let existing = repoLocks[root] {
            return existing
        }
        let created = NSLock()
        repoLocks[root] = created
        return created
    }

    private func cachedMetadata(for root: String, now: CFAbsoluteTime) -> ChangesSidebarModel.GitRepoMetadata? {
        registryLock.lock()
        defer { registryLock.unlock() }
        guard let entry = recentCache[root] else { return nil }
        if now - entry.timestamp <= cacheTTL {
            return entry.metadata
        }
        recentCache.removeValue(forKey: root)
        return nil
    }

    private func store(_ metadata: ChangesSidebarModel.GitRepoMetadata, for root: String, now: CFAbsoluteTime) {
        registryLock.lock()
        defer { registryLock.unlock() }
        recentCache[root] = CachedMetadata(metadata: metadata, timestamp: now)
        if recentCache.count > 32 {
            recentCache = recentCache.filter { now - $0.value.timestamp <= cacheTTL }
        }
    }
}

@MainActor
final class ChangesDirectoryWatcher {
    private static let eventQueue = DispatchQueue(
        label: "dev.adeck.changes.fsevents",
        qos: .utility
    )

    private nonisolated(unsafe) var stream: FSEventStreamRef?
    private let onChange: () -> Void

    nonisolated static func shouldIgnoreEventPaths(_ paths: [String]) -> Bool {
        guard !paths.isEmpty else { return false }
        return paths.allSatisfy { path in
            path.contains("/.git/fsmonitor--daemon")
        }
    }

    init?(paths: [String], onChange: @escaping () -> Void) {
        guard !paths.isEmpty else { return nil }
        self.onChange = onChange
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil)
        // Directory-level coalesced events on a background queue avoid waking the
        // main thread for every individual file write during large builds.
        let flags = kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagWatchRoot
        stream = FSEventStreamCreate(
            nil,
            { _, info, _, rawPaths, _, _ in
                guard let info else { return }
                if let eventPaths = unsafeBitCast(rawPaths, to: NSArray.self) as? [String],
                   ChangesDirectoryWatcher.shouldIgnoreEventPaths(eventPaths) {
                    return
                }
                let watcher = Unmanaged<ChangesDirectoryWatcher>.fromOpaque(info).takeUnretainedValue()
                DispatchQueue.main.async { [weak watcher] in
                    watcher?.deliverChange()
                }
            },
            &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.35,
            FSEventStreamCreateFlags(flags))
        guard let stream else { return nil }
        FSEventStreamSetDispatchQueue(stream, Self.eventQueue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            return nil
        }
    }

    private func deliverChange() {
        guard stream != nil else { return }
        onChange()
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    func invalidate() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}

/// The "Changes" tab in the right sidebar: Winc-inspired Git Changes panel with
/// multi-subrepo support, staging checkboxes, branch switcher, sync pill, and stashes.
struct ChangesPanel: View {
    @ObservedObject var model: ChangesSidebarModel
    @State private var hostingWindow: NSWindow?

    var body: some View {
        WincGitChangesPanelView(
            model: model,
            mode: .sidebar(openDiff: { file, section in
                model.openDiff(for: file, in: section, over: hostingWindow)
            }),
            hostingWindow: hostingWindow
        )
        .background(
            ChangesActivityObserver(model: model, window: $hostingWindow)
                .frame(width: 0, height: 0)
        )
    }
}

/// Tracks the enclosing window's visibility (occlusion / miniaturization / view hiding)
/// so shared `ChangesSidebarModel` instances only watch and scan while at least one
/// visible tab is displaying them, and avoids redundant `hostingWindow` updates.
struct ChangesActivityObserver: NSViewRepresentable {
    let model: ChangesSidebarModel
    @Binding var window: NSWindow?

    func makeNSView(context: Context) -> ObserverView {
        ObserverView()
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.onWindowChange = { newWindow in
            if window !== newWindow {
                window = newWindow
            }
        }
        view.bind(to: model)
        // Defer visibility sync out of SwiftUI's updateNSView graph pass so
        // @Published mutations (e.g. `isRefreshing`) never re-enter GraphHost.
        view.scheduleVisibilityUpdate()
    }

    static func dismantleNSView(_ view: ObserverView, coordinator: ()) {
        view.tearDown()
    }

    final class ObserverView: NSView {
        private weak var model: ChangesSidebarModel?
        private weak var observedWindow: NSWindow?
        private var windowObservers: [NSObjectProtocol] = []
        private var pendingWindowVisibilityUpdate: DispatchWorkItem?
        private var pendingWindowChangeNotification = false
        private var activeOwnerID: String?
        var onWindowChange: ((NSWindow?) -> Void)?

        deinit {
            removeWindowObservers()
            if let ownerID = activeOwnerID, let model {
                Task { @MainActor [weak model] in
                    model?.stopObserving(owner: ownerID)
                }
            }
        }

        func bind(to nextModel: ChangesSidebarModel) {
            guard model !== nextModel else { return }
            detachModelAsynchronously()
            model = nextModel
        }

        func tearDown() {
            pendingWindowVisibilityUpdate?.cancel()
            pendingWindowVisibilityUpdate = nil
            pendingWindowChangeNotification = false
            removeWindowObservers()
            // Defer stopObserving out of dismantleNSView because
            // NSHostingView.deinit runs dismantleNSView while
            // GraphHost.invalidate() holds exclusive access to the graph.
            detachModelAsynchronously()
            model = nil
            onWindowChange = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            rebindWindowObservers()
            // Coalesce visibility across synchronous reparenting
            // (`removeFromSuperview` -> `addSubview`) so tab switches do not
            // tear down and recreate git watchers on the transient nil window.
            scheduleVisibilityUpdate(notifyWindowChange: true)
        }

        override func viewDidHide() {
            super.viewDidHide()
            scheduleVisibilityUpdate()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            scheduleVisibilityUpdate()
        }

        func scheduleVisibilityUpdate(notifyWindowChange: Bool = false) {
            if notifyWindowChange {
                pendingWindowChangeNotification = true
            }
            pendingWindowVisibilityUpdate?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingWindowVisibilityUpdate = nil
                let shouldNotifyWindow = self.pendingWindowChangeNotification
                self.pendingWindowChangeNotification = false
                if shouldNotifyWindow {
                    self.onWindowChange?(self.window)
                }
                self.updateVisibility()
            }
            pendingWindowVisibilityUpdate = work
            DispatchQueue.main.async(execute: work)
        }

        private func detachModelAsynchronously() {
            guard let ownerID = activeOwnerID else { return }
            activeOwnerID = nil
            guard let modelToStop = model else { return }
            DispatchQueue.main.async { [weak modelToStop] in
                modelToStop?.stopObserving(owner: ownerID)
            }
        }

        func updateVisibility() {
            let visible: Bool
            if let window {
                visible = window.occlusionState.contains(.visible)
                    && !window.isMiniaturized
                    && !isHiddenOrHasHiddenAncestor
            } else {
                visible = false
            }

            if visible {
                guard activeOwnerID == nil else { return }
                let ownerID = "changes:\(UUID().uuidString)"
                activeOwnerID = ownerID
                model?.startObserving(owner: ownerID)
            } else {
                guard let ownerID = activeOwnerID else { return }
                activeOwnerID = nil
                model?.stopObserving(owner: ownerID)
            }
        }

        private func rebindWindowObservers() {
            guard observedWindow !== window else { return }
            removeWindowObservers()
            observedWindow = window
            guard let window else { return }
            let names: [Notification.Name] = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
            ]
            for name in names {
                windowObservers.append(
                    NotificationCenter.default.addObserver(
                        forName: name,
                        object: window,
                        queue: .main
                    ) { [weak self] _ in
                        self?.scheduleVisibilityUpdate()
                    }
                )
            }
        }

        private func removeWindowObservers() {
            for observer in windowObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            windowObservers.removeAll()
            observedWindow = nil
        }
    }
}
