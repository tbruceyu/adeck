import AppKit
import AdeckCore
import Testing
@testable import Adeck

@Suite("Orca-inspired Desktop Features")
struct OrcaInspiredFeaturesTests {
    // MARK: - Inline Diff Review Annotations

    @MainActor
    @Test func diffReviewAnnotationStoreComposesOrderedBatchPromptAndTracksLineShifts() {
        let suiteName = "DiffReviewAnnotationStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = DiffReviewAnnotationStore(defaults: defaults)
        let first = store.add(
            filePath: "Sources/Auth.swift",
            startLine: 20,
            endLine: 24,
            codeSnippet: "guard let token else { return }",
            body: "Return an explicit unauthorized error instead of silently returning."
        )
        let second = store.add(
            filePath: "Sources/Auth.swift",
            startLine: 8,
            body: "Rename helper to clarify token expiry check."
        )
        let resolved = store.add(
            filePath: "Sources/App.swift",
            startLine: 3,
            body: "Already addressed."
        )
        #expect(first != nil && second != nil && resolved != nil)
        store.toggleResolved(id: resolved!.id)

        // Shift lines after line 10 by +3: line 8 stays at 8, lines 20-24 become 23-27.
        store.shiftLines(inFile: "Sources/Auth.swift", afterLine: 10, delta: 3)
        let authNotes = store.annotations(forFile: "Sources/Auth.swift", includeResolved: false)
        #expect(authNotes.count == 2)
        #expect(authNotes[0].lineRangeLabel == "L8")
        #expect(authNotes[1].lineRangeLabel == "L23-L27")

        let prompt = store.composeBatchPrompt()
        #expect(prompt != nil)
        #expect(prompt!.contains("1. `Sources/Auth.swift:L8`"))
        #expect(prompt!.contains("2. `Sources/Auth.swift:L23-L27`"))
        #expect(prompt!.contains("guard let token else { return }"))
        #expect(!prompt!.contains("Already addressed."))
        #expect(!prompt!.contains("Additional instructions:"))

        let promptWithExtra = store.composeBatchPrompt(
            additionalPrompt: "  Keep the diff minimal and add unit tests.  "
        )
        #expect(promptWithExtra != nil)
        #expect(promptWithExtra!.contains("Additional instructions:\nKeep the diff minimal and add unit tests."))

        // Removing sent IDs drops them immediately without leaving resolved history behind.
        store.remove(ids: Set([first!.id, second!.id]))
        #expect(store.annotations(forFile: "Sources/Auth.swift").isEmpty)
    }

    @MainActor
    @Test func ephemeralReviewAnnotationStoreDoesNotPersistAcrossInstances() {
        let suiteName = "DiffReviewAnnotationStoreEphemeralTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = DiffReviewAnnotationStore(defaults: defaults, persistToDefaults: false)
        _ = store.add(filePath: "Sources/Foo.swift", startLine: 12, body: "Simplify guard")
        #expect(store.annotations.count == 1)

        let reloaded = DiffReviewAnnotationStore(defaults: defaults, persistToDefaults: true)
        #expect(reloaded.annotations.isEmpty)
    }

    @Test func wincEditorLineRangeResolverHandlesDownwardUpwardAndSingleLineAnchors() {
        let fullText = [
            "line 1",
            "    let a = 1",
            "    let b = 2",
            "    let c = 3",
            "line 5",
        ].joined(separator: "\n")

        // Downward multi-line selection (cursor at line 4).
        let downward = WincEditorLineRangeResolver.resolve(
            cursorLine: 4,
            selectedText: "let a = 1\n    let b = 2\n    let c = 3",
            fullText: fullText
        )
        #expect(downward.startLine == 2)
        #expect(downward.endLine == 4)
        #expect(downward.snippet?.contains("let b = 2") == true)

        // Upward multi-line selection (cursor at line 2).
        let upward = WincEditorLineRangeResolver.resolve(
            cursorLine: 2,
            selectedText: "let a = 1\n    let b = 2\n    let c = 3\n",
            fullText: fullText
        )
        #expect(upward.startLine == 2)
        #expect(upward.endLine == 4)

        // No selection: captures trimmed current line snippet.
        let caretOnly = WincEditorLineRangeResolver.resolve(
            cursorLine: 3,
            selectedText: nil,
            fullText: fullText
        )
        #expect(caretOnly.startLine == 3)
        #expect(caretOnly.endLine == 3)
        #expect(caretOnly.snippet == "let b = 2")

        #expect(WincEditorLineRangeResolver.lineReference(filePath: "Sources/A.swift", startLine: 3, endLine: 3) == "Sources/A.swift:L3")
        #expect(WincEditorLineRangeResolver.lineReference(filePath: "Sources/A.swift", startLine: 2, endLine: 4) == "Sources/A.swift:L2-L4")
    }

