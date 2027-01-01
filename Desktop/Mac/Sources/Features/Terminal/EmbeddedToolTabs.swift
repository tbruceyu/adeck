#if os(macOS)
import AppKit
import AdeckHUD
import Combine
import GhosttyKit
import OSLog
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Tool Tab Kind & Split Primitives

enum EmbeddedToolTabKind: String, Equatable, Sendable {
    case filePreview
    case diffReview
    case gitLog
    case gitConflictResolver
    case agentSessionDetail
    case agentSessionHistory
    case tokenUsage

    var systemImage: String {
        switch self {
        case .filePreview: return "doc.text"
        case .diffReview: return "doc.text.magnifyingglass"
        case .gitLog: return "clock.arrow.circlepath"
        case .gitConflictResolver: return "exclamationmark.triangle"
        case .agentSessionDetail: return "sparkles"
        case .agentSessionHistory: return "clock"
        case .tokenUsage: return "chart.bar.xaxis"
        }
    }

    var localizedKindName: String {
        switch self {
        case .filePreview: return String(localized: "Files")
        case .diffReview: return String(localized: "Code Changes")
        case .gitLog: return String(localized: "Git Log")
        case .gitConflictResolver: return String(localized: "Resolve Conflicts")
        case .agentSessionDetail: return String(localized: "Agent Session")
        case .agentSessionHistory: return String(localized: "Session History")
        case .tokenUsage: return String(localized: "Token Usage")
        }
    }
}

/// Identifies a navigable slot inside a terminal window's top-tab split layout:
/// either the pinned Terminal tab (hosting its split tree) or a specific tool tab.
enum EmbeddedToolTabSlotID: Equatable, Hashable {
    case terminal
    case tool(UUID)
}

/// Binary split axis matching `SplitViewDirection` (`.horizontal` = left | right,
/// `.vertical` = top / bottom).
enum EmbeddedToolTabSplitAxis: Equatable, Hashable, Sendable {
    case horizontal
    case vertical

    var splitViewDirection: SplitViewDirection {
        switch self {
        case .horizontal: return .horizontal
        case .vertical: return .vertical
        }
    }
}

/// Drop zone over a tab group pane's content area for drag-to-split or drag-to-move.
enum EmbeddedToolTabDropZone: Equatable, Sendable {
    case left
    case right
    case top
    case bottom
    case center

    static func calculate(
        at point: CGPoint,
        in size: CGSize,
        allowCenter: Bool
    ) -> EmbeddedToolTabDropZone {
        guard size.width > 1, size.height > 1 else {
            return allowCenter ? .center : .right
        }
        let relX = min(max(point.x / size.width, 0), 1)
        let relY = min(max(point.y / size.height, 0), 1)

        if allowCenter,
           relX > 0.28, relX < 0.72,
           relY > 0.28, relY < 0.72 {
            return .center
        }

        let distLeft = relX
        let distRight = 1 - relX
        let distTop = relY
        let distBottom = 1 - relY
        let minDist = min(distLeft, distRight, distTop, distBottom)

        if minDist == distLeft { return .left }
        if minDist == distRight { return .right }
        if minDist == distTop { return .top }
        return .bottom
    }
}

/// Drag payload for reordering tabs, moving tabs across split groups, or splitting
/// a tab into a new pane by dropping on an edge hot zone.
enum EmbeddedToolTabDragPayload: Equatable, Sendable {
    case terminal(sourceGroupID: UUID)
    case tool(tabID: UUID, sourceGroupID: UUID)

    var sourceGroupID: UUID {
        switch self {
        case .terminal(let groupID), .tool(_, let groupID):
            return groupID
        }
    }
}

// MARK: - Binary Tab Group Layout Tree (Orca-Style)

/// Immutable binary split tree describing how tab groups are arranged inside a
/// single terminal window's center workspace. Supports arbitrary horizontal and
/// vertical splits, ratio updates, equalization, and automatic pruning when a
/// non-terminal group becomes empty.
indirect enum EmbeddedToolTabLayoutNode: Equatable {
    case leaf(UUID)
    case split(
        id: UUID,
        axis: EmbeddedToolTabSplitAxis,
        first: EmbeddedToolTabLayoutNode,
        second: EmbeddedToolTabLayoutNode,
        ratio: CGFloat
    )

    static let minRatio: CGFloat = 0.15
    static let maxRatio: CGFloat = 0.85

    var isSplit: Bool {
        if case .split = self { return true }
        return false
    }

    var leafGroupIDs: [UUID] {
        switch self {
        case .leaf(let id):
            return [id]
        case .split(_, _, let first, let second, _):
            return first.leafGroupIDs + second.leafGroupIDs
        }
    }

    /// Topology hash excluding split ratios so SwiftUI rebuilds split containers
    /// cleanly on structural changes without tearing down live subtrees on drag resize.
    var structuralIdentity: Int {
        var hasher = Hasher()
        hashTopology(into: &hasher)
        return hasher.finalize()
    }

    private func hashTopology(into hasher: inout Hasher) {
        switch self {
        case .leaf(let id):
            hasher.combine(0)
            hasher.combine(id)
        case .split(let id, let axis, let first, let second, _):
            hasher.combine(1)
            hasher.combine(id)
            hasher.combine(axis)
            first.hashTopology(into: &hasher)
            second.hashTopology(into: &hasher)
        }
    }

    func contains(groupID: UUID) -> Bool {
        switch self {
        case .leaf(let id):
            return id == groupID
        case .split(_, _, let first, let second, _):
            return first.contains(groupID: groupID) || second.contains(groupID: groupID)
        }
    }

    func splitting(
        targetGroupID: UUID,
        newGroupID: UUID,
        zone: EmbeddedToolTabDropZone,
        ratio: CGFloat = 0.5
    ) -> EmbeddedToolTabLayoutNode {
        let clamped = Self.clampRatio(ratio)
        switch self {
        case .leaf(let id):
            guard id == targetGroupID else { return self }
            let splitID = UUID()
            let existingLeaf: EmbeddedToolTabLayoutNode = .leaf(id)
            let newLeaf: EmbeddedToolTabLayoutNode = .leaf(newGroupID)
            switch zone {
            case .left:
                return .split(id: splitID, axis: .horizontal, first: newLeaf, second: existingLeaf, ratio: clamped)
            case .right, .center:
                return .split(id: splitID, axis: .horizontal, first: existingLeaf, second: newLeaf, ratio: clamped)
            case .top:
                return .split(id: splitID, axis: .vertical, first: newLeaf, second: existingLeaf, ratio: clamped)
            case .bottom:
                return .split(id: splitID, axis: .vertical, first: existingLeaf, second: newLeaf, ratio: clamped)
            }
        case .split(let id, let axis, let first, let second, let currentRatio):
            return .split(
                id: id,
                axis: axis,
                first: first.splitting(targetGroupID: targetGroupID, newGroupID: newGroupID, zone: zone, ratio: clamped),
                second: second.splitting(targetGroupID: targetGroupID, newGroupID: newGroupID, zone: zone, ratio: clamped),
                ratio: currentRatio
            )
        }
    }

    func removing(groupID: UUID) -> EmbeddedToolTabLayoutNode? {
        switch self {
        case .leaf(let id):
            return id == groupID ? nil : self
        case .split(let id, let axis, let first, let second, let ratio):
            let nextFirst = first.removing(groupID: groupID)
            let nextSecond = second.removing(groupID: groupID)
            switch (nextFirst, nextSecond) {
            case (nil, nil):
                return nil
            case (let surviving?, nil):
                return surviving
            case (nil, let surviving?):
                return surviving
            case (let f?, let s?):
                return .split(id: id, axis: axis, first: f, second: s, ratio: ratio)
            }
        }
    }

    func updatingRatio(splitID: UUID, ratio: CGFloat) -> EmbeddedToolTabLayoutNode {
        let clamped = Self.clampRatio(ratio)
        switch self {
        case .leaf:
            return self
        case .split(let id, let axis, let first, let second, let currentRatio):
            if id == splitID {
                return .split(id: id, axis: axis, first: first, second: second, ratio: clamped)
            }
            return .split(
                id: id,
                axis: axis,
                first: first.updatingRatio(splitID: splitID, ratio: clamped),
                second: second.updatingRatio(splitID: splitID, ratio: clamped),
                ratio: currentRatio
            )
        }
    }

    func equalizing(splitID: UUID) -> EmbeddedToolTabLayoutNode {
        updatingRatio(splitID: splitID, ratio: 0.5)
    }

    func siblingGroupID(of groupID: UUID) -> UUID? {
        let ordered = leafGroupIDs
        guard let idx = ordered.firstIndex(of: groupID), ordered.count > 1 else {
            return nil
        }
        if idx > 0 {
            return ordered[idx - 1]
        }
        return ordered[idx + 1]
    }

    private static func clampRatio(_ ratio: CGFloat) -> CGFloat {
        min(max(ratio, minRatio), maxRatio)
    }
}

/// Per-pane tab group inside `EmbeddedToolTabDeck`. Exactly one group in a deck
/// owns `containsTerminal == true` so the window's live terminal PTY is never lost.
struct EmbeddedToolTabGroup: Equatable, Identifiable {
    let id: UUID
    var containsTerminal: Bool
    var tabIDs: [UUID]
    /// `nil` selects the pinned Terminal tab (valid only when `containsTerminal == true`).
    var activeTabID: UUID?

    var itemCount: Int {
        tabIDs.count + (containsTerminal ? 1 : 0)
    }

    var isEmpty: Bool {
        !containsTerminal && tabIDs.isEmpty
    }

    var isShowingTerminal: Bool {
        containsTerminal && activeTabID == nil
    }
}

// MARK: - Lightweight Snapshots for Background Suspension / Re-hydration

struct EmbeddedFileTabSnapshot: Equatable {
    let url: URL
    let kind: FilePreviewKind
    let systemOpenKind: SystemOpenKind
    let lineRange: FileLineRange?
}

struct EmbeddedDiffReviewPayload {
    let sourceTitle: String
    let entries: [DiffReviewEntry]
    let selectedID: String
    let initialSearchQuery: String
    let initialSearchOptions: AgentSessionSearchOptions
    let loader: DiffReviewViewModel.ContentLoader?
    let onFileSaved: (@MainActor () -> Void)?
    weak var liveChangesModel: ChangesSidebarModel?
}

struct EmbeddedGitLogPayload {
    let activeRepo: GitLogRepository
    let allRepos: [GitLogRepository]
}

struct EmbeddedGitConflictPayload {
    let section: ProjectChangesScan
    let initialFilePath: String?
    let remoteEndpoint: RemoteWorkspaceEndpoint?
    let onDidMutateRepo: (() -> Void)?
    let onContinueOperation: (() -> Void)?
}

struct EmbeddedAgentSessionPayload {
    let record: AgentSessionRecord
    let workingDirectory: String?
    let initialSearchQuery: String
    let initialSearchOptions: AgentSessionSearchOptions
    var initialScrollToTurnID: String? = nil
}

// MARK: - Per-Tab Session Model

/// Hosts a single auxiliary workspace tool (File Preview, Git Diff/Log/Conflicts,
/// Agent Session Detail/History, or Token Usage) as an in-window top tab inside a
/// `TerminalController`'s `EmbeddedToolTabDeck`. Supports automatic background LRU
/// suspension to reclaim Winc editor buffers, diff/git caches, and SwiftUI backing
/// stores while preserving tab identity.
@MainActor
final class EmbeddedToolTabSession: ObservableObject, Identifiable {
    let id = UUID()
    let kind: EmbeddedToolTabKind
    let deduplicationKey: String

    @Published private(set) var title: String
    @Published private(set) var subtitle: String?
    @Published private(set) var iconName: String
    @Published private(set) var isSuspended: Bool = false
    @Published private(set) var isDirty: Bool = false
    @Published private(set) var hydrationToken: Int = 0
    @Published private(set) var isVisibleInPane: Bool = false
    @Published private(set) var isFocusedInPane: Bool = false

    /// Persistent AppKit hosting view retained while this tab is warm (not suspended)
    /// so switching tabs hides rather than destroys rendered Agent Session / Winc views.
    /// Released immediately on `suspend()` and `teardown()` to keep memory bounded.
    private(set) var cachedHostingView: NSHostingView<EmbeddedToolTabContentView>?

    /// Updated whenever this tab becomes active so the manager can suspend the
    /// oldest inactive tool tabs beyond `EmbeddedToolTabManager.maxWarmInactiveTabs`.
    var lastActiveAt: Date = Date()

    weak var deck: EmbeddedToolTabDeck?

    // Live per-kind view models (released when suspended or torn down).
    private(set) var fileWorkspace: WincWorkspaceController?
    private(set) var diffViewModel: DiffReviewViewModel?
    private(set) var gitLogViewModel: GitLogViewModel?
    private(set) var conflictViewModel: GitConflictResolverViewModel?
    private(set) var tokenUsageModel: TokenUsageDashboardModel?

    // Lightweight re-hydration state preserved while suspended.
    private var suspendedFileSnapshot: EmbeddedFileTabSnapshot?
    private var diffPayload: EmbeddedDiffReviewPayload?
    private var gitLogPayload: EmbeddedGitLogPayload?
    private var conflictPayload: EmbeddedGitConflictPayload?
    @Published private(set) var agentSessionPayload: EmbeddedAgentSessionPayload?
    @Published private(set) var agentSessionTurnJumpToken: Int = 0

    private var customTitleObserver: NSObjectProtocol?
    private var cancellables: Set<AnyCancellable> = []

    init(
        kind: EmbeddedToolTabKind,
        deduplicationKey: String,
        title: String,
        subtitle: String? = nil
    ) {
        self.kind = kind
        self.deduplicationKey = deduplicationKey
        self.title = title
        self.subtitle = subtitle
        self.iconName = kind.systemImage
    }

    deinit {
        if let customTitleObserver {
            NotificationCenter.default.removeObserver(customTitleObserver)
        }
    }

    // MARK: - Identity & Reference Helpers

    var fileURL: URL? {
        guard kind == .filePreview else { return nil }
        return fileWorkspace?.activeTab?.url ?? suspendedFileSnapshot?.url
    }

    func relativePath(from workspaceRoot: URL?) -> String? {
        guard let url = fileURL, let root = workspaceRoot else { return nil }
        let filePath = url.standardizedFileURL.path(percentEncoded: false)
        var rootPath = root.standardizedFileURL.path(percentEncoded: false)
        if !rootPath.hasSuffix("/") { rootPath += "/" }
        guard filePath.hasPrefix(rootPath) else { return nil }
        let rel = String(filePath.dropFirst(rootPath.count))
        return rel.isEmpty ? nil : rel
    }

    var tooltipText: String {
        if let subtitle, !subtitle.isEmpty, subtitle != title {
            return "\(title)\n\(subtitle)"
        }
        return title
    }

    // MARK: - Dirty State & Close Confirmation

    var hasUnsavedChanges: Bool {
        guard !isSuspended else { return false }
        switch kind {
        case .filePreview:
            return fileWorkspace?.tabs.contains(where: { $0.wincController.snapshot.isDirty }) == true
        case .diffReview:
            return diffViewModel?.activeEditorController?.snapshot.isDirty == true
        case .gitConflictResolver:
            return conflictViewModel?.hasUnsavedEditsInSelectedFile == true
        case .gitLog, .agentSessionDetail, .agentSessionHistory, .tokenUsage:
            return false
        }
    }

    /// Prompts the user to save/discard unsaved edits before closing this tab.
    /// Returns `true` if the tab may close.
    func confirmCloseIfNeeded() -> Bool {
        guard !isSuspended else { return true }
        switch kind {
        case .filePreview:
            return fileWorkspace?.confirmCloseAllTabs() ?? true
        case .diffReview:
            guard let vm = diffViewModel,
                  let editor = vm.activeEditorController,
                  editor.snapshot.isDirty else {
                return true
            }
            let fileName = vm.selectedEntry.map {
                ($0.path as NSString).lastPathComponent
            } ?? ""
            return DiffReviewWindowController.confirmDiscardOrSave(
                fileName: fileName,
                save: { editor.save() }
            )
        case .gitConflictResolver:
            guard let vm = conflictViewModel,
                  vm.hasUnsavedEditsInSelectedFile else {
                return true
            }
            return vm.confirmDiscardUnsavedEdits()
        case .gitLog, .agentSessionDetail, .agentSessionHistory, .tokenUsage:
            return true
        }
    }

    /// Reference path or identifier suitable for tab context menu "Copy Path / ID".
    var copyableReference: (label: String, value: String)? {
        switch kind {
        case .filePreview:
            if let path = fileURL?.path(percentEncoded: false) {
                return (String(localized: "Copy File Path"), path)
            }
            return nil
        case .diffReview:
            if let entry = diffViewModel?.selectedEntry ?? diffPayload?.entries.first {
                return (String(localized: "Copy File Path"), entry.path)
            }
            return nil
        case .gitLog:
            if let path = gitLogViewModel?.activeRepository?.path ?? gitLogPayload?.activeRepo.path {
                return (String(localized: "Copy Repository Path"), path)
            }
            return nil
        case .gitConflictResolver:
            if let root = conflictPayload?.section.worktreeRoot {
                return (String(localized: "Copy Repository Path"), root)
            }
            return nil
        case .agentSessionDetail:
            if let id = agentSessionPayload?.record.id {
                return (String(localized: "Copy Session ID"), id)
            }
            return nil
        case .agentSessionHistory, .tokenUsage:
            return nil
        }
    }

