import AdeckCore
import AppKit
import Combine
import Foundation
import GhosttyKit
import SwiftUI
import Testing
@testable import Adeck

private final class ALNotificationCapture: @unchecked Sendable {
    var userInfo: [AnyHashable: Any]?
}

@Suite
struct ALTerminalResultsTests {
    private func item(_ id: String, command: String, score: Int? = nil) -> ALItem {
        ALItem(
            id: id,
            kind: .command,
            title: command,
            subtitle: "Command",
            systemImage: "terminal",
            accentColor: .blue,
            payload: command,
            relevanceScore: score
        )
    }

    @Test
    func rootProjectionShowsDirectCommandFirstAndBestHistorySecond() throws {
        let primary = [
            ALSection(id: "Command", title: "Command", items: [item("command", command: "git st")]),
        ]
        let heavy = [
            ALSection(id: "Command History", title: "History", items: [
                ALItem(
                    id: "history-1",
                    kind: .command,
                    title: "git status",
                    subtitle: "Command History",
                    systemImage: "clock.arrow.circlepath",
                    accentColor: .blue,
                    payload: "git status",
                    relevanceScore: 89_000
                ),
                ALItem(
                    id: "history-2",
                    kind: .command,
                    title: "git stash",
                    subtitle: "Command History",
                    systemImage: "clock.arrow.circlepath",
                    accentColor: .blue,
                    payload: "git stash",
                    relevanceScore: 88_000
                ),
            ]),
            ALSection(id: "Completions", title: "Completions", items: [
                item("completion-1", command: "git-stage"),
            ]),
        ]

        let section = try #require(ALTerminalResults.section(primary: primary, heavy: heavy))

        #expect(section.id == "Terminal")
        #expect(section.items.map(\.payload) == ["git st", "git status"])
        #expect(section.items.map(\.systemImage) == ["terminal", "clock.arrow.circlepath"])
    }

    @Test
    func exactHistoryMatchPreservesTerminalIconAndInheritsRankScore() throws {
        let primary = [
            ALSection(id: "Command", title: "Command", items: [
                item("command", command: "ls", score: 0),
            ]),
        ]
        let heavy = [
            ALSection(id: "Command History", title: "Command History", items: [
                ALItem(
                    id: "root-command-history:ls",
                    kind: .command,
                    title: "ls",
                    subtitle: "Command History",
                    systemImage: "clock.arrow.circlepath",
                    accentColor: .blue,
                    payload: "ls",
                    relevanceScore: 100_000
                ),
                ALItem(
                    id: "root-command-history:ls -la",
                    kind: .command,
                    title: "ls -la",
                    subtitle: "Command History",
                    systemImage: "clock.arrow.circlepath",
                    accentColor: .blue,
                    payload: "ls -la",
                    relevanceScore: 89_900
                ),
            ]),
        ]

        let section = try #require(ALTerminalResults.section(primary: primary, heavy: heavy))
        #expect(section.items.map(\.payload) == ["ls", "ls -la"])
        #expect(section.items[0].id == "command")
        #expect(section.items[0].systemImage == "terminal")
        #expect(section.items[0].relevanceScore == 100_000)
        #expect(section.items[1].systemImage == "clock.arrow.circlepath")
    }

    @Test
    func candidateListRetainsRankedSourcesAndDeduplicatesCommands() {
        let duplicate = item("completion-duplicate", command: "git status")
        let primary = [
            ALSection(id: "Command", title: "Command", items: [item("command", command: "git st")]),
        ]
        let heavy = [
            ALSection(id: "Command History", title: "History", items: [
                item("history", command: "git status"),
            ]),
            ALSection(id: "Applications", title: "Applications", items: [
                item("unrelated", command: "GitHub Desktop"),
            ]),
            ALSection(id: "Completions", title: "Completions", items: [
                duplicate,
                item("completion", command: "git-stage"),
            ]),
        ]

        let candidates = ALTerminalResults.candidates(primary: primary, heavy: heavy)

        #expect(candidates.map(\.payload) == ["git st", "git status", "git-stage"])
    }