    @Test func wincEditorLineRangeResolverResolvesMarkdownPreviewLinesEvenWhenCursorIsAtLineOne() {
        let markdown = [
            "# Implementation Plan",
            "",
            "## 1. 终端表面管理",
            "",
            "- 显示**时懒创建单个终端表面**，隐藏或切换离开时立即销毁释放。",
            "",
            "## 2. 入口命名",
            "",
            "- 菜单项：`打开图形化会话`",
            "",
            "重复短语",
            "其他内容",
            "重复短语",
        ].joined(separator: "\n")

        // Single-line rendered Markdown selection with inline bold stripped and cursorLine stuck at 1.
        let line5 = WincEditorLineRangeResolver.resolve(
            cursorLine: 1,
            selectedText: "时懒创建单个终端表面，隐藏或切换离开时立即销毁释放。",
            fullText: markdown
        )
        #expect(line5.startLine == 5)
        #expect(line5.endLine == 5)

        // Single-line rendered Markdown selection with inline code backticks.
        let line9 = WincEditorLineRangeResolver.resolve(
            cursorLine: 1,
            selectedText: "打开图形化会话",
            fullText: markdown
        )
        #expect(line9.startLine == 9)
        #expect(line9.endLine == 9)

        // Multi-line selection spanning a blank line between Markdown blocks.
        let crossBlock = WincEditorLineRangeResolver.resolve(
            cursorLine: 1,
            selectedText: "2. 入口命名\n菜单项：打开图形化会话",
            fullText: markdown
        )
        #expect(crossBlock.startLine == 7)
        #expect(crossBlock.endLine == 9)

        // Duplicate phrase disambiguated by proximity to cursorLine.
        let secondDup = WincEditorLineRangeResolver.resolve(
            cursorLine: 13,
            selectedText: "重复短语",
            fullText: markdown
        )
        #expect(secondDup.startLine == 13)
        #expect(secondDup.endLine == 13)
    }

    @Test func diffReviewPathResolverComputesRepoRelativePathForWorkspaceFiles() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("DiffReviewPathResolver.\(UUID().uuidString)")
        let gitDir = tempRoot.appendingPathComponent(".git")
        let nestedDir = tempRoot.appendingPathComponent("Sources/Features")
        let fileURL = nestedDir.appendingPathComponent("Sample.swift")
        try fm.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try "let x = 1\n".write(to: fileURL, atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(at: tempRoot) }