    /// Working directory or file location for Reveal in Finder.
    var revealablePath: String? {
        switch kind {
        case .filePreview:
            return fileURL?.path(percentEncoded: false)
        case .diffReview:
            if let entry = diffViewModel?.selectedEntry ?? diffPayload?.entries.first,
               FileManager.default.fileExists(atPath: entry.path) {
                return entry.path
            }
            return nil
        case .gitLog:
            return gitLogViewModel?.activeRepository?.path ?? gitLogPayload?.activeRepo.path
        case .gitConflictResolver:
            return conflictPayload?.section.worktreeRoot
        case .agentSessionDetail:
            return agentSessionPayload?.workingDirectory
        case .agentSessionHistory, .tokenUsage:
            return nil
        }
    }

    // MARK: - Configuration per Kind

    func openFile(
        url: URL,
        kind previewKind: FilePreviewKind,
        systemOpenKind: SystemOpenKind,
        lineRange: FileLineRange?
    ) {
        let wasNilWorkspace = fileWorkspace == nil
        isSuspended = false
        let workspace = ensureFileWorkspace()
        let tab = workspace.openTab(
            url: url,
            kind: previewKind,
            systemOpenKind: systemOpenKind,
            lineRange: lineRange
        )
        workspace.isWindowActive = true
        observeFileTab(tab)
        updateFilePreviewMetadata(tab: tab)
        if wasNilWorkspace {
            hydrationToken &+= 1
        }
    }

    func reloadFileFromDisk() {
        guard kind == .filePreview else { return }
        resumeIfSuspended()
        fileWorkspace?.activeTab?.reloadFromDisk()
    }

    func configureDiffReview(_ payload: EmbeddedDiffReviewPayload) {
        self.diffPayload = payload
        isSuspended = false
        let vm = diffViewModel ?? DiffReviewViewModel()
        diffViewModel = vm
        vm.configure(
            sourceTitle: payload.sourceTitle,
            entries: payload.entries,
            selectedID: payload.selectedID,
            loader: payload.loader,
            onFileSaved: payload.onFileSaved,
            liveChangesModel: payload.liveChangesModel,
            initialSearchQuery: payload.initialSearchQuery,
            initialSearchOptions: payload.initialSearchOptions
        )
        subtitle = payload.sourceTitle
        title = Self.diffTitle(sourceTitle: payload.sourceTitle, selectedPath: vm.selectedEntry?.path)
        iconName = kind.systemImage
        hydrationToken &+= 1
    }

    func configureGitLog(_ payload: EmbeddedGitLogPayload) {
        self.gitLogPayload = payload
        isSuspended = false
        let vm = gitLogViewModel ?? GitLogViewModel()
        gitLogViewModel = vm
        vm.configure(activeRepo: payload.activeRepo, allRepos: payload.allRepos)
        subtitle = payload.activeRepo.path
        title = Self.gitLogTitle(repo: payload.activeRepo)
        iconName = kind.systemImage
        hydrationToken &+= 1
    }

    func configureGitConflictResolver(_ payload: EmbeddedGitConflictPayload) {
        self.conflictPayload = payload
        isSuspended = false
        guard let root = payload.section.worktreeRoot else { return }
        let conflictFiles = payload.section.files.filter(\.isConflict)
        guard !conflictFiles.isEmpty else { return }
        let vm = conflictViewModel ?? GitConflictResolverViewModel()
        conflictViewModel = vm
        vm.configure(GitConflictResolverConfiguration(
            projectName: payload.section.project.name,
            worktreeRoot: root,
            branch: payload.section.branch,
            operation: payload.section.operation,
            remoteEndpoint: payload.remoteEndpoint,
            conflictFiles: conflictFiles,
            initialFilePath: payload.initialFilePath,
            onDidMutateRepo: payload.onDidMutateRepo,
            onContinueOperation: payload.onContinueOperation
        ))
        subtitle = root
        title = Self.conflictTitle(projectName: payload.section.project.name)
        iconName = kind.systemImage
        hydrationToken &+= 1
    }

    func configureAgentSessionDetail(_ payload: EmbeddedAgentSessionPayload) {
        let sameSession = agentSessionPayload?.record.id == payload.record.id && !isSuspended
        self.agentSessionPayload = payload
        isSuspended = false
        subtitle = payload.workingDirectory
        iconName = kind.systemImage
        installAgentTitleObserverIfNeeded()
        updateAgentSessionTitle()

        if payload.initialScrollToTurnID != nil {
            agentSessionTurnJumpToken &+= 1
        }

        if sameSession {
            if !payload.initialSearchQuery.isEmpty {
                let userInfo: [AnyHashable: Any] = [
                    AgentSessionDetailSearchUpdate.sessionIDKey: payload.record.id,
                    AgentSessionDetailSearchUpdate.queryKey: payload.initialSearchQuery,
                    AgentSessionDetailSearchUpdate.optionsKey: payload.initialSearchOptions,
                ]
                NotificationCenter.default.post(
                    name: AgentSessionDetailSearchUpdate.notificationName,
                    object: nil,
                    userInfo: userInfo
                )
            }
        } else {
            hydrationToken &+= 1
        }
    }

    func updateAgentSessionNavigation(
        searchQuery: String,
        searchOptions: AgentSessionSearchOptions,
        scrollToTurnID: String?
    ) {
        guard let existing = agentSessionPayload else { return }
        agentSessionPayload = EmbeddedAgentSessionPayload(
            record: existing.record,
            workingDirectory: existing.workingDirectory,
            initialSearchQuery: searchQuery.isEmpty ? existing.initialSearchQuery : searchQuery,
            initialSearchOptions: searchQuery.isEmpty ? existing.initialSearchOptions : searchOptions,
            initialScrollToTurnID: scrollToTurnID ?? existing.initialScrollToTurnID
        )
        if scrollToTurnID != nil {
            agentSessionTurnJumpToken &+= 1
        }
        if !searchQuery.isEmpty {
            NotificationCenter.default.post(
                name: AgentSessionDetailSearchUpdate.notificationName,
                object: nil,
                userInfo: [
                    AgentSessionDetailSearchUpdate.sessionIDKey: existing.record.id,
                    AgentSessionDetailSearchUpdate.queryKey: searchQuery,
                    AgentSessionDetailSearchUpdate.optionsKey: searchOptions,
                ]
            )
        }
    }

    func configureAgentSessionHistory() {
        isSuspended = false
        title = String(localized: "Session History")
        iconName = kind.systemImage
        hydrationToken &+= 1
    }

    func configureTokenUsage() {
        isSuspended = false
        let model = tokenUsageModel ?? TokenUsageDashboardModel()
        tokenUsageModel = model
        model.reload()
        title = String(localized: "Token Usage")
        iconName = kind.systemImage
        hydrationToken &+= 1
    }

    func setPaneVisibility(isVisible: Bool, isFocused: Bool) {
        if isVisibleInPane != isVisible {
            isVisibleInPane = isVisible
        }
        if isFocusedInPane != isFocused {
            isFocusedInPane = isFocused
        }
    }

    func ensureHostingView(deck: EmbeddedToolTabDeck) -> NSHostingView<EmbeddedToolTabContentView> {
        if let existing = cachedHostingView {
            return existing
        }
        let view = NSHostingView(rootView: EmbeddedToolTabContentView(session: self, deck: deck))
        view.translatesAutoresizingMaskIntoConstraints = true
        view.autoresizingMask = []
        cachedHostingView = view
        return view
    }

    func releaseHostingView() {
        setPaneVisibility(isVisible: false, isFocused: false)
        cachedHostingView?.removeFromSuperview()
        cachedHostingView = nil
    }

    // MARK: - Background Suspension & On-Demand Re-hydration

    @discardableResult
    func suspend() -> Bool {
        guard !isSuspended, !hasUnsavedChanges else { return false }

        releaseHostingView()

        switch kind {
        case .filePreview:
            if let workspace = fileWorkspace {
                if let tab = workspace.activeTab ?? workspace.tabs.first {
                    suspendedFileSnapshot = EmbeddedFileTabSnapshot(
                        url: tab.url,
                        kind: tab.kind,
                        systemOpenKind: tab.systemOpenKind,
                        lineRange: nil
                    )
                }
                cancellables.removeAll()
                workspace.reset()
                workspace.delegate = nil
                fileWorkspace = nil
            }
        case .diffReview:
            if let vm = diffViewModel {
                if let currentSelected = vm.selectedEntry?.id, let payload = diffPayload {
                    diffPayload = EmbeddedDiffReviewPayload(
                        sourceTitle: payload.sourceTitle,
                        entries: vm.entries.isEmpty ? payload.entries : vm.entries,
                        selectedID: currentSelected,
                        initialSearchQuery: vm.searchQuery,
                        initialSearchOptions: payload.initialSearchOptions,
                        loader: payload.loader,
                        onFileSaved: payload.onFileSaved,
                        liveChangesModel: payload.liveChangesModel
                    )
                }
                vm.clear()
                diffViewModel = nil
            }
        case .gitLog:
            if let vm = gitLogViewModel {
                if let activeRepo = vm.activeRepository {
                    gitLogPayload = EmbeddedGitLogPayload(
                        activeRepo: activeRepo,
                        allRepos: vm.repositories.isEmpty ? [activeRepo] : vm.repositories
                    )
                }
                vm.releaseCaches()
                gitLogViewModel = nil
            }
        case .gitConflictResolver:
            conflictViewModel?.releaseLoadedDocuments()
            conflictViewModel = nil
        case .agentSessionDetail:
            break
        case .agentSessionHistory:
            break
        case .tokenUsage:
            tokenUsageModel = nil
        }

        isDirty = false
        isSuspended = true
        return true
    }

    func resumeIfSuspended() {
        lastActiveAt = Date()
        guard isSuspended else {
            if kind == .tokenUsage {
                tokenUsageModel?.reload()
            } else if kind == .filePreview {
                fileWorkspace?.checkActiveTabDiskSync()
            }
            return
        }
        isSuspended = false

        switch kind {
        case .filePreview:
            if let snap = suspendedFileSnapshot {
                suspendedFileSnapshot = nil
                openFile(
                    url: snap.url,
                    kind: snap.kind,
                    systemOpenKind: snap.systemOpenKind,
                    lineRange: snap.lineRange
                )
            }
        case .diffReview:
            if let payload = diffPayload {
                configureDiffReview(payload)
            }
        case .gitLog:
            if let payload = gitLogPayload {
                configureGitLog(payload)
            }
        case .gitConflictResolver:
            if let payload = conflictPayload {
                configureGitConflictResolver(payload)
            }
        case .agentSessionDetail:
            hydrationToken &+= 1
        case .agentSessionHistory:
            hydrationToken &+= 1
        case .tokenUsage:
            configureTokenUsage()
        }
    }

    func teardown() {
        releaseHostingView()
        cancellables.removeAll()
        if let customTitleObserver {
            NotificationCenter.default.removeObserver(customTitleObserver)
            self.customTitleObserver = nil
        }
        fileWorkspace?.reset()
        fileWorkspace?.delegate = nil
        fileWorkspace = nil
        diffViewModel?.clear()
        diffViewModel = nil
        gitLogViewModel?.releaseCaches()
        gitLogViewModel = nil
        conflictViewModel?.releaseLoadedDocuments()
        conflictViewModel = nil
        tokenUsageModel = nil
        suspendedFileSnapshot = nil
        diffPayload = nil
        gitLogPayload = nil
        conflictPayload = nil
        isDirty = false
    }

    // MARK: - Keyboard Handling for Active Tool Tab

    func handleKeyEvent(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard !isSuspended else { return false }

        switch kind {
        case .filePreview:
            guard let workspace = fileWorkspace else { return false }
            return workspace.handleKeyEvent(event, in: window, chromeMode: .embeddedInTerminal)

        case .diffReview:
            guard let vm = diffViewModel else { return false }
            if EscapeClosableWindow.shouldDismiss(for: event), !vm.searchQuery.isEmpty {
                vm.searchQuery = ""
                return true
            }
            return false

        case .gitLog:
            guard let vm = gitLogViewModel else { return false }
            if EscapeClosableWindow.shouldDismiss(for: event) {
                if vm.compareResult != nil {
                    vm.clearCompare()
                    return true
                }
                if !vm.filter.query.isEmpty {
                    vm.filter.query = ""
                    vm.applyFilterImmediately()
                    return true
                }
                return false
            }
            return handleGitLogKeyDown(event, viewModel: vm, window: window)

        case .gitConflictResolver:
            guard let vm = conflictViewModel else { return false }
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if flags == [.command, .option], chars == "[" || event.keyCode == 33 {
                vm.navigateConflict(step: -1)
                return true
            }
            if flags == [.command, .option], chars == "]" || event.keyCode == 30 {
                vm.navigateConflict(step: 1)
                return true
            }
            if flags == .command, chars == "s" {
                vm.applyCurrentMerge()
                return true
            }
            return false

        case .agentSessionDetail, .agentSessionHistory, .tokenUsage:
            return false
        }
    }

    private func handleGitLogKeyDown(_ event: NSEvent, viewModel: GitLogViewModel, window: NSWindow) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if mods == .command && chars == "f" {
            NotificationCenter.default.post(name: .gitLogFocusSearch, object: nil)
            return true
        }
        if mods == .command && chars == "r" {
            viewModel.refresh()
            return true
        }
        if window.firstResponder is NSTextView {
            return false
        }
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
        case 48 where mods.isEmpty:
            viewModel.isFileListFocused.toggle()
            if viewModel.isFileListFocused && viewModel.selectedFileID == nil {
                viewModel.selectedFileID = viewModel.activeFileList.first?.id
            }
            return true
        case 126 where mods.isEmpty:
            if viewModel.isFileListFocused {
                viewModel.moveFileSelection(delta: -1)
            } else {
                viewModel.moveCommitSelection(delta: -1)
            }
            return true
        case 125 where mods.isEmpty:
            if viewModel.isFileListFocused {
                viewModel.moveFileSelection(delta: 1)
            } else {
                viewModel.moveCommitSelection(delta: 1)
            }
            return true
        case 36 where mods.isEmpty && viewModel.isFileListFocused,
             76 where mods.isEmpty && viewModel.isFileListFocused:
            if let fileID = viewModel.selectedFileID,
               let file = viewModel.activeFileList.first(where: { $0.id == fileID }) {
                viewModel.openFileDiff(file, over: window)
                return true
            }
        default:
            break
        }
        return false
    }

    // MARK: - Pop Out to Standalone Floating Window

    func popOutToFloatingWindow() {
        let anchorWindow = deck?.controller?.window

        switch kind {
        case .filePreview:
            let snap: EmbeddedFileTabSnapshot?
            if let tab = fileWorkspace?.activeTab ?? fileWorkspace?.tabs.first {
                snap = EmbeddedFileTabSnapshot(
                    url: tab.url,
                    kind: tab.kind,
                    systemOpenKind: tab.systemOpenKind,
                    lineRange: nil
                )
            } else {
                snap = suspendedFileSnapshot
            }
            guard let snap else { return }
            FilePreviewController.shared.presentInFloatingWindow(
                url: snap.url,
                kind: snap.kind,
                systemOpenKind: snap.systemOpenKind,
                over: anchorWindow,
                lineRange: snap.lineRange
            )

        case .diffReview:
            guard let payload = diffPayload else { return }
            let selectedID = diffViewModel?.selectedEntry?.id ?? payload.selectedID
            DiffReviewWindowController.shared.presentInFloatingWindow(
                sourceTitle: payload.sourceTitle,
                entries: diffViewModel?.entries.isEmpty == false ? (diffViewModel?.entries ?? payload.entries) : payload.entries,
                selectedID: selectedID,
                initialSearchQuery: diffViewModel?.searchQuery ?? payload.initialSearchQuery,
                initialSearchOptions: payload.initialSearchOptions,
                loader: payload.loader,
                onFileSaved: payload.onFileSaved,
                liveChangesModel: payload.liveChangesModel,
                over: anchorWindow
            )

        case .gitLog:
            let repo = gitLogViewModel?.activeRepository ?? gitLogPayload?.activeRepo
            let all = gitLogViewModel?.repositories ?? gitLogPayload?.allRepos ?? []
            guard let repo else { return }
            GitLogWindowController.shared.presentInFloatingWindow(
                activeRepo: repo,
                allRepos: all.isEmpty ? [repo] : all,
                over: anchorWindow
            )

        case .gitConflictResolver:
            guard let payload = conflictPayload else { return }
            GitConflictResolverWindowController.shared.presentInFloatingWindow(
                section: payload.section,
                initialFilePath: payload.initialFilePath,
                remoteEndpoint: payload.remoteEndpoint,
                onDidMutateRepo: payload.onDidMutateRepo,
                onContinueOperation: payload.onContinueOperation,
                over: anchorWindow
            )

        case .agentSessionDetail:
            guard let payload = agentSessionPayload else { return }
            AgentSessionDetailWindowController.presentInFloatingOrDrawer(
                record: payload.record,
                workingDirectory: payload.workingDirectory,
                initialSearchQuery: payload.initialSearchQuery,
                initialSearchOptions: payload.initialSearchOptions,
                over: anchorWindow
            )

        case .agentSessionHistory:
            AgentSessionHistoryWindowController.shared.presentInFloatingWindow()

        case .tokenUsage:
            TokenUsageWindowController.shared.presentInFloatingWindow()
        }

        deck?.closeTab(id, confirmIfDirty: false)
    }

    // MARK: - Helpers

    private func ensureFileWorkspace() -> WincWorkspaceController {
        if let fileWorkspace { return fileWorkspace }
        let workspace = WincWorkspaceController()
        workspace.delegate = self
        fileWorkspace = workspace
        return workspace
    }

    private func observeFileTab(_ tab: WincWorkspaceTab) {
        cancellables.removeAll()
        tab.wincController.$snapshot
            .map(\.isDirty)
            .removeDuplicates()
            .sink { [weak self] dirty in
                self?.isDirty = dirty
            }
            .store(in: &cancellables)
    }

    private func updateFilePreviewMetadata(tab: WincWorkspaceTab) {
        title = tab.fileName
        subtitle = tab.url.path(percentEncoded: false)
        iconName = tab.tabIconName
        isDirty = tab.wincController.snapshot.isDirty
    }

    private func installAgentTitleObserverIfNeeded() {
        guard customTitleObserver == nil else { return }
        customTitleObserver = NotificationCenter.default.addObserver(
            forName: AgentSessionCustomTitleStore.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateAgentSessionTitle()
            }
        }
    }

    private func updateAgentSessionTitle() {
        guard let payload = agentSessionPayload else { return }
        let resolved = AgentSessionCustomTitleStore.shared.applyingCustomTitle(to: payload.record)
        let baseTitle = resolved.title.isEmpty ? resolved.shortID : resolved.title
        let folderName = payload.workingDirectory
            .map { URL(fileURLWithPath: $0).lastPathComponent }
            .flatMap { $0.isEmpty || $0 == "/" ? nil : $0 }
        if let folderName, !baseTitle.localizedCaseInsensitiveContains(folderName) {
            title = "\(baseTitle) · \(folderName)"
        } else {
            title = "\(baseTitle) · \(resolved.source.displayName)"
        }
    }

    private static func diffTitle(sourceTitle: String, selectedPath: String?) -> String {
        let diffLabel = String(localized: "Diff")
        if let selectedPath, !selectedPath.isEmpty {
            let fileName = (selectedPath as NSString).lastPathComponent
            return "\(diffLabel) · \(fileName) (\(sourceTitle))"
        }
        return "\(diffLabel) · \(sourceTitle)"
    }

    private static func gitLogTitle(repo: GitLogRepository) -> String {
        let logLabel = String(localized: "Git Log")
        return "\(logLabel) · \(repo.name)"
    }

    private static func conflictTitle(projectName: String) -> String {
        let label = String(localized: "Conflicts")
        return "\(label) · \(projectName)"
    }
}