    @Test
    func historyRankingPrioritizesMostRecentlyUsedOverShorterMatches() {
        let commands = [
            "git commit -m \"build repo and check all stats\"",
            "adb shell am broadcast -a com.example.ACTION --es key value",
            "rg LiveBroadcastController",
            "history | grep broadcast",
        ]

        let ranked = ALTerminalResults.rankHistoryCommands(commands, query: "broadcast")

        #expect(ranked.map(\.command) == [
            "adb shell am broadcast -a com.example.ACTION --es key value",
            "rg LiveBroadcastController",
            "history | grep broadcast",
            "git commit -m \"build repo and check all stats\"",
        ])
    }

    @Test
    func candidatesPreserveHistoryRecencyOverRelevanceScoreAndPathCompletions() throws {
        let recentLong = "adb shell am broadcast -a com.example.ACTION --es key value"
        let recentSubstring = "rg LiveBroadcastController"
        let olderShort = "history | grep broadcast"
        let subsequence = "git commit -m \"build repo and check all stats\""

        let heavy = [
            ALSection(id: "Command History", title: "Command History", items: [
                item(
                    "root-command-history:\(recentLong)",
                    command: recentLong,
                    score: QPSearch.score(query: "broadcast", candidate: recentLong)
                ),
                item(
                    "root-command-history:\(recentSubstring)",
                    command: recentSubstring,
                    score: QPSearch.score(query: "broadcast", candidate: recentSubstring)
                ),
                item(
                    "root-command-history:\(olderShort)",
                    command: olderShort,
                    score: QPSearch.score(query: "broadcast", candidate: olderShort)
                ),
                item(
                    "root-command-history:\(subsequence)",
                    command: subsequence,
                    score: QPSearch.score(query: "broadcast", candidate: subsequence)
                ),
            ]),
            ALSection(id: "Completions", title: "Completions", items: [
                item(
                    "completion:broadcastd",
                    command: "broadcastd",
                    score: QPSearch.score(query: "broadcast", candidate: "broadcastd")
                ),
            ]),
        ]

        let candidates = ALTerminalResults.candidates(primary: [], heavy: heavy)
        #expect(candidates.map(\.payload) == [
            recentLong,
            recentSubstring,
            olderShort,
            "broadcastd",
            subsequence,
        ])

        let section = try #require(ALTerminalResults.section(primary: [], heavy: heavy))
        #expect(section.items.map(\.payload) == [recentLong])
    }

    @Test
    func retainedHeavySectionsPreservesHistoryRecencyWhileTyping() throws {
        let recentLong = "adb shell am broadcast -a com.example.ACTION --es key value"
        let olderShort = "history | grep broadcast"
        let previousHeavy = [
            ALSection(id: "Command History", title: "Command History", items: [
                item("root-command-history:\(recentLong)", command: recentLong, score: 79_940),
                item("root-command-history:\(olderShort)", command: olderShort, score: 79_976),
            ]),
        ]

        let retained = ALTerminalResults.retainedHeavySections(
            from: previousHeavy,
            query: "broadcast",
            includeCompletions: false,
            completionPrefix: "broadcast"
        )

        let history = try #require(retained.first(where: { $0.id == "Command History" }))
        #expect(history.items.map(\.payload) == [recentLong, olderShort])
    }

    @Test
    func exactApplicationRanksBeforeFuzzyTerminalHistory() {
        let terminal = ALSection(
            id: "Terminal",
            title: "Terminal",
            items: [item("history", command: "adb install doubao.apk", score: 19_980)]
        )
        let applications = ALSection(
            id: "Applications",
            title: "Applications",
            items: [item("doubao", command: "豆包", score: 100_000)]
        )

        let sorted = ALSectionRanking.sorted([terminal, applications], query: "doubao")

        #expect(sorted.map(\.id) == ["Applications", "Terminal"])
    }

    @Test
    func noCommandSourceProducesNoTerminalSection() {
        let unrelated = ALSection(
            id: "Applications",
            title: "Applications",
            items: [item("app", command: "Terminal")]
        )

        #expect(ALTerminalResults.section(primary: [], heavy: [unrelated]) == nil)
    }

    @Test
    func retainedHeavySectionsKeepsStillMatchingHistoryWithUpdatedScore() throws {
        let curlCommand = "curl --url 'https://mpvideo.qpic.cn/0bf2h4abcaaatyaefcpwwfqfap6dce7qaeia.f100ffff'"
        let previousHeavy = [
            ALSection(id: "Command History", title: "Command History", items: [
                item("root-command-history:\(curlCommand)", command: curlCommand, score: 19_000),
                item("root-command-history:echo foo", command: "echo foo", score: 18_000),
            ]),
        ]

        let retained = ALTerminalResults.retainedHeavySections(
            from: previousHeavy,
            query: "ffffffff",
            includeCompletions: true,
            completionPrefix: "ffffffff"
        )

        let history = try #require(retained.first(where: { $0.id == "Command History" }))
        #expect(history.items.map(\.payload) == [curlCommand])
        #expect(history.items.first?.relevanceScore == QPSearch.score(query: "ffffffff", candidate: curlCommand))
    }

    @Test
    func retainedHeavySectionsDropsHistoryOnEmptyQuery() {
        let previousHeavy = [
            ALSection(id: "Command History", title: "Command History", items: [
                item("root-command-history:git status", command: "git status", score: 80_000),
            ]),
        ]

        let retained = ALTerminalResults.retainedHeavySections(
            from: previousHeavy,
            query: "   ",
            includeCompletions: false,
            completionPrefix: ""
        )

        #expect(retained.isEmpty)
    }

    @Test
    func retainedHeavySectionsFiltersCompletionsByPrefixAndFlag() throws {
        let previousHeavy = [
            ALSection(id: "Completions", title: "Completions", items: [
                item("completion:git", command: "git", score: 90_000),
                item("completion:git-lfs", command: "git-lfs", score: 89_993),
                item("completion:grep", command: "grep", score: 89_996),
            ]),
        ]

        let retained = ALTerminalResults.retainedHeavySections(
            from: previousHeavy,
            query: "git",
            includeCompletions: true,
            completionPrefix: "git"
        )
        let completions = try #require(retained.first(where: { $0.id == "Completions" }))
        #expect(completions.items.map(\.payload) == ["git-lfs"])

        let disabled = ALTerminalResults.retainedHeavySections(
            from: previousHeavy,
            query: "git",
            includeCompletions: false,
            completionPrefix: "git"
        )
        #expect(disabled.isEmpty)
    }

    @Test
    @MainActor
    func typingAdditionalCharacterKeepsMatchingTerminalSectionWithoutFlicker() throws {
        let viewModel = ALViewModel()
        let curlCommand = "curl --url 'https://mpvideo.qpic.cn/0bf2h4abcaaatyaefcpwwfqfap6dce7qaeia.f100ffff'"
        viewModel.lastHeavySections = [
            ALSection(id: "Command History", title: "Command History", items: [
                ALItem(
                    id: "root-command-history:\(curlCommand)",
                    kind: .command,
                    title: curlCommand,
                    subtitle: "Run in Terminal",
                    systemImage: "clock.arrow.circlepath",
                    accentColor: .blue,
                    payload: curlCommand,
                    relevanceScore: QPSearch.score(query: "fffffff", candidate: curlCommand)
                ),
            ]),
        ]

        viewModel.query = "ffffffff"
        let firstTerminal = try #require(viewModel.sections.first(where: { $0.id == "Terminal" }))
        #expect(firstTerminal.items.map(\.payload) == [curlCommand])

        viewModel.query = "fffffffff"
        let secondTerminal = try #require(viewModel.sections.first(where: { $0.id == "Terminal" }))
        #expect(secondTerminal.items.map(\.payload) == [curlCommand])

        // Re-running refresh() for the same query (e.g. live session update)
        // must also keep the Terminal section intact.
        viewModel.refresh()
        let refreshedTerminal = try #require(viewModel.sections.first(where: { $0.id == "Terminal" }))
        #expect(refreshedTerminal.items.map(\.payload) == [curlCommand])

        // Typing a non-matching query immediately drops the stale history match.
        viewModel.query = "zzzzzzzzz"
        #expect(viewModel.sections.first(where: { $0.id == "Terminal" }) == nil)

        // Clearing the query never shows a stale Terminal section.
        viewModel.query = ""
        #expect(viewModel.sections.first(where: { $0.id == "Terminal" }) == nil)
    }

    @Test
    @MainActor
    func commandModeTypingKeepsMatchingHistoryAndFallsBackWhenUnmatched() throws {
        let viewModel = ALViewModel()
        viewModel.lastHeavySections = [
            ALSection(id: "Command History", title: "Command History", items: [
                item("root-command-history:echo status", command: "echo status", score: 89_000),
                item("root-command-history:echo stash", command: "echo stash", score: 88_000),
            ]),
        ]

        viewModel.query = "echo sta"
        let statusTerminal = try #require(viewModel.sections.first(where: { $0.id == "Terminal" }))
        #expect(statusTerminal.items.map(\.payload) == ["echo sta", "echo status"])

        viewModel.query = "echo stas"
        let stashTerminal = try #require(viewModel.sections.first(where: { $0.id == "Terminal" }))
        #expect(stashTerminal.items.map(\.payload) == ["echo stas", "echo stash"])

        viewModel.query = "echo stas --unknown"
        let fallbackTerminal = try #require(viewModel.sections.first(where: { $0.id == "Terminal" }))
        #expect(fallbackTerminal.items.map(\.id) == ["command"])
        #expect(fallbackTerminal.items.map(\.payload) == ["echo stas --unknown"])
    }

    @Test
    func fallbackAIRowDoesNotOutrankPrefixMatches() {
        let ai = ALSection(
            id: "AI",
            title: "AdeckDaemon",
            items: [ALItem(
                id: "agent",
                kind: .agentPrompt,
                title: "saf",
                subtitle: "AdeckDaemon",
                systemImage: "sparkles",
                accentColor: .purple,
                payload: "saf",
                relevanceScore: 0
            )]
        )
        let apps = ALSection(
            id: "Applications",
            title: "Applications",
            items: [ALItem(
                id: "app:/Applications/Safari.app",
                kind: .app,
                title: "Safari",
                subtitle: "Application",
                systemImage: "app.fill",
                accentColor: .gray,
                payload: "/Applications/Safari.app",
                relevanceScore: 89_994
            )]
        )

        let sorted = ALSectionRanking.sorted([ai, apps], query: "saf")
        #expect(sorted.map(\.id) == ["Applications", "AI"])
    }

    @Test
    func commandDetectorDoesNotMisclassifyNaturalLanguageOperators() {
        #expect(!ALCommandDetector.isLikelyCommand("compare A & B"))
        #expect(!ALCommandDetector.isLikelyCommand("why is x > 5?"))
        #expect(!ALCommandDetector.isLikelyCommand("explain `foo` in swift"))
        #expect(ALCommandDetector.isLikelyCommand("echo hello | grep h"))
        #expect(ALCommandDetector.isLikelyCommand("FOO=bar ls -la"))
        #expect(ALCommandDetector.isLikelyCommand("true && false"))
    }

    @Test
    func windowCoordinateConversionFlipsCocoaYToQuartz() {
        // Primary display 1000pt tall; visible frame y=50..975 (height 925, 25pt menu bar at top).
        let cocoaVisible = CGRect(x: 0, y: 50, width: 1600, height: 925)
        let axVisible = QPWindowCommands.axRect(fromCocoa: cocoaVisible, primaryHeight: 1000)
        #expect(axVisible.origin.x == 0)
        #expect(axVisible.origin.y == 25)
        #expect(axVisible.width == 1600)
        #expect(axVisible.height == 925)
    }

    @Test
    func calculatorSupportsPercentagesAndMathFunctions() throws {
        let pctAdd = try #require(ALCalculator.evaluate("200 + 15%"))
        #expect(pctAdd.display == "230")

        let pctOf = try #require(ALCalculator.evaluate("15% of 200"))
        #expect(pctOf.display == "30")

        let root = try #require(ALCalculator.evaluate("sqrt(144) + 3"))
        #expect(root.display == "15")
    }

    @Test
    func calcPlusSupportsDevConvertersAndPrefixCurrency() throws {
        let hex = try #require(QPCalcPlus.evaluate("255 to hex"))
        #expect(hex.display == "0xFF")

        let dec = try #require(QPCalcPlus.evaluate("0xff to dec"))
        #expect(dec.display == "255")

        let rgb = try #require(QPCalcPlus.evaluate("#3b82f6 to rgb"))
        #expect(rgb.display == "rgb(59, 130, 246)")

        let shortHex = try #require(QPCalcPlus.evaluate("#0f8"))
        #expect(shortHex.display == "rgb(0, 255, 136)")

        let hexBack = try #require(QPCalcPlus.evaluate("rgb(59, 130, 246) to hex"))
        #expect(hexBack.display == "#3B82F6")

        let hslBack = try #require(QPCalcPlus.evaluate("hsl(0, 100%, 50%)"))
        #expect(hslBack.display == "#FF0000")

        let ts = try #require(QPCalcPlus.evaluate("1700000000"))
        #expect(ts.display.contains("2023-11-"))

        let usd = try #require(QPCalcPlus.evaluate("$100 to eur"))
        #expect(usd.display.hasSuffix("EUR"))

        let duration = try #require(QPCalcPlus.evaluate("in 1.5 hours"))
        #expect(duration.value > Date().timeIntervalSince1970 + 5_000)
    }

    @Test
    func snippetPlaceholderEngineSupportsLocalDateTransformsAndCursor() {
        let fixed = Date(timeIntervalSince1970: 1_705_320_000) // 2024-01-15 12:00:00 UTC
        let tz = TimeZone(secondsFromGMT: 8 * 3_600)!
        let result = ALSnippetPlaceholderEngine.expand(
            "[{date}] {clipboard|trim} ({cursor})",
            clipboard: "  hello  ",
            now: fixed,
            timeZone: tz
        )
        #expect(result.text == "[2024-01-15] hello ()")
        #expect(result.cursorLeftSteps == 1)
    }

    @Test
    func quicklinkEscapesReservedQueryCharacters() throws {
        let link = QPQuicklink(name: "Google", destination: "https://example.com/search?q={query}", keyword: "g")
        let url = try #require(QPQuicklinks.resolvedURL(link, argument: "C++ & Swift=1"))
        #expect(url.absoluteString.contains("C%2B%2B"))
        #expect(url.absoluteString.contains("%26"))
        #expect(url.absoluteString.contains("%3D"))
    }

    @Test
    func searchMatchedCharacterOffsetsAndCodeBlockExtraction() {
        let offsets = QPSearch.matchedCharacterOffsets(query: "saf", candidate: "Safari")
        #expect(offsets == Set([0, 1, 2]))

        let md = """
        Run this:
        ```sh
        echo hi && ls -la
        ```
        And Python:
        ```python
        print(1)
        ```
        """
        let cmds = ALMarkdownCodeBlocks.extractShellCommands(from: md)
        #expect(cmds == ["echo hi && ls -la"])
    }

    @Test
    @MainActor
    func atMentionPickerSurfacesContextMentions() throws {
        let viewModel = ALViewModel()
        viewModel.query = "fix this @term"
        let mentions = try #require(viewModel.sections.first(where: { $0.id == "Mentions" }))
        #expect(mentions.items.map(\.title) == ["@terminal"])
    }

    @Test
    func commandDetectorHandlesRelativePathsAndProseCollisions() {
        #expect(ALCommandDetector.isLikelyCommand("./build.sh"))
        #expect(ALCommandDetector.isLikelyCommand("../scripts/run.sh"))
        #expect(ALCommandDetector.isLikelyCommand("who"))
        #expect(ALCommandDetector.isLikelyCommand("who -a"))
        #expect(ALCommandDetector.isLikelyCommand("who am i"))
        #expect(!ALCommandDetector.isLikelyCommand("what is the difference between A & B?"))
        #expect(!ALCommandDetector.isLikelyCommand("who is maintaining this project"))
        #expect(!ALCommandDetector.isLikelyCommand("write a swift function to sort numbers"))
    }
}

