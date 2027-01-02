import AdeckCore
import AppKit
import AdeckHUD
import Combine
import Foundation

/// AgenticLauncher 面板呈现的一条结果项。所有能力都归一化到这个模型上。
struct ALItem: Identifiable, Hashable {
    enum Kind: Hashable {
        case command          // A shell command; Return runs it in QuickTerminal.
        case commandCompletion // A candidate that Return runs and Tab inserts.
        case agentPrompt      // An AI prompt; Return sends it to the selected agent.
        case skill            // A "/" skill match; Return/Tab inserts it into the field.
        case app
        case clipboardHistory
        case commandHistory
        case conversations
        case searchAllSessions // Root-page bridge row to open unified Sessions & Bots search with typed query.
        case unifiedSession    // Unified running agent / Bot / historical session row inside Sessions & Bots page.
        case clipboard
        case snippet
        case calculator   // 算术表达式的即时结果 / 计算历史条目
        case conversation // "Ask AI" 会话，回车在面板内打开详情继续对话
        case directory    // 命令 / AI 模式下的工作目录：当前目录 / 最近目录 / 选择目录
        case catalog      // Isolated QuickPalette built-in command
        case systemAction
        case windowCommand
        case file
        case fileSearchQuery
        case webSearchQuery
        case quicklink
        case customCommand
        case note
        case uninstall
        case askAIAgent   // Ask AI detail page: select the CLI agent that runs the prompt.
        case askAIModel   // Ask AI detail page: select the model used by that agent.
        case askAIClaudePermissionMode
        case liveTerminal // Live Adeck terminal tab or running CLI Agent session.
        case openWindow   // Live macOS desktop window (Switch Window).
        case contextMention // Inline `@` context mention picker item.
    }

    enum ClipboardContentType: String, Hashable {
        case text, file, image
    }

    let id: String
    let kind: Kind
    let title: String
    let subtitle: String? // 右侧 secondary text（若无则显示类别名）
    let systemImage: String
    let accentColor: SystemAccent // 图标底色
    /// 供动作层使用的 payload（app path / clipboard id / snippet expansion 等）。
    let payload: String
    /// Raycast-style source/category shown beside the title, such as "Calculator".
    let category: String?
    /// Query-relative match quality. Cross-section ordering uses this before category priority.
    let relevanceScore: Int?
    /// Clipboard semantics must not be inferred from the title or icon.
    let clipboardContentType: ClipboardContentType?
    let clipboardMetadata: ALClipboardMetadata?
    /// Canonical agent source ID (`"claude"`, `"codex"`, `"cursor"`, `"antigravity"`, etc.)
    /// when this row represents a live running CLI Agent session.
    let agentSource: String?
    /// Live execution status badge rendered on `AgentBrandIcon`.
    let agentBadgeStatus: ALLiveAgentStatus?

    enum SystemAccent: Hashable {
        case blue, orange, green, purple, gray, red
    }

    init(
        id: String,
        kind: Kind,
        title: String,
        subtitle: String?,
        systemImage: String,
        accentColor: SystemAccent,
        payload: String,
        category: String? = nil,
        relevanceScore: Int? = nil,
        clipboardContentType: ClipboardContentType? = nil,
        clipboardMetadata: ALClipboardMetadata? = nil,
        agentSource: String? = nil,
        agentBadgeStatus: ALLiveAgentStatus? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.accentColor = accentColor
        self.payload = payload
        self.category = category
        self.relevanceScore = relevanceScore
        self.clipboardContentType = clipboardContentType
        self.clipboardMetadata = clipboardMetadata
        self.agentSource = agentSource
        self.agentBadgeStatus = agentBadgeStatus
    }
}

/// 一组同类别的项目。
struct ALSection: Identifiable, Hashable {
    let id: String  // Category name.
    let title: String
    var items: [ALItem]
}

/// Combines every root command source while keeping only its best row visible.
/// Contiguous history matches preserve most-recently-used order first, followed
/// by PATH completions, subsequence history fallbacks, and the exact input.
enum ALTerminalResults {
    static let sectionIDs: Set<String> = ["Command", "Command History", "Completions"]

    /// Maximum score produced by `QPSearch` for a scattered subsequence match.
    private static let subsequenceMaxScore = 20_000

    /// Filters recency-ordered shell history for a query. Contiguous matches
    /// (exact, prefix, word-start, substring) always outrank scattered
    /// subsequence fallbacks, while preserving most-recently-used order within
    /// each group.
    static func rankHistoryCommands(
        _ commands: [String],
        query: String
    ) -> [(command: String, match: QPSearch.Match)] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }

        var contiguous: [(command: String, match: QPSearch.Match)] = []
        var subsequence: [(command: String, match: QPSearch.Match)] = []
        for command in commands {
            guard let match = QPSearch.match(query: trimmed, candidate: command) else {
                continue
            }
            if match.tier == .subsequence {
                subsequence.append((command, match))
            } else {
                contiguous.append((command, match))
            }
        }
        return contiguous + subsequence
    }

    static func candidates(primary: [ALSection], heavy: [ALSection]) -> [ALItem] {
        let historyItems = heavy.filter { $0.id == "Command History" }.flatMap(\.items)
        var contiguousHistory: [ALItem] = []
        var subsequenceHistory: [ALItem] = []
        for item in historyItems {
            if let score = item.relevanceScore, score <= subsequenceMaxScore {
                subsequenceHistory.append(item)
            } else {
                contiguousHistory.append(item)
            }
        }
        let completionItems = heavy.filter { $0.id == "Completions" }.flatMap(\.items)
        let primaryItems = primary.filter { $0.id == "Command" }.flatMap(\.items)

        // When a direct command matches an exact payload in history or completions,
        // preserve the best match score so the direct-execution row keeps its rank
        // while displaying the canonical `terminal` icon instead of the history clock.
        var bestScoreByPayload: [String: Int] = [:]
        for candidate in historyItems + completionItems {
            if let score = candidate.relevanceScore {
                bestScoreByPayload[candidate.payload] = max(bestScoreByPayload[candidate.payload] ?? 0, score)
            }
        }
        let promotedPrimary: [ALItem] = primaryItems.map { item in
            guard let inherited = bestScoreByPayload[item.payload],
                  inherited > (item.relevanceScore ?? 0) else {
                return item
            }
            return ALItem(
                id: item.id,
                kind: item.kind,
                title: item.title,
                subtitle: item.subtitle,
                systemImage: item.systemImage,
                accentColor: item.accentColor,
                payload: item.payload,
                category: item.category,
                relevanceScore: inherited,
                clipboardContentType: item.clipboardContentType,
                clipboardMetadata: item.clipboardMetadata
            )
        }

        var seen = Set<String>()
        return (promotedPrimary + contiguousHistory + completionItems + subsequenceHistory).filter {
            seen.insert($0.payload).inserted
        }
    }

    static func section(primary: [ALSection], heavy: [ALSection]) -> ALSection? {
        let list = candidates(primary: primary, heavy: heavy)
        guard !list.isEmpty else { return nil }
        let hasDirectCommand = primary.contains { $0.id == "Command" && !$0.items.isEmpty }
        let visibleCount = hasDirectCommand ? 2 : 1
        return ALSection(
            id: "Terminal",
            title: String(localized: "Terminal"),
            items: Array(list.prefix(visibleCount))
        )
    }

    /// Re-filters previously fetched background command sections against the
    /// latest query so the Terminal section stays stable during the debounce
    /// window instead of vanishing and reappearing on every keystroke, while
    /// immediately dropping commands that no longer match.
    static func retainedHeavySections(
        from previousHeavy: [ALSection],
        query: String,
        includeCompletions: Bool,
        completionPrefix: String
    ) -> [ALSection] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }

        var out: [ALSection] = []
        if let historySection = previousHeavy.first(where: { $0.id == "Command History" }) {
            var contiguous: [ALItem] = []
            var subsequence: [ALItem] = []
            for item in historySection.items {
                guard let match = QPSearch.match(query: trimmed, candidate: item.payload) else {
                    continue
                }
                let updated = ALItem(
                    id: item.id,
                    kind: item.kind,
                    title: item.title,
                    subtitle: item.subtitle,
                    systemImage: item.systemImage,
                    accentColor: item.accentColor,
                    payload: item.payload,
                    category: item.category,
                    relevanceScore: match.score,
                    clipboardContentType: item.clipboardContentType,
                    clipboardMetadata: item.clipboardMetadata
                )
                if match.tier == .subsequence {
                    subsequence.append(updated)
                } else {
                    contiguous.append(updated)
                }
            }
            let matched = contiguous + subsequence
            if !matched.isEmpty {
                out.append(ALSection(
                    id: historySection.id,
                    title: historySection.title,
                    items: matched
                ))
            }
        }

        let trimmedPrefix = completionPrefix.trimmingCharacters(in: .whitespaces)
        if includeCompletions,
           !trimmedPrefix.isEmpty,
           let completionsSection = previousHeavy.first(where: { $0.id == "Completions" }) {
            let foldedPrefix = QPSearch.fold(trimmedPrefix)
            let matched = completionsSection.items.compactMap { item -> ALItem? in
                guard item.payload != trimmedPrefix,
                      QPSearch.fold(item.payload).hasPrefix(foldedPrefix)
                else { return nil }
                return ALItem(
                    id: item.id,
                    kind: item.kind,
                    title: item.title,
                    subtitle: item.subtitle,
                    systemImage: item.systemImage,
                    accentColor: item.accentColor,
                    payload: item.payload,
                    category: item.category,
                    relevanceScore: QPSearch.score(query: trimmedPrefix, candidate: item.payload),
                    clipboardContentType: item.clipboardContentType,
                    clipboardMetadata: item.clipboardMetadata
                )
            }
            if !matched.isEmpty {
                out.append(ALSection(
                    id: completionsSection.id,
                    title: completionsSection.title,
                    items: matched
                ))
            }
        }

        return out
    }
}

enum ALSectionRanking {
    static func sorted(_ sections: [ALSection], query: String) -> [ALSection] {
        sections.enumerated().sorted {
            let lhsScore = bestScore(in: $0.element, query: query)
            let rhsScore = bestScore(in: $1.element, query: query)
            if lhsScore != rhsScore { return lhsScore > rhsScore }
            let lhsPriority = priority($0.element)
            let rhsPriority = priority($1.element)
            return lhsPriority == rhsPriority ? $0.offset < $1.offset : lhsPriority < rhsPriority
        }.map(\.element)
    }

    private static func bestScore(in section: ALSection, query: String) -> Int {
        section.items.map { item in
            item.relevanceScore ?? QPSearch.score(query: query, candidate: item.title) ?? 0
        }.max() ?? 0
    }

    private static func priority(_ section: ALSection) -> Int {
        switch section.id {
        case "Terminal": return -2
        case "Calculator", "Launcher Features", "Mentions": return -1
        case "Active Terminals & Agents": return -1
        case "Applications", "Skills": return 0
        case "Command", "Completions", "Commands": return 1
        case "System", "Window", "Files", "Quicklinks", "Custom Commands", "Notes": return 2
        case "Session Search": return 3
        case "AI": return 4
        default: return 2
        }
    }
}

/// Result of the primary action: execute and dismiss, insert and remain open, or none.
enum ALActionResult {
    case executed
    case inserted
    case none
}

/// 面板内短暂提示（复制成功等）。
struct ALToast: Equatable {
    let message: String
    let systemImage: String
}

/// 输入被解释成的模式，用于底部提示栏。
enum ALMode {
    case browse   // 空输入：默认浏览
    case command           // The input is recognized as a command.
    case commandCandidates // Fine-grained command completion list.
    case ai                // AI prompt.
    case skill             // "/" skill picker.
    case clipboard
    case commandHistory
    case conversations
    case calculator
    case catalog
    case fileSearch
    case webSearch
    case notes
    case uninstall
    case quicklinks
    case snippetsBrowse
    case askAIOptions
    case windowSwitcher
    case mention
}

enum ALClipboardFilter: String, CaseIterable, Identifiable, Sendable {
    case all, text, image, file

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return String(localized: "All")
        case .text: return String(localized: "Text")
        case .image: return String(localized: "Images")
        case .file: return String(localized: "Files")
        }
    }
}

enum ALClipboardPins {
    private static let key = "AgenticLauncher.clipboardPinnedIDs"

    static func all() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    static func isPinned(_ itemID: String) -> Bool {
        all().contains(itemID)
    }

    static func toggle(_ itemID: String) {
        var set = all()
        if set.contains(itemID) {
            set.remove(itemID)
        } else {
            set.insert(itemID)
        }
        UserDefaults.standard.set(Array(set), forKey: key)
    }

