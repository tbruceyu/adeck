import AppKit
import SwiftUI

// MARK: - Branch Picker Row Model & Tree Builder (Winc-authentic)

struct WincBranchToggleKey: Hashable, Sendable {
    let isRemote: Bool
    let path: String

    static let recentGroup = Self(isRemote: false, path: "\0recent")
    static let localGroup = Self(isRemote: false, path: "\0local")
    static let remoteGroup = Self(isRemote: true, path: "")
    static let tagsGroup = Self(isRemote: false, path: "")
}

enum WincBranchGroupKind: String, Equatable, Hashable, Sendable {
    case recent
    case local
    case remote
    case tags

    var toggleKey: WincBranchToggleKey {
        switch self {
        case .recent: .recentGroup
        case .local: .localGroup
        case .remote: .remoteGroup
        case .tags: .tagsGroup
        }
    }

    var localizedTitle: String {
        switch self {
        case .recent: String(localized: "Recent")
        case .local: String(localized: "Local")
        case .remote: String(localized: "Remote")
        case .tags: String(localized: "Tags")
        }
    }
}

enum WincBranchPickerRow: Identifiable, Equatable, Sendable {
    case group(kind: WincBranchGroupKind, count: Int, isOpen: Bool)
    case folder(isRemote: Bool, path: String, label: String, depth: Int, count: Int, isOpen: Bool)
    case branch(item: GitPickerBranchItem, depth: Int, label: String, inRecentGroup: Bool)
    case tag(name: String)
    case create(name: String)

    var id: String {
        switch self {
        case .group(let kind, _, _):
            return "group::\(kind.rawValue)"
        case .folder(let isRemote, let path, _, _, _, _):
            return "folder::\(isRemote ? "r" : "l")::\(path)"
        case .branch(let item, _, _, let inRecent):
            return "\(inRecent ? "recent" : "tree")::\(item.id)"
        case .tag(let name):
            return "tag::\(name)"
        case .create(let name):
            return "create::\(name)"
        }
    }

    var isGroupHeader: Bool {
        if case .group = self { return true }
        return false
    }

    var treeDepth: Int? {
        switch self {
        case .folder(_, _, _, let depth, _, _): return depth
        case .branch(_, let depth, _, _): return depth
        default: return nil
        }
    }
}

/// Pure, testable builder implementing Winc's branch picker grouping, folder collapsing,
/// single-remote stripping, sorting, and search filtering.
enum WincBranchPickerBuilder {
    static let maxVisibleRows = 16
    static let maxRecentBranches = 5

    static func buildRows(
        snapshot: GitBranchPickerSnapshot,
        recentBranches: [String],
        query rawQuery: String,
        toggledKeys: Set<WincBranchToggleKey>
    ) -> [WincBranchPickerRow] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = trimmed.lowercased()
        let isSearching = !query.isEmpty
        let currentLocalName = snapshot.locals.first(where: \.isCurrent)?.name

        let allBranches = snapshot.locals + snapshot.remotes
        let hasContiguousMatch = isSearching && allBranches.contains { branch in
            matchScore(query: query, candidate: branch.name)?.isContiguous == true
        }

        func matchesBranch(_ branch: GitPickerBranchItem) -> Bool {
            guard isSearching else { return true }
            guard let score = matchScore(query: query, candidate: branch.name) else { return false }
            return !hasContiguousMatch || score.isContiguous
        }

        var rows: [WincBranchPickerRow] = []

        // 1. Recent group (only when local branches exceed a single screen and not searching).
        if !isSearching && snapshot.locals.count > maxVisibleRows {
            let quick = quickBranches(locals: snapshot.locals, recentNames: recentBranches)
            if !quick.isEmpty {
                let isOpen = !toggledKeys.contains(.recentGroup)
                rows.append(.group(kind: .recent, count: quick.count, isOpen: isOpen))
                if isOpen {
                    for item in quick {
                        rows.append(.branch(item: item, depth: 0, label: item.name, inRecentGroup: true))
                    }
                }
            }
        }

        // 2. Local group (expanded by default).
        let matchingLocals = snapshot.locals.filter(matchesBranch)
        if !matchingLocals.isEmpty {
            let isOpen = isSearching || !toggledKeys.contains(.localGroup)
            rows.append(.group(kind: .local, count: matchingLocals.count, isOpen: isOpen))
            if isOpen {
                appendTree(
                    items: matchingLocals.map { ($0, $0.name) },
                    prefix: "",
                    depth: 0,
                    isRemote: false,
                    isSearching: isSearching,
                    currentLocalName: currentLocalName,
                    toggledKeys: toggledKeys,
                    into: &rows
                )
            }
        }

        // 3. Remote group (collapsed by default; opens on click or search).
        let matchingRemotes = snapshot.remotes.filter(matchesBranch)
        if !matchingRemotes.isEmpty {
            let isOpen = isSearching || toggledKeys.contains(.remoteGroup)
            rows.append(.group(kind: .remote, count: matchingRemotes.count, isOpen: isOpen))
            if isOpen {
                let stripped = stripSingleRemote(matchingRemotes)
                appendTree(
                    items: stripped,
                    prefix: "",
                    depth: 0,
                    isRemote: true,
                    isSearching: isSearching,
                    currentLocalName: nil,
                    toggledKeys: toggledKeys,
                    into: &rows
                )
            }
        }

        // 4. Tags group (collapsed by default; opens on click or search).
        let matchingTags = snapshot.tags.filter { tag in
            guard isSearching else { return true }
            return matchScore(query: query, candidate: tag)?.isContiguous == true
        }
        if !matchingTags.isEmpty {
            let isOpen = isSearching || toggledKeys.contains(.tagsGroup)
            rows.append(.group(kind: .tags, count: matchingTags.count, isOpen: isOpen))
            if isOpen {
                for tag in matchingTags {
                    rows.append(.tag(name: tag))
                }
            }
        }

        // 5. "+ Create branch ..." row when searching for a non-existent local branch.
        if isSearching {
            let sanitized = sanitizeBranchName(trimmed)
            let existsLocal = snapshot.locals.contains { $0.name == trimmed || $0.name == sanitized }
            if !sanitized.isEmpty && !existsLocal {
                rows.append(.create(name: sanitized))
            }
        }