@Suite
@MainActor
struct ALDetailNavigationTests {
    private func commandCandidate(_ command: String) -> ALItem {
        ALItem(
            id: "command-candidate:\(command)",
            kind: .commandCompletion,
            title: command,
            subtitle: "Command History",
            systemImage: "clock.arrow.circlepath",
            accentColor: .blue,
            payload: command
        )
    }

    @Test
    func returnExecutesSelectedCommandCandidate() {
        let viewModel = ALViewModel()
        viewModel.query = "scrcpy"
        viewModel.page = .commandCandidates
        let command = "scrcpy -m 720 -b 2M --max-fps 60"
        let capture = ALNotificationCapture()
        let observer = NotificationCenter.default.addObserver(
            forName: .agenticLauncherRunCommand,
            object: nil,
            queue: .main
        ) { notification in
            capture.userInfo = notification.userInfo
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let result = viewModel.performPrimaryAction(for: commandCandidate(command))

        guard case .inserted = result else {
            Issue.record("Expected the command candidate to run in Launcher Terminal")
            return
        }
        #expect(capture.userInfo?["text"] as? String == command)
        #expect(capture.userInfo?["cwd"] as? String == viewModel.effectiveCwd)
        #expect(viewModel.page == .commandCandidates)
        #expect(viewModel.query == "scrcpy")
    }

    @Test
    func tabCompletesSelectedCommandCandidateWithoutRunning() {
        let viewModel = ALViewModel()
        viewModel.query = "scrcpy"
        viewModel.page = .commandCandidates
        let command = "scrcpy -m 720 -b 2M --max-fps 60"
        let capture = ALNotificationCapture()
        let observer = NotificationCenter.default.addObserver(
            forName: .agenticLauncherRunCommand,
            object: nil,
            queue: .main
        ) { notification in
            capture.userInfo = notification.userInfo
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        #expect(viewModel.acceptCommandCandidate(commandCandidate(command)))
        #expect(capture.userInfo == nil)
        #expect(viewModel.page == .root)
        #expect(viewModel.query == command)
    }

    @Test
    func tabDetailFollowsSelectedFeature() {
        let viewModel = ALViewModel()
        viewModel.query = "conversation"
        viewModel.selectedID = "conversations"

        #expect(viewModel.openSelectedDetail())
        #expect(viewModel.page == .conversations)
        #expect(viewModel.query.isEmpty)
    }

    @Test
    func commandDetailRequiresSelectedTerminalResult() {
        let viewModel = ALViewModel()
        viewModel.query = "clipboard"
        viewModel.selectedID = "clipboard-history"

        #expect(!viewModel.canOpenCommandCandidates)
        #expect(viewModel.openSelectedDetail())
        #expect(viewModel.page == .clipboard)
        #expect(viewModel.query.isEmpty)
    }

    @Test
    func aiPromptTabOpensConversationCategory() {
        let viewModel = ALViewModel()
        viewModel.query = "__adeck_no_such_command_4f2a__ explain this code"
        viewModel.selectedID = "agent"

        #expect(viewModel.openSelectedDetail())
        #expect(viewModel.page == .conversations)
        #expect(viewModel.query.isEmpty)
    }

    @Test
    func terminalDetailCarriesAndRestoresRootQuery() {
        let viewModel = ALViewModel()
        viewModel.query = "echo hello"
        viewModel.selectedID = "command"

        #expect(viewModel.canOpenCommandCandidates)
        #expect(viewModel.openSelectedDetail())
        #expect(viewModel.page == .commandCandidates)
        #expect(viewModel.query == "echo hello")

        viewModel.query = "echo hello world"
        viewModel.closePage()
        #expect(viewModel.page == .root)
        #expect(viewModel.query == "echo hello")
    }

    @Test
    func conversationDetailRestoresListFilter() {
        let viewModel = ALViewModel()
        let conversationID = UUID().uuidString.lowercased()
        viewModel.openPage(.conversations)
        viewModel.query = "build failure"

        viewModel.activeConversationID = conversationID
        #expect(viewModel.activeConversationID == conversationID)

        viewModel.activeConversationID = nil
        #expect(viewModel.page == .conversations)
        #expect(viewModel.query == "build failure")
    }

    @Test
    func conversationRowOpensOnlyWithPrimaryActionNotTab() {
        let viewModel = ALViewModel()
        let conversationID = UUID().uuidString.lowercased()
        let item = ALItem(
            id: "conversation:\(conversationID)",
            kind: .conversation,
            title: "AdeckDaemon Session",
            subtitle: "Done",
            systemImage: "checkmark.bubble",
            accentColor: .green,
            payload: conversationID
        )

        #expect(viewModel.performPrimaryAction(for: item) == .inserted)
        #expect(viewModel.activeConversationID == conversationID)
    }

    @Test
    func displayTitlePrefersExplicitAdeckDaemonTitleThenPreview() {
        let titled = AdeckDaemonConversationSummary(
            id: "conv-1",
            deviceID: "local",
            title: "  Deploy fix  ",
            preview: "Fallback preview",
            messageCount: 2,
            hasActiveRun: false,
            activeRunState: nil,
            adeckDaemonProjectID: nil,
            createdAt: nil,
            updatedAt: nil
        )
        #expect(ALViewModel.displayTitle(for: titled) == "Deploy fix")

        let untitled = AdeckDaemonConversationSummary(
            id: "conv-2",
            deviceID: "local",
            title: nil,
            preview: "First reply snippet",
            messageCount: 1,
            hasActiveRun: false,
            activeRunState: nil,
            adeckDaemonProjectID: nil,
            createdAt: nil,
            updatedAt: nil
        )
        #expect(ALViewModel.displayTitle(for: untitled) == "First reply snippet")
    }
}

@Suite
@MainActor
struct ALSearchEntryTests {
    @Test
    func searchEntriesCarryTheTypedQuery() throws {
        let section = try #require(ALViewModel.searchActionSection(
            query: "annual report & 预算",
            fileSearchEnabled: true
        ))

        #expect(section.items.map(\.id) == ["search-files-query", "google-search-query"])
        #expect(section.items.allSatisfy { $0.payload == "annual report & 预算" })
    }