extension EmbeddedToolTabSession: WincWorkspaceDelegate {
    func workspace(
        _ workspace: WincWorkspaceController,
        openWithSystemApp url: URL,
        systemOpenKind: SystemOpenKind
    ) {
        FilePreviewController.systemOpen(url, kind: systemOpenKind)
    }

    func workspace(_ workspace: WincWorkspaceController, openPreviewSettingsFor url: URL) {
        AdeckHUDManager.shared.showFilePreviewSettings(
            format: FilePreviewKind.settingsFormat(for: url)
        )
    }

    func workspaceDidRequestCloseWindow(_ workspace: WincWorkspaceController) {
        deck?.closeTab(id, confirmIfDirty: false)
    }

    func workspace(_ workspace: WincWorkspaceController, activeTitleDidChange title: String) {
        if let tab = workspace.activeTab {
            updateFilePreviewMetadata(tab: tab)
        }
    }

    func workspace(
        _ workspace: WincWorkspaceController,
        didRequestOpenExternalFile url: URL,
        kind: FilePreviewKind,
        systemOpenKind: SystemOpenKind,
        lineRange: FileLineRange?
    ) -> Bool {
        if let currentURL = fileURL,
           currentURL.standardizedFileURL == url.standardizedFileURL {
            return false
        }
        guard let anchor = deck?.controller?.window else { return false }
        return EmbeddedToolTabManager.shared.openFilePreview(
            url: url,
            kind: kind,
            systemOpenKind: systemOpenKind,
            lineRange: lineRange,
            over: anchor
        )
    }
}

// MARK: - Window-Coordinate Pane Anchor Registry (Zero-Overhead Click-to-Focus)

/// Tracks lightweight weak `NSView` anchors per split pane so a single shared
/// `leftMouseDown` monitor can resolve which split group was clicked — including
/// inside AppKit `NSView`s (`WincEditorNSView`, `Ghostty.SurfaceView`, `NSTextView`)
/// without interfering with clicks, drags, or SwiftUI layout passes.
@MainActor
final class EmbeddedPaneFrameRegistry {
    private var anchors: [UUID: Weak<NSView>] = [:]

    func register(_ view: NSView, for groupID: UUID) {
        anchors[groupID] = Weak(view)
    }

    func unregister(groupID: UUID, matching view: NSView) {
        if anchors[groupID]?.value === view {
            anchors.removeValue(forKey: groupID)
        }
    }

    func prune(keeping validGroupIDs: Set<UUID>) {
        anchors = anchors.filter { id, ref in
            validGroupIDs.contains(id) && ref.value != nil
        }
    }

    func groupID(atWindowPoint point: NSPoint, in window: NSWindow) -> UUID? {
        for (groupID, ref) in anchors {
            guard let view = ref.value,
                  view.window === window,
                  !view.isHiddenOrHasHiddenAncestor else { continue }
            let frameInWindow = view.convert(view.bounds, to: nil)
            if frameInWindow.contains(point) {
                return groupID
            }
        }
        return nil
    }
}

// MARK: - Per-Window Multi-Group Tool Tab Deck

/// Owns the Orca-style binary split tree of in-window top tab groups hosted inside
/// a single `TerminalController`. Exactly one group always owns the pinned live
/// Terminal tab so closing tool tabs never leaves an empty or contextless canvas.
@MainActor
final class EmbeddedToolTabDeck: ObservableObject {
    weak var controller: TerminalController?

    @Published private(set) var layout: EmbeddedToolTabLayoutNode
    @Published private(set) var groups: [UUID: EmbeddedToolTabGroup]
    @Published private(set) var focusedGroupID: UUID
    @Published private(set) var zoomedGroupID: UUID?
    @Published private(set) var activeDragPayload: EmbeddedToolTabDragPayload?

    private var sessionsByID: [UUID: EmbeddedToolTabSession] = [:]
    private var visitHistoryByGroup: [UUID: [EmbeddedToolTabSlotID]] = [:]
    private var groupFocusHistory: [UUID] = []
    let paneFrameRegistry = EmbeddedPaneFrameRegistry()

    /// Evaluates the active tab-close return order setting (injectable for tests).
    var tabCloseReturnOrderProvider: () -> TabCloseReturnOrder = {
        TabNavigationSettings.closeReturnOrder()
    }

    init() {
        let initialGroupID = UUID()
        self.layout = .leaf(initialGroupID)
        self.groups = [
            initialGroupID: EmbeddedToolTabGroup(
                id: initialGroupID,
                containsTerminal: true,
                tabIDs: [],
                activeTabID: nil
            ),
        ]
        self.focusedGroupID = initialGroupID
        self.visitHistoryByGroup = [initialGroupID: [.terminal]]
        self.groupFocusHistory = [initialGroupID]
    }

    // MARK: - Derived State

    /// All open tool tabs across all split groups in visual group order.
    var tabs: [EmbeddedToolTabSession] {
        layout.leafGroupIDs.flatMap { groupID in
            (groups[groupID]?.tabIDs ?? []).compactMap { sessionsByID[$0] }
        }
    }

    var hasOpenTabs: Bool {
        !sessionsByID.isEmpty
    }

    var isSplit: Bool {
        layout.isSplit
    }

    var terminalGroupID: UUID {
        if let match = groups.values.first(where: \.containsTerminal) {
            return match.id
        }
        return layout.leafGroupIDs.first ?? focusedGroupID
    }

    var focusedGroup: EmbeddedToolTabGroup? {
        groups[focusedGroupID] ?? groups[terminalGroupID]
    }

    /// Active tool tab ID of the currently focused group (`nil` when focused group
    /// is showing Terminal).
    var activeTabID: UUID? {
        focusedGroup?.activeTabID
    }

    /// Active tool tab session of the currently focused group (`nil` when focused
    /// group is showing Terminal).
    var activeTab: EmbeddedToolTabSession? {
        guard let id = activeTabID else { return nil }
        return sessionsByID[id]
    }

    /// True when the currently focused split group is showing a tool tab (used for
    /// `Cmd+W` routing so pressing `Cmd+W` closes the focused tool tab rather than
    /// the terminal).
    var isFocusedGroupShowingToolTab: Bool {
        activeTab != nil
    }

    /// Compatibility alias reflecting whether the focused group is showing a tool tab.
    var isShowingToolTab: Bool {
        isFocusedGroupShowingToolTab
    }

    /// True when the window's live Terminal surface is currently visible on screen
    /// (i.e. Terminal is selected in its own group and not hidden by another group's
    /// Zoom state). Allows Terminal + Tool panes side-by-side to render live together!
    var isTerminalVisible: Bool {
        let termGroupID = terminalGroupID
        if let zoomed = zoomedGroupID, zoomed != termGroupID {
            return false
        }
        return groups[termGroupID]?.isShowingTerminal ?? true
    }

    /// Set of tool tab IDs currently visible on screen across all visible split groups
    /// (protected from background LRU suspension).
    var visibleToolTabIDs: Set<UUID> {
        if let zoomed = zoomedGroupID {
            if let active = groups[zoomed]?.activeTabID {
                return [active]
            }
            return []
        }
        var visible: Set<UUID> = []
        for groupID in layout.leafGroupIDs {
            if let active = groups[groupID]?.activeTabID {
                visible.insert(active)
            }
        }
        return visible
    }

    var hasUnsavedChanges: Bool {
        sessionsByID.values.contains(where: \.hasUnsavedChanges)
    }

    func session(for id: UUID) -> EmbeddedToolTabSession? {
        sessionsByID[id]
    }

    func sessions(in groupID: UUID) -> [EmbeddedToolTabSession] {
        (groups[groupID]?.tabIDs ?? []).compactMap { sessionsByID[$0] }
    }

    func groupID(containing tabID: UUID) -> UUID? {
        groups.values.first(where: { $0.tabIDs.contains(tabID) })?.id
    }

    // MARK: - Opening & Smart Placement

    /// Finds an existing tab matching `deduplicationKey` or creates and appends a
    /// new tab using Orca-style smart placement: when split and the user is focused
    /// on Terminal, opens in an existing non-terminal tool pane so the live terminal
    /// stays unobstructed.
    @discardableResult
    func openOrActivate(
        kind: EmbeddedToolTabKind,
        deduplicationKey: String,
        initialTitle: String,
        initialSubtitle: String? = nil,
        preferredGroupID: UUID? = nil,
        configure: (EmbeddedToolTabSession) -> Void
    ) -> EmbeddedToolTabSession {
        if let existing = sessionsByID.values.first(where: { $0.deduplicationKey == deduplicationKey }) {
            configure(existing)
            selectTab(existing.id)
            return existing
        }

        let targetGroupID = resolveDestinationGroupID(preferred: preferredGroupID)
        let created = EmbeddedToolTabSession(
            kind: kind,
            deduplicationKey: deduplicationKey,
            title: initialTitle,
            subtitle: initialSubtitle
        )
        created.deck = self
        sessionsByID[created.id] = created

        if var group = groups[targetGroupID] {
            seedActiveSlotHistoryIfNeeded(for: group)
            group.tabIDs.append(created.id)
            group.activeTabID = created.id
            groups[targetGroupID] = group
            recordVisit(.tool(created.id), in: targetGroupID)
        }

        configure(created)
        selectTab(created.id)
        return created
    }

    /// Smart placement rule:
    /// 1. Explicit `preferredGroupID` if valid.
    /// 2. Currently focused group if it is a non-terminal tool group.
    /// 3. Nearest existing non-terminal tool group when the window is already split
    ///    and focus is on the Terminal group (keeps the live terminal visible!).
    /// 4. Focused / terminal group fallback.
    private func resolveDestinationGroupID(preferred: UUID?) -> UUID {
        if let preferred, groups[preferred] != nil {
            return preferred
        }
        if let focused = groups[focusedGroupID], !focused.containsTerminal {
            return focused.id
        }
        if isSplit {
            if let toolGroupID = layout.leafGroupIDs.first(where: { groups[$0]?.containsTerminal == false }) {
                return toolGroupID
            }
        }
        return focusedGroup?.id ?? terminalGroupID
    }

    // MARK: - Selection & Focus