        return rows
    }

    static func sanitizeBranchName(_ raw: String) -> String {
        raw.split(whereSeparator: \.isWhitespace).joined(separator: "-")
    }

    static func stripSingleRemote(_ remotes: [GitPickerBranchItem]) -> [(GitPickerBranchItem, String)] {
        guard let firstPrefix = remotes.first?.name.split(separator: "/", maxSplits: 1).first else {
            return remotes.map { ($0, $0.name) }
        }
        let prefix = String(firstPrefix) + "/"
        let allSameRemote = remotes.allSatisfy { $0.name.hasPrefix(prefix) }
        guard allSameRemote else {
            return remotes.map { ($0, $0.name) }
        }
        return remotes.map { item in
            (item, String(item.name.dropFirst(prefix.count)))
        }
    }

    static func compactRelativeTime(from timestamp: TimeInterval, now: TimeInterval = Date().timeIntervalSince1970) -> String {
        guard timestamp > 0 else { return "" }
        let delta = max(0, Int(now - timestamp))
        if delta < 60 { return String(localized: "now") }
        let minutes = delta / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        if days < 14 { return "\(days)d" }
        let weeks = days / 7
        if weeks < 8 { return "\(weeks)w" }
        let months = days / 30
        if months < 12 { return "\(months)mo" }
        let years = max(1, days / 365)
        return "\(years)y"
    }

    /// Returns character offsets inside `text` that match `rawQuery` for highlight styling.
    static func matchedCharacterIndices(query rawQuery: String, in text: String) -> Set<Int> {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        let lowerChars = Array(text.lowercased())
        let queryChars = Array(query)
        guard !queryChars.isEmpty, queryChars.count <= lowerChars.count else { return [] }

        // Prefer contiguous substring highlight first.
        if let range = text.lowercased().range(of: query) {
            let start = text.lowercased().distance(from: text.lowercased().startIndex, to: range.lowerBound)
            return Set(start..<(start + queryChars.count))
        }

        // Fall back to ordered subsequence indices.
        var matched = Set<Int>()
        var qIdx = 0
        for (i, ch) in lowerChars.enumerated() where qIdx < queryChars.count {
            if ch == queryChars[qIdx] {
                matched.insert(i)
                qIdx += 1
            }
        }
        return qIdx == queryChars.count ? matched : []
    }

    // MARK: Private Helpers

    private struct MatchScore {
        let isContiguous: Bool
    }

    private static func matchScore(query: String, candidate: String) -> MatchScore? {
        guard !query.isEmpty else { return MatchScore(isContiguous: true) }
        let lower = candidate.lowercased()
        if lower.contains(query) {
            return MatchScore(isContiguous: true)
        }
        var iter = lower.makeIterator()
        for ch in query {
            var found = false
            while let next = iter.next() {
                if next == ch {
                    found = true
                    break
                }
            }
            if !found { return nil }
        }
        return MatchScore(isContiguous: false)
    }

    private static func quickBranches(
        locals: [GitPickerBranchItem],
        recentNames: [String]
    ) -> [GitPickerBranchItem] {
        var candidates: [String] = []
        for defaultName in ["main", "master"] {
            if locals.contains(where: { $0.name == defaultName }) {
                candidates.append(defaultName)
                break
            }
        }
        candidates.append(contentsOf: recentNames)

        var result: [GitPickerBranchItem] = []
        var seen = Set<String>()
        for name in candidates {
            guard !seen.contains(name),
                  let match = locals.first(where: { !$0.isCurrent && $0.name == name }) else {
                continue
            }
            seen.insert(name)
            result.append(match)
            if result.count >= maxRecentBranches { break }
        }
        return result
    }

    private static func branchRank(_ item: GitPickerBranchItem) -> Double {
        if item.isRemote { return 0 }
        if item.isCurrent { return Double.greatestFiniteMagnitude }
        return item.commitTimestamp
    }

    private struct TreeNode {
        let rank: Double
        let isLeaf: Bool
        let name: String
        let items: [(GitPickerBranchItem, String)]
    }

    private static func appendTree(
        items: [(GitPickerBranchItem, String)],
        prefix: String,
        depth: Int,
        isRemote: Bool,
        isSearching: Bool,
        currentLocalName: String?,
        toggledKeys: Set<WincBranchToggleKey>,
        into rows: inout [WincBranchPickerRow]
    ) {
        var folders: [String: [(GitPickerBranchItem, String)]] = [:]
        var leaves: [(GitPickerBranchItem, String)] = []

        for (item, displayName) in items {
            if let slash = displayName.firstIndex(of: "/") {
                let folder = String(displayName[..<slash])
                let rest = String(displayName[displayName.index(after: slash)...])
                folders[folder, default: []].append((item, rest))
            } else {
                leaves.append((item, displayName))
            }
        }

        var nodes: [TreeNode] = []
        for (folder, sub) in folders {
            let newest = sub.map { branchRank($0.0) }.max() ?? 0
            nodes.append(TreeNode(rank: newest, isLeaf: false, name: folder, items: sub))
        }
        for (item, name) in leaves {
            nodes.append(TreeNode(rank: branchRank(item), isLeaf: true, name: name, items: [(item, name)]))
        }

        nodes.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank > rhs.rank }
            if lhs.isLeaf != rhs.isLeaf { return !lhs.isLeaf }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        for node in nodes {
            if node.isLeaf, let first = node.items.first {
                rows.append(.branch(item: first.0, depth: depth, label: first.1, inRecentGroup: false))
                continue
            }

            // Collapse single-child folder chains into one row (e.g. `p/hanyuyang.yuyang`).
            var label = node.name
            var sub = node.items
            while let onlyChild = singleSubfolderName(in: sub) {
                label += "/" + onlyChild
                let dropCount = onlyChild.count + 1
                sub = sub.map { ($0.0, String($0.1.dropFirst(dropCount))) }
            }

            let fullPath = prefix + label
            let containsCurrent = !isRemote && (currentLocalName?.hasPrefix(fullPath + "/") == true)
            let isFlipped = toggledKeys.contains(WincBranchToggleKey(isRemote: isRemote, path: fullPath))
            let isOpen = isSearching || (containsCurrent != isFlipped)

            rows.append(.folder(
                isRemote: isRemote,
                path: fullPath,
                label: label,
                depth: depth,
                count: sub.count,
                isOpen: isOpen
            ))
            if isOpen {
                appendTree(
                    items: sub,
                    prefix: fullPath + "/",
                    depth: depth + 1,
                    isRemote: isRemote,
                    isSearching: isSearching,
                    currentLocalName: currentLocalName,
                    toggledKeys: toggledKeys,
                    into: &rows
                )
            }
        }
    }

    private static func singleSubfolderName(in items: [(GitPickerBranchItem, String)]) -> String? {
        guard let firstRest = items.first?.1,
              let slash = firstRest.firstIndex(of: "/") else {
            return nil
        }
        let candidate = String(firstRest[..<slash])
        let prefix = candidate + "/"
        guard items.allSatisfy({ $0.1.hasPrefix(prefix) }) else { return nil }
        return candidate
    }
}

// MARK: - Winc Worktree Icon (Matches `icons::worktree_small`)

/// Two 5x5 rounded squares linked by an L-shaped rounded line, matching Winc's worktree glyph.
struct WincWorktreeIcon: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            let scale = min(w, h) / 12.0
            let lineWidth: CGFloat = max(1.15, 1.25 * scale)
            let side: CGFloat = 4.6 * scale
            let inset: CGFloat = 0.9 * scale
            let corner: CGFloat = 1.4 * scale

            let topLeft = CGRect(x: inset, y: inset, width: side, height: side)
            let bottomRight = CGRect(
                x: w - inset - side,
                y: h - inset - side,
                width: side,
                height: side
            )

            var path = Path()
            path.addRoundedRect(in: topLeft, cornerSize: CGSize(width: corner, height: corner))
            path.addRoundedRect(in: bottomRight, cornerSize: CGSize(width: corner, height: corner))

            let startX = topLeft.midX
            let startY = topLeft.maxY
            let endX = bottomRight.minX
            let endY = bottomRight.midY
            let elbow: CGFloat = 1.5 * scale

            path.move(to: CGPoint(x: startX, y: startY))
            path.addLine(to: CGPoint(x: startX, y: endY - elbow))
            path.addQuadCurve(
                to: CGPoint(x: startX + elbow, y: endY),
                control: CGPoint(x: startX, y: endY)
            )
            path.addLine(to: CGPoint(x: endX, y: endY))

            context.stroke(
                path,
                with: .foreground,
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
            )
        }
        .frame(width: 12, height: 12)
    }
}

// MARK: - Anchor NSView Reader

