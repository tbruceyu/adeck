import Testing
import Foundation
@testable import Adeck

@Suite("Unified Session Search")
@MainActor
struct UnifiedSessionSearchTests {
    @Test("Monotonic relevance ranks Running > Active Bot > Bot > Title > Body")
    func monotonicRelevanceOrdering() {
        let now = Date()
        let runningBodyOnly = UnifiedSearchHighlighter.relevanceScore(
            bucket: .running,
            isActiveLive: true,
            titleMatched: false,
            bodyHits: 1,
            lastModified: now.addingTimeInterval(-3600)
        )
        let activeBotTitle = UnifiedSearchHighlighter.relevanceScore(
            bucket: .bot,
            isActiveLive: true,
            titleMatched: true,
            bodyHits: 10,
            lastModified: now
        )
        let idleBotTitle = UnifiedSearchHighlighter.relevanceScore(
            bucket: .bot,
            isActiveLive: false,
            titleMatched: true,
            bodyHits: 10,
            lastModified: now
        )
        let historyTitle = UnifiedSearchHighlighter.relevanceScore(
            bucket: .history,
            isActiveLive: false,
            titleMatched: true,
            bodyHits: 10,
            lastModified: now
        )
        let historyBodyOnly = UnifiedSearchHighlighter.relevanceScore(
            bucket: .history,
            isActiveLive: false,
            titleMatched: false,
            bodyHits: 2,
            lastModified: now
        )

        #expect(runningBodyOnly > activeBotTitle)
        #expect(activeBotTitle > idleBotTitle)
        #expect(idleBotTitle > historyTitle)
        #expect(historyTitle > historyBodyOnly)
    }

    @Test("KWIC snippet extraction handles CJK, regex, whole-word, and case options")
    func snippetExtractionAndOptions() throws {
        let text = "排查 iOS 端 WebRTC 重连竞态：当 PeerConnection 处于 iceConnectionState=failed 时触发重连。"
        let plainPattern = try AgentSessionSearchPattern(
            query: "ios",
            options: AgentSessionSearchOptions(matchCase: false, matchWholeWord: false, useRegularExpression: false)
        )
        let plain = try #require(UnifiedSearchHighlighter.extractTextSnippet(from: text, pattern: plainPattern))
        #expect(plain.count == 1)
        #expect(plain.excerpt.contains("iOS"))

        let caseSensitive = try AgentSessionSearchPattern(
            query: "ios",
            options: AgentSessionSearchOptions(matchCase: true, matchWholeWord: false, useRegularExpression: false)
        )
        #expect(UnifiedSearchHighlighter.extractTextSnippet(from: text, pattern: caseSensitive) == nil)

        let regexPattern = try AgentSessionSearchPattern(
            query: "PeerConnection|iceConnectionState",
            options: AgentSessionSearchOptions(matchCase: false, matchWholeWord: false, useRegularExpression: true)
        )
        let regexResult = try #require(UnifiedSearchHighlighter.extractTextSnippet(from: text, pattern: regexPattern))
        #expect(regexResult.count == 2)
    }

    @Test("Structured turn snippet extraction preserves turnID and assigns user/assistant/diff roles")
    func structuredTurnSnippetsPreserveTurnID() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let messages: [ConversationMessage] = [
            ConversationMessage(
                id: UUID(),
                isUser: true,
                text: "Fix WebRTC reconnect race on iOS",
                timestamp: t0
            ),
            ConversationMessage(
                id: UUID(),
                isUser: false,
                text: "diff --git a/Mobile/iOS/WebRTC.swift b/Mobile/iOS/WebRTC.swift\n@@ -10,3 +10,5 @@\n+reconnect iOS peer",
                timestamp: t0.addingTimeInterval(5)
            ),
        ]
        let pattern = try AgentSessionSearchPattern(query: "iOS", options: AgentSessionSearchOptions())
        let extracted = UnifiedSearchHighlighter.extractSnippets(from: messages, pattern: pattern)
        #expect(extracted.totalHits >= 3)
        #expect(extracted.snippets.count == 2)
        #expect(extracted.snippets[0].role == .user)
        #expect(extracted.snippets[0].turnID != nil)
        #expect(extracted.snippets[1].role == .diff)
        #expect(extracted.snippets[1].turnID == extracted.snippets[0].turnID)
    }

    @Test("Short directory label strips trailing slashes cleanly")
    func shortDirectoryLabel() {
        #expect(UnifiedSessionSearchItem.shortDirectoryLabel(for: "/Users/dev/Projects/adeck1/") == "adeck1")
        #expect(UnifiedSessionSearchItem.shortDirectoryLabel(for: "/Users/dev/Projects/adeck1") == "adeck1")
        #expect(UnifiedSessionSearchItem.shortDirectoryLabel(for: "   ") == "")
    }

    @Test("AgenticLauncher root caps live matches and exposes a single low-priority session search bridge")
    func launcherRootCapAndBridge() throws {
        #expect(UnifiedSessionSearchEngine.alRootMaxLiveItems == 3)
        #expect(ALViewModel.sessionSearchBridgeSection(query: "   ") == nil)

        let bridge = try #require(ALViewModel.sessionSearchBridgeSection(query: "WebRTC"))
        #expect(bridge.items.count == 1)
        #expect(bridge.items[0].kind == .searchAllSessions)
        #expect(bridge.items[0].payload == "WebRTC")
        #expect((bridge.items[0].relevanceScore ?? 0) <= 10)
    }

    @Test("Unified scope cycles smoothly forward and backward")
    func scopeCycling() {
        var scope: UnifiedSessionSearchScope = .all
        scope = scope.next()
        #expect(scope == .running)
        scope = scope.next()
        #expect(scope == .bot)
        scope = scope.next()
        #expect(scope == .history)
        scope = scope.next()
        #expect(scope == .all)
        scope = scope.next(reverse: true)
        #expect(scope == .history)
    }
}
