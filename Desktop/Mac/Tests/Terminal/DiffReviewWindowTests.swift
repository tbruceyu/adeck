import AppKit
import Foundation
import Testing
@testable import Adeck

@Suite
struct DiffReviewWindowTests {
    @Test
    func contentCountsOnlyChangedLines() {
        let content = DiffReviewContent(patch: """
            diff --git a/File.swift b/File.swift
            --- a/File.swift
            +++ b/File.swift
            @@ -1,2 +1,3 @@
            -let old = true
            +let new = true
            +let added = true
             let kept = true
            """)

        #expect(content.additions == 2)
        #expect(content.deletions == 1)
    }

    @Test
    func documentParsesHunksAndLineNumbersWithoutMetadata() throws {
        let document = DiffReviewDocument(patch: """
            diff --git a/File.swift b/File.swift
            index 123..456 100644
            --- a/File.swift
            +++ b/File.swift
            @@ -10,3 +10,4 @@ struct Example {
             let kept = true
            -let old = true
            +let new = true
            +let added = true
             let tail = true
            """)

        let hunk = try #require(document.hunks.first)
        #expect(document.hunks.count == 1)
        #expect(hunk.lines.map(\.text) == [
            "let kept = true",
            "let old = true",
            "let new = true",
            "let added = true",
            "let tail = true",
        ])
        #expect(hunk.lines.map(\.oldLineNumber) == [10, 11, nil, nil, 12])
        #expect(hunk.lines.map(\.newLineNumber) == [10, nil, 11, 12, 13])
    }

    @Test
    func documentAlignsReplacementBlocksForSideBySideReview() throws {
        let document = DiffReviewDocument(patch: """
            @@ -1,3 +1,3 @@
            -let first = "old"
            -let removed = true
            +let first = "new"
             let kept = true
            """)

        let rows = try #require(document.hunks.first?.splitRows)
        #expect(rows.count == 3)
        #expect(rows[0].original?.text == "let first = \"old\"")
        #expect(rows[0].modified?.text == "let first = \"new\"")
        #expect(rows[1].original?.text == "let removed = true")
        #expect(rows[1].modified == nil)
        #expect(rows[2].original?.text == "let kept = true")
        #expect(rows[2].modified?.text == "let kept = true")
    }

    @Test
    func documentMarksChangedTextWithinReplacementLines() throws {
        let document = DiffReviewDocument(patch: """
            @@ -1 +1 @@
            -let state = "before"
            +let state = "after"
            """)

        let lines = try #require(document.hunks.first?.lines)
        #expect(lines[0].inlineChange == DiffReviewInlineChange(start: 13, length: 6))
        #expect(lines[1].inlineChange == DiffReviewInlineChange(start: 13, length: 5))
    }

    @Test
    func shortDiffsFitTheAvailableEditorWidth() {
        #expect(DiffReviewMetrics.editorWidth(
            for: 900,
            maximumLineLength: 24,
            layout: .sideBySide
        ) == 900)
        #expect(DiffReviewMetrics.editorWidth(
            for: 900,
            maximumLineLength: 24,
            layout: .inline
        ) == 900)
    }

    @Test
    func longDiffsRemainHorizontallyScrollable() {
        #expect(DiffReviewMetrics.editorWidth(
            for: 900,
            maximumLineLength: 180,
            layout: .sideBySide
        ) > 900)
        #expect(DiffReviewMetrics.editorWidth(
            for: 900,
            maximumLineLength: 180,
            layout: .inline
        ) > 900)
    }

    @Test
    func navigationWidthTracksTheWindowWithinReadableBounds() {
        #expect(DiffReviewMetrics.navigationWidth(for: 760) == 220)
        #expect(DiffReviewMetrics.navigationWidth(for: 1_200) == 252)
        #expect(DiffReviewMetrics.navigationWidth(for: 1_800) == 300)
    }

    @Test
    func clampedNavigationWidthPreservesMinimumEditorSpace() {
        #expect(DiffReviewMetrics.clampedNavigationWidth(120, for: 1_200) == 200)
        #expect(DiffReviewMetrics.clampedNavigationWidth(360, for: 1_200) == 360)
        #expect(DiffReviewMetrics.clampedNavigationWidth(500, for: 1_200) == 420)
        #expect(DiffReviewMetrics.clampedNavigationWidth(400, for: 760) == 280)
    }

    @Test
    func splitPanesAlwaysDivideAvailableViewportEvenly() {
        let even = DiffReviewMetrics.splitPaneWidths(for: 901)
        #expect(even.left == 450)
        #expect(even.right == 450)
        #expect(even.left + even.right + 1 == 901)

        let odd = DiffReviewMetrics.splitPaneWidths(for: 900)
        #expect(odd.left == 449)
        #expect(odd.right == 450)
        #expect(odd.left + odd.right + 1 == 900)

        let shortColumn = DiffReviewMetrics.splitColumnContentWidth(
            forPaneWidth: 450,
            maximumLineLength: 24
        )
        #expect(shortColumn == 450)

        let longColumn = DiffReviewMetrics.splitColumnContentWidth(
            forPaneWidth: 450,
            maximumLineLength: 180
        )
        #expect(longColumn > 450)
    }

    @Test
    func effectiveLayoutAdaptsToInlineWhenEditorIsNarrow() {
        #expect(DiffReviewMetrics.effectiveLayout(
            preferred: .sideBySide,
            editorWidth: 800
        ) == .sideBySide)
        #expect(DiffReviewMetrics.effectiveLayout(
            preferred: .sideBySide,
            editorWidth: 540
        ) == .inline)
        #expect(DiffReviewMetrics.effectiveLayout(
            preferred: .inline,
            editorWidth: 1_200
        ) == .inline)
    }

    @Test
    func windowFrameAdaptsToDisplayInsteadOfShrinkingToNarrowAnchor() {
        let screen = NSRect(x: 0, y: 0, width: 1_728, height: 1_045)
        let narrowAnchor = NSRect(x: 400, y: 150, width: 840, height: 720)
        let frame = DiffReviewMetrics.windowFrame(
            visibleFrame: screen,
            anchorFrame: narrowAnchor
        )

        #expect(frame.width >= 1_180)
        #expect(frame.width <= 1_560)
        #expect(frame.height >= 680)
        #expect(frame.height <= 960)
        #expect(screen.contains(frame))
    }

    @Test
    func windowFrameCapsOnUltrawideAndFitsSmallDisplays() {
        let ultrawide = NSRect(x: 0, y: 0, width: 3_440, height: 1_400)
        let ultrawideFrame = DiffReviewMetrics.windowFrame(
            visibleFrame: ultrawide,
            anchorFrame: ultrawide
        )
        #expect(ultrawideFrame.width == 1_560)
        #expect(ultrawideFrame.height == 960)
        #expect(ultrawide.contains(ultrawideFrame))

        let compactScreen = NSRect(x: 0, y: 0, width: 1_024, height: 680)
        let compactFrame = DiffReviewMetrics.windowFrame(
            visibleFrame: compactScreen,
            anchorFrame: nil
        )
        #expect(compactFrame.width == 976)
        #expect(compactFrame.height == 632)
        #expect(compactScreen.contains(compactFrame))

        let clamped = DiffReviewMetrics.clampedWindowFrame(
            NSRect(x: 900, y: 500, width: 1_400, height: 900),
            within: compactScreen
        )
        #expect(clamped.width == 976)
        #expect(clamped.height == 632)
        #expect(compactScreen.contains(clamped))
    }

    @Test
    func splitHunkOffsetsMatchDocumentRowHeights() throws {
        let document = DiffReviewDocument(patch: """
            @@ -1,2 +1,2 @@
            -old1
            +new1
             kept1
            @@ -10,1 +10,2 @@
             kept2
            +added2
            """)
        let firstHunk = try #require(document.hunks.first)
        let secondHunk = try #require(document.hunks.last)

        #expect(DiffReviewMetrics.splitHunkYOffset(for: firstHunk.id, in: document) == 0)
        #expect(DiffReviewMetrics.splitHunkYOffset(for: secondHunk.id, in: document) == 76)
        #expect(DiffReviewMetrics.splitDocumentHeight(for: document) == 176)
    }

    @Test
    @MainActor
    func summaryTotalsEveryFileInsteadOfSelectedFile() {
        let viewModel = DiffReviewViewModel()
        viewModel.configure(
            sourceTitle: "Agent code changes",
            entries: [
                DiffReviewEntry(
                    id: "first",
                    path: "First.swift",
                    status: .modified,
                    initialContent: DiffReviewContent(
                        patch: "@@ -1 +1 @@\n-old\n+new",
                        additions: 34,
                        deletions: 9
                    )
                ),
                DiffReviewEntry(
                    id: "second",
                    path: "Second.swift",
                    status: .modified,
                    initialContent: DiffReviewContent(
                        patch: "@@ -1 +1 @@\n-old\n+new",
                        additions: 33,
                        deletions: 17
                    )
                ),
            ],
            selectedID: "first",
            loader: nil
        )

        #expect(viewModel.selectedContent?.additions == 34)
        #expect(viewModel.summary == DiffReviewSummary(
            files: 2,
            additions: 67,
            deletions: 26,
            isComplete: true
        ))
    }

    @Test
    @MainActor
    func configureLoadsEveryFileNeededForSummary() async {
        let viewModel = DiffReviewViewModel()
        let entries = [
            DiffReviewEntry(id: "first", path: "First.swift", status: .modified, initialContent: nil),
            DiffReviewEntry(id: "second", path: "Second.swift", status: .modified, initialContent: nil),
        ]
        viewModel.configure(
            sourceTitle: "Git working tree",
            entries: entries,
            selectedID: "first",
            loader: { entry in
                DiffReviewContent(
                    patch: "@@ -1 +1 @@\n-old\n+new",
                    additions: entry.id == "first" ? 3 : 5,
                    deletions: entry.id == "first" ? 2 : 4
                )
            }
        )

        for _ in 0..<20 where !viewModel.summary.isComplete {
            await Task.yield()
        }

        #expect(viewModel.summary == DiffReviewSummary(
            files: 2,
            additions: 8,
            deletions: 6,
            isComplete: true
        ))
    }

    @Test
    func documentParsesCombinedConflictDiffHunks() throws {
        let content = DiffReviewContent(patch: """
            diff --cc Conflict.swift
            index 4dae846,00d20ec..0000000
            --- a/Conflict.swift
            +++ b/Conflict.swift
            @@@ -1,3 -1,3 +1,7 @@@
              let head = 1
            ++<<<<<<< HEAD
             +let value = "ours"
            ++=======
            + let value = "theirs"
            ++>>>>>>> feature
              let tail = 3
            """)

        let hunk = try #require(content.document.hunks.first)
        #expect(content.document.hunks.count == 1)
        #expect(content.additions == 5)
        #expect(content.deletions == 0)
        #expect(hunk.lines.map(\.text) == [
            "let head = 1",
            "<<<<<<< HEAD",
            "let value = \"ours\"",
            "=======",
            "let value = \"theirs\"",
            ">>>>>>> feature",
            "let tail = 3",
        ])
        #expect(hunk.lines.map(\.kind) == [
            .context,
            .addition,
            .addition,
            .addition,
            .addition,
            .addition,
            .context,
        ])
        #expect(hunk.lines.map(\.oldLineNumber) == [1, nil, nil, nil, nil, nil, 3])
        #expect(hunk.lines.map(\.newLineNumber) == [1, 2, 3, 4, 5, 6, 7])
    }

    @Test
    func documentParsesCombinedDiffDeletionsAndNotes() throws {
        let document = DiffReviewDocument(patch: """
            @@@ -1,3 -1,3 +1,2 @@@
              keep
            - removedFromOurs
             -removedFromTheirs
            --removedFromBoth
            ++addedInMerged
            \\ No newline at end of file
            """)

        let hunk = try #require(document.hunks.first)
        #expect(hunk.lines.map(\.kind) == [
            .context,
            .deletion,
            .deletion,
            .deletion,
            .addition,
            .note,
        ])
        #expect(hunk.lines.map(\.text) == [
            "keep",
            "removedFromOurs",
            "removedFromTheirs",
            "removedFromBoth",
            "addedInMerged",
            "\\ No newline at end of file",
        ])
        #expect(hunk.lines.map(\.oldLineNumber) == [1, 2, nil, 3, nil, nil])
        #expect(hunk.lines.map(\.newLineNumber) == [1, nil, nil, nil, 2, nil])
    }

    @Test
    func gitStatusesMapToSharedDiffStatuses() {
        #expect(GitChangedFile(path: "new.swift", status: "??").diffReviewStatus == .new)
        #expect(GitChangedFile(path: "added.swift", status: "A ").diffReviewStatus == .added)
        #expect(GitChangedFile(path: "modified.swift", status: " M").diffReviewStatus == .modified)
        #expect(GitChangedFile(path: "deleted.swift", status: "D ").diffReviewStatus == .deleted)
        #expect(GitChangedFile(path: "renamed.swift", status: "R ").diffReviewStatus == .renamed)
        #expect(GitChangedFile(path: "conflict.swift", status: "UU").diffReviewStatus == .conflict)
        #expect(GitChangedFile(path: "both-added.swift", status: "AA").diffReviewStatus == .conflict)
        #expect(GitChangedFile(path: "both-deleted.swift", status: "DD").diffReviewStatus == .conflict)
        #expect(GitChangedFile(path: "added-by-us.swift", status: "AU").diffReviewStatus == .conflict)
        #expect(GitChangedFile(path: "added-by-them.swift", status: "UA").diffReviewStatus == .conflict)
        #expect(GitChangedFile(path: "deleted-by-us.swift", status: "DU").diffReviewStatus == .conflict)
        #expect(GitChangedFile(path: "deleted-by-them.swift", status: "UD").diffReviewStatus == .conflict)
    }

    @Test
    func gitConflictDiffProducesReviewableHunksForAllUnmergedStates() throws {
        let repository = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repository) }

        try runGit(["init", "--quiet", "-b", "main"], in: repository)
        try runGit(["config", "user.email", "test@example.com"], in: repository)
        try runGit(["config", "user.name", "Test"], in: repository)

        try "line1\nbase\nline3\n".write(
            to: repository.appendingPathComponent("uu.txt"),
            atomically: true,
            encoding: .utf8)
        try "line1\nbase\nline3\n".write(
            to: repository.appendingPathComponent("du.txt"),
            atomically: true,
            encoding: .utf8)
        try "line1\nbase\nline3\n".write(
            to: repository.appendingPathComponent("ud.txt"),
            atomically: true,
            encoding: .utf8)
        try "same1\nsame2\nsame3\nsame4\nsame5\n".write(
            to: repository.appendingPathComponent("rename_base.txt"),
            atomically: true,
            encoding: .utf8)
        try runGit(["add", "."], in: repository)
        try runGit(["commit", "--quiet", "-m", "base"], in: repository)

        try runGit(["checkout", "--quiet", "-b", "feature"], in: repository)
        try "line1\ntheirs\nline3\n".write(
            to: repository.appendingPathComponent("uu.txt"),
            atomically: true,
            encoding: .utf8)
        try "line1\ntheirs_mod\nline3\n".write(
            to: repository.appendingPathComponent("du.txt"),
            atomically: true,
            encoding: .utf8)
        try FileManager.default.removeItem(at: repository.appendingPathComponent("ud.txt"))
        try "theirs_aa\n".write(
            to: repository.appendingPathComponent("aa.txt"),
            atomically: true,
            encoding: .utf8)
        try runGit(["mv", "rename_base.txt", "rename_theirs.txt"], in: repository)
        try runGit(["add", "-A"], in: repository)
        try runGit(["commit", "--quiet", "-m", "feature"], in: repository)

        try runGit(["checkout", "--quiet", "main"], in: repository)
        try "line1\nours\nline3\n".write(
            to: repository.appendingPathComponent("uu.txt"),
            atomically: true,
            encoding: .utf8)
        try FileManager.default.removeItem(at: repository.appendingPathComponent("du.txt"))
        try "line1\nours_mod\nline3\n".write(
            to: repository.appendingPathComponent("ud.txt"),
            atomically: true,
            encoding: .utf8)
        try "ours_aa\n".write(
            to: repository.appendingPathComponent("aa.txt"),
            atomically: true,
            encoding: .utf8)
        try runGit(["mv", "rename_base.txt", "rename_ours.txt"], in: repository)
        try runGit(["add", "-A"], in: repository)
        try runGit(["commit", "--quiet", "-m", "main"], in: repository)

        _ = try runGit(["merge", "feature"], in: repository, expectSuccess: false)

        let scan = ChangesSidebarModel.scan(cwd: repository.path)
        let conflicts = scan.files.filter { $0.diffReviewStatus == .conflict }
        #expect(Set(conflicts.map(\.path)) == [
            "aa.txt",
            "du.txt",
            "rename_base.txt",
            "rename_ours.txt",
            "rename_theirs.txt",
            "ud.txt",
            "uu.txt",
        ])

        for file in conflicts {
            let patch = ChangesSidebarModel.diff(
                cwd: repository.path,
                path: file.path,
                status: file.diffReviewStatus
            )
            let content = DiffReviewContent(patch: patch)
            #expect(!content.document.hunks.isEmpty, "Expected hunks for \(file.status) \(file.path)")
            #expect(content.additions + content.deletions > 0, "Expected changes for \(file.status) \(file.path)")
        }

        let uuPatch = ChangesSidebarModel.diff(
            cwd: repository.path,
            path: "uu.txt",
            status: .conflict
        )
        #expect(uuPatch.contains("<<<<<<< HEAD"))
        #expect(uuPatch.contains("theirs"))
    }

    @Test
    func untrackedFileDiffReturnsReviewableAdditions() throws {
        let repository = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repository) }

        try runGit(["init", "--quiet", "-b", "main"], in: repository)
        try "hello\nworld\n".write(
            to: repository.appendingPathComponent("untracked.txt"),
            atomically: true,
            encoding: .utf8)

        let patch = ChangesSidebarModel.diff(
            cwd: repository.path,
            path: "untracked.txt",
            status: .new
        )
        let content = DiffReviewContent(patch: patch)
        #expect(!content.document.hunks.isEmpty)
        #expect(content.additions == 2)
        #expect(content.deletions == 0)
    }

    @Test
    @MainActor
    func workingTreeConfigureSkipsEagerPatchLoaderAndComputesLightweightStats() async throws {
        let repository = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repository) }

        try runGit(["init", "--quiet", "-b", "main"], in: repository)
        try runGit(["config", "user.email", "test@example.com"], in: repository)
        try runGit(["config", "user.name", "Test"], in: repository)

        let trackedURL = repository.appendingPathComponent("tracked.swift")
        try "let a = 1\nlet b = 2\n".write(to: trackedURL, atomically: true, encoding: .utf8)
        try runGit(["add", "."], in: repository)
        try runGit(["commit", "--quiet", "-m", "init"], in: repository)

        try "let a = 1\nlet b = 3\nlet c = 4\n".write(to: trackedURL, atomically: true, encoding: .utf8)
        let untrackedURL = repository.appendingPathComponent("crash.log")
        try "panic log line\n".write(to: untrackedURL, atomically: true, encoding: .utf8)

        let loaderCalled = LockedFlag()
        let viewModel = DiffReviewViewModel()
        viewModel.configure(
            sourceTitle: "Git working tree",
            entries: [
                DiffReviewEntry(
                    id: "tracked",
                    path: "tracked.swift",
                    status: .modified,
                    initialContent: nil,
                    sourceLocation: DiffReviewSourceLocation(
                        diffRoot: repository.path,
                        repoRelativePath: "tracked.swift"
                    )
                ),
                DiffReviewEntry(
                    id: "untracked",
                    path: "crash.log",
                    status: .new,
                    initialContent: nil,
                    sourceLocation: DiffReviewSourceLocation(
                        diffRoot: repository.path,
                        repoRelativePath: "crash.log"
                    )
                ),
            ],
            selectedID: "tracked",
            loader: { _ in
                loaderCalled.set()
                return DiffReviewContent(patch: "")
            }
        )

        for _ in 0..<40 where !viewModel.statsLoaded {
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        #expect(!loaderCalled.value)
        #expect(viewModel.statsLoaded)
        #expect(viewModel.stats(for: "tracked") == DiffReviewEntryStats(additions: 2, deletions: 1))
        #expect((viewModel.fileSize(for: "untracked") ?? 0) > 0)
    }

    @Test
    @MainActor
    func wincEditorOpensLargeFileAndSavesEditableDiff() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Editable diff opens, reports hunks, edits via C ABI, and saves back to disk.
        let editableURL = dir.appendingPathComponent("sample.swift")
        try "let value = 2\n".write(to: editableURL, atomically: true, encoding: .utf8)

        let controller = WincEditorController()
        let openedDiff = controller.openDiff(
            oldBytes: Data("let value = 1\n".utf8),
            oldMissing: false,
            newPath: editableURL.path,
            newBytes: nil,
            newMissing: false,
            displayName: "sample.swift",
            layout: .sideBySide
        )
        #expect(openedDiff)
        #expect(controller.snapshot.mode == .diffSideBySide)
        #expect(controller.snapshot.canSave)
        #expect(!controller.snapshot.isReadOnly)
        #expect(controller.snapshot.hunkCount == 1)

        if let handle = controller.handle {
            "// edited\n".withCString { cStr in
                winc_embed_insert_text(handle, cStr)
            }
        }
        controller.refreshStatus()
        #expect(controller.snapshot.isDirty)
        #expect(controller.save())
        #expect(!controller.snapshot.isDirty)
        let saved = try String(contentsOf: editableURL, encoding: .utf8)
        #expect(saved.contains("// edited"))

        // 2. Large file (> 16 MiB) automatically switches to LargeText without OOM.
        let largeURL = dir.appendingPathComponent("huge.log")
        let chunk = Data(repeating: 0x41, count: 63) + Data([0x0A]) // 64 bytes/line
        var largeData = Data(capacity: 18 * 1024 * 1024)
        for _ in 0..<(18 * 1024 * 1024 / 64) {
            largeData.append(chunk)
        }
        try largeData.write(to: largeURL)

        let openedLarge = controller.openDiff(
            oldBytes: nil,
            oldMissing: false,
            newPath: largeURL.path,
            newBytes: nil,
            newMissing: false,
            displayName: "huge.log",
            layout: .sideBySide
        )
        #expect(openedLarge)
        #expect(controller.snapshot.mode == .file)
        #expect(controller.snapshot.isLargeFile)
        #expect(controller.snapshot.fellBackFromDiffTooLarge)
    }

    @Test
    func documentReconstructsOldAndNewBuffersForSyntheticPatches() {
        let document = DiffReviewDocument(patch: """
            @@ -1,3 +1,3 @@
             let head = 1
            -let value = "old"
            +let value = "new"
             let tail = 3
            """)
        let buffers = document.reconstructedBuffers()
        #expect(String(data: buffers.old, encoding: .utf8) == "let head = 1\nlet value = \"old\"\nlet tail = 3\n")
        #expect(String(data: buffers.new, encoding: .utf8) == "let head = 1\nlet value = \"new\"\nlet tail = 3\n")
    }

    @Test
    @MainActor
    func windowControllerInstallsHostingViewOnFirstOpenAndAfterClose() throws {
        let controller = DiffReviewWindowController()
        let window = try #require(controller.window)

        // Fresh NSWindow already has a default empty NSView as contentView.
        #expect(window.contentView != nil)
        #expect(!controller.hasInstalledHostingView)

        controller.ensureContentViewInstalled(in: window)
        let firstHostingView = window.contentView
        #expect(controller.hasInstalledHostingView)

        // Repeated calls while mounted must keep the existing hosting view.
        controller.ensureContentViewInstalled(in: window)
        #expect(window.contentView === firstHostingView)

        // Closing tears down the hosting view, and reopening reinstalls it.
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        #expect(window.contentView == nil)
        #expect(!controller.hasInstalledHostingView)

        controller.ensureContentViewInstalled(in: window)
        #expect(controller.hasInstalledHostingView)
        #expect(window.contentView !== firstHostingView)
    }

    @Test
    func parseRawAndNumstatZCombinesStatusRenamesAndStatsInOnePass() throws {
        let output = [
            ":100644 100644 aaaaaaa bbbbbbb M",
            "src/App File.swift",
            ":000000 100644 0000000 ccccccc A",
            "assets/logo.png",
            ":100644 100644 ddddddd eeeeeee R100",
            "old/Name.kt",
            "new/Name.kt",
            ":100644 000000 fffffff 0000000 D",
            "removed.txt",
            "12\t4\tsrc/App File.swift",
            "-\t-\tassets/logo.png",
            "3\t1\t",
            "old/Name.kt",
            "new/Name.kt",
            "0\t9\tremoved.txt",
            "",
        ].joined(separator: "\0")

        let files = GitLogService.parseRawAndNumstatZ(output, idPrefix: "abc1234")
        #expect(files.count == 4)

        #expect(files[0].path == "src/App File.swift")
        #expect(files[0].status == .modified)
        #expect(files[0].additions == 12)
        #expect(files[0].deletions == 4)
        #expect(!files[0].isBinary)

        #expect(files[1].path == "assets/logo.png")
        #expect(files[1].status == .added)
        #expect(files[1].oldPath == nil)
        #expect(files[1].isBinary)

        #expect(files[2].path == "new/Name.kt")
        #expect(files[2].oldPath == "old/Name.kt")
        #expect(files[2].status == .renamed)
        #expect(files[2].additions == 3)
        #expect(files[2].deletions == 1)

        #expect(files[3].path == "removed.txt")
        #expect(files[3].status == .deleted)
        #expect(files[3].deletions == 9)
    }

    @Test
    @MainActor
    func configureLoadsOnlySelectedEntryLazilyInsteadOfAllEntries() async throws {
        let model = DiffReviewViewModel()
        let entries: [DiffReviewEntry] = (0..<25).map { idx in
            DiffReviewEntry(
                id: "entry-\(idx)",
                path: "file-\(idx).swift",
                status: .modified,
                initialContent: nil,
                initialStats: DiffReviewEntryStats(additions: 2, deletions: 1)
            )
        }

        let loaded = LockedStrings()
        model.configure(
            sourceTitle: "Large Stash",
            entries: entries,
            selectedID: "entry-0",
            loader: { entry in
                loaded.append(entry.id)
                return DiffReviewContent(patch: "@@ -1 +1 @@\n-old\n+new\n")
            }
        )

        // Yield once so the single selected load task executes.
        try await Task.sleep(for: .milliseconds(30))

        #expect(loaded.values == ["entry-0"])
        #expect(model.summary.files == 25)
        #expect(model.summary.additions == 49)
        #expect(model.summary.deletions == 25)

        // Selecting another file loads only that file on demand.
        model.select("entry-7")
        try await Task.sleep(for: .milliseconds(30))
        #expect(loaded.values == ["entry-0", "entry-7"])
    }

    @Test
    @MainActor
    func fullFileReconstructionEmbedsSyntheticMultiHunkAgentPatchAndWincDiffsWholeFile() throws {
        var originalLines = (1...240).map { "let fillerLine\($0) = \($0)" }
        originalLines[39] = "// First activation block"
        originalLines[40] = "NSApp.activate(ignoringOtherApps: true)"
        originalLines[119] = "// Second activation block"
        originalLines[120] = "NSApp.activate(ignoringOtherApps: true)"
        originalLines[199] = "controller.scheduleInitialPresentation {"
        originalLines[200] = "    NSApp.activate(ignoringOtherApps: true)"
        originalLines[201] = "}"

        var modifiedLines = originalLines
        modifiedLines.replaceSubrange(199...201, with: [
            "controller.scheduleInitialPresentation {",
            "    if !AppDelegate.isUnitTestHost() {",
            "        NSApp.activate(ignoringOtherApps: true)",
            "    }",
            "}",
        ])
        modifiedLines.replaceSubrange(119...120, with: [
            "// Second activation block (skipped in tests)",
            "if !AppDelegate.isUnitTestHost() {",
            "    NSApp.activate(ignoringOtherApps: true)",
            "}",
        ])
        modifiedLines.replaceSubrange(39...40, with: [
            "// First activation block (skipped in tests)",
            "if !AppDelegate.isUnitTestHost() {",
            "    NSApp.activate(ignoringOtherApps: true)",
            "}",
        ])

        let expectedOld = originalLines.joined(separator: "\n") + "\n"
        let currentDisk = modifiedLines.joined(separator: "\n") + "\n"

        // Synthetic line-1 headers matching snippet-based Agent edit tools merged into one patch.
        let mergedPatch = """
            diff --git a/TerminalController.swift b/TerminalController.swift
            --- a/TerminalController.swift
            +++ b/TerminalController.swift
            @@ -1,2 +1,4 @@
            -// First activation block
            -NSApp.activate(ignoringOtherApps: true)
            +// First activation block (skipped in tests)
            +if !AppDelegate.isUnitTestHost() {
            +    NSApp.activate(ignoringOtherApps: true)
            +}
            @@ -1,2 +1,4 @@
            -// Second activation block
            -NSApp.activate(ignoringOtherApps: true)
            +// Second activation block (skipped in tests)
            +if !AppDelegate.isUnitTestHost() {
            +    NSApp.activate(ignoringOtherApps: true)
            +}
            @@ -1,3 +1,5 @@
             controller.scheduleInitialPresentation {
            -    NSApp.activate(ignoringOtherApps: true)
            +    if !AppDelegate.isUnitTestHost() {
            +        NSApp.activate(ignoringOtherApps: true)
            +    }
             }
            """

        let document = DiffReviewDocument(patch: mergedPatch)
        let full = try #require(
            document.reconstructedFullFileBuffers(
                status: .modified,
                diskBytes: Data(currentDisk.utf8)
            )
        )

        #expect(!full.oldMissing)
        #expect(!full.newMissing)
        #expect(String(data: full.old, encoding: .utf8) == expectedOld)
        #expect(String(data: full.new, encoding: .utf8) == currentDisk)

        let controller = WincEditorController()
        let opened = controller.openDiff(
            oldBytes: full.old,
            oldMissing: full.oldMissing,
            newPath: nil,
            newBytes: full.new,
            newMissing: full.newMissing,
            displayName: "TerminalController.swift",
            layout: .sideBySide
        )
        #expect(opened)
        #expect(controller.snapshot.mode == .diffSideBySide)
        #expect(controller.snapshot.isReadOnly)
        #expect(controller.snapshot.hunkCount == 3)
        #expect(controller.snapshot.lineCount >= 246)
    }

    @Test
    func fullFileReconstructionUnwindsOverlappingSequentialEditsAndSubsequentTurns() throws {
        let baseLines = (1...80).map { "let row\($0) = \($0)" }
        var afterTurn1 = baseLines
        afterTurn1[30] = "let row31 = 100"
        var afterTurn2 = baseLines
        afterTurn2[30] = "let row31 = 200"

        let turn1Patch = try #require(
            AgentTranscriptDiffParser.unifiedDiff(
                path: "Sample.swift",
                oldText: "let row30 = 30\nlet row31 = 31\nlet row32 = 32",
                newText: "let row30 = 30\nlet row31 = 100\nlet row32 = 32"
            )
        )
        let turn2Patch = try #require(
            AgentTranscriptDiffParser.unifiedDiff(
                path: "Sample.swift",
                oldText: "let row30 = 30\nlet row31 = 100\nlet row32 = 32",
                newText: "let row30 = 30\nlet row31 = 200\nlet row32 = 32"
            )
        )

        let diskText = afterTurn2.joined(separator: "\n") + "\n"

        // 1. Viewing merged diff across both overlapping edits reconstructs base -> afterTurn2.
        let merged = AgentCodeDiff.mergedByFile([
            AgentCodeDiff(
                id: "t1",
                toolName: "Edit",
                filePath: "Sample.swift",
                patch: turn1Patch,
                additions: 1,
                deletions: 1,
                turnID: "turn-1",
                timestamp: nil
            ),
            AgentCodeDiff(
                id: "t2",
                toolName: "Edit",
                filePath: "Sample.swift",
                patch: turn2Patch,
                additions: 1,
                deletions: 1,
                turnID: "turn-2",
                timestamp: nil
            ),
        ])
        let mergedFull = try #require(
            DiffReviewDocument(patch: merged[0].patch).reconstructedFullFileBuffers(
                status: .modified,
                diskBytes: Data(diskText.utf8)
            )
        )
        #expect(String(data: mergedFull.old, encoding: .utf8) == baseLines.joined(separator: "\n") + "\n")
        #expect(String(data: mergedFull.new, encoding: .utf8) == diskText)

        // 2. Viewing Turn 1 alone unwinds Turn 2 first and reconstructs base -> afterTurn1.
        let turn1Full = try #require(
            DiffReviewDocument(patch: turn1Patch).reconstructedFullFileBuffers(
                status: .modified,
                diskBytes: Data(diskText.utf8),
                subsequentPatches: [turn2Patch]
            )
        )
        #expect(String(data: turn1Full.old, encoding: .utf8) == baseLines.joined(separator: "\n") + "\n")
        #expect(String(data: turn1Full.new, encoding: .utf8) == afterTurn1.joined(separator: "\n") + "\n")
    }

    @Test
    func fullFileReconstructionHandlesRevertedDiskAddedMergedFuzzAndFallbacks() throws {
        // 1. Forward-apply fallback when the user reverted the Agent's edit on disk.
        let revertedDisk = ((1...50).map { "line \($0)" }).joined(separator: "\n") + "\n"
        var expectedApplied = (1...50).map { "line \($0)" }
        expectedApplied[24] = "line 25 updated"
        let patch = try #require(
            AgentTranscriptDiffParser.unifiedDiff(
                path: "Notes.txt",
                oldText: "line 24\nline 25\nline 26",
                newText: "line 24\nline 25 updated\nline 26"
            )
        )
        let forward = try #require(
            DiffReviewDocument(patch: patch).reconstructedFullFileBuffers(
                status: .modified,
                diskBytes: Data(revertedDisk.utf8)
            )
        )
        #expect(String(data: forward.old, encoding: .utf8) == revertedDisk)
        #expect(String(data: forward.new, encoding: .utf8) == expectedApplied.joined(separator: "\n") + "\n")

        // 2. Added file followed by an edit merged into one AgentCodeDiff.
        let writePatch = """
            diff --git a/Created.swift b/Created.swift
            --- /dev/null
            +++ b/Created.swift
            @@ -0,0 +1,3 @@
            +let a = 1
            +let b = 2
            +let c = 3
            """
        let editPatch = try #require(
            AgentTranscriptDiffParser.unifiedDiff(
                path: "Created.swift",
                oldText: "let a = 1\nlet b = 2\nlet c = 3",
                newText: "let a = 1\nlet b = 20\nlet c = 3"
            )
        )
        let mergedCreated = AgentCodeDiff.mergedByFile([
            AgentCodeDiff(id: "c1", toolName: "Write", filePath: "Created.swift", patch: writePatch, additions: 3, deletions: 0, turnID: "t1", timestamp: nil),
            AgentCodeDiff(id: "c2", toolName: "Edit", filePath: "Created.swift", patch: editPatch, additions: 1, deletions: 1, turnID: "t1", timestamp: nil),
        ])
        let createdDisk = "let a = 1\nlet b = 20\nlet c = 3\n"
        let createdFull = try #require(
            DiffReviewDocument(patch: mergedCreated[0].patch).reconstructedFullFileBuffers(
                status: .added,
                diskBytes: Data(createdDisk.utf8)
            )
        )
        #expect(createdFull.old.isEmpty)
        #expect(createdFull.oldMissing)
        #expect(String(data: createdFull.new, encoding: .utf8) == createdDisk)

        // 3. Outer context edited later still locates hunk uniquely via context trimming
        //    and preserves CRLF line endings.
        let crlfDisk = (1...30).map { idx -> String in
            if idx == 13 { return "let outerContextEditedSeparately = true" }
            if idx == 15 { return "let uniqueTargetIdentifier = \"newValue\"" }
            return "let stableLine\(idx) = \(idx)"
        }.joined(separator: "\r\n") + "\r\n"
        let fuzzPatch = """
            @@ -1,5 +1,5 @@
             let stableLine13 = 13
             let stableLine14 = 14
            -let uniqueTargetIdentifier = "oldValue"
            +let uniqueTargetIdentifier = "newValue"
             let stableLine16 = 16
             let stableLine17 = 17
            """
        let fuzzFull = try #require(
            DiffReviewDocument(patch: fuzzPatch).reconstructedFullFileBuffers(
                status: .modified,
                diskBytes: Data(crlfDisk.utf8)
            )
        )
        let fuzzOldText = try #require(String(data: fuzzFull.old, encoding: .utf8))
        #expect(fuzzOldText.contains("let outerContextEditedSeparately = true\r\n"))
        #expect(fuzzOldText.contains("let uniqueTargetIdentifier = \"oldValue\"\r\n"))

        // 4. Binary file, deleted file, and unmatchable patch return nil cleanly.
        #expect(
            DiffReviewDocument(patch: patch).reconstructedFullFileBuffers(
                status: .modified,
                diskBytes: Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01])
            ) == nil
        )
        #expect(
            DiffReviewDocument(patch: patch).reconstructedFullFileBuffers(
                status: .deleted,
                diskBytes: Data(revertedDisk.utf8)
            ) == nil
        )
        #expect(
            DiffReviewDocument(patch: patch).reconstructedFullFileBuffers(
                status: .modified,
                diskBytes: Data("completely unrelated file\n".utf8)
            ) == nil
        )

        // 5. PatchContext resolves both relative and absolute paths.
        let ctx = DiffReviewPatchContext(workingDirectory: "/tmp/project")
        #expect(ctx.resolvedFilePath(for: "Sources/Foo.swift") == "/tmp/project/Sources/Foo.swift")
        #expect(ctx.resolvedFilePath(for: "/abs/Bar.swift") == "/abs/Bar.swift")
    }

    private final class LockedStrings: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []

        func append(_ value: String) {
            lock.lock()
            storage.append(value)
            lock.unlock()
        }

        var values: [String] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    @discardableResult
    private func runGit(
        _ arguments: [String],
        in directory: URL,
        expectSuccess: Bool = true
    ) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        if expectSuccess {
            #expect(process.terminationStatus == 0)
        }
        return process.terminationStatus
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false

    func set() {
        lock.lock()
        storage = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
