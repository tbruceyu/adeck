import Foundation
import Testing
@testable import Adeck

@Suite
struct WincBranchPickerTests {
    private func branch(
        _ name: String,
        isRemote: Bool = false,
        isCurrent: Bool = false,
        upstream: String? = nil,
        ahead: Int = 0,
        behind: Int = 0,
        timestamp: TimeInterval = 1_700_000_000
    ) -> GitPickerBranchItem {
        GitPickerBranchItem(
            name: name,
            isRemote: isRemote,
            isCurrent: isCurrent,
            upstream: upstream,
            ahead: ahead,
            behind: behind,
            commitTimestamp: timestamp
        )
    }

    @Test
    func defaultGroupingAndCollapsedFoldersMatchWinc() {
        let snapshot = GitBranchPickerSnapshot(
            locals: [
                branch("main", isCurrent: true, upstream: "origin/main", timestamp: 200),
                branch("feature/login", timestamp: 150),
                branch("chore/cleanup", timestamp: 100),
            ],
            remotes: [
                branch("origin/main", isRemote: true),
                branch("origin/p/hanyuyang.yuyang/a", isRemote: true),
                branch("origin/refactor-gdpa-g123", isRemote: true),
            ],
            tags: ["v1.0.0"],
            hasRemote: true
        )

        let rows = WincBranchPickerBuilder.buildRows(
            snapshot: snapshot,
            recentBranches: [],
            query: "",
            toggledKeys: []
        )

        // Local is open by default with current branch first and collapsed feature/chore folders;
        // Remote and Tags are collapsed by default.
        #expect(rows.count == 6)
        #expect(rows[0] == .group(kind: .local, count: 3, isOpen: true))
        if case .branch(let item, let depth, let label, let inRecent) = rows[1] {
            #expect(item.name == "main")
            #expect(item.isCurrent)
            #expect(depth == 0)
            #expect(label == "main")
            #expect(!inRecent)
        } else {
            Issue.record("Expected main branch at index 1")
        }
        #expect(rows[2] == .folder(isRemote: false, path: "feature", label: "feature", depth: 0, count: 1, isOpen: false))
        #expect(rows[3] == .folder(isRemote: false, path: "chore", label: "chore", depth: 0, count: 1, isOpen: false))
        #expect(rows[4] == .group(kind: .remote, count: 3, isOpen: false))
        #expect(rows[5] == .group(kind: .tags, count: 1, isOpen: false))
    }

    @Test
    func remoteStripsSingleRemoteAndCollapsesSingleChildFolderChains() {
        let snapshot = GitBranchPickerSnapshot(
            locals: [branch("main", isCurrent: true)],
            remotes: [
                branch("origin/main", isRemote: true),
                branch("origin/p/hanyuyang.yuyang/fix", isRemote: true),
                branch("origin/refactor-gdpa-g123", isRemote: true),
            ],
            tags: [],
            hasRemote: true
        )

        let rows = WincBranchPickerBuilder.buildRows(
            snapshot: snapshot,
            recentBranches: [],
            query: "",
            toggledKeys: [.remoteGroup]
        )

        #expect(rows.contains(.group(kind: .remote, count: 3, isOpen: true)))
        #expect(rows.contains(.folder(
            isRemote: true,
            path: "p/hanyuyang.yuyang",
            label: "p/hanyuyang.yuyang",
            depth: 0,
            count: 1,
            isOpen: false
        )))
        let remoteLabels = rows.compactMap { row -> String? in
            if case .branch(let item, _, let label, _) = row, item.isRemote {
                return label
            }
            return nil
        }
        #expect(remoteLabels == ["main", "refactor-gdpa-g123"])
    }

    @Test
    func folderContainingCurrentBranchStartsExpanded() {
        let snapshot = GitBranchPickerSnapshot(
            locals: [
                branch("feature/auth/oauth", isCurrent: true, timestamp: 300),
                branch("chore/lint", timestamp: 200),
            ],
            remotes: [],
            tags: [],
            hasRemote: false
        )

        let rows = WincBranchPickerBuilder.buildRows(
            snapshot: snapshot,
            recentBranches: [],
            query: "",
            toggledKeys: []
        )

        #expect(rows.contains(.folder(
            isRemote: false,
            path: "feature/auth",
            label: "feature/auth",
            depth: 0,
            count: 1,
            isOpen: true
        )))
        let oauthRow = rows.first {
            if case .branch(let item, let depth, let label, _) = $0 {
                return item.name == "feature/auth/oauth" && depth == 1 && label == "oauth"
            }
            return false
        }
        #expect(oauthRow != nil)
        #expect(rows.contains(.folder(
            isRemote: false,
            path: "chore",
            label: "chore",
            depth: 0,
            count: 1,
            isOpen: false
        )))
    }

    @Test
    func searchingExpandsGroupsAndAppendsSanitizedCreateRow() {
        let snapshot = GitBranchPickerSnapshot(
            locals: [branch("main", isCurrent: true)],
            remotes: [branch("origin/feature/new-ui", isRemote: true)],
            tags: [],
            hasRemote: true
        )

        let rows = WincBranchPickerBuilder.buildRows(
            snapshot: snapshot,
            recentBranches: [],
            query: "feature new",
            toggledKeys: []
        )

        #expect(rows.last == .create(name: "feature-new"))

        let matchRows = WincBranchPickerBuilder.buildRows(
            snapshot: snapshot,
            recentBranches: [],
            query: "new-ui",
            toggledKeys: []
        )
        #expect(matchRows.contains(.group(kind: .remote, count: 1, isOpen: true)))
        #expect(matchRows.contains(.folder(
            isRemote: true,
            path: "feature",
            label: "feature",
            depth: 0,
            count: 1,
            isOpen: true
        )))
        #expect(matchRows.last == .create(name: "new-ui"))
    }

    @Test
    func parseUpstreamTrackExtractsAheadAndBehindCounts() {
        let both = ChangesSidebarModel.parseUpstreamTrack("[ahead 3, behind 2]")
        #expect(both.ahead == 3)
        #expect(both.behind == 2)

        let aheadOnly = ChangesSidebarModel.parseUpstreamTrack("[ahead 1]")
        #expect(aheadOnly.ahead == 1)
        #expect(aheadOnly.behind == 0)

        let behindOnly = ChangesSidebarModel.parseUpstreamTrack("[behind 5]")
        #expect(behindOnly.ahead == 0)
        #expect(behindOnly.behind == 5)

        let empty = ChangesSidebarModel.parseUpstreamTrack("")
        #expect(empty.ahead == 0)
        #expect(empty.behind == 0)
    }

    @Test
    func compactRelativeTimeFormatsExpectedUnits() {
        let now: TimeInterval = 1_700_100_000
        #expect(WincBranchPickerBuilder.compactRelativeTime(from: now - 300, now: now) == "5m")
        #expect(WincBranchPickerBuilder.compactRelativeTime(from: now - 7_200, now: now) == "2h")
        #expect(WincBranchPickerBuilder.compactRelativeTime(from: now - 3 * 86_400, now: now) == "3d")
        #expect(WincBranchPickerBuilder.compactRelativeTime(from: now - 21 * 86_400, now: now) == "3w")
        #expect(WincBranchPickerBuilder.compactRelativeTime(from: now - 90 * 86_400, now: now) == "3mo")
        #expect(WincBranchPickerBuilder.compactRelativeTime(from: now - 400 * 86_400, now: now) == "1y")
    }
}