    @Test
    func tabIntoFileSearchKeepsTheTypedQuery() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: QPKeys.featureFileSearch)
        defaults.set(true, forKey: QPKeys.featureFileSearch)
        defer {
            if let previous {
                defaults.set(previous, forKey: QPKeys.featureFileSearch)
            } else {
                defaults.removeObject(forKey: QPKeys.featureFileSearch)
            }
        }

        let viewModel = ALViewModel()
        viewModel.query = "quarterly plan"
        viewModel.selectedID = "search-files-query"

        #expect(viewModel.openSelectedDetail())
        #expect(viewModel.page == .fileSearch)
        #expect(viewModel.query == "quarterly plan")

        viewModel.query = "quarterly plan 2026"
        viewModel.closePage()
        #expect(viewModel.page == .root)
        #expect(viewModel.query == "quarterly plan")
    }

    @Test
    func tabIntoGoogleSearchKeepsTheTypedQuery() {
        let viewModel = ALViewModel()
        viewModel.query = "Swift URLComponents"
        viewModel.selectedID = "google-search-query"

        #expect(viewModel.openSelectedDetail())
        #expect(viewModel.page == .webSearch)
        #expect(viewModel.query == "Swift URLComponents")

        viewModel.query = "Swift URLComponents encoding"
        viewModel.closePage()
        #expect(viewModel.page == .root)
        #expect(viewModel.query == "Swift URLComponents")
    }

    @Test
    func googleSearchURLPreservesReservedAndUnicodeCharacters() throws {
        let url = try #require(QPDispatcher.googleSearchURL(for: "A&B 中文?"))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

        #expect(components.scheme == "https")
        #expect(components.host == "www.google.com")
        #expect(components.path == "/search")
        #expect(components.queryItems == [URLQueryItem(name: "q", value: "A&B 中文?")])
    }
}

@Suite(.serialized)
@MainActor
struct ALWorkingDirectoryTests {
    @Test
    func reopeningFollowsTheNewFocusedTerminalDirectory() {
        let viewModel = ALViewModel()
        viewModel.prepareIfNeeded(workspace: "/tmp/adeck-focused-first")
        #expect(viewModel.effectiveCwd == "/tmp/adeck-focused-first")

        viewModel.prepareIfNeeded(workspace: "/tmp/adeck-focused-second")
        #expect(viewModel.effectiveCwd == "/tmp/adeck-focused-second")
    }

    @Test
    func reopeningClearsThePreviousManualDirectory() {
        let viewModel = ALViewModel()
        viewModel.prepareIfNeeded(workspace: "/tmp/adeck-focused-first")
        viewModel.setRunDirectory("/tmp/adeck-manual-directory")
        #expect(viewModel.effectiveCwd == "/tmp/adeck-manual-directory")

        viewModel.prepareIfNeeded(workspace: "/tmp/adeck-focused-second")
        #expect(viewModel.runDirectory == nil)
        #expect(viewModel.effectiveCwd == "/tmp/adeck-focused-second")
    }

    @Test
    func manualDirectorySurvivesUpdatesWithinTheSamePresentation() {
        let viewModel = ALViewModel()
        viewModel.prepareIfNeeded(workspace: "/tmp/adeck-focused-first")
        viewModel.setRunDirectory("/tmp/adeck-manual-directory")
        viewModel.query = "git status"
        viewModel.refresh()

        #expect(viewModel.effectiveCwd == "/tmp/adeck-manual-directory")
    }

    @Test
    func reopeningWithoutATerminalFallsBackToHome() {
        let viewModel = ALViewModel()
        viewModel.prepareIfNeeded(workspace: "/tmp/adeck-focused-first")
        viewModel.setRunDirectory("/tmp/adeck-manual-directory")

        viewModel.prepareIfNeeded(workspace: nil)
        #expect(viewModel.runDirectory == nil)
        #expect(viewModel.effectiveCwd == NSHomeDirectory())
    }

    @Test
    func refreshingTheDirectoryPreservesTheLauncherDraftAndPage() {
        let viewModel = ALViewModel()
        viewModel.query = "git status"
        viewModel.page = .commandCandidates

        viewModel.prepareIfNeeded(workspace: "/tmp/adeck-focused-second")
        #expect(viewModel.query == "git status")
        #expect(viewModel.page == .commandCandidates)
        #expect(viewModel.effectiveCwd == "/tmp/adeck-focused-second")
    }
}

@Suite
struct ALLauncherTabNavigationTests {
    @Test
    func numberedTabsClampToLastAvailableTab() {
        #expect(TerminalTabNavigation.destinationIndex(
            requested: 1,
            selectedIndex: 1,
            count: 3
        ) == 0)
        #expect(TerminalTabNavigation.destinationIndex(
            requested: 8,
            selectedIndex: 0,
            count: 3
        ) == 2)
    }

    @Test
    func previousAndNextTabsWrap() {
        #expect(TerminalTabNavigation.destinationIndex(
            requested: GHOSTTY_GOTO_TAB_PREVIOUS.rawValue,
            selectedIndex: 0,
            count: 3
        ) == 2)
        #expect(TerminalTabNavigation.destinationIndex(
            requested: GHOSTTY_GOTO_TAB_NEXT.rawValue,
            selectedIndex: 2,
            count: 3
        ) == 0)
    }

    @Test
    func shortcutHandlingRequiresCompleteWindowFocus() {
        #expect(TerminalShortcutFocusPolicy.canHandle(
            isKeyWindow: true,
            targetBelongsToWindow: true,
            targetIsFirstResponder: true
        ))
        #expect(!TerminalShortcutFocusPolicy.canHandle(
            isKeyWindow: false,
            targetBelongsToWindow: true,
            targetIsFirstResponder: true
        ))
        #expect(!TerminalShortcutFocusPolicy.canHandle(
            isKeyWindow: true,
            targetBelongsToWindow: false,
            targetIsFirstResponder: true
        ))
        #expect(!TerminalShortcutFocusPolicy.canHandle(
            isKeyWindow: true,
            targetBelongsToWindow: true,
            targetIsFirstResponder: false
        ))
    }

    @Test
    func lastTabAndInvalidRequests() {
        #expect(TerminalTabNavigation.destinationIndex(
            requested: GHOSTTY_GOTO_TAB_LAST.rawValue,
            selectedIndex: 0,
            count: 3
        ) == 2)
        #expect(TerminalTabNavigation.destinationIndex(
            requested: 0,
            selectedIndex: 0,
            count: 3
        ) == nil)
        #expect(TerminalTabNavigation.destinationIndex(
            requested: 1,
            selectedIndex: 0,
            count: 0
        ) == nil)
    }
}

@Suite
struct ALEscapeFallbackPolicyTests {
    @Test
    func onlyKnownShellsCanReturnToSearch() {
        #expect(ALEscapeFallbackPolicy.isKnownShell("/bin/zsh"))
        #expect(ALEscapeFallbackPolicy.isKnownShell("-zsh"))
        #expect(ALEscapeFallbackPolicy.isKnownShell("/opt/homebrew/bin/fish"))
        #expect(!ALEscapeFallbackPolicy.isKnownShell("/usr/bin/ssh"))
        #expect(!ALEscapeFallbackPolicy.isKnownShell("/usr/bin/vim"))
        #expect(!ALEscapeFallbackPolicy.isKnownShell(nil))
    }