    func focusGroup(_ groupID: UUID) {
        guard let group = groups[groupID] else { return }
        if zoomedGroupID != nil && zoomedGroupID != groupID {
            zoomedGroupID = nil
        }
        focusedGroupID = groupID
        recordGroupFocus(groupID)
        if let activeID = group.activeTabID {
            recordVisit(.tool(activeID), in: groupID)
            sessionsByID[activeID]?.resumeIfSuspended()
            resignTerminalResponderIfNeeded()
        } else if group.containsTerminal {
            recordVisit(.terminal, in: groupID)
            controller?.syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)
            focusTerminalSurface(nil)
            syncControllerStateAfterMutation(skipOcclusionSync: true)
            return
        }
        syncControllerStateAfterMutation()
    }

    func selectTab(_ id: UUID) {
        guard let session = sessionsByID[id],
              let ownerID = groupID(containing: id),
              var group = groups[ownerID] else { return }

        seedActiveSlotHistoryIfNeeded(for: group)
        session.resumeIfSuspended()
        group.activeTabID = id
        groups[ownerID] = group
        focusedGroupID = ownerID
        recordGroupFocus(ownerID)
        recordVisit(.tool(id), in: ownerID)
        if zoomedGroupID != nil && zoomedGroupID != ownerID {
            zoomedGroupID = nil
        }

        resignTerminalResponderIfNeeded()
        syncControllerStateAfterMutation()
    }

    func selectTerminal(focusSurface: Ghostty.SurfaceView? = nil) {
        let termGroupID = terminalGroupID
        if var group = groups[termGroupID] {
            seedActiveSlotHistoryIfNeeded(for: group)
            group.activeTabID = nil
            groups[termGroupID] = group
            recordVisit(.terminal, in: termGroupID)
        }
        focusedGroupID = termGroupID
        recordGroupFocus(termGroupID)
        if zoomedGroupID != nil && zoomedGroupID != termGroupID {
            zoomedGroupID = nil
        }

        controller?.syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)
        focusTerminalSurface(focusSurface)
        syncControllerStateAfterMutation(skipOcclusionSync: true)
    }

    func selectRelativeTopTab(delta: Int) {
        guard let group = focusedGroup else { return }
        var slots: [UUID?] = []
        if group.containsTerminal {
            slots.append(nil)
        }
        slots.append(contentsOf: group.tabIDs.map { Optional($0) })

        if slots.count > 1 {
            let currentIdx = slots.firstIndex(where: { $0 == group.activeTabID }) ?? 0
            let nextIdx = (currentIdx + delta + slots.count) % slots.count
            if let targetID = slots[nextIdx] {
                selectTab(targetID)
            } else {
                selectTerminal()
            }
            return
        }

        // Single item in this split group: cycle focus to the adjacent split group.
        let orderedGroups = layout.leafGroupIDs
        guard orderedGroups.count > 1,
              let gIdx = orderedGroups.firstIndex(of: group.id) else { return }
        let nextGroupID = orderedGroups[(gIdx + delta + orderedGroups.count) % orderedGroups.count]
        focusGroup(nextGroupID)
    }

    func resumeVisibleToolTabs() {
        for tabID in visibleToolTabIDs {
            sessionsByID[tabID]?.resumeIfSuspended()
        }
    }

    // MARK: - Split, Move, Reorder, Zoom & Merge Operations

    /// Splits a tool tab out of its current group into a new sibling pane along `zone`.
    /// Requires the source group to contain at least 2 items (so splitting produces
    /// two meaningful panes instead of a no-op).
    @discardableResult
    func splitTab(_ tabID: UUID, direction zone: EmbeddedToolTabDropZone) -> Bool {
        guard zone != .center,
              let sourceGroupID = groupID(containing: tabID),
              let sourceGroup = groups[sourceGroupID],
              sourceGroup.itemCount > 1 else {
            return false
        }
        return moveTab(tabID, toNewSplitOf: sourceGroupID, zone: zone)
    }

    /// Splits the pinned Terminal tab out of its group into a new sibling pane along `zone`
    /// when the terminal group also contains at least one tool tab.
    @discardableResult
    func splitTerminal(direction zone: EmbeddedToolTabDropZone) -> Bool {
        guard zone != .center else { return false }
        let sourceGroupID = terminalGroupID
        guard let sourceGroup = groups[sourceGroupID],
              !sourceGroup.tabIDs.isEmpty else {
            return false
        }
        return moveTerminal(toNewSplitOf: sourceGroupID, zone: zone)
    }

    /// Splits the currently active item in `groupID` along `zone`.
    @discardableResult
    func splitActiveItem(in groupID: UUID, direction zone: EmbeddedToolTabDropZone) -> Bool {
        guard let group = groups[groupID], group.itemCount > 1 else { return false }
        if let activeID = group.activeTabID {
            return splitTab(activeID, direction: zone)
        }
        if group.containsTerminal {
            return splitTerminal(direction: zone)
        }
        return false
    }

    /// Moves a tool tab into an existing group (or reorders within the same group).
    @discardableResult
    func moveTab(_ tabID: UUID, toGroup targetGroupID: UUID, atIndex insertionIndex: Int? = nil) -> Bool {
        guard sessionsByID[tabID] != nil,
              let sourceGroupID = groupID(containing: tabID),
              groups[targetGroupID] != nil else {
            return false
        }

        if sourceGroupID == targetGroupID {
            guard var group = groups[sourceGroupID],
                  let oldIdx = group.tabIDs.firstIndex(of: tabID) else { return false }
            seedActiveSlotHistoryIfNeeded(for: group)
            group.tabIDs.remove(at: oldIdx)
            let rawTarget = insertionIndex ?? group.tabIDs.count
            let clamped = min(max(rawTarget, 0), group.tabIDs.count)
            group.tabIDs.insert(tabID, at: clamped)
            group.activeTabID = tabID
            groups[sourceGroupID] = group
            focusedGroupID = sourceGroupID
            recordGroupFocus(sourceGroupID)
            recordVisit(.tool(tabID), in: sourceGroupID)
            syncControllerStateAfterMutation()
            return true
        }

        removeTabFromGroup(tabID, in: sourceGroupID, preserveFocusOnUnfocusedClose: false)

        if var target = groups[targetGroupID] {
            seedActiveSlotHistoryIfNeeded(for: target)
            let rawTarget = insertionIndex ?? target.tabIDs.count
            let clamped = min(max(rawTarget, 0), target.tabIDs.count)
            target.tabIDs.insert(tabID, at: clamped)
            target.activeTabID = tabID
            groups[targetGroupID] = target
            recordVisit(.tool(tabID), in: targetGroupID)
        }

        focusedGroupID = targetGroupID
        recordGroupFocus(targetGroupID)
        if zoomedGroupID != nil && zoomedGroupID != targetGroupID {
            zoomedGroupID = nil
        }
        sessionsByID[tabID]?.resumeIfSuspended()
        resignTerminalResponderIfNeeded()
        syncControllerStateAfterMutation()
        return true
    }

    /// Moves a tool tab into a freshly created split pane next to `targetGroupID`.
    @discardableResult
    func moveTab(
        _ tabID: UUID,
        toNewSplitOf targetGroupID: UUID,
        zone: EmbeddedToolTabDropZone
    ) -> Bool {
        guard zone != .center,
              sessionsByID[tabID] != nil,
              let sourceGroupID = groupID(containing: tabID),
              let sourceGroup = groups[sourceGroupID],
              groups[targetGroupID] != nil else {
            return false
        }
        // Prevent splitting a 1-item group with itself.
        if sourceGroupID == targetGroupID && sourceGroup.itemCount <= 1 {
            return false
        }

        let newGroupID = UUID()
        let newGroup = EmbeddedToolTabGroup(
            id: newGroupID,
            containsTerminal: false,
            tabIDs: [tabID],
            activeTabID: tabID
        )

        // Split target node first so `targetGroupID` is guaranteed present before pruning source.
        layout = layout.splitting(targetGroupID: targetGroupID, newGroupID: newGroupID, zone: zone)
        groups[newGroupID] = newGroup
        visitHistoryByGroup[newGroupID] = [.tool(tabID)]

        removeTabFromGroup(tabID, in: sourceGroupID, preserveFocusOnUnfocusedClose: false)

        focusedGroupID = newGroupID
        recordGroupFocus(newGroupID)
        zoomedGroupID = nil
        sessionsByID[tabID]?.resumeIfSuspended()
        resignTerminalResponderIfNeeded()
        syncControllerStateAfterMutation()
        return true
    }

    /// Moves the pinned Terminal tab into an existing destination group.
    @discardableResult
    func moveTerminal(toGroup targetGroupID: UUID) -> Bool {
        let sourceGroupID = terminalGroupID
        guard sourceGroupID != targetGroupID,
              var source = groups[sourceGroupID],
              var target = groups[targetGroupID] else {
            return false
        }

        removeSlotFromHistory(.terminal, in: sourceGroupID)
        source.containsTerminal = false
        if source.activeTabID == nil {
            source.activeTabID = nextActiveTabIDAfterRemoval(in: source, removedIndex: 0)
            if let nextID = source.activeTabID {
                recordVisit(.tool(nextID), in: sourceGroupID)
            }
        }
        groups[sourceGroupID] = source

        seedActiveSlotHistoryIfNeeded(for: target)
        target.containsTerminal = true
        target.activeTabID = nil
        groups[targetGroupID] = target
        recordVisit(.terminal, in: targetGroupID)

        if source.isEmpty {
            collapseGroup(sourceGroupID, preserveExistingFocus: true)
        }

        focusedGroupID = targetGroupID
        recordGroupFocus(targetGroupID)
        if zoomedGroupID != nil && zoomedGroupID != targetGroupID {
            zoomedGroupID = nil
        }
        controller?.syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)
        focusTerminalSurface(nil)
        syncControllerStateAfterMutation(skipOcclusionSync: true)
        return true
    }

    /// Moves the pinned Terminal tab into a freshly created split pane next to `targetGroupID`.
    @discardableResult
    func moveTerminal(toNewSplitOf targetGroupID: UUID, zone: EmbeddedToolTabDropZone) -> Bool {
        guard zone != .center,
              groups[targetGroupID] != nil else {
            return false
        }
        let sourceGroupID = terminalGroupID
        guard let source = groups[sourceGroupID] else { return false }
        if sourceGroupID == targetGroupID && source.itemCount <= 1 {
            return false
        }

        let newGroupID = UUID()
        let newGroup = EmbeddedToolTabGroup(
            id: newGroupID,
            containsTerminal: true,
            tabIDs: [],
            activeTabID: nil
        )

        layout = layout.splitting(targetGroupID: targetGroupID, newGroupID: newGroupID, zone: zone)
        groups[newGroupID] = newGroup
        visitHistoryByGroup[newGroupID] = [.terminal]

        if var updatedSource = groups[sourceGroupID] {
            removeSlotFromHistory(.terminal, in: sourceGroupID)
            updatedSource.containsTerminal = false
            if updatedSource.activeTabID == nil {
                updatedSource.activeTabID = nextActiveTabIDAfterRemoval(in: updatedSource, removedIndex: 0)
                if let nextID = updatedSource.activeTabID {
                    recordVisit(.tool(nextID), in: sourceGroupID)
                }
            }
            groups[sourceGroupID] = updatedSource
            if updatedSource.isEmpty {
                collapseGroup(sourceGroupID, preserveExistingFocus: true)
            }
        }

        focusedGroupID = newGroupID
        recordGroupFocus(newGroupID)
        zoomedGroupID = nil
        controller?.syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)
        focusTerminalSurface(nil)
        syncControllerStateAfterMutation(skipOcclusionSync: true)
        return true
    }

    /// Moves a tool tab to the nearest sibling split group (used by "Move to Other Split").
    @discardableResult
    func moveTabToSiblingGroup(_ tabID: UUID) -> Bool {
        guard let sourceGroupID = groupID(containing: tabID),
              let siblingID = layout.siblingGroupID(of: sourceGroupID) else {
            return false
        }
        return moveTab(tabID, toGroup: siblingID)
    }

    func updateSplitRatio(splitID: UUID, ratio: CGFloat) {
        layout = layout.updatingRatio(splitID: splitID, ratio: ratio)
    }

    func equalizeSplit(splitID: UUID) {
        layout = layout.equalizing(splitID: splitID)
    }

    func toggleZoom(groupID: UUID) {
        guard isSplit, groups[groupID] != nil else {
            zoomedGroupID = nil
            return
        }
        if zoomedGroupID == groupID {
            zoomedGroupID = nil
        } else {
            zoomedGroupID = groupID
            focusedGroupID = groupID
        }
        resumeVisibleToolTabs()
        syncControllerStateAfterMutation(forceRefreshIfVisible: isTerminalVisible)
    }

    /// Folds all split groups back into a single unified top tab bar while keeping
    /// every open tool tab and the live Terminal intact.
    func mergeAllSplits() {
        guard isSplit else { return }
        let orderedGroupIDs = layout.leafGroupIDs
        let targetID = terminalGroupID
        let previouslyFocusedActiveTab = focusedGroup?.activeTabID

        var mergedTabIDs: [UUID] = []
        var mergedHistory: [EmbeddedToolTabSlotID] = []
        for gID in orderedGroupIDs {
            mergedTabIDs.append(contentsOf: groups[gID]?.tabIDs ?? [])
            for slot in visitHistoryByGroup[gID] ?? [] {
                mergedHistory.removeAll { $0 == slot }
                mergedHistory.append(slot)
            }
        }

        let mergedGroup = EmbeddedToolTabGroup(
            id: targetID,
            containsTerminal: true,
            tabIDs: mergedTabIDs,
            activeTabID: previouslyFocusedActiveTab
        )
        layout = .leaf(targetID)
        groups = [targetID: mergedGroup]
        focusedGroupID = targetID
        zoomedGroupID = nil
        visitHistoryByGroup = [targetID: mergedHistory]
        recordVisit(previouslyFocusedActiveTab.map { .tool($0) } ?? .terminal, in: targetID)
        groupFocusHistory = [targetID]
        paneFrameRegistry.prune(keeping: [targetID])

        if let activeID = previouslyFocusedActiveTab {
            sessionsByID[activeID]?.resumeIfSuspended()
            resignTerminalResponderIfNeeded()
            syncControllerStateAfterMutation()
        } else {
            controller?.syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)
            focusTerminalSurface(nil)
            syncControllerStateAfterMutation(skipOcclusionSync: true)
        }
    }

    // MARK: - Drag & Drop Coordination

    func beginDrag(_ payload: EmbeddedToolTabDragPayload) {
        activeDragPayload = payload
    }

    func endDrag() {
        activeDragPayload = nil
    }

    func canDrop(_ payload: EmbeddedToolTabDragPayload, ontoGroup targetGroupID: UUID, zone: EmbeddedToolTabDropZone) -> Bool {
        guard let sourceGroup = groups[payload.sourceGroupID],
              groups[targetGroupID] != nil else {
            return false
        }
        if payload.sourceGroupID == targetGroupID {
            if zone == .center { return false }
            return sourceGroup.itemCount > 1
        }
        return true
    }

    @discardableResult
    func performDrop(_ payload: EmbeddedToolTabDragPayload, ontoGroup targetGroupID: UUID, zone: EmbeddedToolTabDropZone) -> Bool {
        defer { activeDragPayload = nil }
        guard canDrop(payload, ontoGroup: targetGroupID, zone: zone) else { return false }
        switch payload {
        case .tool(let tabID, _):
            if zone == .center {
                return moveTab(tabID, toGroup: targetGroupID)
            }
            return moveTab(tabID, toNewSplitOf: targetGroupID, zone: zone)
        case .terminal:
            if zone == .center {
                return moveTerminal(toGroup: targetGroupID)
            }
            return moveTerminal(toNewSplitOf: targetGroupID, zone: zone)
        }
    }

    @discardableResult
    func performTabBarDrop(
        _ payload: EmbeddedToolTabDragPayload,
        ontoGroup targetGroupID: UUID,
        atIndex insertionIndex: Int?
    ) -> Bool {
        defer { activeDragPayload = nil }
        switch payload {
        case .tool(let tabID, _):
            return moveTab(tabID, toGroup: targetGroupID, atIndex: insertionIndex)
        case .terminal:
            return moveTerminal(toGroup: targetGroupID)
        }
    }

    // MARK: - Closing & Automatic Empty-Group Collapse (Orca #59885 Safe)

    @discardableResult
    func closeTab(_ id: UUID, confirmIfDirty: Bool = true) -> Bool {
        guard let session = sessionsByID[id],
              let ownerID = groupID(containing: id) else {
            return false
        }
        if confirmIfDirty, !session.confirmCloseIfNeeded() {
            return false
        }

        let wasFocusedGroup = (ownerID == focusedGroupID)
        sessionsByID.removeValue(forKey: id)
        session.teardown()

        removeTabFromGroup(id, in: ownerID, preserveFocusOnUnfocusedClose: !wasFocusedGroup)

        // If focus remained/landed on the terminal tab, restore terminal keyboard focus.
        if wasFocusedGroup, let focused = focusedGroup {
            if focused.isShowingTerminal {
                controller?.syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)
                focusTerminalSurface(nil)
                syncControllerStateAfterMutation(skipOcclusionSync: true)
                return true
            } else if let nextActiveID = focused.activeTabID {
                sessionsByID[nextActiveID]?.resumeIfSuspended()
            }
        }

        syncControllerStateAfterMutation()
        return true
    }

    @discardableResult
    func closeActiveToolTab(confirmIfDirty: Bool = true) -> Bool {
        guard let activeID = focusedGroup?.activeTabID else { return false }
        return closeTab(activeID, confirmIfDirty: confirmIfDirty)
    }

    func closeOtherToolTabs(keeping id: UUID) {
        guard let ownerID = groupID(containing: id),
              let group = groups[ownerID] else { return }
        let toClose = group.tabIDs.filter { $0 != id }
        for tabID in toClose where !closeTab(tabID, confirmIfDirty: true) {
            break
        }
    }

    func closeToolTabsToRight(of id: UUID) {
        guard let ownerID = groupID(containing: id),
              let group = groups[ownerID],
              let idx = group.tabIDs.firstIndex(of: id) else { return }
        let toClose = Array(group.tabIDs[(idx + 1)...])
        for tabID in toClose where !closeTab(tabID, confirmIfDirty: true) {
            break
        }
    }

    @discardableResult
    func closeAllToolTabs(inGroup groupID: UUID, confirmIfDirty: Bool = true) -> Bool {
        guard let group = groups[groupID] else { return true }
        let toClose = group.tabIDs
        for tabID in toClose where !closeTab(tabID, confirmIfDirty: confirmIfDirty) {
            return false
        }
        return true
    }

    @discardableResult
    func closeAllToolTabs(confirmIfDirty: Bool = true) -> Bool {
        guard hasOpenTabs else { return true }
        if confirmIfDirty, !confirmCloseAllDirtyToolTabs() {
            return false
        }
        for session in sessionsByID.values {
            session.teardown()
        }
        sessionsByID.removeAll()

        let termID = terminalGroupID
        layout = .leaf(termID)
        groups = [
            termID: EmbeddedToolTabGroup(
                id: termID,
                containsTerminal: true,
                tabIDs: [],
                activeTabID: nil
            ),
        ]
        focusedGroupID = termID
        zoomedGroupID = nil
        visitHistoryByGroup = [termID: [.terminal]]
        groupFocusHistory = [termID]
        paneFrameRegistry.prune(keeping: [termID])

        controller?.syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)
        focusTerminalSurface(nil)
        syncControllerStateAfterMutation(skipOcclusionSync: true)
        return true
    }

    func confirmCloseAllDirtyToolTabs() -> Bool {
        for session in tabs where session.hasUnsavedChanges {
            selectTab(session.id)
            if !session.confirmCloseIfNeeded() {
                return false
            }
        }
        return true
    }

    func teardownAll() {
        for session in sessionsByID.values {
            session.teardown()
        }
        sessionsByID.removeAll()
        let termID = terminalGroupID
        layout = .leaf(termID)
        groups = [
            termID: EmbeddedToolTabGroup(
                id: termID,
                containsTerminal: true,
                tabIDs: [],
                activeTabID: nil
            ),
        ]
        focusedGroupID = termID
        zoomedGroupID = nil
        activeDragPayload = nil
        visitHistoryByGroup = [termID: [.terminal]]
        groupFocusHistory = [termID]
        paneFrameRegistry.prune(keeping: [termID])
    }

    // MARK: - Ordered Navigation Entries (Cmd+[ / Cmd+])

    func orderedNavigationEntries(
        terminalSplitIDs: [UUID]
    ) -> [TerminalTabSplitOrder<EmbeddedToolTabSlotID, UUID>.Entry] {
        var entries: [TerminalTabSplitOrder<EmbeddedToolTabSlotID, UUID>.Entry] = []
        for groupID in layout.leafGroupIDs {
            guard let group = groups[groupID] else { continue }
            if group.containsTerminal {
                entries.append(.init(tabID: .terminal, splits: terminalSplitIDs))
            }
            for tabID in group.tabIDs {
                entries.append(.init(tabID: .tool(tabID), splits: []))
            }
        }
        return entries
    }

    // MARK: - Internal Helpers

    private func seedActiveSlotHistoryIfNeeded(for group: EmbeddedToolTabGroup) {
        let currentSlot: EmbeddedToolTabSlotID? = if let activeID = group.activeTabID {
            .tool(activeID)
        } else if group.containsTerminal {
            .terminal
        } else {
            nil
        }
        guard let currentSlot else { return }
        if visitHistoryByGroup[group.id]?.last != currentSlot {
            recordVisit(currentSlot, in: group.id)
        }
    }

    private func recordVisit(_ slot: EmbeddedToolTabSlotID, in groupID: UUID) {
        var history = visitHistoryByGroup[groupID] ?? []
        history.removeAll { $0 == slot }
        history.append(slot)
        visitHistoryByGroup[groupID] = history
    }

    private func removeSlotFromHistory(_ slot: EmbeddedToolTabSlotID, in groupID: UUID) {
        guard var history = visitHistoryByGroup[groupID] else { return }
        history.removeAll { $0 == slot }
        visitHistoryByGroup[groupID] = history
    }

    private func recordGroupFocus(_ groupID: UUID) {
        groupFocusHistory.removeAll { $0 == groupID }
        groupFocusHistory.append(groupID)
    }

    private func nextActiveTabIDAfterRemoval(
        in group: EmbeddedToolTabGroup,
        removedIndex: Int
    ) -> UUID? {
        if tabCloseReturnOrderProvider() == .lastVisited,
           let history = visitHistoryByGroup[group.id] {
            for slot in history.reversed() {
                switch slot {
                case .tool(let candidateID):
                    if group.tabIDs.contains(candidateID) {
                        return candidateID
                    }
                case .terminal:
                    if group.containsTerminal {
                        return nil
                    }
                }
            }
        }
        if group.tabIDs.isEmpty {
            return nil
        }
        let nextIdx = min(removedIndex, group.tabIDs.count - 1)
        return group.tabIDs[nextIdx]
    }

    private func syncSessionVisibilityStates() {
        let visibleIDs = visibleToolTabIDs
        let focusedActiveID = focusedGroup?.activeTabID
        for (id, session) in sessionsByID {
            let isVisible = !session.isSuspended && visibleIDs.contains(id)
            let isFocused = isVisible && (focusedActiveID == id)
            session.setPaneVisibility(isVisible: isVisible, isFocused: isFocused)
        }
    }

    private func removeTabFromGroup(
        _ tabID: UUID,
        in ownerID: UUID,
        preserveFocusOnUnfocusedClose: Bool
    ) {
        guard var group = groups[ownerID],
              let idx = group.tabIDs.firstIndex(of: tabID) else { return }

        let wasActiveInGroup = (group.activeTabID == tabID)
        group.tabIDs.remove(at: idx)
        removeSlotFromHistory(.tool(tabID), in: ownerID)

        if wasActiveInGroup {
            group.activeTabID = nextActiveTabIDAfterRemoval(in: group, removedIndex: idx)
            if let nextID = group.activeTabID {
                recordVisit(.tool(nextID), in: ownerID)
            } else if group.containsTerminal {
                recordVisit(.terminal, in: ownerID)
            }
        }

        groups[ownerID] = group

        if group.isEmpty {
            collapseGroup(ownerID, preserveExistingFocus: preserveFocusOnUnfocusedClose)
        } else if let nextActive = group.activeTabID {
            sessionsByID[nextActive]?.resumeIfSuspended()
        }
    }

    private func collapseGroup(_ groupID: UUID, preserveExistingFocus: Bool) {
        let naturalFallback = layout.siblingGroupID(of: groupID) ?? terminalGroupID
        if let nextLayout = layout.removing(groupID: groupID) {
            layout = nextLayout
        }
        groups.removeValue(forKey: groupID)
        visitHistoryByGroup.removeValue(forKey: groupID)
        groupFocusHistory.removeAll { $0 == groupID }
        paneFrameRegistry.prune(keeping: Set(groups.keys))

        if zoomedGroupID == groupID || !layout.isSplit {
            zoomedGroupID = nil
        }

        let fallbackFocus: UUID = {
            if tabCloseReturnOrderProvider() == .lastVisited,
               let recent = groupFocusHistory.reversed().first(where: { groups[$0] != nil }) {
                return recent
            }
            return naturalFallback
        }()

        // Focus protection (avoids Orca #59885): only move focus when the collapsed
        // group was itself the focused group (or if focusedGroupID no longer exists).
        if !preserveExistingFocus || focusedGroupID == groupID || groups[focusedGroupID] == nil {
            if groups[fallbackFocus] != nil {
                focusedGroupID = fallbackFocus
            } else {
                focusedGroupID = terminalGroupID
            }
            recordGroupFocus(focusedGroupID)
        }
    }

    private func resignTerminalResponderIfNeeded() {
        guard let window = controller?.window,
              window.firstResponder is Ghostty.SurfaceView else { return }
        window.makeFirstResponder(window.contentView)
    }

    private func focusTerminalSurface(_ surface: Ghostty.SurfaceView?) {
        guard let controller else { return }
        // When returning from an embedded file/diff tab back to a full-tab
        // Visual Agent or AdeckDaemon overlay, keep the hidden backing terminal
        // surface out of firstResponder so tab shortcuts stay responsive.
        if surface == nil, controller.isTerminalCoveredByToolTab {
            resignTerminalResponderIfNeeded()
            return
        }
        let target = surface
            ?? controller.focusedSurface
            ?? controller.surfaceTree.root?.leftmostLeaf()
        if let target {
            controller.focusSplitTarget(target, from: nil)
        }
    }

    private var visibleSurfaceSyncGeneration: UInt = 0

    private func syncControllerStateAfterMutation(
        skipOcclusionSync: Bool = false,
        forceRefreshIfVisible: Bool = false
    ) {
        syncSessionVisibilityStates()
        if !skipOcclusionSync {
            controller?.syncSurfaceTreeOcclusionState(forceRefreshIfVisible: forceRefreshIfVisible)
        }
        controller?.syncFocusToSurfaceTree()
        if let controller {
            EmbeddedToolTabManager.shared.deckDidMutate(for: controller)
        }
        if isTerminalVisible {
            scheduleVisibleSurfaceSyncAfterLayout()
        }
    }

    private func scheduleVisibleSurfaceSyncAfterLayout() {
        let generation = visibleSurfaceSyncGeneration &+ 1
        visibleSurfaceSyncGeneration = generation
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.visibleSurfaceSyncGeneration == generation,
                  self.isTerminalVisible else { return }
            self.controller?.syncSurfaceTreeOcclusionState(forceRefreshIfVisible: true)
        }
    }
}