/// Captures a stable `NSView` reference so the floating Winc branch picker can anchor
/// directly below the branch bar in screen coordinates with exact sidebar width alignment.
struct WincBranchAnchorView: NSViewRepresentable {
    let onView: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { onView(view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { onView(nsView) }
    }
}

// MARK: - Picker State & Keyboard-Driven Session

@MainActor
final class WincBranchPickerSession: ObservableObject {
    let section: ProjectChangesScan
    let model: ChangesSidebarModel
    weak var anchorWindow: NSWindow?

    func occupiedWorktree(for item: GitPickerBranchItem) -> GitWorktreeItem? {
        guard !item.isRemote, !item.isCurrent else { return nil }
        return section.worktrees.first(where: {
            !$0.isCurrent && !$0.isMissing && $0.branch == item.name
        })
    }

    @Published var snapshot: GitBranchPickerSnapshot = .empty
    @Published var isLoading = true
    @Published var searchText = "" {
        didSet {
            if searchText != oldValue {
                rebuildRows(resetSelection: true)
            }
        }
    }
    @Published var toggledKeys: Set<WincBranchToggleKey> = []
    @Published var rows: [WincBranchPickerRow] = []
    @Published var selectedIndex: Int = 0
    @Published var isDefaultSelection = true
    @Published var hoveredRowID: String?
    @Published var optionKeyDown = false

    var onDismiss: (() -> Void)?
    var onRowCountChanged: ((Int, Bool) -> Void)?
    var onOpenContextMenu: ((WincBranchPickerRow, NSView, NSPoint) -> Void)?

    init(section: ProjectChangesScan, model: ChangesSidebarModel) {
        self.section = section
        self.model = model
    }

    var isSyncing: Bool {
        model.syncingRepoIDs.contains(section.id)
    }

    var hasRemote: Bool {
        snapshot.hasRemote || section.hasRemote
    }

    var isOnBranch: Bool {
        if let branch = section.branch, !branch.isEmpty, branch != "HEAD" {
            return true
        }
        return snapshot.locals.contains(where: \.isCurrent)
    }

    var canPull: Bool {
        !isSyncing && hasRemote && section.hasUpstream
    }

    var canPush: Bool {
        !isSyncing && hasRemote && isOnBranch
    }

    var canFetch: Bool {
        !isSyncing && hasRemote
    }

    func load() {
        isLoading = true
        Task { [weak self] in
            guard let self else { return }
            let fetched = await self.model.loadBranchPickerSnapshot(for: self.section)
            self.snapshot = fetched
            self.isLoading = false
            self.rebuildRows(resetSelection: true)
        }
    }

    func rebuildRows(resetSelection: Bool) {
        let previousSelectedID = rows.indices.contains(selectedIndex) ? rows[selectedIndex].id : nil
        let nextRows = WincBranchPickerBuilder.buildRows(
            snapshot: snapshot,
            recentBranches: model.recentBranches(for: section),
            query: searchText,
            toggledKeys: toggledKeys
        )
        rows = nextRows

        let isPlain = searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if resetSelection {
            if isPlain {
                if let currentIdx = nextRows.firstIndex(where: {
                    if case .branch(let item, _, _, let inRecent) = $0 {
                        return item.isCurrent && !inRecent
                    }
                    return false
                }) {
                    selectedIndex = currentIdx
                } else if let firstBranch = nextRows.firstIndex(where: {
                    if case .branch = $0 { return true }
                    return false
                }) {
                    selectedIndex = firstBranch
                } else {
                    selectedIndex = 0
                }
                isDefaultSelection = true
            } else {
                selectedIndex = nextRows.firstIndex(where: {
                    if case .branch = $0 { return true }
                    return false
                }) ?? 0
                isDefaultSelection = false
            }
        } else if let previousSelectedID,
                  let kept = nextRows.firstIndex(where: { $0.id == previousSelectedID }) {
            selectedIndex = kept
        } else {
            selectedIndex = min(selectedIndex, max(0, nextRows.count - 1))
        }

        onRowCountChanged?(nextRows.count, isLoading)
    }

    func moveSelection(down: Bool) {
        guard !rows.isEmpty else { return }
        if down {
            if selectedIndex + 1 < rows.count {
                selectedIndex += 1
            }
        } else {
            if selectedIndex > 0 {
                selectedIndex -= 1
            }
        }
        isDefaultSelection = false
    }

    func handleSideKey(right: Bool) -> Bool {
        guard searchText.isEmpty, rows.indices.contains(selectedIndex) else { return false }
        let row = rows[selectedIndex]
        switch row {
        case .group(let kind, _, let isOpen):
            if isOpen != right {
                toggle(key: kind.toggleKey)
            } else if right {
                moveSelection(down: true)
            }
            return true
        case .folder(let isRemote, let path, _, _, _, let isOpen):
            if isOpen != right {
                toggle(key: WincBranchToggleKey(isRemote: isRemote, path: path))
            } else if right {
                moveSelection(down: true)
            } else {
                selectParentContainer(from: selectedIndex)
            }
            return true
        case .branch, .tag:
            if !right {
                selectParentContainer(from: selectedIndex)
                return true
            }
            return false
        case .create:
            return false
        }
    }

    private func selectParentContainer(from index: Int) {
        let currentDepth = rows[index].treeDepth
        for candidate in stride(from: index - 1, through: 0, by: -1) {
            switch rows[candidate] {
            case .group:
                selectedIndex = candidate
                isDefaultSelection = false
                return
            case .folder(_, _, _, let depth, _, _):
                if let currentDepth, depth < currentDepth {
                    selectedIndex = candidate
                    isDefaultSelection = false
                    return
                }
            default:
                continue
            }
        }
    }

    func toggle(key: WincBranchToggleKey) {
        if toggledKeys.contains(key) {
            toggledKeys.remove(key)
        } else {
            toggledKeys.insert(key)
        }
        isDefaultSelection = false
        rebuildRows(resetSelection: false)
    }

    func activateSelectedRow() {
        guard rows.indices.contains(selectedIndex) else { return }
        activate(row: rows[selectedIndex])
    }

    func activate(row: WincBranchPickerRow) {
        switch row {
        case .group(let kind, _, _):
            toggle(key: kind.toggleKey)
        case .folder(let isRemote, let path, _, _, _, _):
            toggle(key: WincBranchToggleKey(isRemote: isRemote, path: path))
        case .branch(let item, _, _, _):
            pickBranch(item)
        case .tag(let name):
            let section = section
            let model = model
            onDismiss?()
            DispatchQueue.main.async {
                WincBranchDialogs.confirmCheckoutTag(name, in: section, model: model)
            }
        case .create(let name):
            onDismiss?()
            model.createBranch(name, checkout: true, in: section)
        }
    }