    @Test
    func idleShellAndExitedTerminalReturnToLauncher() {
        let idleZsh = Ghostty.Surface.ProcessIdentity(
            pid: 100,
            executablePath: "/bin/zsh",
            arguments: ["-zsh"]
        )
        #expect(ALEscapeFallbackPolicy.shouldReturn(
            foregroundProcesses: [idleZsh],
            fallbackExecutablePath: "/bin/zsh",
            mouseCaptured: false,
            processExited: false
        ))
        // Fallback path works even when process group inspection is empty.
        #expect(ALEscapeFallbackPolicy.shouldReturn(
            executablePath: "/bin/zsh",
            mouseCaptured: false,
            processExited: false
        ))
        // Exited terminals have no foreground program and should also return on Escape.
        #expect(ALEscapeFallbackPolicy.shouldReturn(
            executablePath: nil,
            mouseCaptured: false,
            processExited: true
        ))
        // Interactive login shell alongside `/usr/bin/login` wrapper is still idle.
        let loginWrapper = Ghostty.Surface.ProcessIdentity(
            pid: 99,
            executablePath: "/usr/bin/login",
            arguments: ["/usr/bin/login", "-fp", "user"]
        )
        #expect(ALEscapeFallbackPolicy.shouldReturn(
            foregroundProcesses: [loginWrapper, idleZsh],
            fallbackExecutablePath: "/usr/bin/login",
            mouseCaptured: false,
            processExited: false
        ))
    }

    @Test
    func foregroundProgramsAndActiveInputSuppressReturn() {
        // Running a foreground CLI / TUI must keep Escape inside the program.
        let scrcpy = Ghostty.Surface.ProcessIdentity(
            pid: 201,
            executablePath: "/opt/homebrew/bin/scrcpy",
            arguments: ["scrcpy", "-m", "720"]
        )
        #expect(!ALEscapeFallbackPolicy.shouldReturn(
            foregroundProcesses: [scrcpy],
            fallbackExecutablePath: "/opt/homebrew/bin/scrcpy",
            mouseCaptured: false,
            processExited: false
        ))
        #expect(!ALEscapeFallbackPolicy.shouldReturn(
            executablePath: "/usr/bin/vim",
            mouseCaptured: false,
            processExited: false
        ))
        // Running a shell script or `sh -c ...` counts as a foreground program.
        let scriptShell = Ghostty.Surface.ProcessIdentity(
            pid: 202,
            executablePath: "/bin/bash",
            arguments: ["bash", "deploy.sh"]
        )
        #expect(!ALEscapeFallbackPolicy.shouldReturn(
            foregroundProcesses: [scriptShell],
            fallbackExecutablePath: "/bin/bash",
            mouseCaptured: false,
            processExited: false
        ))
        let commandShell = Ghostty.Surface.ProcessIdentity(
            pid: 203,
            executablePath: "/bin/zsh",
            arguments: ["zsh", "-lc", "sleep 60"]
        )
        #expect(!ALEscapeFallbackPolicy.shouldReturn(
            foregroundProcesses: [commandShell],
            fallbackExecutablePath: "/bin/zsh",
            mouseCaptured: false,
            processExited: false
        ))
        // Bare `/usr/bin/login` without an interactive shell is not idle.
        let bareLogin = Ghostty.Surface.ProcessIdentity(
            pid: 204,
            executablePath: "/usr/bin/login",
            arguments: ["/usr/bin/login"]
        )
        #expect(!ALEscapeFallbackPolicy.shouldReturn(
            foregroundProcesses: [bareLogin],
            fallbackExecutablePath: "/usr/bin/login",
            mouseCaptured: false,
            processExited: false
        ))
        // Mouse capture, custom Escape keybind, and pending IME/key-table input suppress return.
        #expect(!ALEscapeFallbackPolicy.shouldReturn(
            executablePath: "/bin/zsh",
            mouseCaptured: true,
            processExited: false
        ))
        #expect(!ALEscapeFallbackPolicy.shouldReturn(
            executablePath: "/bin/zsh",
            mouseCaptured: false,
            processExited: false,
            hasKeyBinding: true
        ))
        #expect(!ALEscapeFallbackPolicy.shouldReturn(
            executablePath: "/bin/zsh",
            mouseCaptured: false,
            processExited: false,
            hasPendingInputState: true
        ))
    }

    @Test
    func performableDefaultEscapeBindingDoesNotBlockIdleReturn() {
        // Ghostty's default macOS keymap registers `performable:escape=end_search`.
        // Performable bindings must not block returning from an idle shell when no
        // search overlay is active, while unconditional bindings still suppress it.
        #expect(!ALEscapeFallbackPolicy.hasBlockingKeyBinding(nil))
        #expect(!ALEscapeFallbackPolicy.hasBlockingKeyBinding([.consumed, .performable]))
        #expect(!ALEscapeFallbackPolicy.hasBlockingKeyBinding([.performable]))
        #expect(ALEscapeFallbackPolicy.hasBlockingKeyBinding([.consumed]))
        #expect(ALEscapeFallbackPolicy.hasBlockingKeyBinding([]))

        let idleZsh = Ghostty.Surface.ProcessIdentity(
            pid: 300,
            executablePath: "/bin/zsh",
            arguments: ["-/bin/zsh"]
        )
        #expect(ALEscapeFallbackPolicy.shouldReturn(
            foregroundProcesses: [idleZsh],
            fallbackExecutablePath: "/bin/zsh",
            mouseCaptured: false,
            processExited: false,
            hasKeyBinding: ALEscapeFallbackPolicy.hasBlockingKeyBinding([.consumed, .performable]),
            hasPendingInputState: false
        ))
        // Active terminal search keeps Escape in the terminal so end_search runs first.
        #expect(!ALEscapeFallbackPolicy.shouldReturn(
            foregroundProcesses: [idleZsh],
            fallbackExecutablePath: "/bin/zsh",
            mouseCaptured: false,
            processExited: false,
            hasKeyBinding: ALEscapeFallbackPolicy.hasBlockingKeyBinding([.consumed, .performable]),
            hasPendingInputState: true
        ))
        // Explicit unconditional user binding on Escape still suppresses fallback.
        #expect(!ALEscapeFallbackPolicy.shouldReturn(
            foregroundProcesses: [idleZsh],
            fallbackExecutablePath: "/bin/zsh",
            mouseCaptured: false,
            processExited: false,
            hasKeyBinding: ALEscapeFallbackPolicy.hasBlockingKeyBinding([.consumed]),
            hasPendingInputState: false
        ))
    }
}

@Suite
@MainActor
struct ALSearchFieldFocusTests {
    @Test
    func searchFieldFocusesOnFirstPanelPresentation() throws {
        _ = NSApplication.shared
        let panel = ALPanel(contentRect: NSRect(x: 120, y: 120, width: 640, height: 360))
        defer { panel.orderOut(nil) }

        var readyField: NSTextField?
        var focusedOnWindowAttachment = false
        var query = ""
        let binding = Binding(get: { query }, set: { query = $0 })
        let host = NSHostingView(rootView: ALSearchField(
            text: binding,
            placeholder: "Search",
            onReady: { field in
                readyField = field
                if ALController.focusSearchFieldIfReady(field, in: panel) {
                    focusedOnWindowAttachment = true
                }
            }
        ))
        host.frame = panel.contentView?.bounds ?? .zero
        panel.contentView = host

        panel.makeKeyAndOrderFront(nil)
        panel.layoutIfNeeded()

        let field = try #require(readyField)
        #expect(field.window === panel)
        #expect(focusedOnWindowAttachment)
        #expect(ALController.isSearchFieldFocused(field, in: panel))
    }

    @Test
    func refocusingAlreadyFocusedSearchFieldPreservesSelection() throws {
        _ = NSApplication.shared
        let panel = ALPanel(contentRect: NSRect(x: 120, y: 120, width: 640, height: 360))
        defer { panel.orderOut(nil) }

        var readyField: NSTextField?
        var query = "git status"
        let binding = Binding(get: { query }, set: { query = $0 })
        let host = NSHostingView(rootView: ALSearchField(
            text: binding,
            placeholder: "Search",
            onReady: { field in
                readyField = field
                _ = ALController.focusSearchFieldIfReady(field, in: panel)
            }
        ))
        host.frame = panel.contentView?.bounds ?? .zero
        panel.contentView = host

        panel.makeKeyAndOrderFront(nil)
        panel.layoutIfNeeded()

        let field = try #require(readyField)
        #expect(ALController.isSearchFieldFocused(field, in: panel))

        let editor = try #require(field.currentEditor())
        let caret = NSRange(location: 3, length: 0)
        editor.selectedRange = caret

        #expect(ALController.focusSearchFieldIfReady(field, in: panel))
        #expect(field.currentEditor()?.selectedRange == caret)
    }