// MARK: - Recursive Split Workspace View

/// Renders the current window's center workspace: either a full-height terminal
/// when no tool tabs are open, or an Orca-style binary split tree of tab groups
/// where Terminal and any open File/Git/Session tabs can live side-by-side.
struct EmbeddedToolTabSplitWorkspaceView<TerminalContent: View>: View {
    @ObservedObject var deck: EmbeddedToolTabDeck
    let terminalTitle: String
    let terminalDirectory: URL?
    let splitCount: Int
    let hiddenTitlebarTopInset: CGFloat
    let dividerColor: Color
    var themeBackgroundColor: Color?
    var themeForegroundColor: Color?
    @ViewBuilder let terminalContent: () -> TerminalContent

    var body: some View {
        Group {
            if !deck.hasOpenTabs {
                terminalContent()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let zoomedID = deck.zoomedGroupID,
                      deck.groups[zoomedID] != nil {
                EmbeddedToolTabGroupPaneView(
                    deck: deck,
                    groupID: zoomedID,
                    terminalTitle: terminalTitle,
                    terminalDirectory: terminalDirectory,
                    splitCount: splitCount,
                    topInset: hiddenTitlebarTopInset,
                    themeBackgroundColor: themeBackgroundColor,
                    themeForegroundColor: themeForegroundColor,
                    terminalContent: terminalContent
                )
            } else {
                VStack(spacing: 0) {
                    if hiddenTitlebarTopInset > 0 {
                        Color.clear.frame(height: hiddenTitlebarTopInset)
                    }
                    EmbeddedToolTabSplitSubtreeView(
                        node: deck.layout,
                        deck: deck,
                        terminalTitle: terminalTitle,
                        terminalDirectory: terminalDirectory,
                        splitCount: splitCount,
                        dividerColor: dividerColor,
                        themeBackgroundColor: themeBackgroundColor,
                        themeForegroundColor: themeForegroundColor,
                        terminalContent: terminalContent
                    )
                    .id(deck.layout.structuralIdentity)
                }
            }
        }
        .ignoresSafeArea(.container, edges: hiddenTitlebarTopInset > 0 ? .top : [])
        .onReceive(NotificationCenter.default.publisher(for: .ghosttySurfaceDidBecomeFocused)) { note in
            guard deck.isSplit,
                  let surface = note.object as? Ghostty.SurfaceView,
                  let controller = deck.controller,
                  controller.surfaceTree.contains(surface),
                  deck.focusedGroupID != deck.terminalGroupID else { return }
            deck.focusGroup(deck.terminalGroupID)
        }
    }
}

private struct EmbeddedToolTabSplitSubtreeView<TerminalContent: View>: View {
    let node: EmbeddedToolTabLayoutNode
    @ObservedObject var deck: EmbeddedToolTabDeck
    let terminalTitle: String
    let terminalDirectory: URL?
    let splitCount: Int
    let dividerColor: Color
    let themeBackgroundColor: Color?
    let themeForegroundColor: Color?
    @ViewBuilder let terminalContent: () -> TerminalContent

    var body: some View {
        switch node {
        case .leaf(let groupID):
            EmbeddedToolTabGroupPaneView(
                deck: deck,
                groupID: groupID,
                terminalTitle: terminalTitle,
                terminalDirectory: terminalDirectory,
                splitCount: splitCount,
                topInset: 0,
                themeBackgroundColor: themeBackgroundColor,
                themeForegroundColor: themeForegroundColor,
                terminalContent: terminalContent
            )

        case .split(let splitID, let axis, let first, let second, let ratio):
            SplitView(
                axis.splitViewDirection,
                Binding(
                    get: { ratio },
                    set: { deck.updateSplitRatio(splitID: splitID, ratio: $0) }
                ),
                dividerColor: dividerColor,
                resizeIncrements: .init(width: 1, height: 1),
                left: {
                    EmbeddedToolTabSplitSubtreeView(
                        node: first,
                        deck: deck,
                        terminalTitle: terminalTitle,
                        terminalDirectory: terminalDirectory,
                        splitCount: splitCount,
                        dividerColor: dividerColor,
                        themeBackgroundColor: themeBackgroundColor,
                        themeForegroundColor: themeForegroundColor,
                        terminalContent: terminalContent
                    )
                },
                right: {
                    EmbeddedToolTabSplitSubtreeView(
                        node: second,
                        deck: deck,
                        terminalTitle: terminalTitle,
                        terminalDirectory: terminalDirectory,
                        splitCount: splitCount,
                        dividerColor: dividerColor,
                        themeBackgroundColor: themeBackgroundColor,
                        themeForegroundColor: themeForegroundColor,
                        terminalContent: terminalContent
                    )
                },
                onEqualize: {
                    deck.equalizeSplit(splitID: splitID)
                }
            )
        }
    }
}

private struct EmbeddedToolTabGroupPaneView<TerminalContent: View>: View {
    @ObservedObject var deck: EmbeddedToolTabDeck
    let groupID: UUID
    let terminalTitle: String
    let terminalDirectory: URL?
    let splitCount: Int
    let topInset: CGFloat
    let themeBackgroundColor: Color?
    let themeForegroundColor: Color?
    @ViewBuilder let terminalContent: () -> TerminalContent

    @State private var dropZone: EmbeddedToolTabDropZone?

    private var group: EmbeddedToolTabGroup? {
        deck.groups[groupID]
    }

    private var isFocused: Bool {
        deck.focusedGroupID == groupID
    }

    var body: some View {
        if let group {
            VStack(spacing: 0) {
                EmbeddedToolTabBarView(
                    deck: deck,
                    group: group,
                    isFocusedGroup: isFocused,
                    terminalTitle: terminalTitle,
                    terminalDirectory: terminalDirectory,
                    splitCount: splitCount,
                    topInset: topInset,
                    themeBackgroundColor: themeBackgroundColor,
                    themeForegroundColor: themeForegroundColor
                )

                GeometryReader { geo in
                    ZStack {
                        let coveringTool = group.activeTabID != nil
                        if group.containsTerminal {
                            terminalContent()
                                .environment(\.ghosttySurfaceHiddenByOverlay, coveringTool)
                                .accessibilityHidden(coveringTool)
                        }

                        EmbeddedToolTabGroupContentHostView(
                            deck: deck,
                            activeTabID: group.activeTabID,
                            tabIDs: group.tabIDs
                        )
                        .allowsHitTesting(coveringTool)
                        .accessibilityHidden(!coveringTool)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay {
                        if deck.activeDragPayload != nil {
                            Color.clear
                                .contentShape(Rectangle())
                                .onDrop(
                                    of: [.plainText],
                                    delegate: EmbeddedPaneContentDropDelegate(
                                        deck: deck,
                                        targetGroupID: groupID,
                                        viewSize: geo.size,
                                        dropZone: $dropZone
                                    )
                                )
                        }
                    }
                    .overlay {
                        if let dropZone {
                            EmbeddedDropZoneOverlay(zone: dropZone, size: geo.size)
                                .allowsHitTesting(false)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(
                EmbeddedPaneWindowFrameAnchor(
                    groupID: groupID,
                    registry: deck.paneFrameRegistry
                )
            )
        }
    }
}

private struct EmbeddedToolTabGroupContentHostView: NSViewRepresentable {
    let deck: EmbeddedToolTabDeck
    let activeTabID: UUID?
    let tabIDs: [UUID]

    func makeNSView(context: Context) -> EmbeddedToolTabGroupContentHostNSView {
        let view = EmbeddedToolTabGroupContentHostNSView()
        view.sync(deck: deck, activeTabID: activeTabID, tabIDs: tabIDs)
        return view
    }

    func updateNSView(_ nsView: EmbeddedToolTabGroupContentHostNSView, context: Context) {
        nsView.sync(deck: deck, activeTabID: activeTabID, tabIDs: tabIDs)
    }

    static func dismantleNSView(_ nsView: EmbeddedToolTabGroupContentHostNSView, coordinator: ()) {
        nsView.detachAllSubviews()
    }
}

/// Retains warm embedded tool tab `NSHostingView`s across tab switches so
/// Agent Session Detail and Winc views keep their rendered layout and scroll
/// position intact. Inactive subviews are hidden via AppKit `isHidden = true`
/// (reclaiming GPU `IOSurface`s and pausing timers via `viewDidHide()`), and
/// are excluded from resize layout passes until reactivated.
@MainActor
private final class EmbeddedToolTabGroupContentHostNSView: NSView {
    private var hasActiveToolTab = false

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard hasActiveToolTab else { return nil }
        return super.hitTest(point)
    }

    override func layout() {
        super.layout()
        for subview in subviews where !subview.isHidden {
            if subview.frame != bounds {
                subview.frame = bounds
            }
        }
    }

    func sync(deck: EmbeddedToolTabDeck, activeTabID: UUID?, tabIDs: [UUID]) {
        hasActiveToolTab = (activeTabID != nil)

        var allowedViews: Set<ObjectIdentifier> = []

        for tabID in tabIDs {
            guard let session = deck.session(for: tabID) else { continue }
            let isActive = (tabID == activeTabID)

            if isActive {
                let view = session.ensureHostingView(deck: deck)
                allowedViews.insert(ObjectIdentifier(view))
                if view.superview !== self {
                    view.removeFromSuperview()
                    addSubview(view)
                }
                let sizeChanged = view.frame != bounds
                if sizeChanged {
                    view.frame = bounds
                }
                if view.isHidden {
                    if sizeChanged {
                        view.layoutSubtreeIfNeeded()
                    }
                    view.isHidden = false
                }
            } else if !session.isSuspended, let existingView = session.cachedHostingView {
                allowedViews.insert(ObjectIdentifier(existingView))
                if existingView.superview !== self {
                    existingView.removeFromSuperview()
                    addSubview(existingView)
                }
                if !existingView.isHidden {
                    existingView.isHidden = true
                }
            }
        }

        for subview in subviews where !allowedViews.contains(ObjectIdentifier(subview)) {
            subview.removeFromSuperview()
        }
    }

    func detachAllSubviews() {
        for subview in subviews {
            subview.removeFromSuperview()
        }
    }
}

private struct EmbeddedPaneWindowFrameAnchor: NSViewRepresentable {
    let groupID: UUID
    let registry: EmbeddedPaneFrameRegistry

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        registry.register(view, for: groupID)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        registry.register(nsView, for: groupID)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        // Registry pruning on group collapse cleans up weak references.
    }
}

private struct EmbeddedPaneContentDropDelegate: DropDelegate {
    let deck: EmbeddedToolTabDeck
    let targetGroupID: UUID
    let viewSize: CGSize
    @Binding var dropZone: EmbeddedToolTabDropZone?

    func validateDrop(info: DropInfo) -> Bool {
        deck.activeDragPayload != nil
    }

    func dropEntered(info: DropInfo) {
        updateZone(at: info.location)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard let payload = deck.activeDragPayload else {
            dropZone = nil
            return DropProposal(operation: .forbidden)
        }
        let allowCenter = payload.sourceGroupID != targetGroupID
        let candidate = EmbeddedToolTabDropZone.calculate(
            at: info.location,
            in: viewSize,
            allowCenter: allowCenter
        )
        if deck.canDrop(payload, ontoGroup: targetGroupID, zone: candidate) {
            dropZone = candidate
            return DropProposal(operation: .move)
        }
        dropZone = nil
        return DropProposal(operation: .forbidden)
    }

    func dropExited(info: DropInfo) {
        dropZone = nil
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let payload = deck.activeDragPayload else {
            dropZone = nil
            return false
        }
        let allowCenter = payload.sourceGroupID != targetGroupID
        let zone = EmbeddedToolTabDropZone.calculate(
            at: info.location,
            in: viewSize,
            allowCenter: allowCenter
        )
        dropZone = nil
        return deck.performDrop(payload, ontoGroup: targetGroupID, zone: zone)
    }

    private func updateZone(at location: CGPoint) {
        guard let payload = deck.activeDragPayload else {
            dropZone = nil
            return
        }
        let allowCenter = payload.sourceGroupID != targetGroupID
        let candidate = EmbeddedToolTabDropZone.calculate(
            at: location,
            in: viewSize,
            allowCenter: allowCenter
        )
        dropZone = deck.canDrop(payload, ontoGroup: targetGroupID, zone: candidate) ? candidate : nil
    }
}

private struct EmbeddedDropZoneOverlay: View {
    let zone: EmbeddedToolTabDropZone
    let size: CGSize

    var body: some View {
        let fill = AdeckHighlight.accent.opacity(0.22)
        let stroke = AdeckHighlight.accent.opacity(0.65)
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        switch zone {
        case .left:
            HStack(spacing: 0) {
                shape.fill(fill).overlay(shape.strokeBorder(stroke, lineWidth: 1.5))
                    .frame(width: max(40, size.width / 2))
                    .padding(4)
                Spacer(minLength: 0)
            }
        case .right:
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                shape.fill(fill).overlay(shape.strokeBorder(stroke, lineWidth: 1.5))
                    .frame(width: max(40, size.width / 2))
                    .padding(4)
            }
        case .top:
            VStack(spacing: 0) {
                shape.fill(fill).overlay(shape.strokeBorder(stroke, lineWidth: 1.5))
                    .frame(height: max(40, size.height / 2))
                    .padding(4)
                Spacer(minLength: 0)
            }
        case .bottom:
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                shape.fill(fill).overlay(shape.strokeBorder(stroke, lineWidth: 1.5))
                    .frame(height: max(40, size.height / 2))
                    .padding(4)
            }
        case .center:
            shape.fill(fill).overlay(shape.strokeBorder(stroke, lineWidth: 1.5))
                .padding(6)
        }
    }
}

// MARK: - Theme-Derived Embedded Tool Tab Palette

/// Theme-adaptive surface, hairline, and ink tokens derived directly from the active
/// Ghostty/Adeck terminal theme so the embedded tool tab strip matches every dark,
/// light, warm, cool, or conditional theme without hardcoded Winc blue pills.
struct EmbeddedToolTabPalette {
    let isDark: Bool
    let resolvedBaseBg: NSColor
    let resolvedBaseFg: NSColor
    let barBg: Color
    let activeTabBg: Color
    let activeTabBgUnfocused: Color
    let hoverBg: Color
    let hoverTabBg: Color
    let closeHoverBg: Color
    let pillBg: Color
    let textActive: Color
    let textActiveUnfocused: Color
    let textInactive: Color
    let textHovered: Color
    let textDim: Color
    let iconActive: Color
    let iconInactive: Color
    let iconHovered: Color
    let tabSeparator: Color
    let border: Color
    let accent: Color