    func pickBranch(_ item: GitPickerBranchItem) {
        let section = section
        let model = model
        let anchor = anchorWindow
        if let occupied = occupiedWorktree(for: item) {
            onDismiss?()
            DispatchQueue.main.async {
                let openTabs = WincWorktreeTabLocator.openTabs(
                    matching: occupied.path,
                    remoteEndpoint: model.remoteEndpoint
                )
                guard WincWorktreeDialogs.confirmOccupiedBranchJump(
                    branchName: item.name,
                    worktree: occupied,
                    openTabTitle: openTabs.first?.tabTitle
                ) else { return }
                let root = section.worktreeRoot ?? section.project.path
                let outcome = WincWorktreeTabLocator.openWorktree(
                    path: occupied.path,
                    repoRoot: root,
                    branchName: occupied.branch,
                    remoteEndpoint: model.remoteEndpoint,
                    action: .newTab,
                    forceNew: false,
                    anchorWindow: anchor
                )
                switch outcome {
                case .copiedRemoteFallback:
                    model.flashToast(String(localized: "Copied remote cd command to clipboard"))
                case .failed(let message):
                    model.flashToast(message, isError: true)
                case .switchedToExisting, .openedNewTab:
                    break
                }
            }
            return
        }
        onDismiss?()
        guard !item.isCurrent else { return }
        let trackedCount = section.trackedChanges.count
        if trackedCount == 0 {
            model.switchToBranch(item, stashFirst: false, in: section)
            return
        }
        DispatchQueue.main.async {
            WincBranchDialogs.confirmDirtySwitch(
                target: item,
                currentBranch: section.branch ?? "HEAD",
                trackedChangeCount: trackedCount,
                in: section,
                model: model
            )
        }
    }

    func runPull() {
        guard canPull else { return }
        let rebase = optionKeyDown || NSEvent.modifierFlags.contains(.option)
        onDismiss?()
        model.pull(section: section, rebase: rebase)
    }

    func runPush() {
        guard canPush else { return }
        onDismiss?()
        model.push(section: section)
    }

    func runFetch() {
        guard canFetch else { return }
        onDismiss?()
        model.fetch(section: section)
    }

    func runNewBranch(from baseRef: String? = nil) {
        let initialName = WincBranchPickerBuilder.sanitizeBranchName(
            searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let section = section
        let model = model
        onDismiss?()
        DispatchQueue.main.async {
            WincBranchDialogs.promptNewBranch(
                initialName: initialName,
                baseRef: baseRef,
                in: section,
                model: model
            )
        }
    }

    func runNewWorktree(from baseRef: String? = nil) {
        let section = section
        let model = model
        let anchor = anchorWindow
        onDismiss?()
        DispatchQueue.main.async {
            WincBranchDialogs.promptNewWorktree(
                baseRef: baseRef,
                in: section,
                model: model,
                anchorWindow: anchor
            )
        }
    }
}

// MARK: - Borderless Floating Panel Controller (Winc Card Presentation)

private final class WincBranchPickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class WincBranchPickerPanelController: ObservableObject {
    static let shared = WincBranchPickerPanelController()

    @Published private(set) var activeSectionID: String?

    private var panel: WincBranchPickerPanel?
    private weak var parentWindow: NSWindow?
    private var session: WincBranchPickerSession?
    private var anchorRectInScreen: NSRect = .zero
    private var triggerRectInScreen: NSRect = .zero
    private var panelWidth: CGFloat = 280
    private var flippedUpward = false
    private var isTrackingContextMenu = false

    private var keyMonitor: Any?
    private var flagsMonitor: Any?
    private var mouseMonitor: Any?
    private var windowObservers: [NSObjectProtocol] = []

    private let shadowHorizontalInset: CGFloat = 16
    private let shadowTopInset: CGFloat = 4
    private let shadowBottomInset: CGFloat = 18
    private let triggerGap: CGFloat = 4

    func toggle(
        for section: ProjectChangesScan,
        model: ChangesSidebarModel,
        rowAnchorView: NSView?,
        triggerAnchorView: NSView? = nil,
        parentWindow: NSWindow?
    ) {
        if activeSectionID == section.id, panel?.isVisible == true {
            dismiss()
            return
        }
        present(
            for: section,
            model: model,
            rowAnchorView: rowAnchorView,
            triggerAnchorView: triggerAnchorView,
            parentWindow: parentWindow
        )
    }

    func present(
        for section: ProjectChangesScan,
        model: ChangesSidebarModel,
        rowAnchorView: NSView?,
        triggerAnchorView: NSView? = nil,
        parentWindow fallbackWindow: NSWindow?
    ) {
        dismiss()

        guard let hostWindow = rowAnchorView?.window ?? triggerAnchorView?.window ?? fallbackWindow ?? NSApp.keyWindow else {
            return
        }
        self.parentWindow = hostWindow

        let anchorRect: NSRect
        if let anchorView = rowAnchorView ?? triggerAnchorView, let win = anchorView.window {
            let inWindow = anchorView.convert(anchorView.bounds, to: nil)
            anchorRect = win.convertToScreen(inWindow)
        } else {
            let f = hostWindow.frame
            anchorRect = NSRect(x: f.maxX - 290, y: f.maxY - 96, width: 274, height: 28)
        }
        anchorRectInScreen = anchorRect
        if let triggerView = triggerAnchorView, let win = triggerView.window {
            let inWindow = triggerView.convert(triggerView.bounds, to: nil)
            triggerRectInScreen = win.convertToScreen(inWindow)
        } else {
            triggerRectInScreen = anchorRect
        }
        panelWidth = min(max(anchorRect.width, 268), 380)

        let session = WincBranchPickerSession(section: section, model: model)
        session.anchorWindow = hostWindow
        self.session = session
        session.onDismiss = { [weak self] in
            self?.dismiss()
        }
        session.onRowCountChanged = { [weak self] count, isLoading in
            self?.resizePanel(rowCount: count, isLoading: isLoading)
        }
        session.onOpenContextMenu = { [weak self] row, view, point in
            self?.showContextMenu(for: row, in: view, at: point)
        }

        let contentView = WincBranchPickerCardView(
            session: session,
            cardWidth: panelWidth,
            shadowHorizontalInset: shadowHorizontalInset,
            shadowTopInset: shadowTopInset,
            shadowBottomInset: shadowBottomInset
        )
        let hostingView = NSHostingView(rootView: contentView)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor

        let initialHeight = computeCardHeight(rowCount: 4, isLoading: true)
        let frame = computePanelFrame(cardWidth: panelWidth, cardHeight: initialHeight)

        let panel = WincBranchPickerPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.appearance = hostWindow.effectiveAppearance
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .ignoresCycle, .moveToActiveSpace]
        panel.animationBehavior = .none
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.contentView = hostingView

        hostWindow.addChildWindow(panel, ordered: .above)
        panel.setFrame(frame, display: true)
        panel.makeKeyAndOrderFront(nil)

        self.panel = panel
        self.activeSectionID = section.id

        installMonitors(for: hostWindow)
        session.load()
    }

    func dismiss() {
        removeMonitors()
        isTrackingContextMenu = false
        if let panel {
            parentWindow?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.contentView = nil
        }
        if let parentWindow, parentWindow.isVisible {
            parentWindow.makeKey()
        }
        panel = nil
        session = nil
        parentWindow = nil
        activeSectionID = nil
    }

    private func computeCardHeight(rowCount: Int, isLoading: Bool) -> CGFloat {
        // Search box (6 + 28 + 4) + 5 action rows (5 * 26) + divider (9) + bottom padding (6) = 183
        let fixedChrome: CGFloat = 183
        let listHeight: CGFloat
        if isLoading {
            listHeight = 52
        } else {
            let visibleRows = min(max(rowCount, 1), WincBranchPickerBuilder.maxVisibleRows)
            // Account for potential 1pt group dividers + 5pt group gaps.
            let extraGroupSpace: CGFloat = min(CGFloat(max(0, visibleRows / 3)) * 6, 18)
            listHeight = CGFloat(visibleRows) * 26 + extraGroupSpace
        }
        let maxAvailable = maxCardHeightAvailable()
        return min(fixedChrome + listHeight, maxAvailable)
    }