    @Test
    func searchFieldTextPolicyNormalizesSingleAndMultilineQueries() {
        #expect(
            ALSearchFieldTextPolicy.displayState(for: "git status ")
                == .init(displayText: "git status ", preservedMultilineQuery: nil)
        )
        #expect(
            ALSearchFieldTextPolicy.displayState(for: "git status\n")
                == .init(displayText: "git status", preservedMultilineQuery: nil)
        )
        #expect(
            ALSearchFieldTextPolicy.displayState(for: "\r\n  ls -la  \r\n")
                == .init(displayText: "ls -la", preservedMultilineQuery: nil)
        )
        #expect(
            ALSearchFieldTextPolicy.displayState(for: "\n   \n\t\n")
                == .init(displayText: "", preservedMultilineQuery: nil)
        )

        let script = """
        osascript -e 'quit app "TTADK Workspace"' >/dev/null 2>&1 || true
        if lsof -nP -iTCP:8790 -sTCP:LISTEN >/dev/null 2>&1; then
          echo "occupied"
        else
          open -a "TTADK Workspace"
        fi
        """
        #expect(
            ALSearchFieldTextPolicy.displayState(for: script)
                == .init(
                    displayText: "osascript -e 'quit app \"TTADK Workspace\"' >/dev/null 2>&1 || true…",
                    preservedMultilineQuery: script
                )
        )

        let leadingBlankScript = "\n\n  echo first\n  echo second\n"
        #expect(
            ALSearchFieldTextPolicy.displayState(for: leadingBlankScript)
                == .init(displayText: "echo first…", preservedMultilineQuery: leadingBlankScript)
        )

        let alreadyEllipsized = "first line...\nsecond line"
        #expect(
            ALSearchFieldTextPolicy.displayState(for: alreadyEllipsized)
                == .init(displayText: "first line...", preservedMultilineQuery: alreadyEllipsized)
        )
    }

    @Test
    func multilineInsertDisplaysSingleLineEllipsisAndPreservesFullQuery() throws {
        _ = NSApplication.shared
        let panel = ALPanel(contentRect: NSRect(x: 120, y: 120, width: 640, height: 360))
        defer { panel.orderOut(nil) }

        var readyField: NSTextField?
        var query = ""
        let binding = Binding(get: { query }, set: { query = $0 })
        let host = NSHostingView(rootView: ALSearchField(
            text: binding,
            placeholder: "Search",
            onReady: { field in
                readyField = field
                _ = ALController.focusSearchFieldIfReady(field, in: panel)
            }
        ))
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 24)
        panel.contentView = host

        panel.makeKeyAndOrderFront(nil)
        panel.layoutIfNeeded()

        let field = try #require(readyField)
        let editor = try #require(field.currentEditor() as? ALSearchFieldEditor)

        let multilineScript = "echo first\necho second\necho third"
        editor.insertText(multilineScript, replacementRange: editor.selectedRange())

        #expect(field.stringValue == "echo first…")
        #expect(editor.string == "echo first…")
        #expect(!field.stringValue.contains("\n"))
        #expect(query == multilineScript)

        // Editing the displayed single-line text clears the preserved multiline payload.
        editor.deleteBackward(nil)
        #expect(field.stringValue == "echo first")
        #expect(query == "echo first")

        // Single-line text with a trailing newline strips the newline without appending an ellipsis.
        editor.selectAll(nil)
        editor.insertText("git status\n", replacementRange: editor.selectedRange())
        #expect(field.stringValue == "git status")
        #expect(query == "git status")
    }
}

@Suite(.serialized)
@MainActor
struct ALPresentationRefreshTests {
    @Test
    func reopeningPopulatedRootDoesNotEmitRedundantUpdates() {
        let viewModel = ALViewModel()
        viewModel.prepareIfNeeded(workspace: "/tmp/adeck-stable-cwd")
        viewModel.refreshForPresentationIfNeeded()
        #expect(!viewModel.sections.isEmpty)

        let initialSections = viewModel.sections
        var changeCount = 0
        let cancellable = viewModel.objectWillChange.sink { _ in
            changeCount += 1
        }
        defer { cancellable.cancel() }

        // Simulate hiding and reopening in the same workspace: should reuse the
        // already-rendered sections without firing any SwiftUI invalidation.
        viewModel.prepareIfNeeded(workspace: "/tmp/adeck-stable-cwd")
        viewModel.refreshForPresentationIfNeeded()

        #expect(changeCount == 0)
        #expect(viewModel.sections == initialSections)
        #expect(!viewModel.isLoadingResults)
    }

    @Test
    func reopeningPopulatedSubpageDoesNotFlashLoadingState() {
        let viewModel = ALViewModel()
        viewModel.prepareIfNeeded(workspace: "/tmp/adeck-stable-cwd")
        viewModel.openPage(.notes)

        let initialSections = viewModel.sections
        var changeCount = 0
        let cancellable = viewModel.objectWillChange.sink { _ in
            changeCount += 1
        }
        defer { cancellable.cancel() }

        viewModel.prepareIfNeeded(workspace: "/tmp/adeck-stable-cwd")
        viewModel.refreshForPresentationIfNeeded()

        #expect(changeCount == 0)
        #expect(viewModel.sections == initialSections)
        #expect(!viewModel.isLoadingResults)
    }

    @Test
    func forceRefreshStillRecomputesCurrentPage() {
        let viewModel = ALViewModel()
        viewModel.prepareIfNeeded(workspace: "/tmp/adeck-stable-cwd")
        viewModel.refreshForPresentationIfNeeded()
        #expect(!viewModel.sections.isEmpty)

        viewModel.forceRefresh()
        #expect(!viewModel.sections.isEmpty)
        #expect(!viewModel.isLoadingResults)
    }

    @Test
    func emptyQueryCatalogShowsUtilityToolsAndHidesAppSettings() {
        let emptyIDs = Set(QPCatalog.items(matching: "").map(\.id))

        let expectedTools: [QPCommandID] = [
            .newAgentSession,
            .screenshot,
            .calculatorHistory,
            .switchWindow,
            .searchSnippets,
            .createSnippet,
            .searchQuicklinks,
            .createQuicklink,
            .uninstallApp,
            .fixGrammar,
            .rewrite,
            .translate,
            .summarize,
        ]
        for command in expectedTools {
            #expect(emptyIDs.contains(command.rawValue))
        }

        let excluded: [QPCommandID] = [
            .clipboardHistory,
            .exportSettings,
            .importSettings,
            .checkForUpdates,
            .settings,
            .about,
            .quitAdeck,
        ]
        for command in excluded {
            #expect(!emptyIDs.contains(command.rawValue))
        }

        // Hidden settings and idle update commands remain searchable when explicitly queried.
        #expect(QPCatalog.items(matching: "settings").contains(where: { $0.id == QPCommandID.settings.rawValue }))
        #expect(QPCatalog.items(matching: "检查更新").contains(where: { $0.id == QPCommandID.checkForUpdates.rawValue }))
    }

    @Test
    func screenshotCommandMatchesLocalizedQueriesAndResolvesSystemApp() {
        for query in ["screenshot", "截图", "截屏", "录屏"] {
            let matches = QPCatalog.items(matching: query)
            #expect(matches.contains(where: { $0.id == QPCommandID.screenshot.rawValue }))
        }

        let appURL = QPDispatcher.systemScreenshotAppURL()
        #expect(appURL.lastPathComponent == "Screenshot.app")
    }
}

@Suite
@MainActor
struct ALBotSelectorAndActiveSessionContextTests {
    @Test
    func resolveSelectedBotPrefersExplicitSelectionThenAssistantThenFirst() {
        let assistant = VaultAgentProfile(id: "assistant", name: "assistant", title: "AdeckDaemon")
        let coder = VaultAgentProfile(id: "coder", name: "coder", title: "Coder")
        let devops = VaultAgentProfile(id: "devops", name: "devops", title: "")

        let selectedCoder = ALViewModel.resolveSelectedBot(
            selectedBotID: "coder",
            in: [assistant, coder, devops]
        )
        #expect(selectedCoder.id == "coder")
        #expect(ALViewModel.botDisplayName(selectedCoder) == "Coder")

        // Falls back to assistant when persisted bot ID is no longer enabled.
        let fallbackAssistant = ALViewModel.resolveSelectedBot(
            selectedBotID: "removed-bot",
            in: [coder, assistant, devops]
        )
        #expect(fallbackAssistant.id == "assistant")
        #expect(ALViewModel.botDisplayName(fallbackAssistant) == "AdeckDaemon")

        // Falls back to first enabled bot when assistant is absent.
        let fallbackFirst = ALViewModel.resolveSelectedBot(
            selectedBotID: "removed-bot",
            in: [devops, coder]
        )
        #expect(fallbackFirst.id == "devops")
        #expect(ALViewModel.botDisplayName(fallbackFirst) == "devops")
    }