    static func resolve(
        themeBackground: Color?,
        themeForeground: Color?,
        colorScheme: ColorScheme
    ) -> Self {
        let isDark = (colorScheme == .dark)

        let fallbackBg = isDark
            ? NSColor(srgbRed: 0x17 / 255.0, green: 0x17 / 255.0, blue: 0x17 / 255.0, alpha: 1)
            : NSColor(srgbRed: 0xF5 / 255.0, green: 0xF5 / 255.0, blue: 0xF7 / 255.0, alpha: 1)
        let fallbackFg = isDark
            ? NSColor(srgbRed: 0xEC / 255.0, green: 0xEC / 255.0, blue: 0xEC / 255.0, alpha: 1)
            : NSColor(srgbRed: 0x1D / 255.0, green: 0x1D / 255.0, blue: 0x1F / 255.0, alpha: 1)

        // Only adopt the terminal background when its polarity matches the active ColorScheme,
        // preventing inverted contrast during conditional `light:…,dark:…` theme transitions.
        let bg: NSColor
        if let themeBackground,
           let candidate = NSColor(themeBackground).usingColorSpace(.sRGB),
           candidate.alphaComponent > 0.2,
           candidate.isLightColor == !isDark {
            bg = candidate
        } else {
            bg = fallbackBg
        }

        let fg: NSColor
        if let themeForeground,
           let candidate = NSColor(themeForeground).usingColorSpace(.sRGB),
           candidate.alphaComponent > 0.2,
           candidate.isLightColor == isDark,
           abs(candidate.luminance - bg.luminance) >= 0.25 {
            fg = candidate
        } else {
            fg = fallbackFg
        }

        let fgColor = Color(nsColor: fg)
        let pureBlack = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        let pureWhite = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

        if isDark {
            // Recessed bar strip with a flush active tab that blends seamlessly
            // into the terminal/editor surface below (no raised gray pill).
            let barSurface = blendSRGB(from: bg, to: pureBlack, fraction: 0.22)
            let activeSurface = blendSRGB(from: bg, to: fg, fraction: 0.015)
            let unfocusedSurface = blendSRGB(from: bg, to: pureBlack, fraction: 0.08)
            let hoverSurface = blendSRGB(from: barSurface, to: fg, fraction: 0.045)
            return Self(
                isDark: true,
                resolvedBaseBg: bg,
                resolvedBaseFg: fg,
                barBg: Color(nsColor: barSurface),
                activeTabBg: Color(nsColor: activeSurface),
                activeTabBgUnfocused: Color(nsColor: unfocusedSurface),
                hoverBg: fgColor.opacity(0.055),
                hoverTabBg: Color(nsColor: hoverSurface),
                closeHoverBg: fgColor.opacity(0.11),
                pillBg: fgColor.opacity(0.085),
                textActive: fgColor.opacity(0.94),
                textActiveUnfocused: fgColor.opacity(0.68),
                textInactive: fgColor.opacity(0.54),
                textHovered: fgColor.opacity(0.84),
                textDim: fgColor.opacity(0.36),
                iconActive: AdeckHighlight.darkForeground,
                iconInactive: fgColor.opacity(0.44),
                iconHovered: fgColor.opacity(0.76),
                tabSeparator: fgColor.opacity(0.08),
                border: fgColor.opacity(0.085),
                accent: AdeckHighlight.darkAccent
            )
        } else {
            let barSurface = blendSRGB(from: bg, to: fg, fraction: 0.06)
            let activeSurface = blendSRGB(from: bg, to: pureWhite, fraction: 0.72)
            let unfocusedSurface = blendSRGB(from: bg, to: pureWhite, fraction: 0.36)
            let hoverSurface = blendSRGB(from: barSurface, to: fg, fraction: 0.04)
            return Self(
                isDark: false,
                resolvedBaseBg: bg,
                resolvedBaseFg: fg,
                barBg: Color(nsColor: barSurface),
                activeTabBg: Color(nsColor: activeSurface),
                activeTabBgUnfocused: Color(nsColor: unfocusedSurface),
                hoverBg: fgColor.opacity(0.05),
                hoverTabBg: Color(nsColor: hoverSurface),
                closeHoverBg: fgColor.opacity(0.095),
                pillBg: fgColor.opacity(0.075),
                textActive: fgColor.opacity(0.92),
                textActiveUnfocused: fgColor.opacity(0.66),
                textInactive: fgColor.opacity(0.56),
                textHovered: fgColor.opacity(0.82),
                textDim: fgColor.opacity(0.40),
                iconActive: AdeckHighlight.lightForeground,
                iconInactive: fgColor.opacity(0.48),
                iconHovered: fgColor.opacity(0.74),
                tabSeparator: fgColor.opacity(0.095),
                border: fgColor.opacity(0.09),
                accent: AdeckHighlight.lightAccent
            )
        }
    }

    static func blendSRGB(from base: NSColor, to target: NSColor, fraction: CGFloat) -> NSColor {
        let clamped = max(0, min(1, fraction))
        guard let c1 = base.usingColorSpace(.sRGB),
              let c2 = target.usingColorSpace(.sRGB) else {
            return base
        }
        return NSColor(
            srgbRed: c1.redComponent + (c2.redComponent - c1.redComponent) * clamped,
            green: c1.greenComponent + (c2.greenComponent - c1.greenComponent) * clamped,
            blue: c1.blueComponent + (c2.blueComponent - c1.blueComponent) * clamped,
            alpha: 1
        )
    }
}

// MARK: - Per-Group Top Tab Bar

struct EmbeddedToolTabBarView: View {
    @ObservedObject var deck: EmbeddedToolTabDeck
    let group: EmbeddedToolTabGroup
    let isFocusedGroup: Bool
    let terminalTitle: String
    let terminalDirectory: URL?
    let splitCount: Int
    let topInset: CGFloat
    var themeBackgroundColor: Color?
    var themeForegroundColor: Color?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveredTabID: UUID?
    @State private var isTerminalHovered = false
    @State private var isTabBarDropTargeted = false

    private var palette: EmbeddedToolTabPalette {
        EmbeddedToolTabPalette.resolve(
            themeBackground: themeBackgroundColor,
            themeForeground: themeForegroundColor,
            colorScheme: colorScheme
        )
    }

    private var groupSessions: [EmbeddedToolTabSession] {
        deck.sessions(in: group.id)
    }

    private var fileDistinctFolders: [UUID: String] {
        let allFileTabs = deck.tabs.compactMap { tab -> (UUID, URL)? in
            guard let url = tab.fileURL else { return nil }
            return (tab.id, url)
        }
        let folders = WincTabBarLayout.distinctFolders(for: allFileTabs.map(\.1))
        var map: [UUID: String] = [:]
        for (idx, pair) in allFileTabs.enumerated() {
            if let folder = folders[idx] {
                map[pair.0] = folder
            }
        }
        return map
    }

    private var canSplitActiveItem: Bool {
        group.itemCount > 1
    }

    private var isZoomed: Bool {
        deck.zoomedGroupID == group.id
    }

    private func shouldShowTerminalSeparator(firstSession: EmbeddedToolTabSession?) -> Bool {
        guard let firstSession else { return false }
        let terminalElevated = group.isShowingTerminal || isTerminalHovered
        let firstElevated = group.activeTabID == firstSession.id || hoveredTabID == firstSession.id
        return !terminalElevated && !firstElevated
    }

    private func shouldShowSeparator(between lhs: EmbeddedToolTabSession, and rhs: EmbeddedToolTabSession) -> Bool {
        let lhsElevated = group.activeTabID == lhs.id || hoveredTabID == lhs.id
        let rhsElevated = group.activeTabID == rhs.id || hoveredTabID == rhs.id
        return !lhsElevated && !rhsElevated
    }

    private func resolvedNavigationTargets(isCommandActive: Bool) -> SplitAndToolTabShortcutResolver.ResolvedTargets {
        guard isCommandActive else { return .empty }
        let bindings = MainWindowCommandShortcutBindings.live(config: deck.controller?.ghostty.config)
        let leaves = deck.controller?.surfaceTree.root?.leaves() ?? []
        let activeSurfaceID = deck.controller?.focusedSurface?.id ?? leaves.first?.id
        let entries = deck.orderedNavigationEntries(terminalSplitIDs: leaves.map(\.id))
        let currentTab: EmbeddedToolTabSlotID = deck.activeTabID.map { .tool($0) } ?? .terminal
        let currentSplit: UUID? = deck.isFocusedGroupShowingToolTab ? nil : activeSurfaceID
        return SplitAndToolTabShortcutResolver.resolveUnified(
            entries: entries,
            currentTab: currentTab,
            currentSplit: currentSplit,
            previousShortcut: bindings.previousSplit,
            nextShortcut: bindings.nextSplit
        )
    }

    static let tabBarHeight: CGFloat = 32
    static let terminalTabMinWidth: CGFloat = 84
    static let terminalTabMaxWidth: CGFloat = 176
    static let toolTabMinWidth: CGFloat = 96
    static let toolTabMaxWidth: CGFloat = 224