    static func remove(_ itemID: String) {
        var set = all()
        if set.remove(itemID) != nil {
            UserDefaults.standard.set(Array(set), forKey: key)
        }
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

enum ALPage: Equatable {
    case root
    case clipboard
    case commandHistory
    case conversations
    case calculatorHistory
    case conversation(String)
    case fileSearch
    case webSearch
    case notes
    case uninstall
    case quicklinks
    case snippets
    case windowSwitcher
    /// Command candidates for the root Terminal result, opened with Tab.
    case commandCandidates
    /// Engine + model picker for the AdeckDaemon quick-entry row.
    case askAIOptions
}

/// AgenticLauncher panel view model: routes input into commands / AdeckDaemon / skills,
/// tracks selection, and exposes actions.
@MainActor
final class ALViewModel: ObservableObject {
    @Published var query: String = "" {
        didSet {
            if query != oldValue {
                userExplicitlySelectedInCurrentQuery = false
            }
            refresh()
        }
    }
    @Published private(set) var sections: [ALSection] = []
    @Published private(set) var mode: ALMode = .browse
    @Published var selectedID: ALItem.ID?
    @Published var page: ALPage = .root {
        didSet {
            if page != oldValue {
                userExplicitlySelectedInCurrentQuery = false
            }
        }
    }
    private var lastSelectionQuery: String?
    private var lastSelectionPage: ALPage?
    private var userExplicitlySelectedInCurrentQuery = false
    @Published private(set) var isCreatingSnippet = false
    /// Existing snippet ID when editing rather than creating a new snippet.
    @Published private(set) var editingSnippetID: String?
    /// Active type filter on the Clipboard History page.
    @Published var clipboardFilter: ALClipboardFilter = .all {
        didSet {
            guard clipboardFilter != oldValue, activeClipboardHistory else { return }
            lastHeavyQuery = nil
            refresh()
        }
    }
    /// Active scope filter on the unified Sessions & Bots subpage (`.conversations`).
    @Published var unifiedSessionScope: UnifiedSessionSearchScope = .all {
        didSet {
            guard unifiedSessionScope != oldValue, page == .conversations else { return }
            applyUnifiedSessionSections()
        }
    }
    /// Case / whole-word / regex search options on the unified Sessions & Bots subpage.
    @Published var unifiedSessionSearchOptions = AgentSessionSearchOptions() {
        didSet {
            guard unifiedSessionSearchOptions != oldValue, page == .conversations else { return }
            lastHeavyQuery = nil
            refreshConversations(immediate: true)
        }
    }
    /// Live per-bucket match counts displayed on the Sessions & Bots scope bar.
    @Published private(set) var unifiedSessionBucketCounts: (total: Int, running: Int, bot: Int, history: Int) = (0, 0, 0, 0)
    /// Inline regex validation error on the Sessions & Bots subpage.
    @Published private(set) var unifiedSessionSearchError: String?

    private var allUnifiedSessionItems: [UnifiedSessionSearchItem] = []
    private var unifiedSessionItemsByID: [String: UnifiedSessionSearchItem] = [:]
    private var cachedSessionHistoryRecords: [AgentSessionHistoryRecord] = []
    private var sessionHistoryLoaded = false
    private var sessionHistoryLoadTask: Task<Void, Never>?
    private var unifiedSessionSearchGeneration = 0

    func unifiedSessionItem(for id: String) -> UnifiedSessionSearchItem? {
        unifiedSessionItemsByID[id]
    }

    var unifiedSessionActivePattern: AgentSessionSearchPattern? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return try? AgentSessionSearchPattern(query: trimmed, options: unifiedSessionSearchOptions)
    }

    func cycleUnifiedSessionScope(reverse: Bool = false) {
        unifiedSessionScope = unifiedSessionScope.next(reverse: reverse)
    }

    func openUnifiedSessionSearch(query initialQuery: String) {
        stashedSearchQuery = self.query
        page = .conversations
        unifiedSessionScope = .all
        lastHeavyQuery = nil
        lastHeavySections = []
        resetClipboardPagination()
        AdeckDaemonStore.shared.preloadLocalSessionsIfNeeded()
        self.query = initialQuery
        refreshConversations(immediate: true)
    }

    func openUnifiedSession(
        _ item: UnifiedSessionSearchItem,
        snippet: UnifiedSessionMatchSnippet? = nil
    ) {
        suppressRestorePreviousAppOnHide = true
        UnifiedSessionJumpRouter.openVisual(
            item: item,
            snippet: snippet,
            query: query,
            options: unifiedSessionSearchOptions
        )
    }

    func performUnifiedSessionSecondaryAction(_ item: UnifiedSessionSearchItem) {
        suppressRestorePreviousAppOnHide = true
        UnifiedSessionJumpRouter.performSecondaryAction(item: item)
    }
    /// Non-nil while the user is typing an inline argument for a `{query}` Quicklink.
    @Published var pendingQuicklink: QPQuicklink?
    /// User-toggled ambient context chips attached to the next AdeckDaemon prompt.
    @Published var attachedContexts: Set<ALContextAttachment> = []
    /// Currently selected Adeck Bot ID for the launcher `BOTS` quick-entry row.
    @Published var selectedBotID: String = UserDefaults.standard.string(
        forKey: ALViewModel.selectedBotDefaultsKey
    ) ?? "assistant"

    private static let selectedBotDefaultsKey = "AgenticLauncher.selectedBotID"

    var enabledBots: [VaultAgentProfile] {
        let active = AdeckDaemonStore.shared.bots.filter { $0.enabled && $0.deletedAt == nil }
        if !active.isEmpty {
            return active
        }
        return [AdeckDaemonStore.shared.resolvedBot(forID: selectedBotID)]
    }

    var selectedBot: VaultAgentProfile {
        Self.resolveSelectedBot(selectedBotID: selectedBotID, in: enabledBots)
    }

    func selectBot(_ botID: String) {
        let trimmed = botID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        selectedBotID = trimmed
        UserDefaults.standard.set(trimmed, forKey: Self.selectedBotDefaultsKey)
    }

    static func resolveSelectedBot(
        selectedBotID: String,
        in bots: [VaultAgentProfile]
    ) -> VaultAgentProfile {
        if let exact = bots.first(where: { $0.id == selectedBotID }) {
            return exact
        }
        if let assistant = bots.first(where: { $0.id == "assistant" }) {
            return assistant
        }
        return bots.first ?? VaultAgentProfile.builtInDefaults[0]
    }

    static func botDisplayName(_ bot: VaultAgentProfile) -> String {
        let title = bot.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        let name = bot.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        return bot.id
    }

    func contextAttachmentLabel(for attachment: ALContextAttachment) -> String {
        if attachment == .terminal, let session = ambientContext?.activeAgentSession {
            return session.chipLabel
        }
        return attachment.label
    }

    func contextAttachmentIcon(for attachment: ALContextAttachment) -> String {
        if attachment == .terminal, ambientContext?.activeAgentSession != nil {
            return "sparkles"
        }
        return attachment.systemImage
    }

    func contextAttachmentTooltip(for attachment: ALContextAttachment) -> String {
        if attachment == .terminal, let session = ambientContext?.activeAgentSession {
            var lines: [String] = [session.chipLabel]
            if let cwd = session.cwd, !cwd.isEmpty {
                lines.append(Self.displayPath(cwd))
            }
            if !session.status.isEmpty {
                lines.append(session.status)
            }
            return lines.joined(separator: " · ")
        }
        if attachment == .terminal, let cwd = ambientContext?.terminalCwd, !cwd.isEmpty {
            return "\(attachment.label) · \(Self.displayPath(cwd))"
        }
        return attachment.label
    }
    /// Searchable `Cmd+K` Action Panel state.
    @Published var actionPanelPresented = false
    @Published var actionPanelFilter = ""
    @Published var actionPanelSelectedIndex = 0
    /// Keyboard selection index for `ALDirectoryMenu`.
    @Published var directoryMenuSelectedIndex = 0
    /// True while an async subpage query is in flight so empty views show a
    /// loading spinner instead of flashing "No results".
    @Published private(set) var isLoadingResults = false
    /// Tracks whether the launcher panel is currently visible so background
    /// AdeckDaemon store updates do not waste main-thread work while hidden.
    var isPanelVisible = false
    /// Ambient context captured right before the panel steals focus. Kept
    /// non-published so changes to terminal tail or clipboard text do not
    /// trigger full SwiftUI re-renders when the available chip set is unchanged.
    private(set) var ambientContext: ALAmbientContext.Snapshot?
    /// Available ambient context chip kinds shown in AI mode; published only
    /// when the set of available chips actually changes.
    @Published private(set) var availableContextAttachments: [ALContextAttachment] = []
    /// Frontmost app captured when the panel opened; used for window commands and paste-back.
    var previousApp: NSRunningApplication?
    /// Set by actions that intentionally transfer focus to a specific window/app/terminal
    /// (such as jumping to a live Adeck terminal, switching desktop windows, or launching
    /// an application) so `ALController.hide()` does not reactivate `previousApp` on top.
    private(set) var suppressRestorePreviousAppOnHide = false

    func markSuppressRestorePreviousAppOnHide() {
        suppressRestorePreviousAppOnHide = true
    }

    func consumeSuppressRestorePreviousAppOnHide() -> Bool {
        let suppressed = suppressRestorePreviousAppOnHide
        suppressRestorePreviousAppOnHide = false
        return suppressed
    }
    /// Non-nil when the panel is showing the chat detail for a AdeckDaemon conversation.
    var activeConversationID: String? {
        get {
            if case .conversation(let id) = page { return id }
            return nil
        }
        set {
            if let newValue {
                stashedConversationQuery = page == .conversations ? query : nil
                page = .conversation(newValue)
                AdeckDaemonStore.shared.selectSession(newValue)
            } else if case .conversation = page {
                page = .conversations
                lastHeavyQuery = nil
                let restoredQuery = stashedConversationQuery ?? ""
                stashedConversationQuery = nil
                query = restoredQuery
            }
        }
    }
    var activeClipboardHistory: Bool { page == .clipboard }
    var activeCalculatorHistory: Bool { page == .calculatorHistory }
    /// Whether the compact working-directory menu is open in the search header.
    @Published var directoryMenuPresented = false
    /// User-picked run directory for the next command / AI execution. Nil means
    /// fall back to the focused terminal's cwd (`workspace`).
    @Published private(set) var runDirectory: String?

    /// Directory the next command / AI will run in: an explicit pick wins, else the
    /// focused terminal cwd, else the home directory.
    var effectiveCwd: String { runDirectory ?? workspace ?? NSHomeDirectory() }
    var effectiveCwdDisplay: String { Self.displayPath(effectiveCwd) }
    var recentRunDirectories: [String] {
        ALDirectoryHistory.all().filter {
            Self.normalize($0) != Self.normalize(effectiveCwd)
        }
    }

    /// Set by ALController: presents an NSOpenPanel to choose a run directory. Lives
    /// on the controller because it owns the panel focus / dialog lifecycle.
    var onPickDirectory: (() -> Void)?

    /// In-panel toast, e.g. "Copied to clipboard" after calculator Enter.
    @Published var toast: ALToast?
    /// Last successful live calculation; committed on Enter or when leaving the calculator.
    private var pendingCalc: (expression: String, result: String)?
    private var toastTask: Task<Void, Never>?

    private var taskCancellable: AnyCancellable?
    /// Debounced background task for heavy queries (completions / apps / clipboard / snippets).
    private var heavyTask: Task<Void, Never>?
    /// Last scheduled heavy query key used to avoid redundant background FFI calls.
    private var lastHeavyQuery: String?
    /// Raw heavy sections from the most recent root background pass, re-filtered
    /// synchronously during the debounce window to prevent Terminal flicker.
    var lastHeavySections: [ALSection] = []
    /// In-flight pagination fetch for the Clipboard History detail page.
    private var clipboardLoadMoreTask: Task<Void, Never>?
    private var clipboardNextOffset: UInt64 = 0
    private var hasMoreClipboardRecords = false
    private var isLoadingMoreClipboard = false
    private var clipboardPaginationGeneration: UInt64 = 0
    /// The prompt held aside while the Ask AI options page borrows the search
    /// field, restored when that page closes.
    private var stashedAgentPrompt: String?
    /// The root query and full ranked list retained while the candidate page is open.
    private var stashedCommandQuery: String?
    /// The root query retained while a generated file or web search result is open.
    private var stashedSearchQuery: String?
    /// The list filter retained while a conversation detail is open.
    private var stashedConversationQuery: String?
    private var commandCandidates: [ALItem] = []

    init() {
        // Refresh the conversations subpage live when AdeckDaemon conversations
        // change state while that page is visible; otherwise mark dirty so
        // reopening the launcher onto Conversations picks up the change without
        // causing unrelated pages to flicker.
        taskCancellable = AdeckDaemonStore.shared.$sessions
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if self.isPanelVisible, self.page == .conversations {
                    self.conversationsDirty = false
                    self.refresh()
                } else {
                    self.conversationsDirty = true
                }
            }
    }

    private var commandsWarmed = false
    /// Guards concurrent app discovery scans when toggling the panel rapidly.
    private var isDiscoveringApps = false
    private var lastAppsDiscoveryAt: Date = .distantPast
    private static let appDiscoveryTTL: TimeInterval = 300
    @Published private(set) var workspace: String?
    /// Full installed app list cached for display-name fallback search.
    private var allApps: [ALSearchResult] = []
    /// Set when `AdeckDaemonStore.shared.sessions` updates while the Conversations
    /// subpage is not visible, so reopening onto Conversations refreshes only when needed.
    private var conversationsDirty = false
    /// Pasteboard `changeCount` captured during the most recent Clipboard History load.
    private var lastClipboardChangeCount: Int = -1

    static func contextAttachments(
        for snapshot: ALAmbientContext.Snapshot?
    ) -> [ALContextAttachment] {
        guard let snapshot else { return [] }
        var chips: [ALContextAttachment] = []
        if snapshot.selectedText?.isEmpty == false { chips.append(.selection) }
        if snapshot.clipboardText?.isEmpty == false { chips.append(.clipboard) }
        if snapshot.activeAgentSession != nil
            || snapshot.terminalSurfaceID?.isEmpty == false
            || snapshot.terminalCwd?.isEmpty == false
            || snapshot.terminalTail?.isEmpty == false {
            chips.append(.terminal)
        }
        return chips
    }

    /// Prepare each new presentation with the focused terminal's directory.
    /// Commands warm once; skills and apps refresh asynchronously without blocking
    /// input or forcing an immediate list reload when existing results are valid.
    func prepareIfNeeded(workspace: String?) {
        AL.invalidateCommandHistoryCache()
        if self.workspace != workspace {
            self.workspace = workspace
        }
        if runDirectory != nil {
            runDirectory = nil
        }
        let captured = ALAmbientContext.capture(previousApp: previousApp, workspace: workspace)
        ambientContext = captured
        let attachments = Self.contextAttachments(for: captured)
        if availableContextAttachments != attachments {
            availableContextAttachments = attachments
        }
        // Refresh skills asynchronously at most once per TTL so opening the panel
        // never blocks on disk scans or triggers redundant re-renders.
        ALSkillCatalog.refreshAsync(workspace: workspace) { [weak self] changed in
            guard let self, changed, self.isPanelVisible, self.mode == .skill else { return }
            self.refresh()
        }
        QPCalcPlus.refreshRatesIfNeeded()
        AdeckDaemonStore.shared.preloadLocalSessionsIfNeeded()
        AdeckDaemonStore.shared.refreshBots()

        if !commandsWarmed {
            commandsWarmed = true
            Task.detached(priority: .userInitiated) {
                AL.commandsWarm()
            }
        }
        refreshInstalledAppsIfStale()
    }

    /// Refresh the active page on panel presentation only when it has never been
    /// loaded yet or its backing data genuinely changed while hidden.
    func refreshForPresentationIfNeeded() {
        switch page {
        case .root:
            if sections.isEmpty && lastHeavyQuery == nil {
                refresh()
            }
        case .conversations:
            if conversationsDirty || sections.isEmpty {
                conversationsDirty = false
                refresh()
            }
        case .clipboard:
            let changeCount = NSPasteboard.general.changeCount
            if sections.isEmpty || lastClipboardChangeCount != changeCount {
                lastHeavyQuery = nil
                refreshClipboardHistory(silent: !sections.isEmpty)
            }
        case .windowSwitcher:
            refreshWindowSwitcher()
        case .conversation:
            break
        case .commandHistory, .calculatorHistory, .fileSearch, .webSearch,
             .notes, .uninstall, .quicklinks, .snippets, .commandCandidates, .askAIOptions:
            if sections.isEmpty && lastHeavyQuery == nil {
                refresh()
            }
        }
    }

    /// Explicitly refresh the active page and background catalogs (e.g. via Cmd+R).
    func forceRefresh() {
        lastHeavyQuery = nil
        lastClipboardChangeCount = -1
        conversationsDirty = false
        sessionHistoryLoaded = false
        ALSkillCatalog.refreshAsync(workspace: workspace, force: true) { [weak self] changed in
            guard let self, changed, self.isPanelVisible, self.mode == .skill else { return }
            self.refresh()
        }
        refreshInstalledAppsIfStale(force: true)
        refresh()
    }

    /// Re-discover installed apps in the background at most once per TTL (or on first open).
    private func refreshInstalledAppsIfStale(force: Bool = false) {
        guard !isDiscoveringApps else { return }
        if !force, !allApps.isEmpty, Date().timeIntervalSince(lastAppsDiscoveryAt) < Self.appDiscoveryTTL {
            return
        }
        isDiscoveringApps = true
        Task.detached(priority: .userInitiated) {
            let list = AL.discoverAppsList()
            for r in list {
                _ = ALAppNameCache.shared.searchAliases(
                    forPath: r.path,
                    fallback: r.displayName,
                    searchName: r.searchName
                )
            }
            await MainActor.run {
                let changed = self.allApps != list
                self.allApps = list
                self.lastAppsDiscoveryAt = Date()
                self.isDiscoveringApps = false
                if changed {
                    self.lastHeavyQuery = nil
                    if self.isPanelVisible {
                        self.refresh()
                    }
                }
            }
        }
    }