    @Test
    func activeAgentSessionChipLabelDisambiguatesTitleAndAgentName() {
        let titled = ALAmbientContext.ActiveAgentSession(
            sessionID: "sess-123",
            surfaceID: "surf-1",
            source: "claude",
            agentName: "Claude Code",
            title: "Fix auth token refresh",
            cwd: "/Users/dev/adeck",
            status: "running",
            lastUserPrompt: nil,
            lastAssistantMessage: nil
        )
        #expect(titled.chipLabel == "Claude Code · Fix auth token refresh")

        // Avoids duplicating the agent name if title already begins with it.
        let prefixed = ALAmbientContext.ActiveAgentSession(
            sessionID: "sess-124",
            surfaceID: "surf-1",
            source: "codex",
            agentName: "Codex",
            title: "Codex · Refactor router",
            cwd: "/Users/dev/adeck",
            status: "idle",
            lastUserPrompt: nil,
            lastAssistantMessage: nil
        )
        #expect(prefixed.chipLabel == "Codex · Refactor router")

        // When title collapses to bare agent name, disambiguates with workspace folder.
        let bare = ALAmbientContext.ActiveAgentSession(
            sessionID: "sess-125",
            surfaceID: "surf-1",
            source: "agy",
            agentName: "Antigravity",
            title: "Antigravity",
            cwd: "/Users/dev/adeck",
            status: "running",
            lastUserPrompt: nil,
            lastAssistantMessage: nil
        )
        #expect(bare.chipLabel == "Antigravity · adeck")
    }

    @Test
    func contextAttachmentsIncludesTerminalChipWhenAgentSessionActiveWithoutTail() {
        let session = ALAmbientContext.ActiveAgentSession(
            sessionID: "sess-999",
            surfaceID: "surf-9",
            source: "agy",
            agentName: "Antigravity",
            title: "Investigate build failure",
            cwd: "/Users/dev/adeck",
            status: "running",
            lastUserPrompt: "Why did tests fail?",
            lastAssistantMessage: nil
        )
        let snapshot = ALAmbientContext.Snapshot(
            selectedText: nil,
            clipboardText: "copied text",
            terminalCwd: "/Users/dev/adeck",
            gitBranch: "main",
            terminalTail: nil,
            sourceAppName: "Adeck",
            activeAgentSession: session
        )
        let chips = ALViewModel.contextAttachments(for: snapshot)
        #expect(chips == [.clipboard, .terminal])
    }

    @Test
    func contextAttachmentsIncludesTerminalChipWhenSurfaceIDPresentWithoutTail() {
        let snapshot = ALAmbientContext.Snapshot(
            selectedText: nil,
            clipboardText: nil,
            terminalCwd: "/Users/dev/adeck",
            terminalSurfaceID: "surf-terminal-7",
            gitBranch: "main",
            terminalTail: nil,
            sourceAppName: "Adeck",
            activeAgentSession: nil
        )
        let chips = ALViewModel.contextAttachments(for: snapshot)
        #expect(chips == [.terminal])
    }

    @Test
    func enrichPromptWithContextFormatsActiveAgentSessionMetadataOnly() {
        let session = ALAmbientContext.ActiveAgentSession(
            sessionID: "sess-real-42",
            surfaceID: "surf-42",
            source: "claude",
            agentName: "Claude Code",
            title: "Refactor daemon RPC",
            cwd: "/Users/dev/adeck",
            status: "running",
            lastUserPrompt: "Split rpc.rs into modules",
            lastAssistantMessage: "Drafting the module split now."
        )
        let snapshot = ALAmbientContext.Snapshot(
            selectedText: nil,
            clipboardText: nil,
            terminalCwd: "/Users/dev/adeck",
            terminalSurfaceID: "surf-42",
            gitBranch: "main",
            terminalTail: "cargo test passed",
            sourceAppName: "Adeck",
            activeAgentSession: session
        )

        let enriched = ALViewModel.enrichPromptWithContext(
            "Summarize progress",
            cwd: "/Users/dev/adeck",
            attachedContexts: [.terminal],
            ambientContext: snapshot
        )
        let expected = """
        [Active Agent Session]
        Agent: Claude Code (claude)
        Session: Refactor daemon RPC
        Session ID: sess-real-42
        Surface ID: surf-42
        Directory: /Users/dev/adeck

        Summarize progress
        """
        #expect(enriched == expected)
        #expect(!enriched.contains("Status:"))
        #expect(!enriched.contains("Last User Prompt:"))
        #expect(!enriched.contains("Last Assistant Reply:"))
        #expect(!enriched.contains("Terminal Output:"))
        #expect(!enriched.contains("cargo test passed"))
    }

    @Test
    func enrichPromptWithContextSendsOnlySurfaceIDAndDirectoryWhenNoAgentRunning() {
        let snapshot = ALAmbientContext.Snapshot(
            selectedText: nil,
            clipboardText: nil,
            terminalCwd: "/Users/dev/adeck",
            terminalSurfaceID: "surf-plain-99",
            gitBranch: "main",
            terminalTail: "$ git status\nnothing to commit",
            sourceAppName: "Adeck",
            activeAgentSession: nil
        )
        let enriched = ALViewModel.enrichPromptWithContext(
            "What happened?",
            cwd: "/Users/dev/adeck",
            attachedContexts: [.terminal],
            ambientContext: snapshot
        )
        let expected = """
        [Active Terminal]
        Surface ID: surf-plain-99
        Directory: /Users/dev/adeck

        What happened?
        """
        #expect(enriched == expected)
        #expect(!enriched.contains("[Active Agent Session]"))
        #expect(!enriched.contains("$ git status"))
        #expect(!enriched.contains("nothing to commit"))
    }

    @Test
    func launcherConversationTitleUsesRawUserPromptSingleLine() {
        #expect(ALViewModel.launcherConversationTitle(from: "  Explain\nthis diff  ") == "Explain this diff")
        let longPrompt = String(repeating: "a", count: 80)
        #expect(ALViewModel.launcherConversationTitle(from: longPrompt).count == 48)
    }

    @Test
    func pendingLauncherSnapshotSeedsUserMessageAndActiveRunOnFrameZero() {
        let pendingID = AdeckDaemonStore.pendingLauncherConversationPrefix + "test-1"
        #expect(AdeckDaemonStore.isPendingLauncherConversationID(pendingID))
        #expect(!AdeckDaemonStore.isPendingLauncherConversationID("real-session-1"))

        let built = AdeckDaemonStore.makePendingLauncherSnapshot(
            pendingID: pendingID,
            title: "Check git status",
            prompt: "[Active Terminal]\nSurface ID: surf-1\nDirectory: ~/repo\n\nCheck git status",
            operationID: "op-123",
            agentID: "assistant",
            nowISO: "2026-12-30T12:00:00Z"
        )
        #expect(built.snapshot.id == pendingID)
        #expect(built.snapshot.title == "Check git status")
        #expect(built.snapshot.messages.count == 1)
        #expect(built.snapshot.messages.first?.role == .user)
        #expect(built.snapshot.messages.first?.clientOperationID == "op-123")
        #expect(built.snapshot.activeRun?.state == .running)
        #expect(built.snapshot.agentID == "assistant")
    }

    @Test
    func viewModelPendingConversationRebindAndSafeAbort() {
        let viewModel = ALViewModel()
        let pendingID = AdeckDaemonStore.pendingLauncherConversationPrefix + "vm-1"
        viewModel.page = .conversation(pendingID)

        // Rebind updates active conversation ID in place when still viewing pendingID.
        viewModel.replaceActiveConversationID(from: pendingID, to: "real-conv-42")
        #expect(viewModel.activeConversationID == "real-conv-42")

        // Stale rebind from an older pending ID does not hijack the active conversation.
        viewModel.replaceActiveConversationID(from: pendingID, to: "other-conv")
        #expect(viewModel.activeConversationID == "real-conv-42")

        // Abort returns to root and restores prompt when query is empty.
        viewModel.page = .conversation(pendingID)
        viewModel.query = ""
        viewModel.abortPendingConversation(pendingID, restoreQuery: "original prompt")
        #expect(viewModel.page == .root)
        #expect(viewModel.query == "original prompt")

        // Abort never clobbers new text the user has already started typing.
        viewModel.page = .conversation(pendingID)
        viewModel.query = "new typing"
        viewModel.abortPendingConversation(pendingID, restoreQuery: "original prompt")
        #expect(viewModel.page == .root)
        #expect(viewModel.query == "new typing")
    }