    var body: some View {
        let sessions = groupSessions
        WindowCommandKeyActiveContainer { isCommandActive in
            let navTargets = resolvedNavigationTargets(isCommandActive: isCommandActive)
            VStack(spacing: 0) {
                if topInset > 0 {
                    Color.clear.frame(height: topInset)
                }

                HStack(spacing: 0) {
                    if group.containsTerminal {
                        pinnedTerminalTab(navigationShortcutHint: navTargets.tabBadges[.terminal])

                        if !sessions.isEmpty, shouldShowTerminalSeparator(firstSession: sessions.first) {
                            Rectangle()
                                .fill(palette.tabSeparator)
                                .frame(width: 1, height: 14)
                        }
                    }

                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 0) {
                                let distinctMap = fileDistinctFolders
                                ForEach(Array(sessions.enumerated()), id: \.element.id) { index, tab in
                                    if index > 0 {
                                        let prev = sessions[index - 1]
                                        if shouldShowSeparator(between: prev, and: tab) {
                                            Rectangle()
                                                .fill(palette.tabSeparator)
                                                .frame(width: 1, height: 14)
                                        }
                                    }

                                    let isActiveTab = group.activeTabID == tab.id
                                    let isFlushLeftEdge = !group.containsTerminal && index == 0
                                    EmbeddedToolTabItemView(
                                        deck: deck,
                                        session: tab,
                                        groupID: group.id,
                                        tabIndex: index,
                                        isActive: isActiveTab,
                                        isFlushLeftEdge: isFlushLeftEdge,
                                        isFocusedGroup: isFocusedGroup,
                                        isHovered: hoveredTabID == tab.id,
                                        distinctFolder: distinctMap[tab.id],
                                        workspaceRoot: terminalDirectory,
                                        palette: palette,
                                        reduceMotion: reduceMotion,
                                        canSplit: canSplitActiveItem,
                                        hasOtherGroups: deck.isSplit,
                                        hasOtherTabs: sessions.count > 1,
                                        hasTabsToRight: tab.id != sessions.last?.id,
                                        navigationShortcutHint: navTargets.tabBadges[.tool(tab.id)],
                                        closeShortcutHint: (isCommandActive && isFocusedGroup && isActiveTab) ? "⌘W" : nil,
                                        onSelect: { deck.selectTab(tab.id) },
                                        onClose: { deck.closeTab(tab.id) },
                                        onSplitRight: { deck.splitTab(tab.id, direction: .right) },
                                        onSplitDown: { deck.splitTab(tab.id, direction: .bottom) },
                                        onMoveToOtherSplit: { deck.moveTabToSiblingGroup(tab.id) },
                                        onPopOut: { tab.popOutToFloatingWindow() },
                                        onJumpToTerminal: { deck.selectTerminal() },
                                        onCloseOthers: { deck.closeOtherToolTabs(keeping: tab.id) },
                                        onCloseToRight: { deck.closeToolTabsToRight(of: tab.id) },
                                        onCloseAllInGroup: { deck.closeAllToolTabs(inGroup: group.id) },
                                        onMergeSplits: { deck.mergeAllSplits() }
                                    )
                                    .id(tab.id)
                                    .onHover { inside in
                                        if inside {
                                            hoveredTabID = tab.id
                                        } else if hoveredTabID == tab.id {
                                            hoveredTabID = nil
                                        }
                                    }
                                }
                            }
                        }
                        .onChange(of: group.activeTabID) { _, newID in
                            guard let newID else { return }
                            if reduceMotion {
                                proxy.scrollTo(newID, anchor: .center)
                            } else {
                                withAnimation(.easeOut(duration: 0.14)) {
                                    proxy.scrollTo(newID, anchor: .center)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Rectangle()
                        .fill(palette.tabSeparator)
                        .frame(width: 1, height: 14)
                        .padding(.leading, 6)
                        .padding(.trailing, 4)

                    trailingControls(isCommandActive: isCommandActive)
                        .padding(.trailing, 6)
                }
                .frame(height: Self.tabBarHeight)
                .background(alignment: .bottom) {
                    ZStack(alignment: .bottom) {
                        isTabBarDropTargeted
                            ? palette.accent.opacity(0.12)
                            : palette.barBg
                        Rectangle()
                            .fill(palette.border)
                            .frame(height: 1)
                    }
                }
                .onDrop(
                    of: [.plainText],
                    delegate: EmbeddedTabBarContainerDropDelegate(
                        deck: deck,
                        targetGroupID: group.id,
                        isTargeted: $isTabBarDropTargeted
                    )
                )
            }
        }
    }

    private func pinnedTerminalTab(navigationShortcutHint: String?) -> some View {
        let isActive = group.isShowingTerminal
        let surfaceColor: Color = if isActive {
            isFocusedGroup ? palette.activeTabBg : palette.activeTabBgUnfocused
        } else if isTerminalHovered {
            palette.hoverTabBg
        } else {
            palette.barBg
        }

        return Button {
            deck.selectTerminal()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                    .font(.system(size: 11, weight: isActive ? .medium : .regular))
                    .foregroundStyle(
                        isActive
                            ? (isFocusedGroup ? palette.iconActive : palette.textActiveUnfocused)
                            : (isTerminalHovered ? palette.iconHovered : palette.iconInactive)
                    )

                Text(terminalTabLabel)
                    .font(.system(size: 12, weight: isActive ? .medium : .regular))
                    .foregroundStyle(
                        isActive
                            ? (isFocusedGroup ? palette.textActive : palette.textActiveUnfocused)
                            : (isTerminalHovered ? palette.textHovered : palette.textInactive)
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)

                if splitCount > 1 {
                    Text("\(splitCount)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(isActive && isFocusedGroup ? palette.textActive : palette.textDim)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule().fill(palette.pillBg)
                        )
                }
            }
            .padding(.horizontal, 12)
            .frame(minWidth: Self.terminalTabMinWidth, maxWidth: Self.terminalTabMaxWidth, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
            .frame(height: Self.tabBarHeight)
            .background {
                if isActive {
                    surfaceColor
                } else if isTerminalHovered {
                    // Preserve the 1pt bottom bar hairline under hovered inactive tabs.
                    palette.hoverTabBg.padding(.bottom, 1)
                }
            }
            .overlay(alignment: .top) {
                if isActive {
                    Rectangle()
                        .fill(isFocusedGroup ? palette.accent : palette.border)
                        .frame(height: 1.5)
                }
            }
            .overlay(alignment: .trailing) {
                if isActive {
                    Rectangle()
                        .fill(palette.border)
                        .frame(width: 1)
                }
            }
            .overlay(alignment: .trailing) {
                if let hint = navigationShortcutHint, !hint.isEmpty {
                    EmbeddedToolTabShortcutOverlay(badge: hint, surfaceColor: surfaceColor)
                        .padding(.top, isActive ? 1.5 : 0)
                        .padding(.bottom, isActive ? 0 : 1)
                        .padding(.trailing, isActive ? 1 : 0)
                }
            }
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: isTerminalHovered)
        }
        .buttonStyle(.plain)
        .onHover { isTerminalHovered = $0 }
        .onDrag {
            deck.beginDrag(.terminal(sourceGroupID: group.id))
            return NSItemProvider(object: "adeck-tool-tab" as NSString)
        }
        .help(terminalTabTooltip)
        .contextMenu {
            Button(String(localized: "Focus Terminal")) {
                deck.selectTerminal()
            }
            if !groupSessions.isEmpty {
                Divider()
                Button(String(localized: "Split Right")) {
                    deck.splitTerminal(direction: .right)
                }
                Button(String(localized: "Split Down")) {
                    deck.splitTerminal(direction: .bottom)
                }
            }
            if let dir = terminalDirectory {
                Divider()
                Button(String(localized: "Copy Working Directory")) {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(dir.path(percentEncoded: false), forType: .string)
                }
                if FileManager.default.fileExists(atPath: dir.path) {
                    Button(String(localized: "Reveal in Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([dir])
                    }
                }
            }
            Divider()
            if deck.isSplit {
                Button(String(localized: "Merge All Splits")) {
                    deck.mergeAllSplits()
                }
            }
            Button(String(localized: "Close All Tool Tabs")) {
                deck.closeAllToolTabs()
            }
        }
    }

    private var terminalTabLabel: String {
        let trimmed = terminalTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if let folder = terminalDirectory?.lastPathComponent, !folder.isEmpty, folder != "/" {
            return folder
        }
        return String(localized: "Terminal")
    }

    private var terminalTabTooltip: String {
        var parts: [String] = [String(localized: "Terminal")]
        if !terminalTitle.isEmpty {
            parts.append(terminalTitle)
        }
        if let path = terminalDirectory?.path(percentEncoded: false), !path.isEmpty {
            parts.append(path)
        }
        return parts.joined(separator: "\n")
    }

    private func trailingControls(isCommandActive: Bool) -> some View {
        HStack(spacing: 2) {
            if canSplitActiveItem {
                EmbeddedToolTabToolbarButton(
                    systemName: "rectangle.split.2x1",
                    palette: palette,
                    help: String(localized: "Split Right")
                ) {
                    deck.splitActiveItem(in: group.id, direction: .right)
                }

                EmbeddedToolTabToolbarButton(
                    systemName: "rectangle.split.1x2",
                    palette: palette,
                    help: String(localized: "Split Down")
                ) {
                    deck.splitActiveItem(in: group.id, direction: .bottom)
                }
            }

            if deck.isSplit {
                EmbeddedToolTabToolbarButton(
                    systemName: isZoomed
                        ? "arrow.down.right.and.arrow.up.left"
                        : "arrow.up.left.and.arrow.down.right",
                    iconSize: 11,
                    isHighlighted: isZoomed,
                    palette: palette,
                    help: ShortcutTooltipFormatter.tooltip(
                        isZoomed
                            ? String(localized: "Restore Split Layout")
                            : String(localized: "Expand Split Pane"),
                        shortcut: "⇧⌘⏎"
                    )
                ) {
                    deck.toggleZoom(groupID: group.id)
                }
                .overlay(alignment: .center) {
                    if isCommandActive {
                        CommandShortcutKeycapBadge(shortcut: "⇧⌘⏎", style: .overlay, compact: true)
                    }
                }
            }

            if let activeID = group.activeTabID,
               let active = deck.session(for: activeID) {
                EmbeddedToolTabToolbarButton(
                    systemName: "macwindow.badge.plus",
                    palette: palette,
                    help: String(localized: "Open in Floating Window")
                ) {
                    active.popOutToFloatingWindow()
                }
            }

            EmbeddedToolTabOverflowMenu(
                deck: deck,
                group: group,
                groupSessions: groupSessions,
                terminalTabLabel: terminalTabLabel,
                palette: palette
            )
        }
    }
}

private struct EmbeddedToolTabToolbarButton: View {
    let systemName: String
    var iconSize: CGFloat = 11.5
    var isHighlighted: Bool = false
    let palette: EmbeddedToolTabPalette
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .regular))
                .foregroundStyle(
                    isHighlighted
                        ? palette.accent
                        : (isHovered ? palette.textActive : palette.iconInactive)
                )
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isHovered ? palette.hoverBg : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
    }
}

private struct EmbeddedToolTabOverflowMenu: View {
    let deck: EmbeddedToolTabDeck
    let group: EmbeddedToolTabGroup
    let groupSessions: [EmbeddedToolTabSession]
    let terminalTabLabel: String
    let palette: EmbeddedToolTabPalette

    @State private var isHovered = false

    var body: some View {
        Menu {
            if group.containsTerminal {
                Button {
                    deck.selectTerminal()
                } label: {
                    if group.isShowingTerminal {
                        Label(terminalTabLabel, systemImage: "checkmark")
                    } else {
                        Label(terminalTabLabel, systemImage: "terminal")
                    }
                }

                if !groupSessions.isEmpty {
                    Divider()
                }
            }

            ForEach(groupSessions) { tab in
                Button {
                    deck.selectTab(tab.id)
                } label: {
                    if group.activeTabID == tab.id {
                        Label(tab.title, systemImage: "checkmark")
                    } else {
                        Label(tab.title, systemImage: tab.iconName)
                    }
                }
            }

            Divider()

            if deck.isSplit {
                Button(String(localized: "Merge All Splits")) {
                    deck.mergeAllSplits()
                }
            }

            Button(String(localized: "Close All Tool Tabs")) {
                deck.closeAllToolTabs()
            }
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(isHovered ? palette.textActive : palette.iconInactive)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isHovered ? palette.hoverBg : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHovered = $0 }
        .help(String(localized: "Switch Open Tabs"))
    }
}

private struct EmbeddedTabBarContainerDropDelegate: DropDelegate {
    let deck: EmbeddedToolTabDeck
    let targetGroupID: UUID
    @Binding var isTargeted: Bool

    func validateDrop(info: DropInfo) -> Bool {
        deck.activeDragPayload != nil
    }

    func dropEntered(info: DropInfo) {
        isTargeted = deck.activeDragPayload != nil
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard deck.activeDragPayload != nil else {
            isTargeted = false
            return DropProposal(operation: .forbidden)
        }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        guard let payload = deck.activeDragPayload else { return false }
        return deck.performTabBarDrop(payload, ontoGroup: targetGroupID, atIndex: nil)
    }
}

private struct EmbeddedTabItemDropDelegate: DropDelegate {
    let deck: EmbeddedToolTabDeck
    let targetGroupID: UUID
    let targetIndex: Int
    let targetTabID: UUID
    @Binding var isDropTargeted: Bool

    func validateDrop(info: DropInfo) -> Bool {
        guard let payload = deck.activeDragPayload else { return false }
        if case .tool(let draggedID, _) = payload, draggedID == targetTabID {
            return false
        }
        return true
    }

    func dropEntered(info: DropInfo) {
        isDropTargeted = validateDrop(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info) else {
            isDropTargeted = false
            return DropProposal(operation: .forbidden)
        }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        isDropTargeted = false
    }

    func performDrop(info: DropInfo) -> Bool {
        isDropTargeted = false
        guard let payload = deck.activeDragPayload else { return false }
        return deck.performTabBarDrop(payload, ontoGroup: targetGroupID, atIndex: targetIndex)
    }
}

/// Trailing Command-hold keycap overlay with a surface-matched fade scrim so
/// truncated tab titles fade cleanly into the keycap without overlapping text
/// or causing horizontal layout jitter.
private struct EmbeddedToolTabShortcutOverlay: View {
    let badge: String
    let surfaceColor: Color