    func openPage(_ page: ALPage) {
        self.page = page
        lastHeavyQuery = nil
        lastHeavySections = []
        resetClipboardPagination()
        if page == .conversations {
            AdeckDaemonStore.shared.preloadLocalSessionsIfNeeded()
        }
        query = ""
        refresh()
    }

    private func openSearchPage(_ page: ALPage, query: String) {
        stashedSearchQuery = self.query
        self.page = page
        lastHeavyQuery = nil
        lastHeavySections = []
        resetClipboardPagination()
        self.query = query
    }

    func closePage() {
        let closingPage = page
        heavyTask?.cancel()
        heavyTask = nil
        setLoadingResults(false)
        page = .root
        lastHeavyQuery = nil
        lastHeavySections = []
        resetClipboardPagination()
        // Restore the text borrowed by a picker; ordinary feature pages return
        // to the empty launcher root.
        switch closingPage {
        case .askAIOptions:
            query = stashedAgentPrompt ?? ""
        case .commandCandidates:
            query = stashedCommandQuery ?? ""
        case .fileSearch, .webSearch:
            query = stashedSearchQuery ?? ""
        case .conversations:
            query = stashedSearchQuery ?? ""
        default:
            query = ""
        }
        stashedAgentPrompt = nil
        stashedCommandQuery = nil
        stashedSearchQuery = nil
        refresh()
    }

    func beginSnippetCreation() {
        directoryMenuPresented = false
        actionPanelPresented = false
        editingSnippetID = nil
        isCreatingSnippet = true
    }

    func beginSnippetEditing(itemID: String) {
        let snippetID = itemID.hasPrefix("snip:") ? String(itemID.dropFirst(5)) : itemID
        directoryMenuPresented = false
        actionPanelPresented = false
        editingSnippetID = snippetID
        isCreatingSnippet = true
    }

    var editingSnippet: ALSnippet? {
        guard let editingSnippetID else { return nil }
        return AL.loadSnippets()
            .compactMap(ALSnippet.init(json:))
            .first(where: { $0.id == editingSnippetID })
    }

    func cancelSnippetCreation() {
        editingSnippetID = nil
        isCreatingSnippet = false
    }

    @discardableResult
    func saveNewSnippet(name: String, keyword: String, expansion: String) -> Bool {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty,
              !expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return false }