    @Test
    func newQueryInputAlwaysResetsSelectionToFirstItem() throws {
        let viewModel = ALViewModel()
        viewModel.query = "hello world"
        let firstBefore = try #require(viewModel.sections.flatMap(\.items).first)
        #expect(viewModel.selectedID == firstBefore.id)

        // Manually move selection down onto a lower item (e.g., BOTS row `"agent"`).
        viewModel.moveSelection(2)
        #expect(viewModel.selectedID != firstBefore.id)

        // Typing any new input must snap focus back to the very first item even when
        // the previously selected item ID still exists in the updated sections.
        viewModel.query = "ls"
        let firstAfter = try #require(viewModel.sections.flatMap(\.items).first)
        #expect(viewModel.selectedID == firstAfter.id)
        #expect(firstAfter.id == "command")
    }

    @Test
    func slashSkillsSettingDefaultsOffAndGatesSkillMode() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: QPKeys.featureSlashSkills)
        defer {
            if let previous {
                defaults.set(previous, forKey: QPKeys.featureSlashSkills)
            } else {
                defaults.removeObject(forKey: QPKeys.featureSlashSkills)
            }
        }

        defaults.removeObject(forKey: QPKeys.featureSlashSkills)
        #expect(!QPKeys.slashSkillsEnabled)

        let viewModel = ALViewModel()
        viewModel.query = "/commit"
        #expect(viewModel.mode != .skill)

        defaults.set(true, forKey: QPKeys.featureSlashSkills)
        #expect(QPKeys.slashSkillsEnabled)
    }

    @Test
    func fileSearchQueryValidationNoiseFilteringAndWorkspaceRanking() {
        #expect(!QPFileSearch.isSearchableQuery(""))
        #expect(!QPFileSearch.isSearchableQuery(" "))
        #expect(!QPFileSearch.isSearchableQuery("a"))
        #expect(QPFileSearch.isSearchableQuery("ab"))
        // Single CJK character carries enough intent to search.
        #expect(QPFileSearch.isSearchableQuery("图"))

        // Build artifacts and Library caches are excluded by default.
        #expect(QPFileSearch.isExcludedPath("/Users/dev/app/target/debug/deps/app.o", query: "app"))
        #expect(QPFileSearch.isExcludedPath("/Users/dev/Library/Application Support/Foo/img.png", query: "img"))
        #expect(QPFileSearch.isExcludedPath("/Users/dev/app/DerivedData/Build/ALController.o", query: "ALController"))
        #expect(!QPFileSearch.isExcludedPath("/Users/dev/app/Sources/ALController.swift", query: "ALController"))
        // Explicit extension query allows matching that extension outside excluded dirs.
        #expect(!QPFileSearch.isExcludedPath("/Users/dev/Desktop/sample.o", query: ".o"))

        let wsScore = QPFileSearch.scoreHit(
            path: "/Users/dev/Projects/adeck/README.md",
            name: "README.md",
            query: "README",
            workspace: "/Users/dev/Projects/adeck",
            homeDirectory: "/Users/dev"
        )
        let desktopScore = QPFileSearch.scoreHit(
            path: "/Users/dev/Desktop/README.md",
            name: "README.md",
            query: "README",
            workspace: "/Users/dev/Projects/adeck",
            homeDirectory: "/Users/dev"
        )
        let otherScore = QPFileSearch.scoreHit(
            path: "/Users/dev/Archive/README.md",
            name: "README.md",
            query: "README",
            workspace: "/Users/dev/Projects/adeck",
            homeDirectory: "/Users/dev"
        )
        #expect((wsScore ?? 0) > (desktopScore ?? 0))
        #expect((desktopScore ?? 0) > (otherScore ?? 0))
    }

    @Test
    func fileSearchLocalScanFindsWorkspaceFilesImmediatelyAndSkipsBuildJunk() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
            .appendingPathComponent("QPFileSearchTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let goodDir = tempRoot.appendingPathComponent("Sources", isDirectory: true)
        let junkDir = tempRoot.appendingPathComponent("target/debug/deps", isDirectory: true)
        try fm.createDirectory(at: goodDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: junkDir, withIntermediateDirectories: true)

        let goodFile = goodDir.appendingPathComponent("LauncherNotes.md")
        let junkFile = junkDir.appendingPathComponent("LauncherNotes.o")
        try Data("hello".utf8).write(to: goodFile)
        try Data("bin".utf8).write(to: junkFile)

        let hits = QPFileSearch.scanLocalDirectories(
            roots: [tempRoot.path],
            query: "LauncherNotes",
            workspace: tempRoot.path,
            homeDirectory: "/Users/dev",
            maxDepth: 4,
            maxEntriesPerRoot: 500
        )
        #expect(hits.count == 1)
        #expect(hits.first?.name == "LauncherNotes.md")
    }

    @Test
    @MainActor
    func liveSessionFocusPostsCanonicalSurfaceIdKeyAndSuppressesPreviousAppRestore() {
        let capture = ALNotificationCapture()
        let token = NotificationCenter.default.addObserver(
            forName: ALLiveSessions.focusTerminalNotification,
            object: nil,
            queue: nil
        ) { note in
            capture.userInfo = note.userInfo
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let vm = ALViewModel()
        let item = ALItem(
            id: "live-terminal:SURFACE-123",
            kind: .liveTerminal,
            title: "Gradle Build Error",
            subtitle: "Cursor · Android · main",
            systemImage: "cpu",
            accentColor: .purple,
            payload: "SURFACE-123",
            agentSource: "cursor",
            agentBadgeStatus: .idle
        )
        let result = vm.performPrimaryAction(for: item)

        #expect(result == .executed)
        #expect(capture.userInfo?["surfaceId"] as? String == "SURFACE-123")
        #expect(vm.consumeSuppressRestorePreviousAppOnHide())
        #expect(!vm.consumeSuppressRestorePreviousAppOnHide())
    }

    @Test
    func liveSessionResolvesAgentBrandIconsAcrossHUDCursorTitleAndPlainShells() {
        let hudClaude = ALLiveSessions.resolveAgentIdentity(
            hudSource: "claude",
            hudStatus: .running,
            streamingSourceID: nil,
            streamingDisplayName: nil,
            streamingIsRunning: nil,
            remoteSource: nil,
            remoteDisplayName: nil,
            remoteStatus: nil,
            foregroundAgentID: nil,
            restoredAgentID: nil,
            surfaceTitle: "Fix build"
        )
        #expect(hudClaude?.sourceID == "claude")
        #expect(hudClaude?.status == .running)

        let cursorReady = ALLiveSessions.resolveAgentIdentity(
            hudSource: nil,
            hudStatus: nil,
            streamingSourceID: nil,
            streamingDisplayName: nil,
            streamingIsRunning: nil,
            remoteSource: nil,
            remoteDisplayName: nil,
            remoteStatus: nil,
            foregroundAgentID: nil,
            restoredAgentID: nil,
            surfaceTitle: "Gradle Build Error - ✅ Ready"
        )
        #expect(cursorReady?.sourceID == "cursor")
        #expect(cursorReady?.status == .idle)

        let cursorWorking = ALLiveSessions.resolveAgentIdentity(
            hudSource: nil,
            hudStatus: nil,
            streamingSourceID: nil,
            streamingDisplayName: nil,
            streamingIsRunning: nil,
            remoteSource: nil,
            remoteDisplayName: nil,
            remoteStatus: nil,
            foregroundAgentID: nil,
            restoredAgentID: nil,
            surfaceTitle: "编译错误分析 - ⏳ Working ..."
        )
        #expect(cursorWorking?.sourceID == "cursor")
        #expect(cursorWorking?.status == .running)

        let foregroundAgy = ALLiveSessions.resolveAgentIdentity(
            hudSource: nil,
            hudStatus: nil,
            streamingSourceID: nil,
            streamingDisplayName: nil,
            streamingIsRunning: nil,
            remoteSource: nil,
            remoteDisplayName: nil,
            remoteStatus: nil,
            foregroundAgentID: "agy",
            restoredAgentID: nil,
            surfaceTitle: "temp"
        )
        #expect(foregroundAgy?.sourceID == "antigravity")

        let plainShell = ALLiveSessions.resolveAgentIdentity(
            hudSource: nil,
            hudStatus: nil,
            streamingSourceID: nil,
            streamingDisplayName: nil,
            streamingIsRunning: nil,
            remoteSource: nil,
            remoteDisplayName: nil,
            remoteStatus: nil,
            foregroundAgentID: nil,
            restoredAgentID: nil,
            surfaceTitle: ".../Projects/Works/hflAICoding2"
        )
        #expect(plainShell == nil)
    }
}