        let resolved = DiffReviewPathResolver.resolve(url: fileURL)
        #expect(resolved.repositoryRoot == tempRoot.standardizedFileURL.path(percentEncoded: false))
        #expect(resolved.filePath == "Sources/Features/Sample.swift")
    }

    @Test func diffReviewPathResolverTerminatesOnBridgedURLOutsideGitRepo() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("NoGitRoot.\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let fileURL = tempRoot.appendingPathComponent("clip.png")
        try Data([0x01, 0x02]).write(to: fileURL)

        // Simulate bridged NSURL instances returned by FileManager.contentsOfDirectory
        // and NSPasteboard, where URL.deletingLastPathComponent() at `/` loops forever.
        let bridgedDirect = NSURL(fileURLWithPath: fileURL.path) as URL
        let resolvedDirect = DiffReviewPathResolver.resolve(url: bridgedDirect)
        #expect(resolvedDirect.repositoryRoot == nil)
        #expect(resolvedDirect.filePath == fileURL.standardizedFileURL.path(percentEncoded: false))

        let enumerated = try fm.contentsOfDirectory(at: tempRoot, includingPropertiesForKeys: nil)
        let bridgedEnumerated = try #require(enumerated.first)
        let resolvedEnumerated = DiffReviewPathResolver.resolve(url: bridgedEnumerated)
        #expect(resolvedEnumerated.repositoryRoot == nil)
        #expect(resolvedEnumerated.filePath == bridgedEnumerated.standardizedFileURL.path(percentEncoded: false))
    }

    // MARK: - Agent Hibernation 8-Condition Safety Policy

    private func makeCandidate(
        isManualRequest: Bool = false,
        isAutomaticEnabled: Bool = true,
        isVisibleTab: Bool = false,
        isAlreadyHibernated: Bool = false,
        isRestorable: Bool = true,
        agentID: String? = "claude",
        sessionID: String? = "sess-123",
        agentStatus: AgentStatus? = .idle,
        idleSeconds: TimeInterval = 2_400,
        requiredIdleSeconds: TimeInterval = 1_800,
        activeSubagentCount: Int = 0,
        isControlledByMobile: Bool = false,
        hasUnsettledOrchestrationDispatch: Bool = false
    ) -> AgentHibernationCandidate {
        AgentHibernationCandidate(
            tabIdentifier: "Tab 1",
            isManualRequest: isManualRequest,
            isAutomaticEnabled: isAutomaticEnabled,
            isVisibleTab: isVisibleTab,
            isAlreadyHibernated: isAlreadyHibernated,
            isRestorable: isRestorable,
            agentID: agentID,
            sessionID: sessionID,
            agentStatus: agentStatus,
            idleSeconds: idleSeconds,
            requiredIdleSeconds: requiredIdleSeconds,
            activeSubagentCount: activeSubagentCount,
            isControlledByMobile: isControlledByMobile,
            hasUnsettledOrchestrationDispatch: hasUnsettledOrchestrationDispatch
        )
    }

    @Test func hibernationPolicyEnforcesAllEightSafetyConditions() {
        #expect(AgentHibernationSettings.defaultEnabled == false)
        #expect(AgentHibernationPolicy.evaluate(makeCandidate()) == .hibernate)
        #expect(AgentHibernationPolicy.evaluate(makeCandidate(isAutomaticEnabled: false)) == .skip(.disabled))
        #expect(AgentHibernationPolicy.evaluate(makeCandidate(isVisibleTab: true)) == .skip(.tabVisible))
        #expect(AgentHibernationPolicy.evaluate(makeCandidate(agentStatus: .running)) == .skip(.agentNotIdle))
        #expect(AgentHibernationPolicy.evaluate(makeCandidate(agentStatus: .waitingApproval)) == .skip(.agentNotIdle))
        #expect(AgentHibernationPolicy.evaluate(makeCandidate(idleSeconds: 600)) == .skip(.idleWindowNotReached))
        #expect(AgentHibernationPolicy.evaluate(makeCandidate(activeSubagentCount: 1)) == .skip(.activeSubagentsAttached))
        #expect(AgentHibernationPolicy.evaluate(makeCandidate(isControlledByMobile: true)) == .skip(.mobileControllingTerminal))
        #expect(AgentHibernationPolicy.evaluate(makeCandidate(hasUnsettledOrchestrationDispatch: true)) == .skip(.unsettledOrchestrationDispatch))
        #expect(AgentHibernationPolicy.evaluate(makeCandidate(sessionID: nil)) == .skip(.noResumableSession))

        // Manual sleep bypasses visibility/idle/auto toggle, but still protects active work.
        #expect(
            AgentHibernationPolicy.evaluate(makeCandidate(
                isManualRequest: true,
                isAutomaticEnabled: false,
                isVisibleTab: true,
                idleSeconds: 0
            )) == .hibernate
        )
        #expect(
            AgentHibernationPolicy.evaluate(makeCandidate(
                isManualRequest: true,
                agentStatus: .processing
            )) == .skip(.agentNotIdle)
        )
    }

    // MARK: - Image Pin & Box Annotator

    @Test func imagePinAnnotatorRendersPNGAndFormatsNumberedNotes() {
        let size = NSSize(width: 240, height: 160)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSBezierPath.fill(NSRect(origin: .zero, size: size))
        image.unlockFocus()

        let annotations = [
            ImagePinAnnotationItem(index: 1, kind: .pin(x: 0.25, y: 0.5), note: "Tighten padding here"),
            ImagePinAnnotationItem(index: 2, kind: .box(x: 0.5, y: 0.2, width: 0.35, height: 0.4), note: "Align card edges"),
        ]
        let pngData = ImagePinAnnotationRenderer.render(sourceImage: image, annotations: annotations)
        #expect(pngData != nil)
        #expect(pngData!.starts(with: [0x89, 0x50, 0x4E, 0x47]))

        let formatted = ImagePinAnnotationPromptFormatter.format(
            imagePath: "/tmp/annotated.png",
            annotations: annotations
        )
        #expect(formatted.contains("Attached annotated image: /tmp/annotated.png"))
        #expect(formatted.contains("1. [Pin] Tighten padding here"))
        #expect(formatted.contains("2. [Box] Align card edges"))
    }

    // MARK: - Quick Commands Bidirectional Store

    @MainActor
    @Test func quickCommandsStoreUpsertsDeletesAndRoundTripsDictionary() {
        let suiteName = "QuickCommandsStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = QuickCommandsStore(defaults: defaults)
        #expect(!store.commands.isEmpty)

        let custom = RemoteQuickCommand(
            id: "custom-deploy-check",
            title: "Check Health",
            body: "curl -i http://localhost/api/health",
            kind: .terminal,
            autoEnter: false
        )
        #expect(store.upsert(custom))
        let dict = custom.dictionary
        let decoded = RemoteQuickCommand.fromDictionary(dict)
        #expect(decoded == custom)
        #expect(store.delete(id: "custom-deploy-check"))
        #expect(!store.commands.contains(where: { $0.id == "custom-deploy-check" }))
    }
}