        var items = AL.loadSnippets().compactMap { json -> [String: String]? in
            guard let id = json["id"] as? String,
                  let existingExpansion = json["expansion"] as? String
            else { return nil }
            return [
                "id": id,
                "name": (json["name"] as? String) ?? id,
                "keyword": (json["keyword"] as? String) ?? "",
                "expansion": existingExpansion,
            ]
        }
        let targetID = editingSnippetID ?? UUID().uuidString
        let record: [String: String] = [
            "id": targetID,
            "name": cleanName,
            "keyword": cleanKeyword,
            "expansion": expansion,
        ]
        if let idx = items.firstIndex(where: { $0["id"] == targetID }) {
            items[idx] = record
        } else {
            items.append(record)
        }
        AL.saveSnippets(items)
        ALSnippetExpander.shared.reloadSnippets()
        editingSnippetID = nil
        isCreatingSnippet = false
        openPage(.snippets)
        return true
    }

    func deleteSnippet(itemID: String) {
        let snippetID = itemID.hasPrefix("snip:") ? String(itemID.dropFirst(5)) : itemID
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Delete Snippet")
        alert.informativeText = String(localized: "Are you sure you want to delete this snippet?")
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.level = .modalPanel
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let remaining = AL.loadSnippets().compactMap { json -> [String: String]? in
            guard let id = json["id"] as? String,
                  id != snippetID,
                  let existingExpansion = json["expansion"] as? String
            else { return nil }
            return [
                "id": id,
                "name": (json["name"] as? String) ?? id,
                "keyword": (json["keyword"] as? String) ?? "",
                "expansion": existingExpansion,
            ]
        }
        AL.saveSnippets(remaining)
        ALSnippetExpander.shared.reloadSnippets()
        lastHeavyQuery = nil
        refresh()
    }

    /// Open the agent + model picker for the Ask AI row, keeping the prompt aside
    /// so the search field can filter the picker instead.
    func openAskAIOptions() {
        stashedAgentPrompt = query
        openPage(.askAIOptions)
    }

    /// Open the terminal detail page with an independent category query.
    @discardableResult
    func openCommandCandidates() -> Bool {
        guard canOpenCommandCandidates else { return false }
        stashedCommandQuery = query
        page = .commandCandidates
        lastHeavyQuery = nil
        lastHeavySections = []
        refresh()
        return true
    }

    /// Whether Tab can drill into the selected Terminal result.
    var canOpenCommandCandidates: Bool {
        guard page == .root else { return false }
        return selectedItem?.kind == .command
    }

    /// Whether the current selection has an Ask AI options page behind Tab.
    var canOpenAskAIOptions: Bool {
        guard page == .root, activeConversationID == nil else { return false }
        return selectedItem?.kind == .agentPrompt
    }

    /// Opens the detail surface associated with the current selection.
    @discardableResult
    func openSelectedDetail() -> Bool {
        guard let item = selectedItem else { return false }
        switch item.kind {
        case .clipboardHistory:
            openPage(.clipboard)
        case .commandHistory:
            openPage(.commandHistory)
        case .conversations:
            openPage(.conversations)
        case .searchAllSessions where page == .root:
            openUnifiedSessionSearch(query: item.payload)
        case .command:
            return openCommandCandidates()
        case .agentPrompt:
            openPage(.conversations)
        case .fileSearchQuery where page == .root:
            openSearchPage(.fileSearch, query: item.payload)
        case .webSearchQuery where page == .root:
            openSearchPage(.webSearch, query: item.payload)
        case .catalog where item.payload == QPCommandID.clipboardHistory.rawValue:
            openPage(.clipboard)
        default:
            return false
        }
        return true
    }

    var isSubPage: Bool {
        page != .root && activeConversationID == nil
    }

    private func setMode(_ newMode: ALMode) {
        if mode != newMode {
            mode = newMode
        }
    }

    private func setLoadingResults(_ newValue: Bool) {
        if isLoadingResults != newValue {
            isLoadingResults = newValue
        }
    }

    private func setSections(_ newSections: [ALSection]) {
        if sections != newSections {
            sections = newSections
        }
    }

    private func setSelectedID(_ newID: ALItem.ID?) {
        if selectedID != newID {
            selectedID = newID
        }
    }

    /// Recompute the active mode and sections for the current query.
    ///
    /// Executes in two passes so typing stays responsive: the main thread computes
    /// instant, IO-free results (mode detection, primary rows, synchronous sections),
    /// while FFI/disk/SQLite lookups (completions, apps, clipboard, snippets) run
    /// on a debounced background task.
    func refresh() {
        switch page {
        case .commandHistory:
            refreshCommandHistory()
            return
        case .conversations:
            refreshConversations()
            return
        case .calculatorHistory:
            refreshCalculatorHistory()
            return
        case .clipboard:
            refreshClipboardHistory()
            return
        case .fileSearch:
            refreshFileSearch()
            return
        case .webSearch:
            refreshWebSearch()
            return
        case .notes:
            refreshNotes()
            return
        case .uninstall:
            refreshUninstall()
            return
        case .quicklinks:
            refreshQuicklinks()
            return
        case .snippets:
            refreshSnippetsBrowse()
            return
        case .windowSwitcher:
            refreshWindowSwitcher()
            return
        case .commandCandidates:
            refreshCommandCandidates()
            return
        case .askAIOptions:
            refreshAskAIOptions()
            return
        case .root, .conversation:
            setLoadingResults(false)
        }

        let raw = query
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let instant = buildInstant(raw: raw, trimmed: trimmed)
        setMode(instant.mode)

        // Publish instant results immediately (primary row and synchronous
        // sections). Retain non-terminal heavy sections and re-filter cached
        // terminal history/completions against the new query so the Terminal
        // section does not disappear and reappear during the 50ms debounce.
        let keptHeavy: [ALSection]
        if instant.wantsHeavy {
            let keptOtherHeavy = sections.filter {
                Self.heavySectionIDs.contains($0.id) && !ALTerminalResults.sectionIDs.contains($0.id)
            }
            let keptTerminalHeavy = ALTerminalResults.retainedHeavySections(
                from: lastHeavySections,
                query: instant.secondaryQuery,
                includeCompletions: instant.includeCompletions,
                completionPrefix: instant.completionPrefix
            )
            keptHeavy = keptTerminalHeavy + keptOtherHeavy
        } else {
            keptHeavy = []
            lastHeavySections = []
        }
        commandCandidates = ALTerminalResults.candidates(primary: instant.primary, heavy: keptHeavy)
        let instantSections = instant.assemble(heavy: keptHeavy)
        setSections(instantSections)
        reconcileSelection()

        guard instant.wantsHeavy else {
            heavyTask?.cancel()
            heavyTask = nil
            lastHeavyQuery = nil
            return
        }

        // Skip scheduling duplicate background work when the query is unchanged
        // (for example, when live conversation state triggers refresh()).
        guard raw != lastHeavyQuery else { return }
        lastHeavyQuery = raw

        let appsSnapshot = allApps
        let includeCompletions = instant.includeCompletions
        let completionPrefix = instant.completionPrefix
        let secondaryQuery = instant.secondaryQuery

        heavyTask?.cancel()
        heavyTask = Task { [weak self] in
            // Debounce rapid keystrokes before running FFI/disk queries.
            try? await Task.sleep(nanoseconds: 50_000_000)
            if Task.isCancelled { return }
            let heavy = await Task.detached(priority: .userInitiated) {
                Self.buildHeavy(
                    secondaryQuery: secondaryQuery,
                    includeCompletions: includeCompletions,
                    completionPrefix: completionPrefix,
                    allApps: appsSnapshot
                )
            }.value
            if Task.isCancelled { return }
            guard let self, self.page == .root, self.query == raw else { return }
            self.lastHeavySections = heavy
            self.commandCandidates = ALTerminalResults.candidates(
                primary: instant.primary,
                heavy: heavy
            )
            let updatedSections = instant.assemble(heavy: heavy)
            self.setSections(updatedSections)
            self.reconcileSelection(replacingFallback: true)
        }
    }

    private static let clipboardSectionID = "Clipboard Records"

    private struct ClipboardRecordsPage: Sendable {
        let items: [ALItem]
        let nextOffset: UInt64
        let hasMore: Bool
    }

    private func resetClipboardPagination() {
        clipboardPaginationGeneration &+= 1
        clipboardLoadMoreTask?.cancel()
        clipboardLoadMoreTask = nil
        clipboardNextOffset = 0
        hasMoreClipboardRecords = false
        isLoadingMoreClipboard = false
    }

    /// Clipboard History is a second-level page. Only this page searches record
    /// contents; the launcher root exposes one entry for the feature itself.
    private func refreshClipboardHistory(silent: Bool = false) {
        let raw = query
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let filter = clipboardFilter
        let requestKey = "clipboard:\(filter.rawValue):\(raw)"
        setMode(.clipboard)

        // Do not carry first-level applications/commands into the detail page.
        let hasNonClipboardItems = sections.flatMap(\.items).contains { $0.kind != .clipboard }
        if hasNonClipboardItems {
            setSections([])
            setSelectedID(nil)
        }

        guard requestKey != lastHeavyQuery else { return }
        lastHeavyQuery = requestKey
        lastClipboardChangeCount = NSPasteboard.general.changeCount
        if !silent && sections.isEmpty {
            setLoadingResults(true)
        }
        resetClipboardPagination()
        let generation = clipboardPaginationGeneration
        heavyTask?.cancel()
        heavyTask = Task { [weak self] in
            if !silent {
                try? await Task.sleep(nanoseconds: 50_000_000)
                if Task.isCancelled { return }
            }
            let page = await Task.detached(priority: .userInitiated) {
                Self.clipboardRecordsPage(query: trimmed, offset: 0, filter: filter)
            }.value
            if Task.isCancelled { return }
            guard let self,
                  self.activeClipboardHistory,
                  self.query == raw,
                  self.clipboardPaginationGeneration == generation
            else { return }
            self.setLoadingResults(false)
            self.clipboardNextOffset = page.nextOffset
            self.hasMoreClipboardRecords = page.hasMore
            self.isLoadingMoreClipboard = false
            self.setSections(page.items.isEmpty
                ? []
                : [.init(
                    id: Self.clipboardSectionID,
                    title: String(localized: "Clipboard History"),
                    items: page.items
                )])
            self.reconcileSelection()
        }
    }

    /// Prefetch the next page of clipboard records as scrolling or keyboard
    /// selection approaches the end of the currently loaded list.
    func loadMoreClipboardHistoryIfNeeded(currentItemID: ALItem.ID) {
        guard activeClipboardHistory,
              hasMoreClipboardRecords,
              !isLoadingMoreClipboard,
              let sectionIndex = sections.firstIndex(where: { $0.id == Self.clipboardSectionID })
        else { return }

        let currentItems = sections[sectionIndex].items
        guard ALClipboardHistoryPagination.shouldLoadMore(
            currentItemID: currentItemID,
            items: currentItems,
            hasMore: hasMoreClipboardRecords,
            isLoading: isLoadingMoreClipboard
        ) else { return }

        let raw = query
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let filter = clipboardFilter
        let offset = clipboardNextOffset
        let generation = clipboardPaginationGeneration
        isLoadingMoreClipboard = true

        clipboardLoadMoreTask?.cancel()
        clipboardLoadMoreTask = Task { [weak self] in
            let page = await Task.detached(priority: .userInitiated) {
                Self.clipboardRecordsPage(query: trimmed, offset: offset, filter: filter)
            }.value
            if Task.isCancelled { return }
            guard let self,
                  self.activeClipboardHistory,
                  self.query == raw,
                  self.clipboardPaginationGeneration == generation
            else { return }
            self.isLoadingMoreClipboard = false
            self.clipboardNextOffset = page.nextOffset
            self.hasMoreClipboardRecords = page.hasMore
            guard let idx = self.sections.firstIndex(where: { $0.id == Self.clipboardSectionID }) else { return }
            let merged = ALClipboardHistoryPagination.appendUnique(
                self.sections[idx].items,
                incoming: page.items
            )
            self.sections[idx] = ALSection(
                id: Self.clipboardSectionID,
                title: self.sections[idx].title,
                items: merged
            )
        }
    }

    func closeClipboardHistory() {
        closePage()
    }

    private func refreshCommandHistory() {
        setMode(.commandHistory)
        let raw = query
        let requestKey = "command-history:\(raw)"
        if sections.contains(where: { $0.id != "Command History" }) {
            setSections([])
            setSelectedID(nil)
        }
        guard requestKey != lastHeavyQuery else { return }
        lastHeavyQuery = requestKey
        if sections.isEmpty {
            setLoadingResults(true)
        }
        heavyTask?.cancel()
        heavyTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 50_000_000)
            if Task.isCancelled { return }
            let commands = await Task.detached(priority: .userInitiated) {
                AL.commandsWarm()
                return AL.commandsHistory(raw.trimmingCharacters(in: .whitespaces))
            }.value
            guard !Task.isCancelled, let self, self.page == .commandHistory, self.query == raw else { return }
            self.setLoadingResults(false)
            let items = commands.map {
                ALItem(
                    id: "command-history:\($0)",
                    kind: .command,
                    title: $0,
                    subtitle: String(localized: "Run in Terminal"),
                    systemImage: "clock.arrow.circlepath",
                    accentColor: .blue,
                    payload: $0
                )
            }
            self.setSections(items.isEmpty
                ? []
                : [.init(id: "Command History", title: String(localized: "Command History"), items: items)])
            self.reconcileSelection()
        }
    }

    private func refreshConversations(immediate: Bool = false) {
        setMode(.conversations)
        conversationsDirty = false
        let raw = query
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let options = unifiedSessionSearchOptions

        if !trimmed.isEmpty {
            do {
                _ = try AgentSessionSearchPattern(query: trimmed, options: options)
                if unifiedSessionSearchError != nil { unifiedSessionSearchError = nil }
            } catch {
                unifiedSessionSearchError = String(localized: "Invalid regular expression")
                setLoadingResults(false)
                return
            }
        } else if unifiedSessionSearchError != nil {
            unifiedSessionSearchError = nil
        }

        if cachedSessionHistoryRecords.isEmpty {
            cachedSessionHistoryRecords = AgentSessionScanner.cachedSessionHistory()
        }
        if !sessionHistoryLoaded && sessionHistoryLoadTask == nil {
            sessionHistoryLoadTask = Task { [weak self] in
                let scanned = await Task.detached(priority: .utility) {
                    AgentSessionScanner.sessionHistory()
                }.value
                guard !Task.isCancelled, let self else { return }
                self.cachedSessionHistoryRecords = scanned
                self.sessionHistoryLoaded = true
                self.sessionHistoryLoadTask = nil
                if self.page == .conversations {
                    self.lastHeavyQuery = nil
                    self.refreshConversations(immediate: true)
                }
            }
        }

        let requestKey = "unified-sessions:\(options.matchCase):\(options.matchWholeWord):\(options.useRegularExpression):\(raw)"
        guard immediate || requestKey != lastHeavyQuery else { return }
        lastHeavyQuery = requestKey

        let collected = UnifiedSessionCollector.liveRunningAgentItems()
        let botSnapshot = UnifiedSessionCollector.botSessionItems()
        let historySnapshot = cachedSessionHistoryRecords
        let excludingIDs = collected.activeSessionIDs.union(AdeckHUDManager.shared.liveSessionIDs())

        unifiedSessionSearchGeneration &+= 1
        let generation = unifiedSessionSearchGeneration
        let hasPreviousItems = !allUnifiedSessionItems.isEmpty
        if !hasPreviousItems {
            setLoadingResults(true)
        }

        heavyTask?.cancel()
        heavyTask = Task { [weak self] in
            if !immediate && !trimmed.isEmpty {
                try? await Task.sleep(nanoseconds: 90_000_000)
            }
            guard !Task.isCancelled else { return }
            let items = await UnifiedSessionSearchEngine.search(
                query: trimmed,
                options: options,
                scope: .all,
                agentFilterID: nil,
                directoryFilterPath: nil,
                runningItems: collected.items,
                botItems: botSnapshot,
                historyRecords: historySnapshot,
                excludingLiveSessionIDs: excludingIDs
            )
            guard !Task.isCancelled,
                  let self,
                  self.page == .conversations,
                  self.unifiedSessionSearchGeneration == generation else { return }
            self.setLoadingResults(false)
            self.allUnifiedSessionItems = items
            self.unifiedSessionItemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            var running = 0
            var bot = 0
            var history = 0
            for entry in items {
                switch entry.bucket {
                case .running: running += 1
                case .bot: bot += 1
                case .history: history += 1
                }
            }
            self.unifiedSessionBucketCounts = (running + bot + history, running, bot, history)
            self.applyUnifiedSessionSections()
        }
    }

    private func applyUnifiedSessionSections() {
        let filtered: [UnifiedSessionSearchItem]
        switch unifiedSessionScope {
        case .all:
            filtered = allUnifiedSessionItems
        case .running:
            filtered = allUnifiedSessionItems.filter { $0.bucket == .running }
        case .bot:
            filtered = allUnifiedSessionItems.filter { $0.bucket == .bot }
        case .history:
            filtered = allUnifiedSessionItems.filter { $0.bucket == .history }
        }

        var runningItems: [ALItem] = []
        var botItems: [ALItem] = []
        var historyItems: [ALItem] = []

        for entry in filtered {
            let alItem = ALItem(
                id: entry.id,
                kind: .unifiedSession,
                title: entry.title,
                subtitle: entry.shortDirectory.isEmpty ? entry.sourceDisplayName : entry.shortDirectory,
                systemImage: entry.bucket == .bot ? "cpu" : "bubble.left.and.bubble.right",
                accentColor: entry.bucket == .bot ? .purple : .blue,
                payload: entry.id,
                relevanceScore: entry.relevanceScore,
                agentSource: entry.agentRecord?.source.id
            )
            switch entry.bucket {
            case .running: runningItems.append(alItem)
            case .bot: botItems.append(alItem)
            case .history: historyItems.append(alItem)
            }
        }

        var nextSections: [ALSection] = []
        if !runningItems.isEmpty {
            nextSections.append(ALSection(
                id: "Unified Running",
                title: UnifiedSessionBucket.running.sectionTitle,
                items: runningItems
            ))
        }
        if !botItems.isEmpty {
            nextSections.append(ALSection(
                id: "Unified Bots",
                title: UnifiedSessionBucket.bot.sectionTitle,
                items: botItems
            ))
        }
        if !historyItems.isEmpty {
            nextSections.append(ALSection(
                id: "Unified History",
                title: UnifiedSessionBucket.history.sectionTitle,
                items: Array(historyItems.prefix(60))
            ))
        }
        setSections(nextSections)
        reconcileSelection()
    }

    /// Calculator history subpage: filters locally on the main thread (at most 50 entries).
    private func refreshCalculatorHistory() {
        setMode(.calculator)
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let entries = ALCalculatorHistory.all()
        let filtered = q.isEmpty
            ? entries
            : entries.filter { $0.expression.lowercased().contains(q) || $0.result.lowercased().contains(q) }
        let items = filtered.map { e in
            ALItem(
                id: "calc-history:\(e.id)",
                kind: .calculator,
                title: e.expression,
                subtitle: "",
                systemImage: "clock.arrow.circlepath",
                accentColor: .gray,
                payload: e.result
            )
        }
        setSections(items.isEmpty
            ? []
            : [.init(
                id: "Calculator History",
                title: String(localized: "Calculator History"),
                items: items
            )])
        reconcileSelection()
    }

    func closeCalculatorHistory() {
        closePage()
    }

    /// Cancels an active File Search subprocess without discarding results already found.
    func stopFileSearch() {
        heavyTask?.cancel()
        heavyTask = nil
        setLoadingResults(false)
    }

    private func refreshFileSearch() {
        setMode(.fileSearch)
        let raw = query
        let requestKey = "files:\(raw)"
        guard requestKey != lastHeavyQuery else { return }
        lastHeavyQuery = requestKey
        heavyTask?.cancel()
        heavyTask = nil

        guard QPFileSearch.isSearchableQuery(raw) else {
            setLoadingResults(false)
            setSections([])
            reconcileSelection()
            return
        }

        let activeWorkspace = effectiveCwd
        setLoadingResults(true)
        heavyTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000)
            if Task.isCancelled { return }
            await QPFileSearch.searchProgressive(
                raw,
                workspace: activeWorkspace,
                limit: 30
            ) { [weak self] hits in
                await MainActor.run {
                    guard let self,
                          self.page == .fileSearch,
                          self.query == raw,
                          !Task.isCancelled else { return }
                    let items = hits.map { $0.asItem() }
                    self.setSections(items.isEmpty
                        ? []
                        : [.init(id: "Files", title: String(localized: "Files"), items: items)])
                    self.reconcileSelection()
                }
            }
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self, self.page == .fileSearch, self.query == raw else { return }
                self.setLoadingResults(false)
            }
        }
    }

    private func refreshWebSearch() {
        setMode(.webSearch)
        heavyTask?.cancel()
        heavyTask = nil
        lastHeavyQuery = nil
        guard let section = Self.searchActionSection(query: query, fileSearchEnabled: false),
              let item = section.items.first(where: { $0.kind == .webSearchQuery })
        else {
            setSections([])
            setSelectedID(nil)
            return
        }
        setSections([ALSection(id: "Search", title: String(localized: "Search"), items: [item])])
        reconcileSelection()
    }

    private func refreshNotes() {
        setMode(.notes)
        let items = QPNotes.items(matching: query)
        setSections(items.isEmpty
            ? []
            : [.init(id: "Notes", title: String(localized: "Notes"), items: items)])
        reconcileSelection()
    }

    private func refreshUninstall() {
        setMode(.uninstall)
        let items = QPUninstall.items(from: allApps, matching: query)
        setSections(items.isEmpty
            ? []
            : [.init(id: "Uninstall", title: String(localized: "Uninstall App"), items: items)])
        reconcileSelection()
    }

    private func refreshQuicklinks() {
        setMode(.quicklinks)
        let q = query.trimmingCharacters(in: .whitespaces)
        let items = QPQuicklinks.all().compactMap { link -> ALItem? in
            if !q.isEmpty,
               QPSearch.match(query: q, candidate: link.name) == nil,
               QPSearch.match(query: q, candidate: link.keyword) == nil {
                return nil
            }
            return ALItem(
                id: "qp-link:\(link.id)",
                kind: .quicklink,
                title: link.name,
                subtitle: link.destination,
                systemImage: "link",
                accentColor: .blue,
                payload: link.id
            )
        }
        setSections(items.isEmpty
            ? []
            : [.init(id: "Quicklinks", title: String(localized: "Quicklinks"), items: items)])
        reconcileSelection()
    }

    private func refreshSnippetsBrowse() {
        setMode(.snippetsBrowse)
        setLoadingResults(false)
        let snippetSection = Self.snippetSection(query: query, limit: nil)
        setSections(snippetSection.items.isEmpty ? [] : [snippetSection])
        reconcileSelection()
    }

    private func refreshWindowSwitcher() {
        setMode(.windowSwitcher)
        setLoadingResults(false)
        heavyTask?.cancel()
        heavyTask = nil
        lastHeavyQuery = nil
        let items = QPWindowSwitcher.items(matching: query)
        setSections(items.isEmpty
            ? []
            : [.init(id: "Open Windows", title: String(localized: "Open Windows"), items: items)])
        reconcileSelection()
    }

    /// The terminal detail page refines the root query across command sources.
    /// Candidate rows execute with Return and fill the search field with Tab.
    private func refreshCommandCandidates() {
        setMode(.commandCandidates)
        let raw = query
        let filter = raw.trimmingCharacters(in: .whitespaces)
        let requestKey = "command-candidates:\(raw)"
        guard requestKey != lastHeavyQuery else { return }
        lastHeavyQuery = requestKey
        if sections.contains(where: { $0.id != "Command Candidates" }) {
            setSections([])
            setSelectedID(nil)
        }
        if sections.isEmpty {
            setLoadingResults(true)
        }
        heavyTask?.cancel()
        heavyTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 50_000_000)
            if Task.isCancelled { return }
            let items = await Task.detached(priority: .userInitiated) {
                AL.commandsWarm()
                let allHistory = AL.commandsHistory("", limit: 1_000)
                let contiguousHistory: [String]
                let subsequenceHistory: [String]
                if filter.isEmpty {
                    contiguousHistory = Array(allHistory.prefix(100))
                    subsequenceHistory = []
                } else {
                    let ranked = ALTerminalResults.rankHistoryCommands(allHistory, query: filter).prefix(100)
                    contiguousHistory = ranked.filter { $0.match.tier != .subsequence }.map(\.command)
                    subsequenceHistory = ranked.filter { $0.match.tier == .subsequence }.map(\.command)
                }
                let suggestions = filter.isEmpty ? [] : AL.commandsSuggest(filter, limit: 100)
                var seen = Set<String>()
                let candidates = contiguousHistory.map { ($0, true) }
                    + suggestions.map { ($0.command, $0.source == "history") }
                    + subsequenceHistory.map { ($0, true) }
                return candidates.compactMap { command, isHistory -> ALItem? in
                    guard seen.insert(command).inserted else { return nil }
                    let subtitle = isHistory
                        ? String(localized: "Command History")
                        : String(localized: "Command")
                    return ALItem(
                        id: "command-candidate:\(command)",
                        kind: .commandCompletion,
                        title: command,
                        subtitle: subtitle,
                        systemImage: isHistory ? "clock.arrow.circlepath" : "terminal",
                        accentColor: .blue,
                        payload: command
                    )
                }
            }.value
            guard !Task.isCancelled,
                  let self,
                  self.page == .commandCandidates,
                  self.query == raw
            else { return }
            self.setLoadingResults(false)
            self.setSections(items.isEmpty
                ? []
                : [.init(id: "Command Candidates", title: String(localized: "Completions"), items: items)])
            self.reconcileSelection()
        }
    }

    /// The AdeckDaemon engine + model picker page. Typing filters both lists, and
    /// anything typed that isn't a known model becomes a custom model the user can pick.
    private func refreshAskAIOptions() {
        setMode(.askAIOptions)
        let settings = AdeckDaemonSettings.shared
        let filter = query.trimmingCharacters(in: .whitespaces)

        func matches(_ candidate: String) -> Bool {
            filter.isEmpty || QPSearch.match(query: filter, candidate: candidate) != nil
        }

        let installed = ALAgentCatalog.installed()
        let activeAgent = settings.driverAgent
        settings.refreshDetectedModels(for: activeAgent) { [weak self] in
            guard let self, self.mode == .askAIOptions else { return }
            self.refreshAskAIOptions()
        }

        let agentItems = installed.filter { matches($0.displayName) }.map { agent -> ALItem in
            let isActive = agent.id == activeAgent.id
            return ALItem(
                id: "askai-agent:\(agent.id)",
                kind: .askAIAgent,
                title: agent.displayName,
                subtitle: isActive ? String(localized: "In use") : "",
                systemImage: isActive ? "checkmark.circle.fill" : "terminal",
                accentColor: isActive ? .green : .gray,
                payload: agent.id
            )
        }

        var out: [ALSection] = []
        if installed.isEmpty {
            // An empty page would read as a bug. Say what's wrong instead; the
            // payload is deliberately unusable so Return does nothing.
            out.append(.init(
                id: "Ask AI Agent",
                title: String(localized: "Agent"),
                items: [ALItem(
                    id: "askai-agent-none",
                    kind: .askAIAgent,
                    title: String(localized: "No agent installed"),
                    subtitle: String(localized: "Install Claude Code, Codex, Cursor, TraeCli, Antigravity, OpenCode, or Gemini"),
                    systemImage: "exclamationmark.triangle",
                    accentColor: .orange,
                    payload: ""
                )]))
        } else if !agentItems.isEmpty {
            out.append(.init(
                id: "Ask AI Agent",
                title: String(localized: "Agent"),
                items: agentItems))
        }

        let activeModel = settings.driverModelID
        let availableModels = settings.models(for: activeAgent)
        var modelItems = availableModels
            .filter { matches($0.displayName) || matches($0.id) }
            .map { model -> ALItem in
                let isActive = model.id == activeModel
                return ALItem(
                    id: "askai-model:\(model.id)",
                    kind: .askAIModel,
                    title: model.displayName,
                    subtitle: isActive ? String(localized: "In use") : "",
                    systemImage: isActive ? "checkmark.circle.fill" : "cpu",
                    accentColor: isActive ? .green : .gray,
                    payload: model.id
                )
            }

        // A model list can never keep up with these CLIs, so whatever the
        // user types is offered as a model in its own right.
        let known = availableModels.map(\.id)
        if !filter.isEmpty, !known.contains(filter) {
            modelItems.append(ALItem(
                id: "askai-model-custom",
                kind: .askAIModel,
                title: filter,
                subtitle: String(localized: "Use as model"),
                systemImage: "square.and.pencil",
                accentColor: .purple,
                payload: filter
            ))
        }

        if !modelItems.isEmpty {
            out.append(.init(
                id: "Ask AI Model",
                title: String(localized: "Model for \(activeAgent.displayName)"),
                items: modelItems))
        }

        setSections(out)
        reconcileSelection()
    }

    /// Always resets focus to the first record whenever the user enters new input
    /// or changes pages, while preserving an explicit manual selection made for
    /// the current query when unrelated background state updates arrive.
    private func reconcileSelection(replacingFallback: Bool = false) {
        let defaultID = defaultSelectionID
        let queryOrPageChanged = (lastSelectionQuery != query || lastSelectionPage != page)
        lastSelectionQuery = query
        lastSelectionPage = page

        if queryOrPageChanged || !userExplicitlySelectedInCurrentQuery {
            setSelectedID(defaultID)
            return
        }
        if replacingFallback,
           let selectedID,
           selectedID == "agent" || selectedID == "command",
           selectedID != defaultID {
            setSelectedID(defaultID)
            return
        }
        if let sel = selectedID, sections.flatMap(\.items).contains(where: { $0.id == sel }) {
            return
        }
        setSelectedID(defaultID)
    }

    /// 默认应获得焦点的项。Working Directory 行只能通过方向键 / ⌘N 主动选中，永远不做
    /// 默认焦点（否则命令/AI 模式下回车会误落到目录切换器上），故跳过。
    private var defaultSelectionID: ALItem.ID? {
        let flat = sections.flatMap(\.items)
        return flat.first(where: { $0.kind != .directory })?.id ?? flat.first?.id
    }

    /// Query-dependent heavy section IDs retained during instant refreshes to reduce flicker.
    private static let heavySectionIDs: Set<String> =
        ["Command History", "Completions", "Applications", "Snippets"]

    // MARK: - Instant pass (main thread, no IO)

    /// 即时计算的结果：模式 + 主结果 / skill 分组 + 会话分组 + 后台重活所需参数。
    private struct InstantResult {
        let mode: ALMode
        let primary: [ALSection]
        let wantsHeavy: Bool
        let includeCompletions: Bool
        let completionPrefix: String
        let secondaryQuery: String
        var extras: [ALSection] = []

        /// Assemble immediate and background sections in deterministic relevance order.
        /// On a non-empty root query, all command sources become one Terminal row;
        /// Tab exposes the retained full list for fine-grained completion.
        func assemble(heavy: [ALSection]) -> [ALSection] {
            let nonEmptyHeavy = heavy.filter { !$0.items.isEmpty }
            let extra = extras.filter { !$0.items.isEmpty }
            let terminal = ALTerminalResults.section(primary: primary, heavy: nonEmptyHeavy)
            var out = (primary + extra + nonEmptyHeavy).filter {
                !ALTerminalResults.sectionIDs.contains($0.id)
            }
            if let terminal { out.append(terminal) }
            return ALSectionRanking.sorted(out, query: secondaryQuery)
        }
    }

    private func buildInstant(raw: String, trimmed: String) -> InstantResult {
        if trimmed.isEmpty {
            // 清空输入等于退出计算，先落盘最后一次结果。
            commitPendingCalculator()
            // Empty input exposes feature entries; records stay on their own pages.
            return .init(
                mode: .browse,
                primary: [Self.featureEntrySection(query: "")],
                wantsHeavy: true,
                includeCompletions: false,
                completionPrefix: "",
                secondaryQuery: "",
                extras: extraSections(query: "")
            )
        }

        if QPKeys.slashSkillsEnabled, let filter = skillPickerFilter(raw) {
            commitPendingCalculator()
            // The skill picker only needs the immediate skill results.
            let skills = skillSection(filter: filter)
            let primary = skills.items.isEmpty
                ? [primarySection(mode: .ai, text: raw)]
                : [skills]
            return .init(
                mode: skills.items.isEmpty ? .ai : .skill,
                primary: primary,
                wantsHeavy: false,
                includeCompletions: false,
                completionPrefix: "",
                secondaryQuery: ""
            )
        }

        if let filter = mentionPickerFilter(raw) {
            commitPendingCalculator()
            let mentions = mentionSection(filter: filter)
            if !mentions.items.isEmpty {
                return .init(
                    mode: .mention,
                    primary: [mentions, primarySection(mode: .ai, text: raw)],
                    wantsHeavy: false,
                    includeCompletions: false,
                    completionPrefix: "",
                    secondaryQuery: ""
                )
            }
        }

        // Calculator evaluates arithmetic, units, dates, currencies, bases, timestamps, colors, and timezones.
        if let calc = ALCalculator.evaluate(trimmed) ?? QPCalcPlus.evaluate(trimmed) {
            pendingCalc = (calc.expression, calc.display)
            return .init(
                mode: .calculator,
                primary: [
                    calculatorSection(calc),
                    calculatorHistoryCommandSection(),
                    primarySection(mode: .ai, text: raw),
                ],
                wantsHeavy: false,
                includeCompletions: false,
                completionPrefix: "",
                secondaryQuery: ""
            )
        }

        // 输入不再是计算：视为退出计算，写入最后一次成功的结果。
        commitPendingCalculator()

        let single = !trimmed.contains(where: { $0 == " " || $0 == "\t" })
        let features = Self.featureEntrySection(query: trimmed)
        let builtIns = features.items.isEmpty ? [] : [features]
        let extras = extraSections(query: trimmed)
        if ALCommandDetector.isLikelyCommand(trimmed) {
            return .init(
                mode: .command,
                primary: builtIns + [primarySection(mode: .command, text: trimmed)],
                wantsHeavy: true,
                includeCompletions: true, // Command mode always attempts completion.
                completionPrefix: trimmed,
                secondaryQuery: trimmed,
                extras: extras
            )
        }

        return .init(
            mode: extras.contains(where: { !$0.items.isEmpty }) ? .catalog : .ai,
            primary: builtIns + [primarySection(mode: .ai, text: raw)],
            wantsHeavy: true,
            includeCompletions: single, // Complete command names only for a single token.
            completionPrefix: trimmed,
            secondaryQuery: trimmed,
            extras: extras
        )
    }

    static func searchActionSection(query: String, fileSearchEnabled: Bool) -> ALSection? {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        var items: [ALItem] = []
        if fileSearchEnabled {
            items.append(ALItem(
                id: "search-files-query",
                kind: .fileSearchQuery,
                title: String(localized: "Search Files"),
                subtitle: query,
                systemImage: "doc.text.magnifyingglass",
                accentColor: .blue,
                payload: query
            ))
        }
        items.append(ALItem(
            id: "google-search-query",
            kind: .webSearchQuery,
            title: String(localized: "Google Search"),
            subtitle: query,
            systemImage: "globe",
            accentColor: .blue,
            payload: query
        ))
        return ALSection(id: "Search", title: String(localized: "Search"), items: items)
    }

    static func sessionSearchBridgeSection(query: String) -> ALSection? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return ALSection(
            id: "Session Search",
            title: String(localized: "Sessions & Bots"),
            items: [
                ALItem(
                    id: "search-all-sessions-query",
                    kind: .searchAllSessions,
                    title: String(localized: "Search Sessions & Bots"),
                    subtitle: trimmed,
                    systemImage: "bubble.left.and.bubble.right",
                    accentColor: .purple,
                    payload: trimmed,
                    relevanceScore: 1
                ),
            ]
        )
    }

    private func extraSections(query: String) -> [ALSection] {
        var out: [ALSection] = []
        if let search = Self.searchActionSection(
            query: query,
            fileSearchEnabled: QPKeys.fileSearchEnabled
        ) {
            out.append(search)
        }
        let liveTerminals = ALLiveSessions.items(matching: query)
        if !liveTerminals.isEmpty {
            out.append(.init(
                id: "Active Terminals & Agents",
                title: String(localized: "Active Terminals & Agents"),
                items: liveTerminals
            ))
        }
        if let sessionBridge = Self.sessionSearchBridgeSection(query: query) {
            out.append(sessionBridge)
        }
        let catalog = QPCatalog.items(matching: query)
        if !catalog.isEmpty {
            out.append(.init(id: "Commands", title: String(localized: "Commands"), items: catalog))
        }
        let system = QPSystemActions.items(matching: query)
        if !system.isEmpty {
            out.append(.init(id: "System", title: String(localized: "System"), items: system))
        }
        let windows = QPWindowCommands.items(matching: query)
        if !windows.isEmpty {
            out.append(.init(id: "Window", title: String(localized: "Window"), items: windows))
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        let custom = QPCustomCommands.all().compactMap { cmd -> ALItem? in
            if q.isEmpty { return nil }
            let fields = [cmd.name, cmd.keyword, cmd.command].filter { !$0.isEmpty }
            guard let best = fields.compactMap({ QPSearch.score(query: q, candidate: $0) }).max() else {
                return nil
            }
            return ALItem(
                id: "qp-custom:\(cmd.id)",
                kind: .customCommand,
                title: cmd.name,
                subtitle: cmd.command,
                systemImage: "terminal.fill",
                accentColor: .blue,
                payload: cmd.id,
                relevanceScore: best
            )
        }
        if !custom.isEmpty {
            out.append(.init(id: "Custom Commands", title: String(localized: "Custom Commands"), items: custom))
        }
        let links = QPQuicklinks.all().compactMap { link -> ALItem? in
            if q.isEmpty { return nil }
            let fields = [link.name, link.keyword].filter { !$0.isEmpty }
            guard let best = fields.compactMap({ QPSearch.score(query: q, candidate: $0) }).max() else {
                return nil
            }
            return ALItem(
                id: "qp-link:\(link.id)",
                kind: .quicklink,
                title: link.name,
                subtitle: link.destination,
                systemImage: "link",
                accentColor: .blue,
                payload: link.id,
                relevanceScore: best
            )
        }
        if !links.isEmpty {
            out.append(.init(id: "Quicklinks", title: String(localized: "Quicklinks"), items: links))
        }
        let notes = QPNotes.items(matching: query)
        if !q.isEmpty, !notes.isEmpty {
            out.append(.init(id: "Notes", title: String(localized: "Notes"), items: notes))
        }
        return out
    }

    // MARK: - Mode helpers

    private func mentionPickerFilter(_ raw: String) -> String? {
        guard let lastAt = raw.lastIndex(of: "@") else { return nil }
        if lastAt > raw.startIndex {
            let before = raw[raw.index(before: lastAt)]
            guard before == " " || before == "\t" else { return nil }
        }
        let rest = raw[raw.index(after: lastAt)...]
        if rest.contains(" ") || rest.contains("\t") { return nil }
        return String(rest)
    }

    private func mentionSection(filter: String) -> ALSection {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        let items = ALContextMention.allCases.compactMap { mention -> ALItem? in
            if !needle.isEmpty,
               !mention.rawValue.lowercased().contains(needle),
               !mention.subtitle.lowercased().contains(needle) {
                return nil
            }
            return ALItem(
                id: "mention:\(mention.rawValue)",
                kind: .contextMention,
                title: mention.title,
                subtitle: mention.subtitle,
                systemImage: mention.systemImage,
                accentColor: .purple,
                payload: mention.rawValue,
                relevanceScore: 95_000
            )
        }
        return .init(id: "Mentions", title: String(localized: "Context Mentions"), items: items)
    }

    /// Returns the filter after "/" when the input is an in-progress skill token.
    private func skillPickerFilter(_ raw: String) -> String? {
        guard raw.first == "/" else { return nil }
        let rest = raw.dropFirst()
        if rest.contains(" ") || rest.contains("\t") { return nil }
        return String(rest)
    }

    /// The single primary result shown in command or AI mode.
    private func primarySection(mode: ALMode, text: String) -> ALSection {
        let display = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .command:
            let item = ALItem(
                id: "command",
                kind: .command,
                title: display.isEmpty ? String(localized: "(command)") : display,
                subtitle: String(localized: "Run in Terminal"),
                systemImage: "terminal",
                accentColor: .blue,
                payload: display
            )
            return .init(id: "Command", title: String(localized: "Command"), items: [item])
        default:
            let item = ALItem(
                id: "agent",
                kind: .agentPrompt,
                title: display.isEmpty ? String(localized: "(prompt)") : display,
                subtitle: String(localized: "Bots"),
                systemImage: "sparkles",
                accentColor: .purple,
                payload: text,
                relevanceScore: 0
            )
            return .init(id: "AI", title: String(localized: "Bots"), items: [item])
        }
    }

    /// 计算器即时结果分组（单条）。title=表达式，payload=结果，供动作层复制。
    private func calculatorSection(_ calc: ALCalculator.Result) -> ALSection {
        let item = ALItem(
            id: "calculator",
            kind: .calculator,
            title: calc.expression,
            subtitle: calc.operationLabel,
            systemImage: "equal.square",
            accentColor: .gray,
            payload: calc.display
        )
        return .init(id: "Calculator", title: String(localized: "Calculator"), items: [item])
    }

    /// 计算器模式下附带的 "Calculator History" 命令（标题 + Calculator 分类 + Command）。
    private func calculatorHistoryCommandSection() -> ALSection {
        .init(
            id: "Commands",
            title: String(localized: "Commands"),
            items: [QPCommandID.calculatorHistory.makeItem()]
        )
    }

    /// "/" 选择器命中的 skill 列表。
    private func skillSection(filter: String) -> ALSection {
        let skills = ALSkillCatalog.search(filter, workspace: workspace)
        let items = skills.prefix(8).map { s in
            ALItem(
                id: "skill:\(s.path)",
                kind: .skill,
                title: s.name,
                subtitle: s.description.isEmpty ? String(localized: "Skill") : s.description,
                systemImage: "chevron.left.forwardslash.chevron.right",
                accentColor: .green,
                payload: s.name
            )
        }
        return .init(id: "Skills", title: String(localized: "Skills"), items: Array(items))
    }

    // MARK: - Heavy pass (background thread, IO)

    /// 后台计算重活分组：命令补全（可选）+ apps + snippets。全部只依赖入参
    /// 与线程安全的全局对象（`AL` FFI 内部有 Zig 侧锁、`ALAppNameCache` 是 NSCache），
    /// 可安全在后台线程执行。
    nonisolated private static func buildHeavy(
        secondaryQuery: String,
        includeCompletions: Bool,
        completionPrefix: String,
        allApps: [ALSearchResult]
    ) -> [ALSection] {
        var out: [ALSection] = []
        let history = commandHistorySection(query: secondaryQuery)
        if !history.items.isEmpty { out.append(history) }
        let apps = appSection(query: secondaryQuery, allApps: allApps)
        if !apps.items.isEmpty { out.append(apps) }
        if includeCompletions {
            let c = commandCompletionSection(prefix: completionPrefix)
            if !c.items.isEmpty { out.append(c) }
        }
        let snippets = snippetSection(query: secondaryQuery)
        if !snippets.items.isEmpty { out.append(snippets) }
        return out
    }

    /// Match recent and imported shell history on the launcher root, preserving
    /// most-recently-used order for contiguous matches before subsequence fallbacks.
    nonisolated private static func commandHistorySection(query: String) -> ALSection {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            return .init(id: "Command History", title: String(localized: "Command History"), items: [])
        }

        let matches = ALTerminalResults.rankHistoryCommands(
            AL.commandsHistory("", limit: 1_000),
            query: trimmed
        )

        let items = matches.prefix(10).map { command, match in
            ALItem(
                id: "root-command-history:\(command)",
                kind: .command,
                title: command,
                subtitle: String(localized: "Command History"),
                systemImage: "clock.arrow.circlepath",
                accentColor: .blue,
                payload: command,
                relevanceScore: match.score
            )
        }
        return .init(id: "Command History", title: String(localized: "Command History"), items: items)
    }

    /// PATH completions remain separate from the higher-priority history section.
    nonisolated private static func commandCompletionSection(prefix: String) -> ALSection {
        let items = AL.commandsSuggest(prefix, limit: 100).compactMap { s -> ALItem? in
            guard s.command != prefix, s.source != "history" else { return nil }
            return ALItem(
                id: "completion:\(s.command)",
                kind: .command,
                title: s.command,
                subtitle: String(localized: "Command"),
                systemImage: "terminal",
                accentColor: .blue,
                payload: s.command,
                relevanceScore: QPSearch.score(query: prefix, candidate: s.command)
            )
        }
        return .init(id: "Completions", title: String(localized: "Completions"), items: Array(items.prefix(10)))
    }

    // MARK: - Sections

    nonisolated private static func appSection(query q: String, allApps: [ALSearchResult]) -> ALSection {
        let favoritesList = QPFavorites.all()
        let favorites = Set(favoritesList)
        let aliasTarget = q.isEmpty ? nil : QPAliases.target(for: q)
        let raw = q.isEmpty ? AL.topApps(limit: 6) : AL.searchApps(q)

        let catalog: [ALSearchResult] = {
            let finderPath = "/System/Library/CoreServices/Finder.app"
            if allApps.contains(where: { $0.path == finderPath })
                || !FileManager.default.fileExists(atPath: finderPath) {
                return allApps
            }
            return allApps + [ALSearchResult(
                path: finderPath,
                displayName: "Finder",
                searchName: "finder",
                hasIcon: false,
                isFavourite: false,
                ranking: 0
            )]
        }()

        let augmented: [ALSearchResult] = {
            if q.isEmpty {
                var results = raw
                var known = Set(results.map(\.path))
                for favPath in favoritesList where !known.contains(favPath) {
                    if let match = catalog.first(where: { $0.path == favPath }) {
                        results.insert(match, at: 0)
                        known.insert(favPath)
                    }
                }
                if results.isEmpty {
                    return Array(catalog.prefix(6))
                }
                return results
            }
            var results = raw
            var known = Set(results.map(\.path))
            if let aliasTarget, !known.contains(aliasTarget),
               let aliased = catalog.first(where: { $0.path == aliasTarget }) {
                results.insert(aliased, at: 0)
                known.insert(aliasTarget)
            }
            let extras = catalog.filter { result in
                guard !known.contains(result.path) else { return false }
                let userAliases = QPAliases.aliases(forTarget: result.path)
                if userAliases.contains(where: { QPSearch.match(query: q, candidate: $0) != nil }) {
                    return true
                }
                return ALAppNameCache.shared.searchAliases(
                    forPath: result.path,
                    fallback: result.displayName,
                    searchName: result.searchName
                ).contains { alias in
                    QPSearch.match(query: q, candidate: alias) != nil
                }
            }
            return results + extras
        }()

        let runningPaths = Set(
            NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.path }
        )

        struct ScoredApp {
            let item: ALItem
            let ranking: Int
            let isExactAlias: Bool
            let isPinned: Bool
        }

        let scored: [ScoredApp] = augmented.map { r in
            let name = ALAppNameCache.shared.displayName(forPath: r.path, fallback: r.displayName)
            let pinned = favorites.contains(r.path)
            let running = runningPaths.contains(r.path)
            let isExactAlias = aliasTarget == r.path
            let searchAliases = ALAppNameCache.shared.searchAliases(
                forPath: r.path,
                fallback: r.displayName,
                searchName: r.searchName
            ) + QPAliases.aliases(forTarget: r.path)
            let baseScore = q.isEmpty ? 0 : searchAliases
                .compactMap { QPSearch.score(query: q, candidate: $0) }
                .max() ?? 0
            let frecencyBonus = min(max(r.ranking, 0), 100) * 5
            let relevanceScore: Int
            if q.isEmpty {
                relevanceScore = 0
            } else if isExactAlias {
                relevanceScore = 110_000 + frecencyBonus
            } else {
                relevanceScore = baseScore + frecencyBonus
            }
            let subtitle: String
            if pinned && running {
                subtitle = String(localized: "Favorite · Running")
            } else if pinned {
                subtitle = String(localized: "Favorite")
            } else if running {
                subtitle = String(localized: "Running")
            } else {
                subtitle = String(localized: "Application")
            }
            let item = ALItem(
                id: "app:\(r.path)",
                kind: .app,
                title: name,
                subtitle: subtitle,
                systemImage: pinned ? "star.fill" : "app.fill",
                accentColor: pinned ? .orange : .gray,
                payload: r.path,
                relevanceScore: relevanceScore
            )
            return ScoredApp(item: item, ranking: r.ranking, isExactAlias: isExactAlias, isPinned: pinned)
        }
        let sorted = scored.enumerated().sorted {
            if $0.element.isExactAlias != $1.element.isExactAlias {
                return $0.element.isExactAlias
            }
            let lhsScore = $0.element.item.relevanceScore ?? 0
            let rhsScore = $0.element.item.relevanceScore ?? 0
            if lhsScore != rhsScore { return lhsScore > rhsScore }
            if $0.element.isPinned != $1.element.isPinned {
                return $0.element.isPinned
            }
            if $0.element.ranking != $1.element.ranking {
                return $0.element.ranking > $1.element.ranking
            }
            return $0.offset < $1.offset
        }.map(\.element.item)
        return .init(
            id: "Applications",
            title: String(localized: "Applications"),
            items: Array(sorted.prefix(8))
        )
    }

    nonisolated private static func featureEntrySection(query q: String) -> ALSection {
        let needle = q.trimmingCharacters(in: .whitespaces)
        let entries: [(item: ALItem, aliases: [String])] = [
            (ALItem(
                id: "clipboard-history",
                kind: .clipboardHistory,
                title: String(localized: "Clipboard History"),
                subtitle: String(localized: "Clipboard"),
                systemImage: "doc.on.clipboard",
                accentColor: .orange,
                payload: ""
            ), ["clipboard history", "clipboard", "剪贴板", "剪切板"]),
            (ALItem(
                id: "command-history",
                kind: .commandHistory,
                title: String(localized: "Command History"),
                subtitle: String(localized: "Command"),
                systemImage: "clock.arrow.circlepath",
                accentColor: .blue,
                payload: ""
            ), ["command history", "terminal history", "shell history", "命令历史", "命令行记录", "终端历史"]),
            (ALItem(
                id: "conversations",
                kind: .conversations,
                title: String(localized: "Sessions & Bots"),
                subtitle: String(localized: "Agents & Bots"),
                systemImage: "bubble.left.and.bubble.right",
                accentColor: .purple,
                payload: ""
            ), ["conversations", "conversation", "chats", "sessions", "session", "bots", "bot", "adeck-daemon", "daemon", "会话", "对话", "会话搜索"]),
        ]
        let items = entries.compactMap { entry -> ALItem? in
            if needle.isEmpty { return entry.item }
            let fields = [entry.item.title] + entry.aliases
            guard let best = fields.compactMap({ QPSearch.score(query: needle, candidate: $0) }).max() else {
                return nil
            }
            return ALItem(
                id: entry.item.id,
                kind: entry.item.kind,
                title: entry.item.title,
                subtitle: entry.item.subtitle,
                systemImage: entry.item.systemImage,
                accentColor: entry.item.accentColor,
                payload: entry.item.payload,
                relevanceScore: best
            )
        }
        return .init(id: "Launcher Features", title: String(localized: "Suggestions"), items: items)
    }

    nonisolated private static func clipboardRecordsPage(
        query q: String,
        offset: UInt64,
        filter: ALClipboardFilter = .all
    ) -> ClipboardRecordsPage {
        let fetchLimit = ALClipboardHistoryPagination.fetchLimit()
        let rawSource: [[String: Any]] = q.isEmpty
            ? AL.clipboardRecent(limit: fetchLimit, offset: offset)
            : AL.clipboardSearch(q, limit: fetchLimit, offset: offset)
        let sliced = ALClipboardHistoryPagination.slicePage(rawSource)
        let pinnedIDs = ALClipboardPins.all()
        let records = sliced.rows.compactMap { j -> ALItem? in
            guard let id = j["id"] as? Int64 ?? (j["id"] as? Int).map(Int64.init) else { return nil }
            let type = (j["content_type"] as? String) ?? "text"
            switch filter {
            case .all: break
            case .text where type != "text": return nil
            case .image where type != "image": return nil
            case .file where type != "file": return nil
            default: break
            }
            let itemID = "clip:\(id)"
            let isPinned = pinnedIDs.contains(itemID)
            let text = (j["text"] as? String) ?? ""
            let filePath = j["file_path"] as? String
            let imageName = j["image_filename"] as? String
            let title: String
            let subtitle: String
            let icon: String
            switch type {
            case "image":
                title = imageName ?? String(localized: "Image")
                subtitle = isPinned ? String(localized: "Pinned · Image") : String(localized: "Image")
                icon = isPinned ? "pin.fill" : "photo"
            case "file":
                title = filePath.flatMap { ($0 as NSString).lastPathComponent } ?? String(localized: "File")
                subtitle = filePath ?? String(localized: "File")
                icon = isPinned ? "pin.fill" : "doc"
            default:
                title = text.prefix(80).replacingOccurrences(of: "\n", with: " ")
                subtitle = isPinned ? String(localized: "Pinned · Clipboard") : String(localized: "Clipboard")
                icon = isPinned ? "pin.fill" : "doc.on.clipboard"
            }
            return ALItem(
                id: itemID,
                kind: .clipboard,
                title: title.isEmpty ? String(localized: "(empty)") : title,
                subtitle: subtitle,
                systemImage: icon,
                accentColor: isPinned ? .blue : .orange,
                payload: type == "text" ? text : (imageName ?? filePath ?? ""),
                category: isPinned ? String(localized: "Pinned") : nil,
                clipboardContentType: ALItem.ClipboardContentType(rawValue: type) ?? .text,
                clipboardMetadata: ALClipboardMetadata(json: j)
            )
        }
        let sorted = records.enumerated().sorted { lhs, rhs in
            let lp = pinnedIDs.contains(lhs.element.id)
            let rp = pinnedIDs.contains(rhs.element.id)
            if lp != rp { return lp }
            return lhs.offset < rhs.offset
        }.map(\.element)
        return ClipboardRecordsPage(
            items: sorted,
            nextOffset: offset + UInt64(sliced.rows.count),
            hasMore: sliced.hasMore
        )
    }

    nonisolated private static func snippetSection(query q: String, limit: Int? = 5) -> ALSection {
        let all = AL.loadSnippets().compactMap(ALSnippet.init(json:))
        let trimmed = q.trimmingCharacters(in: .whitespaces)
        let scored: [(snippet: ALSnippet, score: Int?)]
        if trimmed.isEmpty {
            let slice = limit.map { Array(all.prefix($0)) } ?? all
            scored = slice.map { ($0, nil) }
        } else {
            scored = all.compactMap { snippet -> (ALSnippet, Int?)? in
                let fields = [snippet.name, snippet.keyword].filter { !$0.isEmpty }
                guard let best = fields.compactMap({ QPSearch.score(query: trimmed, candidate: $0) }).max() else {
                    return nil
                }
                return (snippet, best)
            }
            .sorted { ($0.1 ?? 0) > ($1.1 ?? 0) }
        }
        let items = scored.map { entry in
            let s = entry.snippet
            return ALItem(
                id: "snip:\(s.id)",
                kind: .snippet,
                title: s.name,
                subtitle: s.keyword.isEmpty
                    ? String(localized: "Snippet")
                    : String(localized: "Snippet · \(s.keyword)"),
                systemImage: "text.append",
                accentColor: .green,
                payload: s.expansion,
                relevanceScore: entry.score
            )
        }
        return .init(id: "Snippets", title: String(localized: "Snippets"), items: items)
    }

    /// Abbreviate the home directory with `~` for compact display.
    nonisolated static func displayPath(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    /// Normalize paths for comparison and deduplication.
    nonisolated private static func normalize(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// AdeckDaemon conversations (from `AdeckDaemonStore`), running first. The
    /// subtitle shows a snippet of the latest reply so results are visible inline.
    private func conversationSection(query: String) -> ALSection {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let store = AdeckDaemonStore.shared
        let visibleSessions = store.sessions.filter { summary in
            summary.messageCount > 0
                || summary.hasActiveRun
                || summary.adeckDaemonProjectID != nil
                || !(summary.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        let filtered = visibleSessions.filter { summary in
            guard !needle.isEmpty else { return true }
            if Self.displayTitle(for: summary).localizedCaseInsensitiveContains(needle) {
                return true
            }
            if let preview = summary.preview, preview.localizedCaseInsensitiveContains(needle) {
                return true
            }
            if let cached = store.cachedSnapshot(for: summary.id),
               cached.messages.contains(where: { $0.content.localizedCaseInsensitiveContains(needle) }) {
                return true
            }
            return false
        }.enumerated().sorted { lhs, rhs in
            let lhsActive = lhs.element.hasActiveRun && (lhs.element.activeRunState?.isActive == true)
            let rhsActive = rhs.element.hasActiveRun && (rhs.element.activeRunState?.isActive == true)
            if lhsActive != rhsActive { return lhsActive }
            return lhs.offset < rhs.offset
        }.map(\.element)

        let items = filtered.map { summary -> ALItem in
            let icon: String
            let accent: ALItem.SystemAccent
            let subtitle: String
            if summary.hasActiveRun, let runState = summary.activeRunState {
                switch runState {
                case .awaitingConfiguration:
                    icon = "checklist"; accent = .purple
                    subtitle = String(localized: "Waiting for confirmation")
                case .planning, .queued, .dispatching, .running, .verifying, .cancelRequested:
                    icon = "ellipsis.bubble"; accent = .blue
                    subtitle = String(localized: "Thinking…")
                case .failed:
                    icon = "exclamationmark.bubble"; accent = .orange
                    subtitle = String(localized: "Failed")
                case .succeeded, .partial, .blocked, .canceled:
                    icon = "checkmark.bubble"; accent = .green
                    subtitle = summary.preview.map(Self.snippet) ?? String(localized: "Done")
                }
            } else if summary.activeRunState == .failed {
                icon = "exclamationmark.bubble"; accent = .orange
                subtitle = String(localized: "Failed")
            } else {
                icon = "checkmark.bubble"; accent = .green
                subtitle = summary.preview.map(Self.snippet) ?? String(localized: "Done")
            }
            return ALItem(
                id: "conversation:\(summary.id)",
                kind: .conversation,
                title: Self.displayTitle(for: summary),
                subtitle: subtitle,
                systemImage: icon,
                accentColor: accent,
                payload: summary.id
            )
        }
        return .init(
            id: "Conversations",
            title: String(localized: "Conversations"),
            items: Array(items)
        )
    }

    static func displayTitle(for summary: AdeckDaemonConversationSummary) -> String {
        if let title = summary.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title.replacingOccurrences(of: "\n", with: " ")
        }
        if let preview = summary.preview?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
            return snippet(preview)
        }
        return String(localized: "New Conversation")
    }

    private static func snippet(_ s: String) -> String {
        let oneLine = s.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return oneLine.count > 80 ? String(oneLine.prefix(80)) + "…" : oneLine
    }

    // MARK: - Actions

    /// 主动作：Return / 双击调用。
    /// - Returns: 执行结果。`.executed` 表示应关闭面板；`.inserted` 表示已把 skill
    ///   插入输入框、保持面板打开；`.none` 表示没有可执行项。
    func performPrimaryAction() -> ALActionResult {
        guard let id = selectedID, let item = findItem(id: id) else { return .none }
        return performPrimaryAction(for: item)
    }

    func performPrimaryAction(for item: ALItem) -> ALActionResult {
        switch item.kind {
        case .command, .commandCompletion:
            let command = ALCommandText.normalized(item.payload)
            guard !command.isEmpty else { return .none }
            AL.commandRecord(command)
            let cwd = effectiveCwd
            ALDirectoryHistory.record(cwd)
            NotificationCenter.default.post(
                name: .agenticLauncherRunCommand,
                object: nil,
                userInfo: ["text": command, "cwd": cwd]
            )
            // The command is now visible in the launcher's retained PTY.
            return .inserted
        case .agentPrompt:
            return startAdeckDaemonPrompt(item.payload)
        case .skill:
            // insert-then-send：把 "/<name> " 写回输入框，切到 AI 模式，保持面板打开。
            query = "/\(item.payload) "
            return .inserted
        case .app:
            AL.incrementRanking(item.payload)
            suppressRestorePreviousAppOnHide = true
            let url = URL(fileURLWithPath: item.payload)
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
            return .executed
        case .clipboardHistory:
            openPage(.clipboard)
            return .inserted
        case .commandHistory:
            openPage(.commandHistory)
            return .inserted
        case .conversations:
            openPage(.conversations)
            return .inserted
        case .searchAllSessions:
            openUnifiedSessionSearch(query: item.payload)
            return .inserted
        case .unifiedSession:
            guard let unified = unifiedSessionItemsByID[item.id] else { return .none }
            openUnifiedSession(unified, snippet: nil)
            return .executed
        case .clipboard:
            if item.clipboardContentType == .image {
                guard let directory = AL.clipboardImageDirectory(),
                      QPPaster.copyImage(at: URL(fileURLWithPath: directory, isDirectory: true)
                        .appendingPathComponent(item.payload)) else {
                    NSSound.beep()
                    return .none
                }
                QPPaster.paste(into: previousApp)
            } else {
                QPPaster.copyAndPaste(item.payload, into: previousApp)
            }
            return .executed
        case .snippet:
            let clipboard = NSPasteboard.general.string(forType: .string) ?? ""
            let expanded = AL.expandSnippet(
                item.payload,
                clipboard: clipboard,
                selection: ambientContext?.selectedText,
                cwd: effectiveCwd
            ) ?? item.payload
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(expanded, forType: .string)
            showCopiedToast()
            return .executed
        case .calculator:
            // Return = Copy Answer + toast。即时结果写入历史；历史条目只复制其结果。
            if item.id == "calculator" {
                commitPendingCalculator(expression: item.title, result: item.payload)
            }
            copyToClipboard(item.payload, toast: true)
            return .inserted
        case .conversation:
            // Open the in-panel chat detail to view results / continue the AdeckDaemon session.
            guard !item.payload.isEmpty else { return .none }
            activeConversationID = item.payload
            return .inserted
        case .directory:
            if item.id == "dir-picker" {
                // 打开系统文件夹选择器（由 ALController 提供，负责面板焦点生命周期）。
                onPickDirectory?()
                return .inserted
            }
            // 当前 / 最近目录：设为运行目录，保持面板打开。
            setRunDirectory(item.payload)
            return .inserted
        case .catalog:
            guard let id = QPCatalog.command(forItemID: item.id) else { return .none }
            return QPDispatcher.runCatalog(id, vm: self)
        case .systemAction:
            guard let action = QPSystemActions.action(forItemID: item.id) else { return .none }
            QPSystemActions.run(action)
            return .executed
        case .windowCommand:
            guard let command = QPWindowCommands.command(forItemID: item.id) else { return .none }
            switch QPWindowCommands.run(command, targetApp: previousApp) {
            case .succeeded:
                return .executed
            case .accessibilityPermissionRequired:
                showToast(
                    message: String(localized: "Grant Accessibility permission in System Settings to move windows"),
                    systemImage: "hand.raised"
                )
                return .inserted
            case .noTargetWindow:
                return .none
            }
        case .file:
            NSWorkspace.shared.open(URL(fileURLWithPath: item.payload))
            return .executed
        case .fileSearchQuery:
            openSearchPage(.fileSearch, query: item.payload)
            return .inserted
        case .webSearchQuery:
            return QPDispatcher.runGoogleSearch(item.payload)
        case .quicklink:
            guard let link = QPQuicklinks.all().first(where: { $0.id == item.payload || "qp-link:\($0.id)" == item.id }) else {
                return .none
            }
            if link.needsArgument {
                pendingQuicklink = link
                stashedSearchQuery = query
                query = ""
                return .inserted
            }
            return QPDispatcher.runQuicklink(link, argument: "")
        case .customCommand:
            let id = item.payload
            guard let cmd = QPCustomCommands.all().first(where: { $0.id == id }) else { return .none }
            return QPDispatcher.runCustomCommand(cmd, cwd: effectiveCwd)
        case .note:
            QPNotes.open(item.payload)
            return .executed
        case .uninstall:
            QPUninstall.uninstall(appPath: item.payload)
            return .executed
        case .askAIAgent:
            // Switching AdeckDaemon's engine stays on the page so the model list updates live.
            guard let agent = ALAgentCatalog.agent(id: item.payload) else { return .none }
            AdeckDaemonSettings.shared.driverEngineID = agent.id
            query = ""
            refresh()
            return .inserted
        case .askAIModel:
            AdeckDaemonSettings.shared.driverModelID = item.payload
            closePage()
            return .inserted
        case .askAIClaudePermissionMode:
            closePage()
            return .inserted
        case .liveTerminal:
            suppressRestorePreviousAppOnHide = true
            ALLiveSessions.focus(surfaceID: item.payload)
            return .executed
        case .openWindow:
            suppressRestorePreviousAppOnHide = true
            _ = QPWindowSwitcher.focus(payload: item.payload)
            return .executed
        case .contextMention:
            if let mention = ALContextMention(rawValue: item.payload) {
                applyContextMention(mention)
            }
            return .inserted
        }
    }

    // MARK: - Inline Quicklink Argument, Context Chips, Clipboard CRUD, & Power Actions

    @discardableResult
    func submitPendingQuicklinkArgument() -> ALActionResult {
        guard let link = pendingQuicklink else { return .none }
        let argument = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !argument.isEmpty else {
            showToast(message: String(localized: "Type an argument first"), systemImage: "link")
            return .inserted
        }
        pendingQuicklink = nil
        query = stashedSearchQuery ?? ""
        stashedSearchQuery = nil
        return QPDispatcher.runQuicklink(link, argument: argument)
    }

    func cancelPendingQuicklink() {
        pendingQuicklink = nil
        query = stashedSearchQuery ?? ""
        stashedSearchQuery = nil
    }

    func toggleContextAttachment(_ attachment: ALContextAttachment) {
        if attachedContexts.contains(attachment) {
            attachedContexts.remove(attachment)
        } else {
            attachedContexts.insert(attachment)
        }
    }

    func applyContextMention(_ mention: ALContextMention) {
        if let attachment = mention.attachment {
            attachedContexts.insert(attachment)
        }
        if let lastAt = query.lastIndex(of: "@") {
            query = String(query[..<lastAt]) + mention.token + " "
        } else {
            query += mention.token + " "
        }
    }

    func toggleClipboardPin(_ item: ALItem) {
        guard item.kind == .clipboard else { return }
        ALClipboardPins.toggle(item.id)
        lastHeavyQuery = nil
        refresh()
    }

    func deleteClipboardItem(_ item: ALItem) {
        guard item.kind == .clipboard,
              item.id.hasPrefix("clip:"),
              let rawID = Int64(item.id.dropFirst(5))
        else { return }
        AL.clipboardDelete(id: rawID)
        ALClipboardPins.remove(item.id)
        lastHeavyQuery = nil
        refresh()
        showToast(message: String(localized: "Deleted"), systemImage: "trash")
    }

    func clearAllClipboardHistory() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Clear Clipboard History")
        alert.informativeText = String(localized: "Remove all saved clipboard records? This cannot be undone.")
        alert.addButton(withTitle: String(localized: "Clear All"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.level = .modalPanel
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        AL.clipboardClear()
        ALClipboardPins.clear()
        lastHeavyQuery = nil
        refresh()
        showToast(message: String(localized: "Clipboard cleared"), systemImage: "trash")
    }

    @discardableResult
    func pasteClipboardPlainText(_ item: ALItem) -> ALActionResult {
        guard item.kind == .clipboard else { return .none }
        let plain = item.clipboardContentType == .image
            ? item.title
            : item.payload
        QPPaster.copyAndPaste(plain, into: previousApp)
        return .executed
    }

    func extractTextFromClipboardImage(_ item: ALItem) {
        guard item.kind == .clipboard,
              item.clipboardContentType == .image,
              let dir = AL.clipboardImageDirectory()
        else { return }
        let url = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(item.payload)
        showToast(message: String(localized: "Recognizing text…"), systemImage: "text.viewfinder")
        Task { [weak self] in
            let text = await Task.detached(priority: .userInitiated) {
                ALImageOCR.extractText(from: url)
            }.value
            guard let self else { return }
            if let text {
                QPPaster.copyText(text)
                self.showToast(
                    message: String(localized: "Copied recognized text"),
                    systemImage: "doc.on.clipboard"
                )
            } else {
                self.showToast(
                    message: String(localized: "No text detected in image"),
                    systemImage: "exclamationmark.triangle"
                )
            }
        }
    }

    func editQuicklink(id: String) {
        let cleanID = id.hasPrefix("qp-link:") ? String(id.dropFirst(8)) : id
        guard let link = QPQuicklinks.all().first(where: { $0.id == cleanID }) else { return }
        QPDispatcher.promptNewQuicklink(editing: link)
        refresh()
    }

    func deleteQuicklink(id: String) {
        let cleanID = id.hasPrefix("qp-link:") ? String(id.dropFirst(8)) : id
        QPQuicklinks.delete(id: cleanID)
        refresh()
        showToast(message: String(localized: "Deleted"), systemImage: "trash")
    }

    func editCustomCommand(id: String) {
        let cleanID = id.hasPrefix("qp-custom:") ? String(id.dropFirst(10)) : id
        guard let cmd = QPCustomCommands.all().first(where: { $0.id == cleanID }) else { return }
        QPDispatcher.promptEditCustomCommand(cmd)
        refresh()
    }

    func deleteCustomCommand(id: String) {
        let cleanID = id.hasPrefix("qp-custom:") ? String(id.dropFirst(10)) : id
        QPCustomCommands.delete(id: cleanID)
        refresh()
        showToast(message: String(localized: "Deleted"), systemImage: "trash")
    }

    func renameNote(path: String) {
        let currentName = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        let alert = NSAlert()
        alert.messageText = String(localized: "Rename Note")
        let field = NSTextField(string: currentName)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: String(localized: "Rename"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.level = .modalPanel
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if QPNotes.rename(path: path, to: field.stringValue) != nil {
            refresh()
        }
    }

    func deleteNote(path: String) {
        if QPNotes.delete(path: path) {
            refresh()
            showToast(message: String(localized: "Moved to Trash"), systemImage: "trash")
        }
    }

    @discardableResult
    func runCommandInLauncherTerminal(_ command: String, cwd: String? = nil) -> ALActionResult {
        let normalized = ALCommandText.normalized(command)
        guard !normalized.isEmpty else { return .none }
        let targetCwd = cwd ?? effectiveCwd
        AL.commandRecord(normalized)
        ALDirectoryHistory.record(targetCwd)
        NotificationCenter.default.post(
            name: .agenticLauncherRunCommand,
            object: nil,
            userInfo: ["text": normalized, "cwd": targetCwd]
        )
        return .inserted
    }

    /// Synthesize a shell command from a natural-language request via AdeckDaemon.
    @discardableResult
    func synthesizeShellCommand(_ rawRequest: String) -> ALActionResult {
        let trimmed = rawRequest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none }
        let prompt = String(localized: "Generate the exact macOS shell command for this task. Put the command inside a ```sh code block and keep the explanation brief:\n\n") + trimmed
        return startAdeckDaemonPrompt(prompt)
    }

    /// Hand the Launcher Terminal's identity (`Surface ID` + `Directory`) straight
    /// to AdeckDaemon so the Bot can inspect terminal output on demand.
    @discardableResult
    func askAdeckDaemonAboutTerminal(surfaceID: String?, cwd: String) -> ALActionResult {
        let userPrompt = String(localized: "Help me with my current terminal session.")
        let contextBlock = Self.terminalContextBlock(surfaceID: surfaceID, cwd: cwd)
        let fullPrompt = contextBlock.map { "\($0)\n\n\(userPrompt)" } ?? userPrompt
        return startAdeckDaemonPrompt(
            fullPrompt,
            explicitCwd: cwd,
            displayTitle: userPrompt,
            includeAmbientContext: false
        )
    }

    func moveSelectionToStart() {
        let flat = sections.flatMap(\.items)
        if let first = flat.first {
            userExplicitlySelectedInCurrentQuery = true
            selectedID = first.id
        }
    }

    func moveSelectionToEnd() {
        let flat = sections.flatMap(\.items)
        if let last = flat.last {
            userExplicitlySelectedInCurrentQuery = true
            selectedID = last.id
        }
    }

    func selectItem(id: ALItem.ID) {
        userExplicitlySelectedInCurrentQuery = true
        selectedID = id
    }

    func moveSelectionPage(_ delta: Int) {
        moveSelection(delta * 6)
    }

    @discardableResult
    func executeItemAtIndex(_ index: Int) -> ALActionResult {
        let flat = sections.flatMap(\.items)
        guard index >= 0, index < flat.count else { return .none }
        let target = flat[index]
        selectedID = target.id
        return performPrimaryAction(for: target)
    }

    func toggleFavorite(path: String) {
        QPFavorites.toggle(path)
        lastHeavyQuery = nil
        refresh()
    }

    func quitApp(path: String) {
        QPAppActions.quit(path: path)
        lastHeavyQuery = nil
        refresh()
    }

    /// Select the directory for this run while keeping the launcher open. Selecting
    /// the focused terminal directory clears the override and resumes following it.
    func setRunDirectory(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        if let workspace, Self.normalize(trimmed) == Self.normalize(workspace) {
            runDirectory = nil
        } else {
            runDirectory = trimmed
        }
        directoryMenuPresented = false
        selectedID = nil
        lastHeavyQuery = nil
        refresh()
    }

    func chooseRunDirectory() {
        directoryMenuPresented = false
        onPickDirectory?()
    }

    // MARK: - Clipboard & Quick Copy Actions

    /// Resolves a local file URL for image or file clipboard entries.
    func clipboardFileURL(for item: ALItem) -> URL? {
        guard item.kind == .clipboard, !item.payload.isEmpty else { return nil }
        switch item.clipboardContentType {
        case .image:
            guard let directory = AL.clipboardImageDirectory() else { return nil }
            return URL(fileURLWithPath: directory, isDirectory: true)
                .appendingPathComponent(item.payload)
        case .file:
            return URL(fileURLWithPath: item.payload)
        case .text, .none:
            return nil
        }
    }

    /// Copies a clipboard history item to the system pasteboard without pasting into the previous app.
    @discardableResult
    func copyClipboardItem(_ item: ALItem) -> Bool {
        guard item.kind == .clipboard else { return false }
        if item.clipboardContentType == .image {
            guard let url = clipboardFileURL(for: item),
                  QPPaster.copyImage(at: url) else {
                NSSound.beep()
                return false
            }
            showCopiedToast()
            return true
        }
        copyToClipboard(item.payload, toast: true)
        return true
    }

    /// Copies the canonical text/path/command/value of the currently selected item (`Cmd+C`).
    @discardableResult
    func copySelectedItem() -> Bool {
        guard let item = selectedItem else { return false }
        switch item.kind {
        case .clipboard:
            return copyClipboardItem(item)
        case .snippet:
            let clipboard = NSPasteboard.general.string(forType: .string) ?? ""
            let expanded = AL.expandSnippet(item.payload, clipboard: clipboard) ?? item.payload
            copyToClipboard(expanded, toast: true)
            return true
        case .calculator:
            copyToClipboard(item.payload, toast: true)
            return true
        case .command, .commandCompletion:
            copyToClipboard(item.payload.isEmpty ? item.title : item.payload, toast: true)
            return true
        case .file, .app, .note, .directory:
            guard !item.payload.isEmpty, item.id != "dir-picker" else { return false }
            copyToClipboard(item.payload, toast: true)
            return true
        case .quicklink:
            let dest = QPQuicklinks.all()
                .first(where: { $0.id == item.payload || "qp-link:\($0.id)" == item.id })?
                .destination ?? item.subtitle ?? ""
            guard !dest.isEmpty else { return false }
            copyToClipboard(dest, toast: true)
            return true
        case .customCommand:
            let cmd = QPCustomCommands.all().first(where: { $0.id == item.payload })?.command ?? item.subtitle ?? ""
            guard !cmd.isEmpty else { return false }
            copyToClipboard(cmd, toast: true)
            return true
        case .conversation:
            if let lastReply = latestAssistantReply(forConversationID: item.payload) {
                copyToClipboard(lastReply, toast: true)
                return true
            }
            let subtitle = item.subtitle ?? ""
            let fallback = subtitle.isEmpty ? item.title : subtitle
            copyToClipboard(fallback, toast: true)
            return true
        default:
            let fallback = item.payload.isEmpty ? item.title : item.payload
            guard !fallback.isEmpty else { return false }
            copyToClipboard(fallback, toast: true)
            return true
        }
    }

    func latestAssistantReply(forConversationID conversationID: String) -> String? {
        guard !conversationID.isEmpty else { return nil }
        if let cached = AdeckDaemonStore.shared.cachedSnapshot(for: conversationID),
           let reply = cached.messages.last(where: {
               $0.role == .assistant && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
           })?.content {
            return reply
        }
        return AdeckDaemonStore.shared.sessions.first(where: { $0.id == conversationID })?.preview
    }

    // MARK: - Calculator actions

    /// Shift+Cmd+C: copy `"expression = result"` for both live calculator and history items.
    @discardableResult
    func copyCalculatorQuestionAndAnswer() -> Bool {
        if let item = selectedItem, item.kind == .calculator {
            if item.id == "calculator" {
                commitPendingCalculator(expression: item.title, result: item.payload)
            }
            copyToClipboard("\(item.title) = \(item.payload)", toast: true)
            return true
        }
        guard let r = currentCalculatorResult() else { return false }
        commitPendingCalculator(expression: r.expression, result: r.display)
        copyToClipboard("\(r.expression) = \(r.display)", toast: true)
        return true
    }

    /// Copy only the calculator expression.
    @discardableResult
    func copyCalculatorExpression() -> Bool {
        if let item = selectedItem, item.kind == .calculator {
            copyToClipboard(item.title, toast: true)
            return true
        }
        guard let r = currentCalculatorResult() else { return false }
        copyToClipboard(r.expression, toast: true)
        return true
    }

    /// Shift+Cmd+Return: fill the search bar with the answer for continued calculation.
    @discardableResult
    func putCalculatorAnswerInSearchBar() -> Bool {
        if let item = selectedItem, item.kind == .calculator, !item.payload.isEmpty {
            if page != .root {
                closePage()
            }
            query = item.payload
            return true
        }
        guard let r = currentCalculatorResult() else { return false }
        query = r.display
        return true
    }

    /// Shift+Cmd+H: open calculator history subpage after committing the pending entry.
    func openCalculatorHistory() {
        commitPendingCalculator()
        openPage(.calculatorHistory)
    }

    /// Resolve the active calculator result from the selected item or current query.
    private func currentCalculatorResult() -> ALCalculator.Result? {
        if let item = selectedItem, item.kind == .calculator {
            return ALCalculator.evaluate(item.title) ?? QPCalcPlus.evaluate(item.title)
        }
        return ALCalculator.evaluate(query) ?? QPCalcPlus.evaluate(query)
    }

    /// 面板隐藏 / 回车 / 打开历史页时写入最后一次成功的计算。
    func commitPendingCalculator(expression: String? = nil, result: String? = nil) {
        if let expression, let result, !expression.isEmpty, !result.isEmpty {
            ALCalculatorHistory.record(expression: expression, result: result)
            if pendingCalc?.expression == expression, pendingCalc?.result == result {
                pendingCalc = nil
            }
            return
        }
        guard let pending = pendingCalc else { return }
        ALCalculatorHistory.record(expression: pending.expression, result: pending.result)
        pendingCalc = nil
    }

    private func copyToClipboard(_ s: String, toast: Bool) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
        if toast { showCopiedToast() }
    }

    private func setClipboard(_ s: String) {
        copyToClipboard(s, toast: false)
    }

    func showCopiedToast() {
        showToast(
            message: String(localized: "Copied to clipboard"),
            systemImage: "doc.on.clipboard"
        )
    }

    func showSplitUnsupportedToast() {
        showToast(
            message: String(localized: "Splits aren't supported in Launcher Terminal."),
            systemImage: "exclamationmark.triangle.fill"
        )
    }

    func showToast(message: String, systemImage: String) {
        toast = ALToast(message: message, systemImage: systemImage)
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    /// Tab on the candidate page accepts a completion without executing it.
    @discardableResult
    func acceptSelectedCommandCandidate() -> Bool {
        guard let item = selectedItem else { return false }
        return acceptCommandCandidate(item)
    }

    @discardableResult
    func acceptCommandCandidate(_ item: ALItem) -> Bool {
        guard page == .commandCandidates, item.kind == .commandCompletion else { return false }
        let command = ALCommandText.normalized(item.payload)
        guard !command.isEmpty else { return false }
        page = .root
        lastHeavyQuery = nil
        stashedCommandQuery = nil
        query = command
        return true
    }

    static func launcherConversationTitle(from rawPrompt: String) -> String {
        let singleLine = rawPrompt
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        return String(singleLine.prefix(48))
    }

    /// Seamlessly rebinds an active pending launcher conversation view to its
    /// daemon-assigned ID without flashing or triggering a duplicate fetch.
    func replaceActiveConversationID(from oldID: String, to newID: String) {
        guard activeConversationID == oldID else { return }
        page = .conversation(newID)
    }

    /// Reverts a failed pending launcher conversation back to the root search
    /// bar without clobbering any new text the user has started typing.
    func abortPendingConversation(_ pendingID: String, restoreQuery originalQuery: String) {
        guard activeConversationID == pendingID else { return }
        page = .root
        lastHeavyQuery = nil
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            query = originalQuery
        }
    }

    /// Start a new AdeckDaemon conversation from AgenticLauncher, enriching the
    /// prompt with any user-attached ambient context chips or `@` mentions.
    @discardableResult
    func startAdeckDaemonPrompt(
        _ rawPrompt: String,
        explicitCwd: String? = nil,
        displayTitle: String? = nil,
        includeAmbientContext: Bool = true
    ) -> ALActionResult {
        let trimmed = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none }
        let cwd = explicitCwd ?? effectiveCwd
        ALDirectoryHistory.record(cwd)

        let prompt = includeAmbientContext ? enrichPromptWithContext(trimmed, cwd: cwd) : trimmed
        let titleSource = (displayTitle ?? trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
        let conversationTitle = Self.launcherConversationTitle(from: titleSource)
        let targetBotID = selectedBot.id
        attachedContexts.removeAll()

        var pendingConversationID: String?
        let convoID = AdeckDaemonStore.shared.startLauncherConversation(
            prompt: prompt,
            title: conversationTitle,
            workingDirectory: cwd,
            agentID: targetBotID,
            onConversationReady: { [weak self] resolvedID in
                guard let self else { return }
                if let pendingID = pendingConversationID {
                    self.replaceActiveConversationID(from: pendingID, to: resolvedID)
                } else {
                    self.activeConversationID = resolvedID
                    self.query = ""
                }
            },
            onError: { [weak self] message in
                guard let self else { return }
                if let pendingID = pendingConversationID {
                    self.abortPendingConversation(pendingID, restoreQuery: trimmed)
                }
                self.showToast(
                    message: message,
                    systemImage: "exclamationmark.triangle"
                )
            }
        )
        pendingConversationID = convoID
        if let convoID {
            // Switch into the optimistic conversation BEFORE clearing `query`
            // so the launcher never flashes back to its root home screen.
            activeConversationID = convoID
            query = ""
        } else {
            query = ""
        }
        return .inserted
    }

    private func enrichPromptWithContext(_ prompt: String, cwd: String) -> String {
        Self.enrichPromptWithContext(
            prompt,
            cwd: cwd,
            attachedContexts: attachedContexts,
            ambientContext: ambientContext
        )
    }

    static func terminalContextBlock(surfaceID: String?, cwd: String?) -> String? {
        var lines: [String] = []
        if let surfaceID = surfaceID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !surfaceID.isEmpty {
            lines.append("Surface ID: \(surfaceID)")
        }
        if let cwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cwd.isEmpty {
            lines.append("Directory: \(Self.displayPath(cwd))")
        }
        guard !lines.isEmpty else { return nil }
        return "[Active Terminal]\n" + lines.joined(separator: "\n")
    }

    static func enrichPromptWithContext(
        _ prompt: String,
        cwd: String,
        attachedContexts: Set<ALContextAttachment>,
        ambientContext: ALAmbientContext.Snapshot?
    ) -> String {
        var blocks: [String] = []
        let wantsSelection = attachedContexts.contains(.selection) || prompt.contains("@selection")
        let wantsClipboard = attachedContexts.contains(.clipboard) || prompt.contains("@clipboard")
        let wantsTerminal = attachedContexts.contains(.terminal) || prompt.contains("@terminal")
        let wantsGit = prompt.contains("@git")

        if wantsSelection, let sel = ambientContext?.selectedText, !sel.isEmpty {
            blocks.append("[Selected Text]\n\(sel)")
        }
        if wantsClipboard, let clip = ambientContext?.clipboardText, !clip.isEmpty {
            blocks.append("[Clipboard]\n\(clip)")
        }
        if wantsTerminal {
            if let session = ambientContext?.activeAgentSession {
                var lines: [String] = []
                lines.append("Agent: \(session.agentName) (\(session.source))")
                if !session.title.isEmpty {
                    lines.append("Session: \(session.title)")
                }
                if !session.sessionID.isEmpty && !SessionSnapshot.isSyntheticSessionId(session.sessionID) {
                    lines.append("Session ID: \(session.sessionID)")
                }
                if !session.surfaceID.isEmpty {
                    lines.append("Surface ID: \(session.surfaceID)")
                }
                lines.append("Directory: \(Self.displayPath(session.cwd ?? cwd))")
                blocks.append("[Active Agent Session]\n" + lines.joined(separator: "\n"))
            } else {
                let resolvedCwd = ambientContext?.terminalCwd?.trimmingCharacters(in: .whitespacesAndNewlines)
                let effectiveDir = (resolvedCwd?.isEmpty == false ? resolvedCwd : cwd)
                if let terminalBlock = terminalContextBlock(
                    surfaceID: ambientContext?.terminalSurfaceID,
                    cwd: effectiveDir
                ) {
                    blocks.append(terminalBlock)
                }
            }
        }
        if wantsGit, let branch = ALSnippetPlaceholderEngine.gitBranch(in: cwd) {
            blocks.append("[Git Context]\nDirectory: \(Self.displayPath(cwd))\nBranch: \(branch)")
        }
        guard !blocks.isEmpty else { return prompt }
        return blocks.joined(separator: "\n\n") + "\n\n" + prompt
    }

    /// Send a follow-up message in a AdeckDaemon conversation (from the chat detail input).
    func sendFollowUp(conversationID: String, text: String) {
        AdeckDaemonStore.shared.sendLauncherFollowUp(conversationID: conversationID, text: text)
    }

    /// Move selection up or down across sections.
    func moveSelection(_ delta: Int) {
        let flat = sections.flatMap(\.items)
        guard !flat.isEmpty else { return }
        let idx = flat.firstIndex { $0.id == selectedID } ?? -1
        let next = max(0, min(flat.count - 1, idx + delta))
        let nextID = flat[next].id
        userExplicitlySelectedInCurrentQuery = true
        selectedID = nextID
        if activeClipboardHistory {
            loadMoreClipboardHistoryIfNeeded(currentItemID: nextID)
        }
    }

    func findItem(id: ALItem.ID) -> ALItem? {
        for s in sections {
            if let i = s.items.first(where: { $0.id == id }) { return i }
        }
        return nil
    }

    var selectedItem: ALItem? {
        guard let id = selectedID else { return nil }
        return findItem(id: id)
    }
}

// 兼容旧 API：ALSearchResult 与 launchSelected 仍被 ALController 引用。
struct ALSearchResult: Identifiable, Hashable {
    let path: String
    let displayName: String
    let searchName: String
    let hasIcon: Bool
    let isFavourite: Bool
    let ranking: Int

    var id: String { path }

    init(
        path: String,
        displayName: String,
        searchName: String,
        hasIcon: Bool,
        isFavourite: Bool,
        ranking: Int
    ) {
        self.path = path
        self.displayName = displayName
        self.searchName = searchName
        self.hasIcon = hasIcon
        self.isFavourite = isFavourite
        self.ranking = ranking
    }

    init?(json: [String: Any]) {
        guard let path = json["path"] as? String,
              let displayName = json["display_name"] as? String
        else { return nil }
        self.path = path
        self.displayName = displayName
        self.searchName = (json["search_name"] as? String) ?? displayName.lowercased()
        self.hasIcon = (json["has_icon"] as? Bool) ?? false
        self.isFavourite = (json["is_favourite"] as? Bool) ?? false
        self.ranking = (json["ranking"] as? Int) ?? 0
    }
}