    private func maxCardHeightAvailable() -> CGFloat {
        let screen = NSScreen.screens.first {
            $0.frame.contains(NSPoint(x: anchorRectInScreen.midX, y: anchorRectInScreen.midY))
        } ?? NSScreen.main
        let visible = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)).insetBy(dx: 8, dy: 8)
        let spaceBelow = anchorRectInScreen.minY - triggerGap - visible.minY
        let spaceAbove = visible.maxY - (anchorRectInScreen.maxY + triggerGap)
        return max(220, min(580, max(spaceBelow, spaceAbove)))
    }

    private func computePanelFrame(cardWidth: CGFloat, cardHeight: CGFloat) -> NSRect {
        let screen = NSScreen.screens.first {
            $0.frame.contains(NSPoint(x: anchorRectInScreen.midX, y: anchorRectInScreen.midY))
        } ?? NSScreen.main
        let visible = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)).insetBy(dx: 8, dy: 8)

        let cardX = min(max(anchorRectInScreen.minX, visible.minX), visible.maxX - cardWidth)
        let spaceBelow = anchorRectInScreen.minY - triggerGap - visible.minY
        let spaceAbove = visible.maxY - (anchorRectInScreen.maxY + triggerGap)

        let cardY: CGFloat
        if spaceBelow >= cardHeight || spaceBelow >= spaceAbove {
            flippedUpward = false
            cardY = max(visible.minY, anchorRectInScreen.minY - triggerGap - cardHeight)
        } else {
            flippedUpward = true
            cardY = min(visible.maxY - cardHeight, anchorRectInScreen.maxY + triggerGap)
        }

        return NSRect(
            x: cardX - shadowHorizontalInset,
            y: cardY - shadowBottomInset,
            width: cardWidth + shadowHorizontalInset * 2,
            height: cardHeight + shadowTopInset + shadowBottomInset
        )
    }

    private func resizePanel(rowCount: Int, isLoading: Bool) {
        guard let panel else { return }
        let newCardHeight = computeCardHeight(rowCount: rowCount, isLoading: isLoading)
        let newFrame = computePanelFrame(cardWidth: panelWidth, cardHeight: newCardHeight)
        if abs(panel.frame.height - newFrame.height) > 0.5 || abs(panel.frame.origin.y - newFrame.origin.y) > 0.5 {
            panel.setFrame(newFrame, display: true, animate: false)
        }
    }

    private func installMonitors(for hostWindow: NSWindow) {
        removeMonitors()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let panel = self.panel, panel.isKeyWindow, !self.isTrackingContextMenu else {
                return event
            }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            switch event.keyCode {
            case 53: // Escape
                if modifiers.isEmpty {
                    self.dismiss()
                    return nil
                }
            case 125: // Down Arrow
                self.session?.moveSelection(down: true)
                return nil
            case 126: // Up Arrow
                self.session?.moveSelection(down: false)
                return nil
            case 123: // Left Arrow
                if self.session?.handleSideKey(right: false) == true {
                    return nil
                }
            case 124: // Right Arrow
                if self.session?.handleSideKey(right: true) == true {
                    return nil
                }
            case 36, 76: // Return / Keypad Enter
                if modifiers.isEmpty {
                    self.session?.activateSelectedRow()
                    return nil
                }
            default:
                break
            }
            return event
        }

        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible else { return event }
            self.session?.optionKeyDown = event.modifierFlags.contains(.option)
            return event
        }

        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible, !self.isTrackingContextMenu else {
                return event
            }
            if event.window === panel {
                // Click inside transparent shadow gutter outside the visible card dismisses too.
                let cardRect = NSRect(
                    x: self.shadowHorizontalInset,
                    y: self.shadowBottomInset,
                    width: self.panelWidth,
                    height: panel.frame.height - self.shadowTopInset - self.shadowBottomInset
                )
                if !cardRect.contains(event.locationInWindow) {
                    self.dismiss()
                }
                return event
            }
            // Clicking outside the panel dismisses it. If the click hit the same branch
            // trigger button, let the button's toggle handler avoid immediately re-opening.
            let clickInScreen = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
            let hitTrigger = self.triggerRectInScreen.contains(clickInScreen)
            self.dismiss()
            return hitTrigger ? nil : event
        }

        let center = NotificationCenter.default
        windowObservers = [
            center.addObserver(forName: NSWindow.willCloseNotification, object: hostWindow, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.dismiss() }
            },
            center.addObserver(forName: NSWindow.didMoveNotification, object: hostWindow, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.dismiss() }
            },
            center.addObserver(forName: NSWindow.didResizeNotification, object: hostWindow, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.dismiss() }
            },
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.dismiss() }
            },
        ]
    }

    private func removeMonitors() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let flagsMonitor {
            NSEvent.removeMonitor(flagsMonitor)
            self.flagsMonitor = nil
        }
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
    }

    // MARK: Row Context Menu (`⋯` Button & Right-Click)

    private func showContextMenu(for row: WincBranchPickerRow, in view: NSView, at point: NSPoint) {
        guard let session else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false

        func addItem(title: String, enabled: Bool = true, action: @escaping @MainActor () -> Void) {
            let item = WincClosureMenuItem(title: title, actionBlock: action)
            item.isEnabled = enabled
            menu.addItem(item)
        }

        switch row {
        case .branch(let item, _, _, _):
            if let occupied = session.occupiedWorktree(for: item) {
                let isOpen = !WincWorktreeTabLocator.openTabs(
                    matching: occupied.path,
                    remoteEndpoint: session.model.remoteEndpoint
                ).isEmpty
                addItem(
                    title: isOpen
                        ? String(localized: "Switch to Worktree Tab")
                        : String(format: String(localized: "Open Worktree \"%@\""), occupied.name)
                ) {
                    session.pickBranch(item)
                }
            } else {
                addItem(title: String(localized: "Checkout"), enabled: !item.isCurrent) {
                    session.pickBranch(item)
                }
            }
            addItem(title: String(localized: "Checkout in New Worktree...")) {
                session.runNewWorktree(from: item.name)
            }
            addItem(title: String(localized: "New Branch from Here...")) {
                session.runNewBranch(from: item.name)
            }
            menu.addItem(.separator())
            addItem(title: String(localized: "Merge into Current Branch"), enabled: !item.isCurrent) { [weak self] in
                self?.dismiss()
                session.model.mergeBranch(item.name, in: session.section)
            }
            addItem(title: String(localized: "Rebase Current onto This"), enabled: !item.isCurrent) { [weak self] in
                self?.dismiss()
                session.model.rebaseOntoBranch(item.name, in: session.section)
            }
            menu.addItem(.separator())
            if !item.isRemote {
                addItem(title: String(localized: "Rename...")) { [weak self] in
                    let section = session.section
                    let model = session.model
                    self?.dismiss()
                    DispatchQueue.main.async {
                        WincBranchDialogs.promptRenameBranch(item.name, in: section, model: model)
                    }
                }
            }
            addItem(title: String(localized: "Copy Branch Name")) { [weak self] in
                self?.dismiss()
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(item.name, forType: .string)
                session.model.flashToast(String(localized: "Copied branch name"))
            }
            if !item.isRemote {
                addItem(title: String(localized: "Delete..."), enabled: !item.isCurrent) { [weak self] in
                    let section = session.section
                    let model = session.model
                    self?.dismiss()
                    DispatchQueue.main.async {
                        WincBranchDialogs.confirmDeleteBranch(item.name, in: section, model: model)
                    }
                }
            }

        case .tag(let name):
            addItem(title: String(localized: "Checkout Tag")) { [weak self] in
                let section = session.section
                let model = session.model
                self?.dismiss()
                DispatchQueue.main.async {
                    WincBranchDialogs.confirmCheckoutTag(name, in: section, model: model)
                }
            }
            addItem(title: String(localized: "New Branch from Here...")) {
                session.runNewBranch(from: name)
            }
            menu.addItem(.separator())
            addItem(title: String(localized: "Copy Tag Name")) { [weak self] in
                self?.dismiss()
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(name, forType: .string)
                session.model.flashToast(String(localized: "Copied tag name"))
            }

        default:
            return
        }

        isTrackingContextMenu = true
        menu.popUp(positioning: nil, at: point, in: view)
        isTrackingContextMenu = false
    }
}

