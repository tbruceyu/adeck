import AppKit
import Foundation
import Testing
@testable import Adeck

@Suite("Conversation Turn Quick-Review Rail")
struct ConversationTurnReviewRailTests {
    @Test("maps rendered suffix turn index to global index when earlier turns are hidden")
    func globalActiveIndexAccountsForHiddenTurns() {
        #expect(
            ConversationTurnReviewLayout.globalActiveIndex(
                renderedIndex: 0,
                totalCount: 100,
                renderedCount: 40
            ) == 60
        )
        #expect(
            ConversationTurnReviewLayout.globalActiveIndex(
                renderedIndex: 39,
                totalCount: 100,
                renderedCount: 40
            ) == 99
        )
        #expect(
            ConversationTurnReviewLayout.globalActiveIndex(
                renderedIndex: nil,
                totalCount: 12,
                renderedCount: 12
            ) == 11
        )
        #expect(
            ConversationTurnReviewLayout.globalActiveIndex(
                renderedIndex: 0,
                totalCount: 0,
                renderedCount: 0
            ) == nil
        )
    }

    @Test("dashSlots keeps 1-to-1 slots for small sessions and compresses large sessions to bounded O(1) slots")
    func dashSlotsCompressesLargeSessions() {
        let small = ConversationTurnReviewLayout.dashSlots(totalCount: 6, activeIndex: 4, maxDashes: 32)
        #expect(small.count == 6)
        #expect(small.map(\.targetTurnIndex) == [0, 1, 2, 3, 4, 5])
        #expect(small.filter(\.isActive).map(\.id) == [4])

        let large = ConversationTurnReviewLayout.dashSlots(totalCount: 200, activeIndex: 199, maxDashes: 32)
        #expect(large.count == 32)
        #expect(large.first?.targetTurnIndex == 0)
        #expect(large.last?.targetTurnIndex == 199)
        #expect(large.filter(\.isActive).map(\.id) == [31])
    }

    @Test("precomputed review entries compact multiline prompts and fall back cleanly when prompt is missing")
    func buildsCompactReviewEntries() {
        let t1 = AgentConversationTurn(
            id: "turn-1",
            turnID: "turn-1",
            prompt: ConversationMessage(id: UUID(), isUser: true, text: "  Fix   login\n\nredirect bug  ", turnID: "turn-1"),
            responses: [],
            tools: [],
            diffs: [],
            startedAt: nil
        )
        let t2 = AgentConversationTurn(
            id: "turn-2",
            turnID: "turn-2",
            prompt: nil,
            responses: [ConversationMessage(id: UUID(), isUser: false, text: "Applied fix cleanly.", turnID: "turn-2")],
            tools: [],
            diffs: [],
            startedAt: nil
        )
        let entries = ConversationTurnReviewEntry.entries(from: [t1, t2])
        #expect(entries.count == 2)
        #expect(entries[0].ordinal == 1)
        #expect(entries[0].title == "Fix login redirect bug")
        #expect(entries[0].copyablePrompt == "Fix   login\n\nredirect bug")
        #expect(entries[1].ordinal == 2)
        #expect(entries[1].title == "Applied fix cleanly.")
        #expect(entries[1].copyablePrompt == nil)
    }

    @Test("review entries extract clean assistant response snippets and timestamps for hover cards")
    func extractsAssistantSnippetsAndTimestamps() {
        let started = Date(timeIntervalSince1970: 1_700_000_000)
        let ended = started.addingTimeInterval(42)
        let turn = AgentConversationTurn(
            id: "turn-1",
            turnID: "turn-1",
            prompt: ConversationMessage(id: UUID(), isUser: true, text: "DCS 智能派遣是什么", turnID: "turn-1"),
            responses: [
                ConversationMessage(
                    id: UUID(),
                    isUser: false,
                    text: "## 核心原理\n- **DCS** = `Destination Control System`\n```swift\nlet ignored = true\n```",
                    turnID: "turn-1"
                ),
            ],
            tools: [],
            diffs: [],
            startedAt: started,
            endedAt: ended
        )
        let entries = ConversationTurnReviewEntry.entries(from: [turn])
        #expect(entries.count == 1)
        #expect(entries[0].title == "DCS 智能派遣是什么")
        #expect(entries[0].snippet == "核心原理 • DCS = Destination Control System let ignored = true")
        #expect(entries[0].timestamp == ended)
    }

    @Test("continuous hover slot lookup maps every vertical coordinate with zero dead gaps")
    func continuousHoverSlotIndexAndCardOffset() {
        #expect(ConversationTurnReviewLayout.slotIndex(forY: 0, slotCount: 5, slotPitch: 10, topPadding: 6) == 0)
        #expect(ConversationTurnReviewLayout.slotIndex(forY: 6, slotCount: 5, slotPitch: 10, topPadding: 6) == 0)
        #expect(ConversationTurnReviewLayout.slotIndex(forY: 15.9, slotCount: 5, slotPitch: 10, topPadding: 6) == 0)
        #expect(ConversationTurnReviewLayout.slotIndex(forY: 16.0, slotCount: 5, slotPitch: 10, topPadding: 6) == 1)
        #expect(ConversationTurnReviewLayout.slotIndex(forY: 999, slotCount: 5, slotPitch: 10, topPadding: 6) == 4)
        #expect(ConversationTurnReviewLayout.slotIndex(forY: 10, slotCount: 0, slotPitch: 10, topPadding: 6) == nil)

        let topOffset = ConversationTurnReviewLayout.previewCardOffsetY(
            forSlotIndex: 0,
            slotCount: 5,
            slotPitch: 10,
            topPadding: 6,
            bottomPadding: 6
        )
        let midOffset = ConversationTurnReviewLayout.previewCardOffsetY(
            forSlotIndex: 2,
            slotCount: 5,
            slotPitch: 10,
            topPadding: 6,
            bottomPadding: 6
        )
        let bottomOffset = ConversationTurnReviewLayout.previewCardOffsetY(
            forSlotIndex: 4,
            slotCount: 5,
            slotPitch: 10,
            topPadding: 6,
            bottomPadding: 6
        )
        #expect(topOffset == -20)
        #expect(midOffset == 0)
        #expect(bottomOffset == 20)
    }

    @MainActor
    @Test("embedded tool session increments turn jump token when re-targeting the same session")
    func embeddedToolSessionIncrementsTurnJumpToken() {
        let record = AgentSessionRecord(
            id: "session-1",
            source: AgentSource(id: "agy", displayName: "Antigravity", colorHex: nil),
            title: "Session 1",
            transcriptPath: "/tmp/nonexistent-session-1.jsonl",
            lastModified: Date(timeIntervalSince1970: 1_700_000_000),
            isRunning: false
        )
        let tab = EmbeddedToolTabSession(
            kind: .agentSessionDetail,
            deduplicationKey: "agentSession:session-1",
            title: "Session 1"
        )
        #expect(tab.agentSessionTurnJumpToken == 0)

        tab.configureAgentSessionDetail(EmbeddedAgentSessionPayload(
            record: record,
            workingDirectory: "/tmp",
            initialSearchQuery: "",
            initialSearchOptions: AgentSessionSearchOptions(),
            initialScrollToTurnID: "turn-5"
        ))
        #expect(tab.agentSessionTurnJumpToken == 1)
        #expect(tab.agentSessionPayload?.initialScrollToTurnID == "turn-5")

        // Clicking the same turn again or a different turn must still advance the token.
        tab.configureAgentSessionDetail(EmbeddedAgentSessionPayload(
            record: record,
            workingDirectory: "/tmp",
            initialSearchQuery: "",
            initialSearchOptions: AgentSessionSearchOptions(),
            initialScrollToTurnID: "turn-5"
        ))
        #expect(tab.agentSessionTurnJumpToken == 2)

        tab.updateAgentSessionNavigation(
            searchQuery: "",
            searchOptions: AgentSessionSearchOptions(),
            scrollToTurnID: "turn-9"
        )
        #expect(tab.agentSessionTurnJumpToken == 3)
        #expect(tab.agentSessionPayload?.initialScrollToTurnID == "turn-9")
    }

    @MainActor
    @Test("WincConversationContainerNSView preserves pending turn flash until window mount and first frame")
    func conversationViewDefersPromptFlashUntilMounted() async throws {
        let doc = WincConversationDocument(
            baseDirectory: nil,
            items: [
                WincConversationItem(
                    id: "t1:prompt",
                    turnID: "t1",
                    spacingTop: 0,
                    payload: .userBubble(
                        text: "First prompt",
                        copyText: "First prompt",
                        timestamp: "",
                        expandLabel: "",
                        copied: false,
                        attachments: []
                    )
                ),
                WincConversationItem(
                    id: "t1:resp",
                    turnID: "t1",
                    spacingTop: 14,
                    payload: .assistantMarkdown(
                        markdown: String(repeating: "Response line with enough text to scroll.\n\n", count: 25),
                        copyMarkdown: "",
                        fontScale: 1.0,
                        expandLabel: "",
                        footerMeta: ""
                    )
                ),
                WincConversationItem(
                    id: "t2:prompt",
                    turnID: "t2",
                    spacingTop: 28,
                    payload: .userBubble(
                        text: "Target prompt to flash",
                        copyText: "Target prompt to flash",
                        timestamp: "",
                        expandLabel: "",
                        copied: false,
                        attachments: []
                    )
                ),
            ]
        )

        let view = WincConversationContainerNSView(fontSize: 13.5)
        // Initial configure while unmounted (zero bounds, window == nil).
        view.configure(
            document: doc,
            documentRevision: 1,
            isDark: true,
            searchQuery: "",
            searchOptions: AgentSessionSearchOptions(),
            activeSearchMatchIndex: nil,
            searchScrollToken: 0,
            scrollToBottomToken: 0,
            scrollToTurnID: "t2",
            scrollToTurnToken: 1,
            initialScrollToBottom: false,
            isPinnedToBottom: false,
            preserveAnchorOnPrepend: false,
            onScrollMetricsChange: nil,
            onActiveTurnIndexChange: nil,
            onSearchStateChange: nil,
            onAction: nil,
            contextMenuBuilder: nil
        )
        #expect(view.promptFlashIsActiveOrPendingForTesting)

        // Resize and bump doc revision BEFORE attaching to a window: pending flash must survive.
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        view.configure(
            document: doc,
            documentRevision: 2,
            isDark: true,
            searchQuery: "",
            searchOptions: AgentSessionSearchOptions(),
            activeSearchMatchIndex: nil,
            searchScrollToken: 0,
            scrollToBottomToken: 0,
            scrollToTurnID: "t2",
            scrollToTurnToken: 1,
            initialScrollToBottom: false,
            isPinnedToBottom: false,
            preserveAnchorOnPrepend: false,
            onScrollMetricsChange: nil,
            onActiveTurnIndexChange: nil,
            onSearchStateChange: nil,
            onAction: nil,
            contextMenuBuilder: nil
        )
        #expect(view.promptFlashIsActiveOrPendingForTesting)

        // Attach to window and lay out; wait briefly for deferred post-first-frame flash.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView?.addSubview(view)
        window.layoutIfNeeded()
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(120))

        let expectedRect = view.controller.conversationTurnPromptRect(forTurnID: "t2")
        #expect(expectedRect != nil)
        #expect(view.promptFlashIsActiveOrPendingForTesting)
        if let expectedRect {
            #expect(abs(view.promptFlashFrameForTesting.origin.x - expectedRect.origin.x) < 1.0)
            #expect(abs(view.promptFlashFrameForTesting.origin.y - expectedRect.origin.y) < 1.0)
            #expect(abs(view.promptFlashFrameForTesting.width - expectedRect.width) < 1.0)
            #expect(abs(view.promptFlashFrameForTesting.height - expectedRect.height) < 1.0)
        }
        view.teardown()
    }

    @MainActor
    @Test("WincConversationContainerNSView restores full viewport surface after hidden update and scroll")
    func conversationViewRestoresFullSurfaceAfterHiddenUpdateAndReclaim() throws {
        func makeDoc(replyCount: Int) -> WincConversationDocument {
            var items: [WincConversationItem] = [
                WincConversationItem(
                    id: "t1:prompt",
                    turnID: "t1",
                    spacingTop: 0,
                    payload: .userBubble(
                        text: "Check pending tasks",
                        copyText: "Check pending tasks",
                        timestamp: "",
                        expandLabel: "",
                        copied: false,
                        attachments: []
                    )
                ),
            ]
            for i in 0..<replyCount {
                items.append(
                    WincConversationItem(
                        id: "t\(i + 1):resp",
                        turnID: "t\(i + 1)",
                        spacingTop: 14,
                        payload: .assistantMarkdown(
                            markdown: String(repeating: "Detailed assistant response paragraph \(i).\n\n", count: 14),
                            copyMarkdown: "",
                            fontScale: 1.0,
                            expandLabel: "",
                            footerMeta: ""
                        )
                    )
                )
            }
            return WincConversationDocument(baseDirectory: nil, items: items)
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let slot = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        let view = WincConversationContainerNSView(fontSize: 13.5)
        view.frame = slot.bounds
        slot.addSubview(view)
        window.contentView?.addSubview(slot)

        view.configure(
            document: makeDoc(replyCount: 1),
            documentRevision: 1,
            isDark: true,
            searchQuery: "",
            searchOptions: AgentSessionSearchOptions(),
            activeSearchMatchIndex: nil,
            searchScrollToken: 0,
            scrollToBottomToken: 0,
            scrollToTurnID: nil,
            scrollToTurnToken: 0,
            initialScrollToBottom: true,
            isPinnedToBottom: true,
            preserveAnchorOnPrepend: false,
            onScrollMetricsChange: nil,
            onActiveTurnIndexChange: nil,
            onSearchStateChange: nil,
            onAction: nil,
            contextMenuBuilder: nil
        )
        window.layoutIfNeeded()
        window.displayIfNeeded()

        let scale = window.backingScaleFactor
        let expectedW = Int(UInt32(Float(700) * Float(scale)))
        let expectedH = Int(UInt32(Float(500) * Float(scale)))
        let initialSize = view.renderedSurfacePixelSizeForTesting
        #expect(initialSize.width == expectedW)
        #expect(initialSize.height == expectedH)

        // Hide ancestor slot (simulating switching from Bot to Terminal tab):
        // buffers are reclaimed and controller shrinks to 1x1.
        slot.isHidden = true
        let hiddenSize = view.renderedSurfacePixelSizeForTesting
        #expect(hiddenSize.width == 0)
        #expect(hiddenSize.height == 0)

        // While hidden, a new Bot reply arrives and triggers auto-scroll to bottom.
        // This must NOT allocate a poisoned 1x1 IOSurface offscreen.
        view.configure(
            document: makeDoc(replyCount: 2),
            documentRevision: 2,
            isDark: true,
            searchQuery: "",
            searchOptions: AgentSessionSearchOptions(),
            activeSearchMatchIndex: nil,
            searchScrollToken: 0,
            scrollToBottomToken: 0,
            scrollToTurnID: nil,
            scrollToTurnToken: 0,
            initialScrollToBottom: true,
            isPinnedToBottom: true,
            preserveAnchorOnPrepend: false,
            onScrollMetricsChange: nil,
            onActiveTurnIndexChange: nil,
            onSearchStateChange: nil,
            onAction: nil,
            contextMenuBuilder: nil
        )
        let stillHiddenSize = view.renderedSurfacePixelSizeForTesting
        #expect(stillHiddenSize.width == 0)
        #expect(stillHiddenSize.height == 0)

        // Unhide slot (switching back to Bot): full viewport surface must restore immediately.
        slot.isHidden = false
        let restoredSize = view.renderedSurfacePixelSizeForTesting
        #expect(restoredSize.width == expectedW)
        #expect(restoredSize.height == expectedH)

        // Simulate background memory-pressure reclaim while visible, followed by a
        // direct scroll/interaction render before `restoreRenderBuffersIfNeeded()`:
        // the canvas must self-heal to full viewport dimensions rather than 1x1.
        #expect(view.reclaimOffscreenRenderBuffers())
        #expect(view.renderedSurfacePixelSizeForTesting == (0, 0))
        view.scrollToBottom(animated: false)
        let healedSize = view.renderedSurfacePixelSizeForTesting
        #expect(healedSize.width == expectedW)
        #expect(healedSize.height == expectedH)

        view.teardown()
    }
}