    var body: some View {
        HStack(spacing: 0) {
            LinearGradient(
                colors: [surfaceColor.opacity(0), surfaceColor],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: 18)

            CommandShortcutKeycapBadge(shortcut: badge, style: .inline, compact: true)
                .padding(.trailing, 7)
                .frame(maxHeight: .infinity)
                .background(surfaceColor)
        }
        .frame(maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct EmbeddedToolTabItemView: View {
    let deck: EmbeddedToolTabDeck
    @ObservedObject var session: EmbeddedToolTabSession
    let groupID: UUID
    let tabIndex: Int
    let isActive: Bool
    let isFlushLeftEdge: Bool
    let isFocusedGroup: Bool
    let isHovered: Bool
    let distinctFolder: String?
    let workspaceRoot: URL?
    let palette: EmbeddedToolTabPalette
    let reduceMotion: Bool
    let canSplit: Bool
    let hasOtherGroups: Bool
    let hasOtherTabs: Bool
    let hasTabsToRight: Bool
    let navigationShortcutHint: String?
    let closeShortcutHint: String?
    let onSelect: () -> Void
    let onClose: () -> Void
    let onSplitRight: () -> Void
    let onSplitDown: () -> Void
    let onMoveToOtherSplit: () -> Void
    let onPopOut: () -> Void
    let onJumpToTerminal: () -> Void
    let onCloseOthers: () -> Void
    let onCloseToRight: () -> Void
    let onCloseAllInGroup: () -> Void
    let onMergeSplits: () -> Void

    @State private var isCloseHovered = false
    @State private var isDropTargeted = false

    var body: some View {
        let surfaceColor: Color = if isActive {
            isFocusedGroup ? palette.activeTabBg : palette.activeTabBgUnfocused
        } else if isHovered {
            palette.hoverTabBg
        } else {
            palette.barBg
        }
        let trailingBadge = navigationShortcutHint ?? closeShortcutHint

        HStack(spacing: 6) {
            Image(systemName: session.iconName)
                .font(.system(size: 11, weight: isActive ? .medium : .regular))
                .foregroundStyle(
                    isActive
                        ? (isFocusedGroup ? palette.iconActive : palette.textActiveUnfocused)
                        : (isHovered ? palette.iconHovered : palette.iconInactive)
                )

            HStack(spacing: 4) {
                Text(session.title)
                    .font(.system(size: 12, weight: isActive ? .medium : .regular))
                    .foregroundStyle(
                        isActive
                            ? (isFocusedGroup ? palette.textActive : palette.textActiveUnfocused)
                            : (isHovered ? palette.textHovered : palette.textInactive)
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let distinctFolder, !distinctFolder.isEmpty {
                    Text(distinctFolder)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(palette.textDim)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }

            if session.isSuspended && !isActive {
                Image(systemName: "moon.zzz")
                    .font(.system(size: 9))
                    .foregroundStyle(palette.textDim)
            }

            Button(action: onClose) {
                ZStack {
                    if session.isDirty && !isCloseHovered && !isHovered {
                        Circle()
                            .fill(palette.accent)
                            .frame(width: 5.5, height: 5.5)
                    } else {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(
                                isCloseHovered
                                    ? palette.textActive
                                    : (isActive || isHovered ? palette.iconInactive : Color.clear)
                            )
                    }
                }
                .frame(width: 16, height: 16)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isCloseHovered ? palette.closeHoverBg : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isCloseHovered = $0 }
            .help(String(localized: "Close Tab (⌘W)"))
        }
        .padding(.leading, 11)
        .padding(.trailing, 7)
        .frame(
            minWidth: EmbeddedToolTabBarView.toolTabMinWidth,
            maxWidth: EmbeddedToolTabBarView.toolTabMaxWidth,
            alignment: .leading
        )
        .frame(height: EmbeddedToolTabBarView.tabBarHeight)
        .background {
            if isActive {
                surfaceColor
            } else if isHovered {
                palette.hoverTabBg.padding(.bottom, 1)
            }
        }
        .overlay(alignment: .top) {
            if isActive {
                Rectangle()
                    .fill(isFocusedGroup ? palette.accent : palette.border)
                    .frame(height: 1.5)
            }
        }
        .overlay(alignment: .leading) {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 1)
                    .fill(palette.accent)
                    .frame(width: 2, height: 18)
            } else if isActive && !isFlushLeftEdge {
                Rectangle()
                    .fill(palette.border)
                    .frame(width: 1)
            }
        }
        .overlay(alignment: .trailing) {
            if isActive {
                Rectangle()
                    .fill(palette.border)
                    .frame(width: 1)
            }
        }
        .overlay(alignment: .trailing) {
            if let badge = trailingBadge, !badge.isEmpty {
                EmbeddedToolTabShortcutOverlay(badge: badge, surfaceColor: surfaceColor)
                    .padding(.top, isActive ? 1.5 : 0)
                    .padding(.bottom, isActive ? 0 : 1)
                    .padding(.trailing, isActive ? 1 : 0)
            }
        }
        .contentShape(Rectangle())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: isHovered)
        .onTapGesture(perform: onSelect)
        .onDrag {
            deck.beginDrag(.tool(tabID: session.id, sourceGroupID: groupID))
            return NSItemProvider(object: "adeck-tool-tab" as NSString)
        }
        .onDrop(
            of: [.plainText],
            delegate: EmbeddedTabItemDropDelegate(
                deck: deck,
                targetGroupID: groupID,
                targetIndex: tabIndex,
                targetTabID: session.id,
                isDropTargeted: $isDropTargeted
            )
        )
        .help(session.tooltipText)
        .contextMenu {
            if canSplit {
                Button(String(localized: "Split Right"), action: onSplitRight)
                Button(String(localized: "Split Down"), action: onSplitDown)
            }
            if hasOtherGroups {
                Button(String(localized: "Move to Other Split"), action: onMoveToOtherSplit)
            }
            if canSplit || hasOtherGroups {
                Divider()
            }

            Button(String(localized: "Open in Floating Window"), action: onPopOut)
            Button(String(localized: "Jump to Terminal"), action: onJumpToTerminal)

            Divider()

            if let ref = session.copyableReference {
                Button(ref.label) {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(ref.value, forType: .string)
                }
            }
            if let rel = session.relativePath(from: workspaceRoot) {
                Button(String(localized: "Copy Relative Path")) {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(rel, forType: .string)
                }
            }
            if let path = session.revealablePath,
               FileManager.default.fileExists(atPath: path) {
                Button(String(localized: "Reveal in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
            }
            if session.kind == .filePreview {
                Button(String(localized: "Reload from Disk")) {
                    session.reloadFileFromDisk()
                }
            }

            Divider()

            Button(String(localized: "Close Tab"), action: onClose)
            if hasOtherTabs {
                Button(String(localized: "Close Other Tool Tabs"), action: onCloseOthers)
            }
            if hasTabsToRight {
                Button(String(localized: "Close Tool Tabs to the Right"), action: onCloseToRight)
            }
            if hasOtherGroups {
                Button(String(localized: "Merge All Splits"), action: onMergeSplits)
            }
            Button(String(localized: "Close All Tool Tabs"), action: onCloseAllInGroup)
        }
    }
}

// MARK: - In-Window Tool Tab Content Host

struct EmbeddedToolTabContentView: View {
    @ObservedObject var session: EmbeddedToolTabSession
    weak var deck: EmbeddedToolTabDeck?
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared

    var body: some View {
        Group {
            if session.isSuspended {
                VStack(spacing: 10) {
                    Image(systemName: session.iconName)
                        .font(.system(size: 24, weight: .regular))
                        .foregroundStyle(.secondary)
                    Text(session.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                    Text(String(localized: "Suspended in background to save memory"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Button(String(localized: "Restore View")) {
                        session.resumeIfSuspended()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                liveToolBody
                    .id(session.hydrationToken)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WincChromePalette.forScheme(colorScheme).surfaceBg)
    }

    @ViewBuilder
    private var liveToolBody: some View {
        switch session.kind {
        case .filePreview:
            if let workspace = session.fileWorkspace {
                WincWorkspaceView(workspace: workspace, chromeMode: .embeddedInTerminal)
            }
        case .diffReview:
            if let vm = session.diffViewModel {
                DiffReviewWindow(viewModel: vm)
            }
        case .gitLog:
            if let vm = session.gitLogViewModel {
                GitLogWindowRootView(viewModel: vm, hostingWindow: deck?.controller?.window)
            }
        case .gitConflictResolver:
            if let vm = session.conflictViewModel {
                GitConflictResolverRootView(
                    viewModel: vm,
                    editorController: vm.editorController,
                    onClose: { [weak deck, id = session.id] in
                        deck?.closeTab(id)
                    },
                    isEmbeddedInTab: true
                )
            }
        case .agentSessionDetail:
            if let payload = session.agentSessionPayload {
                AgentSessionDetailView(
                    record: payload.record,
                    workingDirectory: payload.workingDirectory,
                    initialSearchQuery: payload.initialSearchQuery,
                    initialSearchOptions: payload.initialSearchOptions,
                    initialScrollToTurnID: payload.initialScrollToTurnID,
                    initialScrollToTurnToken: session.agentSessionTurnJumpToken,
                    isActive: session.isVisibleInPane,
                    isFocusedContainer: session.isFocusedInPane,
                    onClose: { [weak deck, id = session.id] in
                        deck?.closeTab(id)
                    }
                )
            }
        case .agentSessionHistory:
            AgentSessionHistoryView()
        case .tokenUsage:
            if let model = session.tokenUsageModel {
                TokenUsageDashboardView(model: model)
            }
        }
    }
}

// MARK: - Embedded Tool Tab Manager & Unified Split/Tab Navigator

@MainActor
final class EmbeddedToolTabManager {
    static let shared = EmbeddedToolTabManager()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "EmbeddedToolTabs"
    )

    /// Maximum number of hidden inactive tool tabs kept warm in memory globally
    /// across all terminal windows for instant switching with preserved scroll
    /// position and rendered layout. Hidden Winc views release their GPU
    /// `IOSurface`s and pause timers via `viewDidHide()`, while tabs beyond this
    /// cap (or under OS memory pressure) suspend completely to keep RAM bounded.
    /// Visible tabs in split panes are never suspended.
    static let maxWarmInactiveTabs = 8

    private var trackedControllers: [ObjectIdentifier: Weak<TerminalController>] = [:]
    private var keyMonitor: Any?
    private var mouseMonitor: Any?

    private init() {}

    // MARK: - Eligibility & Anchor Resolution

    var isEnabled: Bool {
        EmbeddedToolTabsSettings.isEnabled()
    }

    func resolveAnchorController(over anchor: NSWindow? = nil) -> TerminalController? {
        guard isEnabled else { return nil }
        guard !AgentSessionPreviewProcess.isPreviewInstance else { return nil }
        // Keep standalone floating windows / drawers when triggered from AdeckDaemon.
        if (anchor ?? NSApp.keyWindow)?.windowController is AdeckDaemonWindowController {
            return nil
        }

        let candidates: [NSWindow?] = [
            anchor,
            NSApp.keyWindow,
            NSApp.mainWindow,
            TerminalController.lastMain?.window,
            TerminalController.all.first?.window,
        ]

        for candidate in candidates {
            guard let window = candidate,
                  let controller = window.windowController as? TerminalController,
                  !controller.isClosingWindow,
                  window.contentView != nil else { continue }
            return controller
        }
        return nil
    }

    // MARK: - Registration, Monitors & Memory Reclamation

    func deckDidMutate(for controller: TerminalController) {
        if controller.embeddedToolDeck.hasOpenTabs {
            trackedControllers[ObjectIdentifier(controller)] = Weak(controller)
        } else {
            trackedControllers.removeValue(forKey: ObjectIdentifier(controller))
        }
        pruneStaleControllers()
        updateEventMonitorsLifecycle()
        suspendInactiveTabs(keepMostRecent: Self.maxWarmInactiveTabs)
    }

    func unregister(_ controller: TerminalController) {
        trackedControllers.removeValue(forKey: ObjectIdentifier(controller))
        pruneStaleControllers()
        updateEventMonitorsLifecycle()
    }

    /// Suspends eligible hidden inactive tool tabs beyond `keepMostRecent` (LRU order).
    /// Tabs currently visible in any split pane of the active window are never suspended.
    @discardableResult
    func suspendInactiveTabs(keepMostRecent: Int) -> Int {
        pruneStaleControllers()
        let keyWindow = NSApp.keyWindow
        let inactiveSessions: [EmbeddedToolTabSession] = trackedControllers.values
            .compactMap { $0.value }
            .flatMap { controller -> [EmbeddedToolTabSession] in
                guard !controller.isClosingWindow else { return [] }
                let windowIsActive = controller.window === keyWindow
                let visibleIDs = windowIsActive ? controller.embeddedToolDeck.visibleToolTabIDs : []
                return controller.embeddedToolDeck.tabs.filter { session in
                    guard !session.isSuspended, !session.hasUnsavedChanges else { return false }
                    return !visibleIDs.contains(session.id)
                }
            }
            .sorted { $0.lastActiveAt > $1.lastActiveAt }

        guard inactiveSessions.count > keepMostRecent else { return 0 }
        var suspendedCount = 0
        for session in inactiveSessions.dropFirst(max(0, keepMostRecent)) where session.suspend() {
            suspendedCount += 1
        }
        if suspendedCount > 0 {
            Self.logger.info("suspended \(suspendedCount, privacy: .public) inactive embedded tool tabs")
        }
        return suspendedCount
    }

    private func pruneStaleControllers() {
        trackedControllers = trackedControllers.filter { _, ref in
            guard let ctrl = ref.value else { return false }
            return !ctrl.isClosingWindow && ctrl.embeddedToolDeck.hasOpenTabs
        }
    }

    private func updateEventMonitorsLifecycle() {
        if trackedControllers.isEmpty {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
                self.keyMonitor = nil
            }
            if let mouseMonitor {
                NSEvent.removeMonitor(mouseMonitor)
                self.mouseMonitor = nil
            }
            return
        }

        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self,
                      let keyWindow = NSApp.keyWindow,
                      let controller = keyWindow.windowController as? TerminalController,
                      !controller.isClosingWindow,
                      let activeSession = controller.embeddedToolDeck.activeTab else {
                    return event
                }
                if self.handleToolTabKeyDown(
                    event,
                    controller: controller,
                    session: activeSession,
                    window: keyWindow
                ) {
                    return nil
                }
                return event
            }
        }

        let anySplit = trackedControllers.values.contains { $0.value?.embeddedToolDeck.isSplit == true }
        if anySplit && mouseMonitor == nil {
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
                guard let window = event.window,
                      let controller = window.windowController as? TerminalController,
                      !controller.isClosingWindow,
                      controller.embeddedToolDeck.isSplit else {
                    return event
                }
                if let hitGroupID = controller.embeddedToolDeck.paneFrameRegistry.groupID(
                    atWindowPoint: event.locationInWindow,
                    in: window
                ), hitGroupID != controller.embeddedToolDeck.focusedGroupID {
                    controller.embeddedToolDeck.focusGroup(hitGroupID)
                }
                return event
            }
        } else if !anySplit, let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
    }

    // MARK: - Open / Deduplicate Tool Tabs

    @discardableResult
    func openFilePreview(
        url: URL,
        kind: FilePreviewKind,
        systemOpenKind: SystemOpenKind,
        lineRange: FileLineRange?,
        over anchor: NSWindow?
    ) -> Bool {
        guard let controller = resolveAnchorController(over: anchor) else { return false }
        let standardized = url.standardizedFileURL
        let key = "file:\(standardized.path(percentEncoded: false))"
        controller.embeddedToolDeck.openOrActivate(
            kind: .filePreview,
            deduplicationKey: key,
            initialTitle: standardized.lastPathComponent,
            initialSubtitle: standardized.path(percentEncoded: false)
        ) { session in
            session.openFile(
                url: standardized,
                kind: kind,
                systemOpenKind: systemOpenKind,
                lineRange: lineRange
            )
        }
        bringControllerWindowForward(controller)
        return true
    }

    @discardableResult
    func openDiffReview(_ payload: EmbeddedDiffReviewPayload, over anchor: NSWindow?) -> Bool {
        guard !payload.entries.isEmpty,
              let controller = resolveAnchorController(over: anchor) else { return false }
        let key = "diffReview:\(payload.sourceTitle)"
        controller.embeddedToolDeck.openOrActivate(
            kind: .diffReview,
            deduplicationKey: key,
            initialTitle: "\(String(localized: "Diff")) · \(payload.sourceTitle)",
            initialSubtitle: payload.sourceTitle
        ) { session in
            session.configureDiffReview(payload)
        }
        bringControllerWindowForward(controller)
        return true
    }

    @discardableResult
    func openGitLog(_ payload: EmbeddedGitLogPayload, over anchor: NSWindow?) -> Bool {
        guard let controller = resolveAnchorController(over: anchor) else { return false }
        let key = "gitLog:\(payload.activeRepo.path)"
        controller.embeddedToolDeck.openOrActivate(
            kind: .gitLog,
            deduplicationKey: key,
            initialTitle: "\(String(localized: "Git Log")) · \(payload.activeRepo.name)",
            initialSubtitle: payload.activeRepo.path
        ) { session in
            session.configureGitLog(payload)
        }
        bringControllerWindowForward(controller)
        return true
    }

    @discardableResult
    func openGitConflictResolver(_ payload: EmbeddedGitConflictPayload, over anchor: NSWindow?) -> Bool {
        guard let root = payload.section.worktreeRoot,
              let controller = resolveAnchorController(over: anchor) else { return false }
        let key = "gitConflict:\(root)"
        controller.embeddedToolDeck.openOrActivate(
            kind: .gitConflictResolver,
            deduplicationKey: key,
            initialTitle: "\(String(localized: "Conflicts")) · \(payload.section.project.name)",
            initialSubtitle: root
        ) { session in
            session.configureGitConflictResolver(payload)
        }
        bringControllerWindowForward(controller)
        return true
    }

    @discardableResult
    func openAgentSessionDetail(_ payload: EmbeddedAgentSessionPayload, over anchor: NSWindow?) -> Bool {
        if anchor?.windowController is AdeckDaemonWindowController {
            return false
        }
        guard let controller = resolveAnchorController(over: anchor) else { return false }
        let key = "agentSession:\(payload.record.id)"
        let resolved = AgentSessionCustomTitleStore.shared.applyingCustomTitle(to: payload.record)
        let title = resolved.title.isEmpty ? resolved.shortID : resolved.title
        controller.embeddedToolDeck.openOrActivate(
            kind: .agentSessionDetail,
            deduplicationKey: key,
            initialTitle: title,
            initialSubtitle: payload.workingDirectory
        ) { session in
            session.configureAgentSessionDetail(payload)
        }
        bringControllerWindowForward(controller)
        return true
    }

    @discardableResult
    func openAgentSessionHistory(over anchor: NSWindow? = nil) -> Bool {
        guard let controller = resolveAnchorController(over: anchor) else { return false }
        controller.embeddedToolDeck.openOrActivate(
            kind: .agentSessionHistory,
            deduplicationKey: "agentSessionHistory",
            initialTitle: String(localized: "Session History")
        ) { session in
            session.configureAgentSessionHistory()
        }
        bringControllerWindowForward(controller)
        return true
    }

    @discardableResult
    func openTokenUsage(over anchor: NSWindow? = nil) -> Bool {
        guard let controller = resolveAnchorController(over: anchor) else { return false }
        controller.embeddedToolDeck.openOrActivate(
            kind: .tokenUsage,
            deduplicationKey: "tokenUsage",
            initialTitle: String(localized: "Token Usage")
        ) { session in
            session.configureTokenUsage()
        }
        bringControllerWindowForward(controller)
        return true
    }

    @discardableResult
    func activateIfPresentedAgentSession(
        sessionID: String,
        searchQuery: String,
        searchOptions: AgentSessionSearchOptions,
        scrollToTurnID: String? = nil
    ) -> Bool {
        pruneStaleControllers()
        let key = "agentSession:\(sessionID)"
        for ref in trackedControllers.values {
            guard let controller = ref.value,
                  let tab = controller.embeddedToolDeck.tabs.first(where: { $0.deduplicationKey == key }) else {
                continue
            }
            tab.updateAgentSessionNavigation(
                searchQuery: searchQuery,
                searchOptions: searchOptions,
                scrollToTurnID: scrollToTurnID
            )
            controller.embeddedToolDeck.selectTab(tab.id)
            bringControllerWindowForward(controller)
            return true
        }
        return false
    }

    func closeAgentSessionTab(sessionID: String) {
        pruneStaleControllers()
        let key = "agentSession:\(sessionID)"
        for ref in trackedControllers.values {
            guard let controller = ref.value,
                  let tab = controller.embeddedToolDeck.tabs.first(where: { $0.deduplicationKey == key }) else {
                continue
            }
            controller.embeddedToolDeck.closeTab(tab.id, confirmIfDirty: false)
        }
    }

    private func bringControllerWindowForward(_ controller: TerminalController) {
        guard let window = controller.window else { return }
        // Dismiss any inline Bot / Cron overlay covering the terminal's
        // embeddedToolDeck so newly opened file previews, diffs, Git logs,
        // and session tabs are immediately visible instead of hidden behind it.
        AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: window)
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.tabGroup?.selectedWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: - Unified Cmd+[ / Cmd+] Navigation Across All Split Groups & Terminal Splits

    @discardableResult
    func navigateSplitsAndTabs(
        from controller: TerminalController,
        currentSurface: Ghostty.SurfaceView? = nil,
        direction: TerminalTabSplitOrder<EmbeddedToolTabSlotID, UUID>.Direction
    ) -> Bool {
        let deck = controller.embeddedToolDeck
        guard deck.hasOpenTabs else { return false }

        let leaves = controller.surfaceTree.root?.leaves() ?? []
        var surfaceByID: [UUID: Ghostty.SurfaceView] = [:]
        for leaf in leaves {
            surfaceByID[leaf.id] = leaf
        }

        let entries = deck.orderedNavigationEntries(terminalSplitIDs: leaves.map(\.id))
        let currentTab: EmbeddedToolTabSlotID = deck.activeTabID.map { .tool($0) } ?? .terminal
        let activeSurface = currentSurface ?? controller.focusedSurface
        let currentSplit: UUID? = deck.isFocusedGroupShowingToolTab ? nil : activeSurface?.id

        guard let nextSlot = TerminalTabSplitOrder.nextSlot(
            entries: entries,
            currentTab: currentTab,
            currentSplit: currentSplit,
            direction: direction
        ) else {
            return false
        }

        switch nextSlot {
        case .split(.terminal, let splitID):
            let targetSurface = surfaceByID[splitID]
            if deck.isFocusedGroupShowingToolTab || !deck.isTerminalVisible {
                deck.selectTerminal(focusSurface: targetSurface)
            } else if let targetSurface {
                controller.focusSplitTarget(targetSurface, from: activeSurface)
            }
            return true

        case .tab(.terminal):
            deck.selectTerminal()
            return true

        case .tab(.tool(let toolID)), .split(.tool(let toolID), _):
            deck.selectTab(toolID)
            return true
        }
    }

    // MARK: - Keyboard Shortcut Routing for Focused In-Window Tool Tab

    private func handleToolTabKeyDown(
        _ event: NSEvent,
        controller: TerminalController,
        session: EmbeddedToolTabSession,
        window: NSWindow
    ) -> Bool {
        if let textInput = window.firstResponder as? NSTextInputClient,
           textInput.hasMarkedText() {
            return false
        }

        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // Cmd+W always closes the focused group's active tool tab (ANSI keyCode 13 for IMEs).
        if mods == .command, chars == "w" || event.keyCode == 13 {
            controller.embeddedToolDeck.closeActiveToolTab()
            return true
        }

        // Unified Cmd+[ / Cmd+] cycling across all split groups, terminal splits, and tool tabs.
        if mods == .command, chars == "[" || event.keyCode == 33 {
            return navigateSplitsAndTabs(from: controller, direction: .previous)
        }
        if mods == .command, chars == "]" || event.keyCode == 30 {
            return navigateSplitsAndTabs(from: controller, direction: .next)
        }

        // Cmd+Shift+[ / Cmd+Shift+] cycles tabs inside the focused group (or across groups).
        if mods == [.command, .shift], chars == "[" || event.keyCode == 33 {
            controller.embeddedToolDeck.selectRelativeTopTab(delta: -1)
            return true
        }
        if mods == [.command, .shift], chars == "]" || event.keyCode == 30 {
            controller.embeddedToolDeck.selectRelativeTopTab(delta: 1)
            return true
        }

        // Cmd+Shift+Return toggles split zoom for the focused pane (matching Orca & Ghostty).
        if mods == [.command, .shift],
           event.keyCode == 36 || event.keyCode == 76,
           controller.embeddedToolDeck.isSplit {
            controller.embeddedToolDeck.toggleZoom(groupID: controller.embeddedToolDeck.focusedGroupID)
            return true
        }

        if session.handleKeyEvent(event, in: window) {
            return true
        }

        return false
    }
}
#endif