private final class WincClosureMenuItem: NSMenuItem {
    private let actionBlock: @MainActor () -> Void

    init(title: String, actionBlock: @escaping @MainActor () -> Void) {
        self.actionBlock = actionBlock
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func invoke() {
        Task { @MainActor in
            actionBlock()
        }
    }
}

// MARK: - SwiftUI Card View (Matches Winc `view/git/picker.rs`)

private struct WincBranchPickerCardView: View {
    @ObservedObject var session: WincBranchPickerSession
    let cardWidth: CGFloat
    let shadowHorizontalInset: CGFloat
    let shadowTopInset: CGFloat
    let shadowBottomInset: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isSearchFocused: Bool
    @State private var hoveredAction: QuickAction?

    private enum QuickAction: Hashable {
        case pull, push, fetch, newBranch, newWorktree
    }

    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared

    private var palette: WincGitPalette {
        WincGitPalette.forScheme(colorScheme)
    }

    private var cardBorderColor: Color {
        palette.isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.12)
    }

    private var searchFieldBg: Color {
        palette.isDark
            ? Color(red: 0x1B / 255.0, green: 0x1E / 255.0, blue: 0x24 / 255.0)
            : Color.white
    }

    private var defaultRowBg: Color {
        palette.isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.06)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            searchBar
            quickActionsSection
            cardDivider
            branchListSection
        }
        .padding(.bottom, 6)
        .frame(width: cardWidth)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.popupBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(cardBorderColor, lineWidth: 1)
        )
        .shadow(
            color: Color.black.opacity(palette.isDark ? 0.48 : 0.18),
            radius: 12,
            x: 0,
            y: 5
        )
        .padding(.leading, shadowHorizontalInset)
        .padding(.trailing, shadowHorizontalInset)
        .padding(.top, shadowTopInset)
        .padding(.bottom, shadowBottomInset)
        .autoFocusOnAppear($isSearchFocused)
    }

    // MARK: Search Bar

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(palette.textDim)
                .frame(width: 16, alignment: .center)

            TextField(
                String(localized: "Search or create a branch"),
                text: $session.searchText
            )
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .foregroundStyle(palette.text)
            .focused($isSearchFocused)
            .onSubmit {
                session.activateSelectedRow()
            }

            if !session.searchText.isEmpty {
                Button {
                    session.searchText = ""
                    isSearchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textDim)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(searchFieldBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(
                    isSearchFocused ? palette.accent : palette.border,
                    lineWidth: isSearchFocused ? 1.25 : 1
                )
        )
        .padding(.horizontal, 6)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    // MARK: Quick Actions (Pull / Push / Fetch / New Branch / New Worktree)

    private var quickActionsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            actionRow(
                id: .pull,
                title: session.optionKeyDown
                    ? String(localized: "Pull (Rebase)")
                    : String(localized: "Pull"),
                enabled: session.canPull,
                badge: session.section.behind > 0 ? "↓\(session.section.behind)" : nil,
                helpText: pullTooltip,
                icon: {
                    Image(systemName: "arrow.down.left")
                        .font(.system(size: 11, weight: .medium))
                },
                action: { session.runPull() }
            )

            actionRow(
                id: .push,
                title: String(localized: "Push"),
                enabled: session.canPush,
                badge: session.section.ahead > 0 ? "↑\(session.section.ahead)" : nil,
                helpText: pushTooltip,
                icon: {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 11, weight: .medium))
                },
                action: { session.runPush() }
            )

            actionRow(
                id: .fetch,
                title: String(localized: "Fetch"),
                enabled: session.canFetch,
                badge: nil,
                helpText: fetchTooltip,
                icon: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11, weight: .medium))
                },
                action: { session.runFetch() }
            )

            actionRow(
                id: .newBranch,
                title: String(localized: "New Branch"),
                enabled: true,
                badge: nil,
                helpText: String(localized: "Create a new branch"),
                icon: {
                    Image(systemName: "plus")
                        .font(.system(size: 11.5, weight: .medium))
                },
                action: { session.runNewBranch() }
            )

            actionRow(
                id: .newWorktree,
                title: String(localized: "New Worktree"),
                enabled: true,
                badge: nil,
                helpText: String(localized: "Create a new Git worktree"),
                icon: {
                    WincWorktreeIcon()
                },
                action: { session.runNewWorktree() }
            )
        }
    }

    private var pullTooltip: String {
        if !session.hasRemote { return String(localized: "No remote configured") }
        if !session.section.hasUpstream { return String(localized: "Current branch has no upstream") }
        return session.optionKeyDown
            ? String(localized: "Pull and rebase onto upstream")
            : String(localized: "Pull from upstream (hold Option to rebase)")
    }

    private var pushTooltip: String {
        if !session.hasRemote { return String(localized: "No remote configured") }
        if !session.isOnBranch { return String(localized: "Detached HEAD cannot be pushed") }
        return session.section.hasUpstream
            ? String(localized: "Push commits to upstream")
            : String(localized: "Publish branch to remote")
    }

    private var fetchTooltip: String {
        session.hasRemote
            ? String(localized: "Fetch remote updates")
            : String(localized: "No remote configured")
    }

    private func actionRow<Icon: View>(
        id: QuickAction,
        title: String,
        enabled: Bool,
        badge: String?,
        helpText: String,
        @ViewBuilder icon: () -> Icon,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = enabled && hoveredAction == id
        let iconColor: Color = !enabled ? palette.textDim : (isHovered ? palette.text : palette.textMuted)
        let textColor: Color = enabled ? palette.text : palette.textDim

        return Button(action: action) {
            HStack(spacing: 6) {
                icon()
                    .foregroundStyle(iconColor)
                    .frame(width: 16, alignment: .center)

                Text(title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(textColor)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if let badge {
                    Text(badge)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.accent)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered ? palette.hoverBg : Color.clear)
            )
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hovering in
            if hovering {
                hoveredAction = id
            } else if hoveredAction == id {
                hoveredAction = nil
            }
        }
        .help(helpText)
    }

    private var cardDivider: some View {
        Rectangle()
            .fill(palette.border)
            .frame(height: 1)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
    }

    // MARK: Branch List Section

    private var branchListSection: some View {
        Group {
            if session.isLoading {
                HStack {
                    Spacer()
                    ProgressView()
                        .controlSize(.small)
                    Spacer()
                }
                .frame(height: 44)
            } else if session.rows.isEmpty {
                HStack(spacing: 0) {
                    Text(String(localized: "No matching branches"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.textDim)
                    Spacer()
                }
                .padding(.leading, 32)
                .padding(.trailing, 14)
                .frame(height: 26)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(session.rows.enumerated()), id: \.element.id) { index, row in
                                VStack(alignment: .leading, spacing: 0) {
                                    if row.isGroupHeader && index > 0 {
                                        Rectangle()
                                            .fill(palette.border)
                                            .frame(height: 1)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 3)
                                    }

                                    let occupiedWtName: String? = {
                                        if case .branch(let item, _, _, _) = row {
                                            return session.occupiedWorktree(for: item)?.name
                                        }
                                        return nil
                                    }()
                                    WincBranchPickerRowView(
                                        row: row,
                                        query: session.searchText,
                                        occupiedWorktreeName: occupiedWtName,
                                        isSelected: index == session.selectedIndex && !session.isDefaultSelection,
                                        isDefaultSelected: index == session.selectedIndex && session.isDefaultSelection,
                                        isHovered: session.hoveredRowID == row.id,
                                        palette: palette,
                                        defaultRowBg: defaultRowBg,
                                        onTap: {
                                            session.selectedIndex = index
                                            session.activate(row: row)
                                        },
                                        onHoverChanged: { hovering in
                                            if hovering {
                                                session.hoveredRowID = row.id
                                            } else if session.hoveredRowID == row.id {
                                                session.hoveredRowID = nil
                                            }
                                        },
                                        onOpenMenu: { nsView, point in
                                            session.selectedIndex = index
                                            session.isDefaultSelection = false
                                            session.onOpenContextMenu?(row, nsView, point)
                                        }
                                    )
                                }
                                .id(row.id)
                            }
                        }
                    }
                    .onChange(of: session.selectedIndex) { _, newIndex in
                        guard session.rows.indices.contains(newIndex) else { return }
                        proxy.scrollTo(session.rows[newIndex].id, anchor: nil)
                    }
                }
            }
        }
    }
}

// MARK: - Individual Picker Row

private struct WincBranchPickerRowView: View {
    let row: WincBranchPickerRow
    let query: String
    var occupiedWorktreeName: String? = nil
    let isSelected: Bool
    let isDefaultSelected: Bool
    let isHovered: Bool
    let palette: WincGitPalette
    let defaultRowBg: Color
    let onTap: () -> Void
    let onHoverChanged: (Bool) -> Void
    let onOpenMenu: (NSView, NSPoint) -> Void

    @State private var rowNSView: NSView?
    @State private var moreButtonHovered = false

    private var rowFill: Color {
        if isSelected { return palette.accentFill }
        if isDefaultSelected { return defaultRowBg }
        if isHovered { return palette.hoverBg }
        return .clear
    }

    private var primaryInk: Color {
        isSelected ? Color.white : palette.text
    }

    private var dimInk: Color {
        isSelected ? Color.white.opacity(0.85) : palette.textDim
    }

    private var showMoreButton: Bool {
        switch row {
        case .branch, .tag:
            return isHovered || isSelected
        default:
            return false
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            rowContent
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(rowFill)
        )
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        .background(WincRowContextHost(onNSView: { rowNSView = $0 }, onRightClick: { view, point in
            switch row {
            case .branch, .tag:
                onOpenMenu(view, point)
            default:
                break
            }
        }))
        .onTapGesture {
            onTap()
        }
        .onHover(perform: onHoverChanged)
    }

    @ViewBuilder
    private var rowContent: some View {
        switch row {
        case .group(let kind, let count, let isOpen):
            HStack(spacing: 6) {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(dimInk)
                    .frame(width: 16, alignment: .center)

                Text(kind.localizedTitle)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white : palette.textDim)
                    .lineLimit(1)

                Spacer(minLength: 6)

                Text("\(count)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white : palette.textMuted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(
                        Capsule(style: .continuous)
                            .fill(isSelected ? Color.white.opacity(0.22) : palette.hoverBg)
                    )
            }

        case .folder(_, _, let label, let depth, _, let isOpen):
            // Indented inside group (inner = 1): chevron aligns at `depth`, folder icon at `depth + 1`.
            HStack(spacing: 0) {
                Color.clear
                    .frame(width: CGFloat(depth) * 16)

                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(dimInk)
                    .frame(width: 16, alignment: .center)

                Image(systemName: "folder")
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(dimInk)
                    .frame(width: 16, alignment: .center)

                Spacer().frame(width: 6)

                highlightedLabel(label)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)
            }

        case .branch(let item, let depth, let label, _):
            let indent = CGFloat(depth + 1) * 16
            HStack(spacing: 0) {
                Color.clear
                    .frame(width: indent)

                branchGlyph(for: item)
                    .frame(width: 16, alignment: .center)

                Spacer().frame(width: 6)

                highlightedLabel(label)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 8)

                branchTrailingAccessory(for: item)
            }

        case .tag(let name):
            HStack(spacing: 0) {
                Color.clear.frame(width: 16)

                Image(systemName: "tag")
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(dimInk)
                    .frame(width: 16, alignment: .center)

                Spacer().frame(width: 6)

                highlightedLabel(name)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 6)

                if showMoreButton {
                    moreButton
                }
            }

        case .create(let name):
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.white : palette.accent)
                    .frame(width: 16, alignment: .center)

                Text(String(format: String(localized: "Create branch \"%@\""), name))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white : palette.text)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)
            }
        }
    }

    @ViewBuilder
    private func branchGlyph(for item: GitPickerBranchItem) -> some View {
        if item.isCurrent {
            Image(systemName: "checkmark")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(primaryInk)
        } else if item.isRemote {
            Image(systemName: "cloud")
                .font(.system(size: 10.5, weight: .regular))
                .foregroundStyle(dimInk)
        } else {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 10.5, weight: .regular))
                .foregroundStyle(dimInk)
        }
    }

    @ViewBuilder
    private func branchTrailingAccessory(for item: GitPickerBranchItem) -> some View {
        let trackText = trackBadge(for: item)

        HStack(spacing: 6) {
            if let occupiedWorktreeName, !occupiedWorktreeName.isEmpty {
                WincWorktreeIcon()
                    .foregroundStyle(isSelected ? Color.white : palette.accent)
                    .help(String(
                        format: String(localized: "Checked out in worktree \"%@\""),
                        occupiedWorktreeName
                    ))
            }

            if !trackText.isEmpty {
                Text(trackText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white : palette.accent)
                    .fixedSize()
            }

            if showMoreButton {
                moreButton
            } else if let meta = metadataText(for: item), !meta.isEmpty {
                Text(meta)
                    .font(.system(size: 11.5))
                    .foregroundStyle(dimInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(-1)
            }
        }
    }

    private var moreButton: some View {
        Button {
            guard let view = rowNSView else { return }
            onOpenMenu(view, NSPoint(x: view.bounds.maxX - 16, y: view.bounds.minY))
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(primaryInk)
                .frame(width: 22, height: 18)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(moreButtonHovered
                              ? (isSelected ? Color.white.opacity(0.22) : palette.hoverBg)
                              : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { moreButtonHovered = $0 }
        .help(String(localized: "Branch Actions"))
    }

    private func trackBadge(for item: GitPickerBranchItem) -> String {
        switch (item.behind, item.ahead) {
        case (0, 0): return ""
        case (0, let a): return "↑\(a)"
        case (let b, 0): return "↓\(b)"
        case (let b, let a): return "↓\(b) ↑\(a)"
        }
    }

    private func metadataText(for item: GitPickerBranchItem) -> String? {
        if item.isCurrent {
            return item.upstream ?? String(localized: "Current")
        }
        if !item.isRemote && item.commitTimestamp > 0 {
            return WincBranchPickerBuilder.compactRelativeTime(from: item.commitTimestamp)
        }
        return nil
    }

    private func highlightedLabel(_ text: String) -> Text {
        let matched = isSelected
            ? Set<Int>()
            : WincBranchPickerBuilder.matchedCharacterIndices(query: query, in: text)
        guard !matched.isEmpty else {
            return Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(primaryInk)
        }
        var attributed = AttributedString(text)
        attributed.font = .system(size: 12.5)
        attributed.foregroundColor = primaryInk
        for (offset, charIndex) in text.indices.enumerated() where matched.contains(offset) {
            if let attrStart = AttributedString.Index(charIndex, within: attributed),
               let nextIndex = text.index(charIndex, offsetBy: 1, limitedBy: text.endIndex),
               let attrEnd = AttributedString.Index(nextIndex, within: attributed) {
                attributed[attrStart..<attrEnd].foregroundColor = palette.accent
                attributed[attrStart..<attrEnd].font = .system(size: 12.5, weight: .semibold)
            }
        }
        return Text(attributed)
    }
}

/// Captures right-clicks and provides an `NSView` anchor for popping native `NSMenu`s inside the panel.
private struct WincRowContextHost: NSViewRepresentable {
    let onNSView: (NSView) -> Void
    let onRightClick: (NSView, NSPoint) -> Void

    func makeNSView(context: Context) -> RightClickHostView {
        let view = RightClickHostView()
        view.onRightClick = onRightClick
        DispatchQueue.main.async { onNSView(view) }
        return view
    }

    func updateNSView(_ nsView: RightClickHostView, context: Context) {
        nsView.onRightClick = onRightClick
        DispatchQueue.main.async { onNSView(nsView) }
    }

    final class RightClickHostView: NSView {
        var onRightClick: ((NSView, NSPoint) -> Void)?

        override func rightMouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            onRightClick?(self, point)
        }
    }
}

// MARK: - Native Dialog Helpers (New Branch / New Worktree / Dirty Switch / Rename / Delete)

@MainActor
enum WincBranchDialogs {
    static func confirmDirtySwitch(
        target: GitPickerBranchItem,
        currentBranch: String,
        trackedChangeCount: Int,
        in section: ProjectChangesScan,
        model: ChangesSidebarModel
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(format: String(localized: "Switch to \"%@\"?"), target.localName)
        alert.informativeText = String(
            format: String(localized: "%@ has %lld uncommitted changes. Carry them to the new branch or stash them first?"),
            currentBranch,
            trackedChangeCount
        )
        alert.addButton(withTitle: String(localized: "Carry Changes"))
        alert.addButton(withTitle: String(localized: "Stash & Switch"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            model.switchToBranch(target, stashFirst: false, in: section)
        case .alertSecondButtonReturn:
            model.switchToBranch(target, stashFirst: true, in: section)
        default:
            break
        }
    }

    static func promptNewBranch(
        initialName: String = "",
        baseRef: String? = nil,
        in section: ProjectChangesScan,
        model: ChangesSidebarModel
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "New Branch")
        if let baseRef, !baseRef.isEmpty {
            alert.informativeText = String(format: String(localized: "Create a new branch starting from %@."), baseRef)
        } else {
            alert.informativeText = String(localized: "Enter a name for the new branch.")
        }

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 56))
        let nameField = NSTextField(frame: NSRect(x: 0, y: 30, width: 300, height: 24))
        nameField.placeholderString = String(localized: "feature/my-branch")
        nameField.stringValue = initialName
        container.addSubview(nameField)

        let checkoutCheckbox = NSButton(
            checkboxWithTitle: String(localized: "Switch to new branch"),
            target: nil,
            action: nil
        )
        checkoutCheckbox.frame = NSRect(x: 0, y: 4, width: 300, height: 20)
        checkoutCheckbox.state = .on
        container.addSubview(checkoutCheckbox)

        alert.accessoryView = container
        alert.addButton(withTitle: String(localized: "Create Branch"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = nameField

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = WincBranchPickerBuilder.sanitizeBranchName(
            nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard !name.isEmpty else { return }
        model.createBranch(
            name,
            from: baseRef,
            checkout: checkoutCheckbox.state == .on,
            in: section
        )
    }

    static func promptNewWorktree(
        baseRef: String? = nil,
        in section: ProjectChangesScan,
        model: ChangesSidebarModel,
        anchorWindow: NSWindow? = nil
    ) {
        let repoRoot = section.worktreeRoot ?? section.project.path
        let initialBranch: String
        if let baseRef, !baseRef.isEmpty {
            initialBranch = baseRef.split(separator: "/").last.map(String.init) ?? baseRef
        } else {
            initialBranch = ""
        }

        let isRemote = model.remoteEndpoint != nil
        let workspaceRoot = model.primaryScan?.project.path
        let hasSubProjectsConfig = model.isMultiProject && section.project.isPrimary
        guard let request = WincWorktreeDialogs.promptNewWorktree(
            repoRoot: repoRoot,
            repoName: section.project.name,
            baseRef: baseRef ?? section.branch,
            initialBranch: initialBranch,
            workspaceRoot: workspaceRoot,
            isPrimaryProject: section.project.isPrimary,
            hasSubProjectsConfig: hasSubProjectsConfig,
            isRemote: isRemote,
            confirmTitle: String(localized: "Create Worktree")
        ) else { return }

        let remote = model.remoteEndpoint
        let onCreated: (@MainActor (String) -> Void)?
        if request.openAfterCreate {
            onCreated = { [weak model] createdPath in
                let outcome = WincWorktreeTabLocator.openWorktree(
                    path: createdPath,
                    repoRoot: repoRoot,
                    branchName: request.branchName,
                    remoteEndpoint: remote,
                    action: .newTab,
                    forceNew: true,
                    launchOption: request.launchOption,
                    runSetupScript: request.runSetupScript,
                    anchorWindow: anchorWindow
                )
                switch outcome {
                case .copiedRemoteFallback:
                    model?.flashToast(String(localized: "Copied remote cd command to clipboard"))
                case .failed(let message):
                    model?.flashToast(message, isError: true)
                case .switchedToExisting, .openedNewTab:
                    break
                }
            }
        } else {
            onCreated = nil
        }
        model.createWorktree(
            branchName: request.branchName,
            from: baseRef,
            directoryPath: request.directoryPath,
            in: section,
            onCreated: onCreated
        )
    }

    static func promptRenameBranch(
        _ oldName: String,
        in section: ProjectChangesScan,
        model: ChangesSidebarModel
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(format: String(localized: "Rename \"%@\""), oldName)
        alert.informativeText = String(localized: "Enter a new name for this local branch.")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = oldName
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Rename"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newName = WincBranchPickerBuilder.sanitizeBranchName(
            field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard !newName.isEmpty, newName != oldName else { return }
        model.renameBranch(oldName, to: newName, in: section)
    }

    static func confirmDeleteBranch(
        _ branchName: String,
        in section: ProjectChangesScan,
        model: ChangesSidebarModel
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(format: String(localized: "Delete branch \"%@\"?"), branchName)
        alert.informativeText = String(localized: "This local branch will be deleted.")
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        model.deleteBranch(branchName, force: false, in: section)
    }

    static func confirmCheckoutTag(
        _ tagName: String,
        in section: ProjectChangesScan,
        model: ChangesSidebarModel
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(format: String(localized: "Checkout tag \"%@\"?"), tagName)
        alert.informativeText = String(localized: "Checking out a tag will put HEAD in a detached state.")
        alert.addButton(withTitle: String(localized: "Checkout"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        model.checkoutTag(tagName, in: section)
    }
}
