import Foundation

public enum SessionTitleSource: String, Sendable, Codable {
    case codexThreadName
    case codexFirstPrompt
    case traeCliThreadName
    case traeCliFirstPrompt
    case claudeCustomTitle
    case claudeAiTitle
    case antigravityTitle
    case antigravityPreview

    /// True when the title is a generated summary or explicit rename rather
    /// than a first-prompt / preview fallback.
    public var isSummaryTitle: Bool {
        switch self {
        case .codexFirstPrompt, .traeCliFirstPrompt, .antigravityPreview:
            return false
        case .codexThreadName, .traeCliThreadName, .claudeCustomTitle, .claudeAiTitle, .antigravityTitle:
            return true
        }
    }
}

public enum TelemetryOrigin: String, Sendable, Codable, Equatable {
    case hook
    case osc7501
}

public struct SessionSnapshot: Sendable {
    public static let customCLIConfigsKey = "custom_cli_configs_v1"

    public static let supportedSources: Set<String> = [
        "claude",
        "codex",
        "gemini",
        "cursor",
        "cursor-cli",
        "trae",
        "traecn",
        "traecli",
        "copilot",
        "qoder",
        "qoder-cli",
        "droid",
        "codebuddy",
        "codybuddycn",
        "stepfun",
        "opencode",
        "antigravity",
        "google-antigravity",
        "workbuddy",
        "hermes",
        "qwen",
        "kimi",
        "pi",
        "kiro",
        "cline",
        "windsurf",
        "amp",
        "auggie",
        "goose",
        "crush",
        "aider",
    ]

    /// Desktop-IDE *host* sources. Their GUI host/helper processes (e.g.
    /// "Cursor Helper", "Trae Helper", the IDE's own `.../MacOS/<App>` binary)
    /// appear in the process ancestry of ANY CLI agent launched from that IDE's
    /// integrated terminal, and would be greedily matched by the loose
    /// `/<source>` substring rule in `CLIProcessResolver.sourceMatchesExecutablePath`.
    /// These must never be recovered via ancestry inference: a desktop IDE always
    /// reports itself explicitly through `--source`, or is detected via its
    /// dedicated `-cli` variant (`cursor-cli`, `qoder-cli`, `traecli`). Excluding
    /// them keeps e.g. Claude Code run inside Cursor's terminal — whose `claude`
    /// process is a source-less Node binary — from being mis-attributed to
    /// "cursor". (#220)
    public static let ideHostSources: Set<String> = [
        "cursor",
        "trae",
        "traecn",
        "qoder",
        "codebuddy",
        "codybuddycn",
        "stepfun",
        "antigravity",
        "windsurf",
    ]

    public var status: AgentStatus = .idle
    public var currentTool: String? {
        didSet { if currentTool != oldValue { currentToolUseId = nil } }
    }
    /// The `tool_use_id` that put up `currentTool`; cleared whenever
    /// `currentTool` changes. Used to ignore late out-of-order `PostToolUse`
    /// events for an earlier tool call.
    public var currentToolUseId: String?
    public var toolDescription: String?
    public var lastActivity: Date = Date()
    public var cwd: String?
    public var model: String?
    public var permissionMode: String?
    public var toolHistory: [ToolHistoryEntry] = []
    public var totalToolCallCount: Int = 0
    public var subagents: [String: SubagentState] = [:]
    /// Recently finished subagents retained so session trees can display
    /// completed children alongside active ones during a live session.
    public var completedSubagents: [String: SubagentState] = [:]
    /// Recently stopped subagent IDs mapped to the time they stopped. Prevents
    /// out-of-order hook events (e.g. a late PostToolUse arriving after
    /// SubagentStop) from recreating a finished subagent permanently.
    public var stoppedSubagentIds: [String: Date] = [:]
    public var startTime: Date = Date()
    public var lastUserPrompt: String?
    public var lastAssistantMessage: String?
    /// Absolute path to the JSONL transcript currently backing this session. Populated
    /// by hooks (`transcript_path` field) and by filesystem discovery, consumed by the
    /// JSONLTailer for incremental streaming of the latest assistant reply.
    public var transcriptPath: String?
    /// Bounded conversation messages used by previews and remote clients.
    public var recentMessages: [ChatMessage] = []
    public static let conversationMessageLimit = 200
    // Terminal info for window activation
    public var termApp: String?        // "iTerm.app", "Apple_Terminal", etc.
    public var itermSessionId: String?  // iTerm2 session ID for direct activation
    public var ttyPath: String?         // /dev/ttys00X
    public var kittyWindowId: String?   // Kitty window ID for precise focus
    public var tmuxPane: String?        // tmux pane identifier (%0, %1, etc.)
    public var tmuxClientTty: String?   // tmux client TTY for real terminal detection
    public var tmuxEnv: String?         // raw TMUX env var (socket info for non-default tmux server)
    public var termBundleId: String?    // __CFBundleIdentifier for precise terminal ID
    public var adeckSurfaceId: String? // Adeck terminal surface UUID (from ADECK_SURFACE_ID env var)
    public var cmuxSurfaceId: String?   // cmux surface UUID (from CMUX_SURFACE_ID env var)
    public var cmuxWorkspaceId: String? // cmux workspace UUID (from CMUX_WORKSPACE_ID env var)
    public var zellijPaneId: String?    // Zellij pane id (numeric string) from ZELLIJ_PANE_ID env var
    public var zellijSessionName: String? // Zellij session name from ZELLIJ_SESSION_NAME env var
    public var weztermPaneId: String?   // WezTerm / Kaku pane id (numeric string) from WEZTERM_PANE env var
    public var supersetWorkspaceId: String? // Superset workspace UUID (from SUPERSET_WORKSPACE_ID env var); presence means running inside Superset
    public var supersetPaneId: String?  // Superset pane/terminal id (from SUPERSET_PANE_ID / SUPERSET_TERMINAL_ID env var)
    public var cliPid: pid_t?            // CLI process PID (resolved by HookServer)
    public var cliStartTime: Date?       // Start time of the tracked CLI PID (guards PID reuse)
    /// True when hooks arrived from Codex's shared app-server daemon rather than
    /// this session's own TUI process.
    public var hooksFromAppServerDaemon: Bool = false
    public static let appServerDaemonKey = "_app_server_daemon"
    public var source: String = "claude" // "claude" or "codex"
    public var interrupted: Bool = false
    /// Diagnostic error summary captured when a turn fails (`StopFailure`,
    /// Cursor `stop(status: "error")`, OpenCode `session.error`, Copilot
    /// `errorOccurred`, Antigravity `ERROR`, etc.). Cleared on next turn start.
    public var lastErrorMessage: String? = nil
    /// Cline-specific: true after TaskComplete/TaskCancel until the next TaskStart/TaskResume.
    /// Cline runs hooks asynchronously (background bridge), so events from prior tools can
    /// arrive after a TaskCancel and revive the session. This flag drops those stale events.
    public var taskRoundEnded: Bool = false
    /// True when the parent turn has stopped but one or more child agents are still active.
    /// Completion is emitted after the final child stops.
    public var completionDeferredForSubagents: Bool = false
    /// True when the model ended its turn (`Stop`) while provider-managed background
    /// tasks (such as Antigravity `agy` async shell commands / timers with
    /// `fullyIdle == false`) are still running. Keeps the session active until
    /// `Stop(fullyIdle: true)` arrives or `conversation_summaries.db` settles.
    public var completionDeferredForBackgroundTasks: Bool = false
    /// Timestamp when the current active turn started (set on UserPromptSubmit,
    /// transcript task_started, or the first active event of a turn; cleared when
    /// the turn settles back to idle). Used to reject stale transcript completion
    /// markers from an earlier turn before the new turn flushes to disk.
    public var turnStartedAt: Date? = nil {
        didSet {
            if turnStartedAt == nil, lastUserPromptAt == nil, let started = oldValue {
                lastUserPromptAt = started
            }
        }
    }
    /// Timestamp when the user submitted the latest visible prompt in this session.
    /// Persists across tool calls, streaming replies, and turn completion so Agent
    /// Status ordering stays stable instead of jumping on every live message.
    public var lastUserPromptAt: Date? = nil
    /// Stable timestamp used for ascending Agent Status ordering within each status
    /// bucket: prefers the latest user prompt submission time, falling back to the
    /// current turn start or session creation time (never live `lastActivity`).
    public var promptOrderTimestamp: Date {
        lastUserPromptAt ?? turnStartedAt ?? startTime
    }
    /// Set when a reliable turn-completion event arrives (Stop / completion events for IDEs /
    /// transcript fallback). Cleared on the next UserPromptSubmit / SessionStart. While set,
    /// late PreToolUse/PostToolUse must not revive the session, and disk mtime must not
    /// revive Claude-like agents after post-turn system lines bump the transcript.
    public var turnEndedAt: Date? = nil
    /// True while waiting for the next user prompt after an explicit turn end.
    public var awaitingNextPrompt: Bool { turnEndedAt != nil }
    public var sessionTitle: String?
    public var sessionTitleSource: SessionTitleSource?
    /// True when the user explicitly renamed the session (e.g. Claude `/rename`
    /// or Codex thread rename) after the latest user prompt, so title surfaces
    /// should show the renamed title instead of the stale earlier prompt.
    public var customTitleSupersedesPrompt: Bool = false
    public var providerSessionId: String?
    public var runContext: AgentRunContext?
    public var remoteHostId: String?
    public var remoteHostName: String?
    /// Origin of this session's live telemetry (`.hook` beats `.osc7501` when both exist on a surface).
    public var telemetryOrigin: TelemetryOrigin = .hook
    /// Optional 0...100 progress percentage reported via OSC 7501.
    public var programStatusProgress: Int?
    /// Optional single-line status message reported via OSC 7501.
    public var programStatusMessage: String?
    /// True when the latest OSC 7501 report indicated an error state.
    public var programStatusError: Bool = false
    /// nil = unchecked, false = not YOLO, true = YOLO
    public var isYoloMode: Bool?

    public init(startTime: Date = Date()) {
        self.startTime = startTime
    }

    /// True when a `PostToolUse` / `PostToolUseFailure` finishes a different
    /// tool call than the currently running one (e.g. out-of-order parallel or
    /// remote hooks). Only triggers when both name a `tool_use_id`.
    public func finishesAnotherToolUse(_ event: HookEvent) -> Bool {
        Self.isStep(event, ofAnotherToolUseThan: currentToolUseId, showing: currentTool)
    }

    static func isStep(_ event: HookEvent, ofAnotherToolUseThan running: String?, showing tool: String?) -> Bool {
        guard tool != nil, let running, let finished = event.toolUseId else { return false }
        return finished != running
    }

    private static let sourceAliases: [String: String] = [
        "claude-code": "claude",
        "claudecode": "claude",
        "factory": "droid",
        "ag": "antigravity",
        "anti-gravity": "antigravity",
        "anti gravity": "antigravity",
        // Google Antigravity (Gemini-based IDE/CLI). A SEPARATE product from
        // the "antigravity" Claude-Code fork above — it reads
        // ~/.gemini/config/hooks.json, not .antigravity/settings.json. Keep
        // the "ag"/"anti-gravity" aliases pointed at the fork; only these
        // explicit google-prefixed / -ide variants resolve here (#215).
        "googleantigravity": "google-antigravity",
        "google antigravity": "google-antigravity",
        "google-anti-gravity": "google-antigravity",
        "antigravity-ide": "google-antigravity",
        "antigravity-cli": "google-antigravity",
        "agy": "google-antigravity",
        "work-buddy": "workbuddy",
        "work body": "workbuddy",
        "work-body": "workbuddy",
        "workbody": "workbuddy",
        "hermes-agent": "hermes",
        "hermes-agents": "hermes",
        "hermes agent": "hermes",
        "hermes agents": "hermes",
        "qwen-code": "qwen",
        "qwencode": "qwen",
        "cursor-agent": "cursor-cli",
        "cursoragent": "cursor-cli",
        "cursorcli": "cursor-cli",
        "qodercli": "qoder-cli",
        "kimi-cli": "kimi",
        "kimicli": "kimi",
        "kiro-cli": "kiro",
        "kirocli": "kiro",
        "codebuddycn": "codybuddycn",
        "codybuddy-cn": "codybuddycn",
        "step-fun": "stepfun",
        "step fun": "stepfun",
        "trae-cn": "traecn",
        "trae_cn": "traecn",
        "trae cn": "traecn",
        "traecli": "traecli",
        "omp": "pi",
        "oh-my-pi": "pi",
        "oh my pi": "pi",
        "github-copilot": "copilot",
        "github-copilot-cli": "copilot",
        "factory-droid": "droid",
        "windsurf-cascade": "windsurf",
        "cascade": "windsurf",
        "ampcode": "amp",
        "sourcegraph-amp": "amp",
        "augment": "auggie",
        "augment-cli": "auggie",
        "augment-code": "auggie",
        "goose-cli": "goose",
        "block-goose": "goose",
        "charm-crush": "crush",
        "aider-chat": "aider",
    ]

    public static func normalizedSupportedSource(_ source: String?) -> String? {
        guard let source else { return nil }
        let normalized = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }

        let canonical = sourceAliases[normalized] ?? normalized
        // Fast path built-in sources without touching UserDefaults or JSON decoding.
        if supportedSources.contains(canonical) { return canonical }
        if loadCustomSources().contains(canonical) { return canonical }
        // Match Google Antigravity variants BEFORE the bare "antigravity" prefix
        // clause below, so a "google-antigravity-*" sub-brand never falls through
        // to the Claude-fork source.
        if canonical.hasPrefix("google-antigravity") || canonical.hasPrefix("googleantigravity") { return "google-antigravity" }
        if canonical.hasPrefix("antigravity") { return "antigravity" }
        if canonical.hasPrefix("workbuddy") { return "workbuddy" }
        if canonical.hasPrefix("hermes") { return "hermes" }
        if canonical.hasPrefix("qwen") { return "qwen" }
        if canonical.hasPrefix("kiro") { return "kiro" }
        if canonical.hasPrefix("kimi") { return "kimi" }
        if canonical.hasPrefix("codybuddycn") || canonical.hasPrefix("codebuddycn") { return "codybuddycn" }
        if canonical.hasPrefix("stepfun") { return "stepfun" }
        if canonical.hasPrefix("traecn") { return "traecn" }
        if canonical.hasPrefix("traecli") { return "traecli" }
        if canonical.hasPrefix("trae") { return "trae" }
        return nil
    }

    private final class CustomSourceCache: @unchecked Sendable {
        static let shared = CustomSourceCache()

        private let lock = NSLock()
        private var cachedSources: Set<String>?
        private var cachedNames: [String: String]?
        private var observer: NSObjectProtocol?

        private init() {
            observer = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: UserDefaults.standard,
                queue: nil
            ) { [weak self] _ in
                self?.invalidate()
            }
        }

        func invalidate() {
            lock.lock()
            cachedSources = nil
            cachedNames = nil
            lock.unlock()
        }

        func customSources() -> Set<String> {
            lock.lock()
            if let cachedSources {
                lock.unlock()
                return cachedSources
            }
            lock.unlock()

            let (sources, names) = decodeFromDefaults()
            lock.lock()
            cachedSources = sources
            cachedNames = names
            lock.unlock()
            return sources
        }

        func customSourceNames() -> [String: String] {
            lock.lock()
            if let cachedNames {
                lock.unlock()
                return cachedNames
            }
            lock.unlock()

            let (sources, names) = decodeFromDefaults()
            lock.lock()
            cachedSources = sources
            cachedNames = names
            lock.unlock()
            return names
        }

        private func decodeFromDefaults() -> (Set<String>, [String: String]) {
            guard let data = UserDefaults.standard.data(forKey: SessionSnapshot.customCLIConfigsKey),
                  let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                return ([], [:])
            }
            var sources = Set<String>()
            var names: [String: String] = [:]
            for item in raw {
                guard let source = (item["source"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased(),
                      !source.isEmpty else { continue }
                sources.insert(source)
                let display = (item["name"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let display, !display.isEmpty {
                    names[source] = display
                }
            }
            return (sources, names)
        }
    }

    private static func loadCustomSources() -> Set<String> {
        CustomSourceCache.shared.customSources()
    }

    private static func loadCustomSourceNames() -> [String: String] {
        CustomSourceCache.shared.customSourceNames()
    }

    public var activeSubagentCount: Int {
        subagents.values.filter { $0.status != .idle }.count
    }

    public mutating func addRecentMessage(
        _ msg: ChatMessage,
        maxCount: Int = SessionSnapshot.conversationMessageLimit
    ) {
        recentMessages.append(msg)
        if recentMessages.count > maxCount {
            recentMessages.removeFirst(recentMessages.count - maxCount)
        }
    }

    public mutating func insertRecentMessage(
        _ msg: ChatMessage,
        at index: Int,
        maxCount: Int = SessionSnapshot.conversationMessageLimit
    ) {
        recentMessages.insert(msg, at: index)
        if recentMessages.count > maxCount {
            recentMessages.removeFirst(recentMessages.count - maxCount)
        }
    }

    public mutating func recordTool(_ tool: String, description: String?, success: Bool, agentType: String?, maxHistory: Int) {
        totalToolCallCount += 1
        let entry = ToolHistoryEntry(tool: tool, description: description, timestamp: Date(), success: success, agentType: agentType)
        toolHistory.append(entry)
        if toolHistory.count > maxHistory {
            toolHistory.removeFirst()
        }
    }

    /// Display name: project folder, or short session ID
    public var displayName: String {
        if let cwd = cwd {
            let last = (cwd as NSString).lastPathComponent
            // If last component is a timestamp/numeric ID (e.g. CodeBuddy "20260406010126"),
            // show the parent directory name instead
            if last.count >= 8 && last.allSatisfy(\.isNumber) {
                let parent = ((cwd as NSString).deletingLastPathComponent as NSString).lastPathComponent
                if !parent.isEmpty && parent != "/" { return parent }
            }
            return last
        }
        return "Session"
    }

    public static let syntheticLiveSurfacePrefix = "live-surface:"
    public static let syntheticOSC7501Prefix = "osc7501:"
    public static let syntheticLivePrefix = "live:"
    public static let syntheticCodexAppPrefix = "codexapp:"

    /// Returns `true` when `raw` is empty or carries an internal routing/placeholder
    /// prefix (`osc7501:`, `live-surface:`, `live:`, `codexapp:`) rather than a real
    /// CLI provider session ID.
    public static func isSyntheticSessionId(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            || trimmed.hasPrefix(syntheticOSC7501Prefix)
            || trimmed.hasPrefix(syntheticLiveSurfacePrefix)
            || trimmed.hasPrefix(syntheticLivePrefix)
            || trimmed.hasPrefix(syntheticCodexAppPrefix)
    }

    public func displayTitle(sessionId: String) -> String {
        if let sessionLabel {
            return sessionLabel
        }
        if sessionId.hasPrefix(Self.syntheticOSC7501Prefix) {
            return projectDisplayName
        }
        return sessionId
    }

    public func displaySessionId(sessionId: String) -> String {
        if let providerSessionId {
            let trimmed = providerSessionId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return sessionId
    }

    /// Returns the real CLI provider session ID when available, or `nil` when only
    /// an internal synthetic routing key (`osc7501:`, `live-surface:`, `live:`,
    /// `codexapp:`) is present. Use this for resume/fork commands, persistence,
    /// launch profiles, handover/hibernation checks, and transcript lookups.
    public func realProviderSessionId(sessionId: String) -> String? {
        if let providerSessionId {
            let trimmed = providerSessionId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !Self.isSyntheticSessionId(trimmed) {
                return trimmed
            }
        }
        let trimmedFallback = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.isSyntheticSessionId(trimmedFallback) ? nil : trimmedFallback
    }

    public var projectDisplayName: String {
        displayName
    }

    public var isRemote: Bool {
        guard let remoteHostId else { return false }
        return !remoteHostId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var remoteDisplayName: String? {
        guard let remoteHostName else { return nil }
        let trimmed = remoteHostName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public var sessionLabel: String? {
        guard let sessionTitle else { return nil }
        let trimmed = sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Shortened model name: "claude-opus-4-6" → "opus"
    public var shortModelName: String? {
        guard let model = model else { return nil }
        let lower = model.lowercased()
        if lower.contains("opus") { return "opus" }
        if lower.contains("sonnet") { return "sonnet" }
        if lower.contains("haiku") { return "haiku" }
        if lower.contains("gemini") { return "gemini" }
        if let last = model.split(separator: "-").last, last.count <= 8 {
            return String(last)
        }
        return String(model.prefix(8))
    }

    /// Source label for display
    public var sourceLabel: String {
        switch source {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "gemini": return "Gemini"
        case "cursor": return "Cursor"
        case "cursor-cli": return "Cursor CLI"
        case "trae": return "Trae"
        case "traecn": return "Trae CN"
        case "traecli": return "Traecli"
        case "qoder": return "Qoder"
        case "qoder-cli": return "Qoder CLI"
        case "droid": return "Factory"
        case "codebuddy": return "CodeBuddy"
        case "codybuddycn": return "CodyBuddyCN"
        case "stepfun": return "StepFun"
        case "opencode": return "OpenCode"
        case "antigravity": return "AntiGravity"
        case "google-antigravity": return "Google Antigravity"
        case "workbuddy": return "WorkBuddy"
        case "hermes": return "Hermes"
        case "qwen": return "Qwen Code"
        case "kimi": return "Kimi Code CLI"
        case "pi": return "Pi"
        case "omp": return "Oh My Pi"
        case "kiro": return "Kiro"
        case "copilot": return "GitHub Copilot"
        case "cline": return "Cline"
        case "windsurf": return "Windsurf"
        case "amp": return "Amp"
        case "auggie": return "Auggie"
        case "goose": return "Goose"
        case "crush": return "Crush"
        case "aider": return "Aider"
        case "adeck-daemon": return "AdeckDaemon"
        default:
            if let customName = Self.loadCustomSourceNames()[source] {
                return customName
            }
            return source.capitalized
        }
    }

    public var isCodex: Bool { source == "codex" }
    public var isClaude: Bool { source == "claude" }

    /// True when the session runs inside a native app in APP mode (Cursor agent, Codex APP, etc.)
    /// — the app IS the agent, not just a terminal hosting a CLI.
    /// Requires both bundle ID AND source to match (Claude CLI in Cursor terminal ≠ native app mode).
    public var isNativeAppMode: Bool {
        guard let bid = termBundleId else { return false }
        guard let expectedSource = Self.appBundleSources[bid] else { return false }
        return source == expectedSource
    }

    /// True when the session runs inside an IDE's integrated terminal.
    /// We can't query IDE tab/pane state, so notification suppression should be skipped.
    public var isIDETerminal: Bool {
        guard let bid = termBundleId else { return false }
        if isNativeAppMode { return false }
        // Known apps used as terminal (e.g., Claude CLI in Cursor's integrated terminal)
        if Self.appBundleNames[bid] != nil { return true }
        let lower = bid.lowercased()
        return lower.contains("vscode") || lower.contains("vscodium")
            || lower == "com.trae.app"
            || lower.contains("windsurf") || lower.contains("codeium")
            || lower.contains("jetbrains")
            || lower.contains("zed")
            || lower.contains("xcode") || lower == "com.apple.dt.xcode"
            || lower.contains("panic.nova")
            || lower.contains("android.studio")
            || lower.contains("antigravity")
    }

    /// Bundle IDs of native apps (not terminals)
    private static let appBundleNames: [String: String] = [
        "com.todesktop.230313mzl4w4u92": "Cursor",
        "com.trae.app": "Trae",
        "com.qoder.ide": "Qoder",
        "com.factory.app": "Factory",
        "com.tencent.codebuddy": "CodeBuddy",
        "com.tencent.codebuddy.cn": "CodyBuddyCN",
        "com.stepfun.app": "StepFun",
        "com.openai.codex": "Codex",
        "ai.opencode.desktop": "OpenCode",
        "com.google.antigravity": "Antigravity",
    ]

    /// Maps native app bundle IDs to their expected source identifier.
    /// Used by isNativeAppMode to distinguish "Cursor agent" from "Claude CLI in Cursor terminal".
    private static let appBundleSources: [String: String] = [
        "com.todesktop.230313mzl4w4u92": "cursor",
        "com.trae.app": "trae",
        "com.qoder.ide": "qoder",
        "com.factory.app": "droid",
        "com.tencent.codebuddy": "codebuddy",
        "com.tencent.codebuddy.cn": "codybuddycn",
        "com.stepfun.app": "stepfun",
        "com.openai.codex": "codex",
        "ai.opencode.desktop": "opencode",
        // Google Antigravity IDE — its integrated terminal launches the agy CLI,
        // whose hooks report --source google-antigravity (#215).
        "com.google.antigravity": "google-antigravity",
    ]

    /// Short terminal/app name for display tag
    public var terminalName: String? {
        if isRemote {
            return remoteDisplayName ?? "Remote"
        }
        // If termBundleId is a known app, show app name (APP mode)
        if let bid = termBundleId, let name = Self.appBundleNames[bid] {
            return name
        }
        // Check bundle ID for terminal identification (more reliable than TERM_PROGRAM)
        if let bid = termBundleId {
            let lower = bid.lowercased()
            if lower.contains("cmux") { return "cmux" }
            if lower.contains("warp") { return "Warp" }
            if lower == "dev.adeck.mac" || lower.hasPrefix("dev.adeck.mac.") { return "Adeck" }
            if lower == "com.mitchellh.ghostty" { return "Ghostty" }
            if lower.contains("iterm2") { return "iTerm2" }
            if lower.contains("kitty") { return "Kitty" }
            if lower.contains("alacritty") { return "Alacritty" }
            if lower.contains("wezterm") { return "WezTerm" }
            // IDE integrated terminals
            if lower.contains("vscode") || lower.contains("vscodium") { return "VS Code" }
            if lower == "com.trae.app" { return "Trae" }
            if lower.contains("windsurf") { return "Windsurf" }
            if lower.contains("jetbrains") {
                if lower.contains("intellij") { return "IDEA" }
                if lower.contains("pycharm") { return "PyCharm" }
                if lower.contains("webstorm") { return "WebStorm" }
                if lower.contains("goland") { return "GoLand" }
                if lower.contains("clion") { return "CLion" }
                if lower.contains("rider") { return "Rider" }
                if lower.contains("rubymine") { return "RubyMine" }
                if lower.contains("phpstorm") { return "PhpStorm" }
                if lower.contains("datagrip") { return "DataGrip" }
                return "JetBrains"
            }
            if lower.contains("zed") { return "Zed" }
            if lower.contains("xcode") || lower == "com.apple.dt.xcode" { return "Xcode" }
            if lower.contains("panic.nova") { return "Nova" }
            if lower.contains("android.studio") { return "Android Studio" }
            if lower.contains("antigravity") { return "Antigravity" }
        }
        // Superset spoofs TERM_PROGRAM to "kitty" and strips __CFBundleIdentifier, so the only
        // way to label it correctly is its own SUPERSET_* env vars. Check before the TERM_PROGRAM
        // fallback below, otherwise it would mislabel as "Kitty". (#213)
        if supersetWorkspaceId != nil || supersetPaneId != nil { return "Superset" }
        // Fallback to TERM_PROGRAM
        guard let app = termApp else { return nil }
        let lower = app.lowercased()
        if lower.contains("cmux") { return "cmux" }
        if lower == "adeck" { return "Adeck" }
        if lower == "ghostty" { return "Ghostty" }
        if lower.contains("iterm") { return "iTerm2" }
        if lower.contains("warp") { return "Warp" }
        if lower.contains("alacritty") { return "Alacritty" }
        if lower.contains("kitty") { return "Kitty" }
        if lower.contains("terminal") { return "Terminal" }
        return app
    }

    /// Subtitle: cwd path or model info
    public var subtitle: String? {
        if let cwd = cwd {
            // Show parent/folder instead of just folder
            let parts = cwd.split(separator: "/")
            let pathText: String
            if parts.count >= 2 {
                pathText = "\(parts[parts.count - 2])/\(parts[parts.count - 1])"
            } else {
                pathText = cwd
            }
            if let remote = remoteDisplayName {
                return "\(pathText) · \(remote)"
            }
            return pathText
        }
        if let remote = remoteDisplayName {
            return remote
        }
        return model
    }
}

public struct SessionSummary {
    public let status: AgentStatus
    public let primarySource: String
    public let activeSessionCount: Int
    public let totalSessionCount: Int

    public init(status: AgentStatus, primarySource: String, activeSessionCount: Int, totalSessionCount: Int) {
        self.status = status
        self.primarySource = primarySource
        self.activeSessionCount = activeSessionCount
        self.totalSessionCount = totalSessionCount
    }
}

public func deriveSessionSummary(from sessions: [String: SessionSnapshot]) -> SessionSummary {
    var highestStatus: AgentStatus = .idle
    var source = "claude"
    var activeCount = 0
    var mostRecentIdleSource: (source: String, time: Date)?

    // Count every session in `sessions` so menu bar, notch, and panel header
    // totals always match the cards rendered in SessionListView (even when two
    // visible sessions share an inherited `adeckSurfaceId`, e.g. tmux panes).
    for session in sessions.values {
        if session.status.isActive {
            activeCount += 1
        } else if mostRecentIdleSource == nil || session.lastActivity > mostRecentIdleSource!.time {
            mostRecentIdleSource = (session.source, session.lastActivity)
        }

        switch session.status {
        case .waitingApproval:
            highestStatus = .waitingApproval
            source = session.source
        case .waitingQuestion:
            if highestStatus != .waitingApproval {
                highestStatus = .waitingQuestion
                source = session.source
            }
        case .running:
            if highestStatus == .idle || highestStatus == .errored || highestStatus == .processing {
                highestStatus = .running
                source = session.source
            }
        case .processing:
            if highestStatus == .idle || highestStatus == .errored {
                highestStatus = .processing
                source = session.source
            }
        case .errored:
            if highestStatus == .idle {
                highestStatus = .errored
                source = session.source
            }
        case .idle:
            break
        }
    }

    if highestStatus == .idle, let idleSource = mostRecentIdleSource?.source {
        source = idleSource
    }

    return SessionSummary(
        status: highestStatus,
        primarySource: source,
        activeSessionCount: activeCount,
        totalSessionCount: sessions.count
    )
}

// MARK: - Side Effects

public enum SideEffect: Equatable {
    case playSound(String)
    case tryMonitorSession(sessionId: String)
    case stopMonitor(sessionId: String)
    case removeSession(sessionId: String)
    case enqueueCompletion(sessionId: String)
    case cancelCompletion(sessionId: String)
    case setActiveSession(sessionId: String?)
}

// MARK: - Pure Reducer

/// Pure reducer: mutates sessions, returns side effects for the caller to execute.
/// Whether `event` is Claude Code compacting a finished session in the
/// background (`idleCompaction`, ~54 minutes after turn end). Automatic
/// `PreCompact`/`PostCompact` on an idle or absent Claude card must not wake
/// the card back into `.processing`; manual `/compact` still shows.
public func isIdleBackgroundCompaction(_ event: HookEvent, session: SessionSnapshot?) -> Bool {
    let source = SessionSnapshot.normalizedSupportedSource(event.rawJSON["_source"] as? String) ?? "claude"
    guard source == "claude" else { return false }
    let eventName = EventNormalizer.normalize(event.eventName)
    guard eventName == "PreCompact" || eventName == "PostCompact",
          event.agentId == nil,
          (event.rawJSON["trigger"] as? String) != "manual" else { return false }
    return session == nil || session?.status == .idle || session?.status == .errored
}

public func reduceEvent(
    sessions: inout [String: SessionSnapshot],
    event: HookEvent,
    maxHistory: Int,
    now: Date = Date()
) -> [SideEffect] {
    let sessionId = event.sessionId ?? "default"
    let eventName = EventNormalizer.normalize(event.eventName)
    var effects: [SideEffect] = []

    if isIdleBackgroundCompaction(event, session: sessions[sessionId]) {
        return effects
    }

    // Ensure session exists
    if sessions[sessionId] == nil {
        sessions[sessionId] = SessionSnapshot(startTime: now)
    }
    if let runContext = event.runContext {
        sessions[sessionId]?.runContext = runContext
    }

    // Always update metadata from parent events. Subagent events are routed
    // through the parent session ID, so applying their metadata here would
    // overwrite the parent's model/transcript/title with child-session values.
    if event.agentId == nil {
        extractMetadata(into: &sessions, sessionId: sessionId, event: event)
    }
    let isRemote = sessions[sessionId]?.isRemote == true

    // Cline ships hooks via shell scripts that spawn the bridge in the background,
    // so events for the same session can arrive out of order. Once a task round
    // ends (TaskComplete/TaskCancel), drop any in-flight tool events that race in
    // afterwards — they would otherwise revive the session into .processing/.running.
    // The next TaskStart (SessionStart) or TaskResume (UserPromptSubmit) clears the flag.
    if sessions[sessionId]?.source == "cline",
       sessions[sessionId]?.taskRoundEnded == true,
       eventName != "SessionStart",
       eventName != "UserPromptSubmit" {
        return effects
    }

    // Route subagent events before the parent turn latch. A background child can
    // continue after the main turn emits Stop, and its lifecycle must remain visible.
    if let agentId = event.agentId {
        let handled = handleSubagentEvent(
            sessions: &sessions,
            sessionId: sessionId,
            agentId: agentId,
            eventName: eventName,
            event: event,
            maxHistory: maxHistory,
            now: now,
            effects: &effects
        )
        if handled { return effects }
    }

    // After an explicit completion event, ignore late parent tool hooks that
    // would flip idle → running/processing before the next user prompt. Claude (and
    // forks) often emit trailing system lines after Stop; those must not reopen the turn.
    // A manual `/compact` (`PreCompact` with trigger == "manual") is user-initiated
    // and allowed through, while automatic idle compaction is already rejected above.
    let isManualPreCompact = eventName == "PreCompact"
        && (event.rawJSON["trigger"] as? String) == "manual"
    let reopensCursorTurnAfterSettle: Bool = {
        guard eventName == "PreToolUse",
              let turnEndedAt = sessions[sessionId]?.turnEndedAt,
              InternalSessionRouting.isCursorFamily(sessions[sessionId]?.source) else {
            return false
        }
        // Cursor sessions running without `beforeSubmitPrompt` (e.g. Claude-hook
        // fallback) still emit `PreToolUse` on follow-up turns. Keep ignoring
        // immediate post-Stop races (< 5s), but reopen once a settled turn starts
        // new tool work so live execution is never permanently latched idle.
        return now.timeIntervalSince(turnEndedAt) >= 5
    }()
    if sessions[sessionId]?.turnEndedAt != nil,
       eventName != "SessionStart",
       eventName != "UserPromptSubmit",
       eventName != "SessionBusy",
       !isManualPreCompact,
       !reopensCursorTurnAfterSettle {
        return effects
    }
    if reopensCursorTurnAfterSettle {
        sessions[sessionId]?.interrupted = false
        sessions[sessionId]?.lastErrorMessage = nil
        sessions[sessionId]?.turnStartedAt = now
        sessions[sessionId]?.lastUserPromptAt = now
        sessions[sessionId]?.turnEndedAt = nil
    }

    // Preserve actionable states: don't let activity updates overwrite waiting states
    let isWaiting = sessions[sessionId]?.status == .waitingApproval
        || sessions[sessionId]?.status == .waitingQuestion

    var endedWithError = false

    // Update this session's state
    switch eventName {
    case "UserPromptSubmit":
        let wasAwaitingNextPrompt = sessions[sessionId]?.turnEndedAt != nil
        sessions[sessionId]?.interrupted = false
        sessions[sessionId]?.lastErrorMessage = nil
        sessions[sessionId]?.taskRoundEnded = false
        sessions[sessionId]?.completionDeferredForSubagents = false
        sessions[sessionId]?.completionDeferredForBackgroundTasks = false
        sessions[sessionId]?.turnStartedAt = now
        sessions[sessionId]?.turnEndedAt = nil
        sessions[sessionId]?.status = .processing
        sessions[sessionId]?.currentTool = nil
        sessions[sessionId]?.toolDescription = nil
        // Probe a wider set of field names + nested containers. Qwen Code (#103),
        // Hermes (#117), and most Claude forks put the prompt at "prompt" top-level,
        // but some forks nest it inside `input` / `data` / `payload` / `params`,
        // and Cursor's `beforeSubmitPrompt` uses a different shape. Empty strings
        // are skipped so we don't insert blank chat rows when a hook fires with
        // a placeholder.
        let rawPrompt = firstStringFromEvent(
            event,
            keys: ["prompt", "user_prompt", "userPrompt", "message", "input", "content", "text"],
            includeNested: true
        )
        let isFromPreInvocation = event.rawJSON["_adeck_from_pre_invocation"] as? Bool == true
        if let rawPrompt {
            if isVisibleUserPrompt(rawPrompt, event: event) {
                let prompt = JSONLTailer.stripPromptWrappers(rawPrompt)
                if !prompt.isEmpty, isVisibleUserPrompt(prompt, event: event) {
                    let previousPrompt = sessions[sessionId]?.lastUserPrompt
                    if previousPrompt != prompt {
                        sessions[sessionId]?.customTitleSupersedesPrompt = false
                    }
                    sessions[sessionId]?.lastUserPrompt = prompt
                    // Antigravity re-emits `PreInvocation(invocationNum == 0)` with the
                    // same prompt on background-task wakeups; avoid duplicating the user
                    // bubble inside `recentMessages` between interim assistant messages
                    // and avoid shifting the prompt sort timestamp mid-turn.
                    let isRepeatedPreInvocation = isFromPreInvocation && previousPrompt == prompt
                    if !isRepeatedPreInvocation || wasAwaitingNextPrompt || sessions[sessionId]?.lastUserPromptAt == nil {
                        sessions[sessionId]?.lastUserPromptAt = now
                    }
                    if !isRepeatedPreInvocation,
                       sessions[sessionId]?.recentMessages.last?.matches(isUser: true, text: prompt) != true {
                        sessions[sessionId]?.addRecentMessage(ChatMessage(isUser: true, text: prompt))
                    }
                }
            }
        } else if !isFromPreInvocation || wasAwaitingNextPrompt || sessions[sessionId]?.lastUserPromptAt == nil {
            sessions[sessionId]?.lastUserPromptAt = now
        }
    case "PreInvocation":
        // Follow-up model invocations within an active turn (e.g. Antigravity
        // `PreInvocation` with `invocationNum > 0`). Ensure sessions attached
        // mid-turn transition to `.processing` without clobbering waiting states.
        sessions[sessionId]?.interrupted = false
        sessions[sessionId]?.lastErrorMessage = nil
        sessions[sessionId]?.completionDeferredForBackgroundTasks = false
        if sessions[sessionId]?.turnStartedAt == nil {
            sessions[sessionId]?.turnStartedAt = now
        }
        if !isWaiting {
            sessions[sessionId]?.status = .processing
        }
    case "SessionBusy":
        // Explicit busy / retry transition (e.g. OpenCode `session.status` with
        // `type: "busy"` or `"retry"` during rate-limit backoff).
        sessions[sessionId]?.interrupted = false
        sessions[sessionId]?.lastErrorMessage = nil
        sessions[sessionId]?.turnEndedAt = nil
        if sessions[sessionId]?.turnStartedAt == nil {
            sessions[sessionId]?.turnStartedAt = now
        }
        if !isWaiting {
            if sessions[sessionId]?.status == .idle || sessions[sessionId]?.status == .errored {
                sessions[sessionId]?.status = .processing
            }
            if let retryMsg = firstStringFromEvent(
                event,
                keys: ["retry_message", "message", "detail"],
                includeNested: true
            ) {
                sessions[sessionId]?.toolDescription = retryMsg
            }
        }
    case "AgentThought":
        // Internal model reasoning event (e.g. Cursor `afterAgentThought`).
        // Keep the turn active without clobbering toolDescription or emitting
        // notification sounds.
        if sessions[sessionId]?.turnStartedAt == nil {
            sessions[sessionId]?.turnStartedAt = now
        }
        if !isWaiting && sessions[sessionId]?.status != .running {
            sessions[sessionId]?.status = .processing
        }
    case "Elicitation":
        // Interactive structured elicitation dialog (e.g. Claude Code MCP elicitation).
        sessions[sessionId]?.status = .waitingQuestion
        if let promptMsg = firstStringFromEvent(
            event,
            keys: ["message", "prompt", "title", "detail"],
            includeNested: true
        ) {
            sessions[sessionId]?.toolDescription = promptMsg
        }
    case "ElicitationResult":
        if sessions[sessionId]?.status == .waitingQuestion {
            sessions[sessionId]?.status = .processing
            sessions[sessionId]?.toolDescription = nil
        }
    case "TaskCompleted", "TeammateIdle":
        // Informational multi-agent coordination milestones: record activity
        // without altering active/waiting status.
        break
    case "PreToolUse":
        sessions[sessionId]?.completionDeferredForBackgroundTasks = false
        if sessions[sessionId]?.turnStartedAt == nil {
            sessions[sessionId]?.turnStartedAt = now
        }
        if HookEvent.isQuestionToolName(event.toolName) {
            // Interactive user-question tools (`ask_question`, `AskUserQuestion`,
            // `request_user_input`, `ask_user`) immediately block on user input;
            // surface `.waitingQuestion` right away instead of showing a stuck
            // "Running" spinner on desktop/mobile.
            sessions[sessionId]?.status = .waitingQuestion
            sessions[sessionId]?.currentTool = event.toolName
            sessions[sessionId]?.currentToolUseId = event.toolUseId
            sessions[sessionId]?.toolDescription = event.toolDescription
        } else if !isWaiting {
            sessions[sessionId]?.status = .running
            sessions[sessionId]?.currentTool = event.toolName
            sessions[sessionId]?.currentToolUseId = event.toolUseId
            sessions[sessionId]?.toolDescription = event.toolDescription
        }
    case "PostToolUse", "PostToolUseFailure":
        let success = eventName == "PostToolUse"
        if sessions[sessionId]?.turnStartedAt == nil {
            sessions[sessionId]?.turnStartedAt = now
        }
        if sessions[sessionId]?.finishesAnotherToolUse(event) == true {
            // Late completion of an earlier tool call overtaken by the next
            // tool's start: record it from its own payload without clearing the
            // currently running tool.
            if let tool = event.toolName {
                sessions[sessionId]?.recordTool(
                    tool,
                    description: event.toolDescription,
                    success: success,
                    agentType: nil,
                    maxHistory: maxHistory
                )
            }
            break
        }
        if let tool = sessions[sessionId]?.currentTool {
            let desc = sessions[sessionId]?.toolDescription
            sessions[sessionId]?.recordTool(tool, description: desc, success: success, agentType: nil, maxHistory: maxHistory)
        }
        let clearsWaitingQuestion = sessions[sessionId]?.status == .waitingQuestion
            && (HookEvent.isQuestionToolName(event.toolName)
                || HookEvent.isQuestionToolName(sessions[sessionId]?.currentTool))
        if !isWaiting || clearsWaitingQuestion {
            sessions[sessionId]?.status = .processing
            sessions[sessionId]?.currentTool = nil
            sessions[sessionId]?.toolDescription = nil
        }
    case "PermissionDenied":
        if sessions[sessionId]?.turnStartedAt == nil {
            sessions[sessionId]?.turnStartedAt = now
        }
        if !isWaiting {
            sessions[sessionId]?.status = .processing
            sessions[sessionId]?.currentTool = nil
            sessions[sessionId]?.toolDescription = nil
        }
    case "SubagentStart":
        if sessions[sessionId]?.turnStartedAt == nil {
            sessions[sessionId]?.turnStartedAt = now
        }
        if !isWaiting {
            sessions[sessionId]?.status = .running
            sessions[sessionId]?.currentTool = "Agent"
            sessions[sessionId]?.toolDescription = event.rawJSON["agent_type"] as? String
                ?? event.rawJSON["subagent_type"] as? String
        }
    case "SubagentStop":
        if !isWaiting {
            sessions[sessionId]?.status = .processing
            sessions[sessionId]?.currentTool = nil
            sessions[sessionId]?.toolDescription = nil
        }
    case "AfterAgentResponse":
        // Cursor emits this after every model response, including responses that
        // immediately request another tool. Capture the text, but keep the turn
        // active until Cursor's explicit Stop event arrives. Treating this as a
        // completion latches the session idle and drops all following tool hooks.
        if sessions[sessionId]?.turnStartedAt == nil {
            sessions[sessionId]?.turnStartedAt = now
        }
        let responseText = firstStringFromEvent(
            event,
            keys: ["text", "message"],
            includeNested: true
        )
        if let text = responseText, !text.isEmpty {
            sessions[sessionId]?.lastAssistantMessage = text
            if sessions[sessionId]?.recentMessages.last?.matches(isUser: false, text: "[回复完成]") == true {
                sessions[sessionId]?.recentMessages.removeLast()
            }
            if sessions[sessionId]?.recentMessages.last?.matches(isUser: false, text: text) != true {
                sessions[sessionId]?.addRecentMessage(ChatMessage(isUser: false, text: text))
            }
        }
        // Cursor and Trae-style agents also emit a dedicated Stop event for turn
        // completion. Until that arrives, a response can be followed by more work.
        sessions[sessionId]?.status = .processing
    case "TaskRoundComplete":
        sessions[sessionId]?.interrupted = (event.eventName == "TaskCancel")
        sessions[sessionId]?.status = .processing
        sessions[sessionId]?.currentTool = nil
        sessions[sessionId]?.toolDescription = nil
        let assistantMsg = firstStringFromEvent(
            event,
            keys: ["last_assistant_message", "text", "message", "summary"],
            includeNested: true
        )
        if let msg = assistantMsg {
            sessions[sessionId]?.lastAssistantMessage = msg
            if sessions[sessionId]?.recentMessages.last?.matches(isUser: false, text: "[回复完成]") == true {
                sessions[sessionId]?.recentMessages.removeLast()
            }
            if sessions[sessionId]?.recentMessages.last?.matches(isUser: false, text: msg) != true {
                sessions[sessionId]?.addRecentMessage(ChatMessage(isUser: false, text: msg))
            }
        } else if sessions[sessionId]?.lastAssistantMessage == nil,
                  sessions[sessionId]?.recentMessages.last?.isUser == true {
            sessions[sessionId]?.addRecentMessage(ChatMessage(isUser: false, text: "[回复完成]"))
        }
        // Cline tasks are single-round — treat completion/cancellation as session end,
        // and latch a flag so out-of-order in-flight tool events don't revive it.
        if sessions[sessionId]?.source == "cline" {
            sessions[sessionId]?.status = .idle
            sessions[sessionId]?.turnStartedAt = nil
            if sessions[sessionId]?.interrupted != true {
                sessions[sessionId]?.turnEndedAt = now
            }
            sessions[sessionId]?.taskRoundEnded = true
        }
        if sessions[sessionId]?.interrupted != true {
            effects.append(.enqueueCompletion(sessionId: sessionId))
        }
    case "Stop":
        // Detect API/turn failures vs ESC/Ctrl+C user interruptions vs normal stops.
        let stopReason = (event.rawJSON["stop_reason"] as? String ?? "").lowercased()
        let cursorStatus = (event.rawJSON["status"] as? String ?? "").lowercased()
        let stopCause = (event.rawJSON["agent_stop_cause"] as? String ?? "").lowercased()
        let terminationReason = (event.rawJSON["terminationReason"] as? String ?? "").uppercased()
        let isAntigravityError = terminationReason == "ERROR"
        let isAntigravityCanceled = terminationReason == "USER_CANCELED"
        let isCursorError = cursorStatus == "error"
        let isCursorAborted = cursorStatus == "aborted" || cursorStatus == "cancelled" || cursorStatus == "canceled"
        let isCauseError = stopCause.contains("error") || stopCause.contains("fail")
        let isCauseAborted = stopCause.contains("abort") || stopCause.contains("cancel")
            || stopCause.contains("user") || stopCause.contains("interrupt")
        let isExplicitErrorEvent = event.eventName == "StopFailure"
            || event.eventName == "stop_failure"
            || event.eventName == "errorOccurred"
            || event.eventName == "session.error"
            || (event.rawJSON["is_error"] as? Bool == true)
        let isErrored = isExplicitErrorEvent || isCursorError || isAntigravityError || isCauseError
        let isUserInterrupted = isAntigravityCanceled || isCursorAborted || isCauseAborted
            || stopReason == "user" || stopReason == "interrupted"
        let hasActiveSubagents = (sessions[sessionId]?.activeSubagentCount ?? 0) > 0
        let hasBackgroundTasks = !isErrored && !isUserInterrupted && isAntigravityBackgroundWorkPending(
            event: event,
            source: sessions[sessionId]?.source
        )
        endedWithError = isErrored
        sessions[sessionId]?.interrupted = isErrored || isUserInterrupted
        sessions[sessionId]?.completionDeferredForSubagents = hasActiveSubagents
        sessions[sessionId]?.completionDeferredForBackgroundTasks = hasBackgroundTasks
        let errorDetail: String? = isErrored
            ? firstStringFromEvent(
                event,
                keys: ["error_message", "errorMessage", "error", "reason", "message", "detail"],
                includeNested: true
            )
            : nil
        sessions[sessionId]?.lastErrorMessage = errorDetail
        if hasActiveSubagents {
            sessions[sessionId]?.status = .running
            sessions[sessionId]?.currentTool = "Agent"
            sessions[sessionId]?.turnEndedAt = nil
        } else if hasBackgroundTasks {
            sessions[sessionId]?.status = .running
            sessions[sessionId]?.currentTool = nil
            sessions[sessionId]?.toolDescription = nil
            sessions[sessionId]?.turnEndedAt = nil
        } else {
            sessions[sessionId]?.status = isErrored ? .errored : .idle
            sessions[sessionId]?.currentTool = nil
            sessions[sessionId]?.toolDescription = isErrored ? errorDetail : nil
            sessions[sessionId]?.turnStartedAt = nil
            sessions[sessionId]?.turnEndedAt = now
        }
        let assistantMsg = firstStringFromEvent(
            event,
            keys: ["last_assistant_message", "text", "message", "summary"],
            includeNested: true
        )
        if let msg = assistantMsg {
            sessions[sessionId]?.lastAssistantMessage = msg
            if sessions[sessionId]?.recentMessages.last?.matches(isUser: false, text: "[回复完成]") == true {
                sessions[sessionId]?.recentMessages.removeLast()
            }
            if sessions[sessionId]?.recentMessages.last?.matches(isUser: false, text: msg) != true {
                sessions[sessionId]?.addRecentMessage(ChatMessage(isUser: false, text: msg))
            }
        } else if sessions[sessionId]?.lastAssistantMessage == nil,
                  sessions[sessionId]?.recentMessages.last?.isUser == true {
            // No reply content from hook (e.g. CodeBuddy) -- add placeholder
            sessions[sessionId]?.addRecentMessage(ChatMessage(isUser: false, text: "[回复完成]"))
        }
        // Try to capture user prompt from Stop event if not already set
        if sessions[sessionId]?.lastUserPrompt == nil {
            if let rawPrompt = event.rawJSON["last_user_message"] as? String,
               isVisibleUserPrompt(rawPrompt, event: event) {
                let prompt = JSONLTailer.stripPromptWrappers(rawPrompt)
                if !prompt.isEmpty, isVisibleUserPrompt(prompt, event: event) {
                    sessions[sessionId]?.lastUserPrompt = prompt
                    if sessions[sessionId]?.lastUserPromptAt == nil {
                        let fallbackPromptTime = sessions[sessionId]?.turnStartedAt
                            ?? sessions[sessionId]?.startTime
                        sessions[sessionId]?.lastUserPromptAt = fallbackPromptTime
                    }
                    let insertAt = max(0, (sessions[sessionId]?.recentMessages.count ?? 1) - 1)
                    sessions[sessionId]?.insertRecentMessage(ChatMessage(isUser: true, text: prompt), at: insertAt)
                }
            }
        }
        if !hasActiveSubagents && !hasBackgroundTasks {
            effects.append(.enqueueCompletion(sessionId: sessionId))
        }
    case "SessionStart":
        effects.append(.stopMonitor(sessionId: sessionId))
        sessions[sessionId] = SessionSnapshot(startTime: Date())
        sessions[sessionId]?.runContext = event.runContext
        // Re-apply metadata from this event (common extraction above wrote to the old session)
        if let terminalCwd = event.rawJSON["_adeck_cwd"] as? String, !terminalCwd.isEmpty {
            sessions[sessionId]?.cwd = terminalCwd
        } else if let cwd = event.rawJSON["cwd"] as? String, !cwd.isEmpty {
            sessions[sessionId]?.cwd = cwd
        }
        if let model = event.rawJSON["model"] as? String, !model.isEmpty { sessions[sessionId]?.model = model }
        if let remoteHostId = event.rawJSON["_remote_host_id"] as? String, !remoteHostId.isEmpty {
            sessions[sessionId]?.remoteHostId = remoteHostId
        }
        if let remoteHostName = event.rawJSON["_remote_host_name"] as? String, !remoteHostName.isEmpty {
            sessions[sessionId]?.remoteHostName = remoteHostName
        }
        if sessions[sessionId]?.isRemote == true {
            // Never store a remote host's PID as a local macOS cliPid.
            sessions[sessionId]?.cliPid = nil
            sessions[sessionId]?.cliStartTime = nil
            sessions[sessionId]?.hooksFromAppServerDaemon = false
        } else {
            sessions[sessionId]?.hooksFromAppServerDaemon =
                event.rawJSON[SessionSnapshot.appServerDaemonKey] as? Bool == true
            if let ppid = event.rawJSON["_ppid"] as? Int, ppid > 0 {
                let newPid = pid_t(ppid)
                if sessions[sessionId]?.cliPid != newPid {
                    sessions[sessionId]?.cliPid = newPid
                    sessions[sessionId]?.cliStartTime = nil
                }
            }
        }
        if let source = SessionSnapshot.normalizedSupportedSource(event.rawJSON["_source"] as? String) {
            sessions[sessionId]?.source = source
        }
        if let app = event.rawJSON["_term_app"] as? String, !app.isEmpty { sessions[sessionId]?.termApp = app }
        if let bundle = event.rawJSON["_term_bundle"] as? String, !bundle.isEmpty { sessions[sessionId]?.termBundleId = bundle }
        if let ses = event.rawJSON["_iterm_session"] as? String, !ses.isEmpty { sessions[sessionId]?.itermSessionId = ses }
        if let tty = event.rawJSON["_tty"] as? String, !tty.isEmpty { sessions[sessionId]?.ttyPath = tty }
        if let kitty = event.rawJSON["_kitty_window"] as? String, !kitty.isEmpty { sessions[sessionId]?.kittyWindowId = kitty }
        if let pane = event.rawJSON["_tmux_pane"] as? String, !pane.isEmpty { sessions[sessionId]?.tmuxPane = pane }
        if let tmuxTty = event.rawJSON["_tmux_client_tty"] as? String, !tmuxTty.isEmpty { sessions[sessionId]?.tmuxClientTty = tmuxTty }
        if let tmux = event.rawJSON["_tmux"] as? String, !tmux.isEmpty { sessions[sessionId]?.tmuxEnv = tmux }
        if let mode = event.rawJSON["permission_mode"] as? String { sessions[sessionId]?.permissionMode = mode }
        if sessions[sessionId]?.cwd == nil,
           let roots = event.rawJSON["workspace_roots"] as? [String], let first = roots.first, !first.isEmpty {
            sessions[sessionId]?.cwd = first
        }
        if let surface = event.rawJSON["_adeck_surface_id"] as? String, !surface.isEmpty {
            sessions[sessionId]?.adeckSurfaceId = surface
        }
        // cmux surface / workspace (restore directly from payload on SessionStart to avoid extractMetadata ordering dependency)
        if let surface = event.rawJSON["_cmux_surface_id"] as? String, !surface.isEmpty {
            sessions[sessionId]?.cmuxSurfaceId = surface
        }
        if let workspace = event.rawJSON["_cmux_workspace_id"] as? String, !workspace.isEmpty {
            sessions[sessionId]?.cmuxWorkspaceId = workspace
        }
        if let zellijPane = event.rawJSON["_zellij_pane_id"] as? String, !zellijPane.isEmpty {
            sessions[sessionId]?.zellijPaneId = zellijPane
        }
        if let zellijSession = event.rawJSON["_zellij_session_name"] as? String, !zellijSession.isEmpty {
            sessions[sessionId]?.zellijSessionName = zellijSession
        }
        if let weztermPane = event.rawJSON["_wezterm_pane"] as? String, !weztermPane.isEmpty {
            sessions[sessionId]?.weztermPaneId = weztermPane
        }
        if let supersetWs = event.rawJSON["_superset_workspace_id"] as? String, !supersetWs.isEmpty {
            sessions[sessionId]?.supersetWorkspaceId = supersetWs
        }
        if let supersetPane = event.rawJSON["_superset_pane_id"] as? String, !supersetPane.isEmpty {
            sessions[sessionId]?.supersetPaneId = supersetPane
        }
        if let env = event.rawJSON["_env"] as? [String: String] {
            applyEnvMetadata(into: &sessions, sessionId: sessionId, env: env)
        }
        if let providerSessionId = event.rawJSON["session_id"] as? String, !providerSessionId.isEmpty,
           sessions[sessionId]?.isRemote == true {
            sessions[sessionId]?.providerSessionId = providerSessionId
        }
        if let sessionTitle = event.rawJSON["session_title"] as? String,
           !sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sessions[sessionId]?.sessionTitle = sessionTitle
        }
        if !isRemote {
            effects.append(.tryMonitorSession(sessionId: sessionId))
        }
    case "SessionEnd":
        // Side effect: AppState handles pending permission deny before removal
        effects.append(.removeSession(sessionId: sessionId))
        return effects
    case "Notification":
        let notificationText = firstStringFromEvent(
            event,
            keys: ["message", "text", "summary", "status", "detail"],
            includeNested: true
        )
        if QuestionPayload.from(event: event) != nil {
            if let msg = notificationText, !msg.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty {
                sessions[sessionId]?.toolDescription = msg
            }
            sessions[sessionId]?.status = .waitingQuestion
        } else if isPermissionPromptNotification(event: event) {
            // Claude Code (`permission_prompt`) and Gemini CLI (`ToolPermission`)
            // notify when a native terminal permission confirmation is awaiting input.
            sessions[sessionId]?.status = .waitingApproval
            if let msg = notificationText, !msg.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty {
                sessions[sessionId]?.toolDescription = msg
            }
        } else if isElicitationNotification(event: event) {
            // Claude Code `elicitation_dialog` awaits user confirmation/input.
            sessions[sessionId]?.status = .waitingQuestion
            if let msg = notificationText, !msg.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty {
                sessions[sessionId]?.toolDescription = msg
            }
        } else if isIdlePromptNotification(event: event, message: notificationText) {
            // Claude Code (and forks) emit Notification(notification_type="idle_prompt",
            // message="Claude is waiting for your input") when sitting idle at the
            // interactive prompt. Never show that text as an active tool on a running
            // card; clear stale subagents and settle the session to idle unless a
            // subagent has been actively working within the grace window.
            if !isWaiting {
                let staleCutoff = now.addingTimeInterval(-AgentLifecyclePolicy.idlePromptSubagentGrace)
                if let subagents = sessions[sessionId]?.subagents, !subagents.isEmpty {
                    let staleIds = subagents.compactMap { id, sub in
                        (sub.status == .idle || sub.lastActivity <= staleCutoff) ? id : nil
                    }
                    for id in staleIds {
                        if let removed = sessions[sessionId]?.subagents.removeValue(forKey: id) {
                            archiveCompletedSubagent(in: &sessions, sessionId: sessionId, subagent: removed, now: now)
                        }
                    }
                }
                let hasRecentSubagents = (sessions[sessionId]?.activeSubagentCount ?? 0) > 0
                if !hasRecentSubagents {
                    let wasActive = sessions[sessionId]?.status != .idle
                    sessions[sessionId]?.completionDeferredForSubagents = false
                    sessions[sessionId]?.completionDeferredForBackgroundTasks = false
                    sessions[sessionId]?.status = .idle
                    sessions[sessionId]?.currentTool = nil
                    sessions[sessionId]?.toolDescription = nil
                    sessions[sessionId]?.turnStartedAt = nil
                    sessions[sessionId]?.turnEndedAt = now
                    if wasActive {
                        effects.append(.enqueueCompletion(sessionId: sessionId))
                    }
                }
            }
        } else if !isWaiting {
            if let msg = notificationText, !msg.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty {
                sessions[sessionId]?.toolDescription = msg
            }
        }
    case "PreCompact":
        if isManualPreCompact {
            sessions[sessionId]?.turnEndedAt = nil
        }
        if sessions[sessionId]?.turnStartedAt == nil {
            sessions[sessionId]?.turnStartedAt = now
        }
        sessions[sessionId]?.status = .processing
        sessions[sessionId]?.toolDescription = "Compacting context\u{2026}"
    case "PostCompact":
        if sessions[sessionId]?.toolDescription == "Compacting context\u{2026}" {
            sessions[sessionId]?.toolDescription = nil
        }
    default:
        break
    }

    sessions[sessionId]?.lastActivity = now

    // Ensure process monitor is set up (covers sessions created implicitly)
    if sessions[sessionId]?.cwd != nil, !isRemote {
        effects.append(.tryMonitorSession(sessionId: sessionId))
    }

    // Trigger sound for this event. User-stopped / interrupted turns end without
    // the completion chime; failed turns play the error sound instead.
    let endedInterruptedTurn = (eventName == "Stop" || eventName == "TaskRoundComplete")
        && sessions[sessionId]?.interrupted == true
    if endedWithError {
        effects.append(.playSound("StopFailure"))
    } else if !endedInterruptedTurn && eventName != "AgentThought" {
        effects.append(.playSound(eventName))
    }

    // Switch display to the session that just had activity
    if eventName == "Stop" {
        // Stop event: keep activeSessionId on completed/errored session (set by enqueueCompletion)
    } else if sessions[sessionId]?.status.isActive == true {
        effects.append(.setActiveSession(sessionId: sessionId))
    }
    // Note: the "else if activeSessionId == sessionId → mostActive" case
    // is handled by AppState since it needs to check current activeSessionId

    return effects
}

// MARK: - Private Helpers

/// Returns `true` when an Antigravity (`agy`) `Stop` hook reports that the model
/// ended its turn while background tasks (async shell commands, timers, etc.) are
/// still running (`fullyIdle == false`, or omitted in proto3 default JSON when
/// `StopHookArgs` fields like `terminationReason`/`executionNum` are present).
private func isAntigravityBackgroundWorkPending(event: HookEvent, source: String?) -> Bool {
    let normalizedSource = SessionSnapshot.normalizedSupportedSource(source)
        ?? SessionSnapshot.normalizedSupportedSource(event.rawJSON["_source"] as? String)
    guard normalizedSource == "google-antigravity" else { return false }
    if let fullyIdle = event.rawJSON["fullyIdle"] as? Bool {
        return !fullyIdle
    }
    if let fullyIdle = event.rawJSON["fully_idle"] as? Bool {
        return !fullyIdle
    }
    // In proto3 JSON (`EmitUnpopulated: false`), `fullyIdle: false` is omitted
    // while `fullyIdle: true` is emitted explicitly. Require real StopHookArgs
    // metadata so minimal synthetic Stop payloads without `fullyIdle` settle normally.
    return event.rawJSON["terminationReason"] != nil || event.rawJSON["executionNum"] != nil
}

private func applyEnvMetadata(into sessions: inout [String: SessionSnapshot], sessionId: String, env: [String: String]) {
    if sessions[sessionId]?.termApp == nil,
       let app = env["TERM_PROGRAM"], !app.isEmpty {
        sessions[sessionId]?.termApp = app
    }
    if sessions[sessionId]?.termBundleId == nil,
       let bundle = env["__CFBundleIdentifier"], !bundle.isEmpty {
        sessions[sessionId]?.termBundleId = bundle
    }
    if sessions[sessionId]?.itermSessionId == nil,
       let ses = env["ITERM_SESSION_ID"], !ses.isEmpty {
        if let colonIdx = ses.firstIndex(of: ":") {
            sessions[sessionId]?.itermSessionId = String(ses[ses.index(after: colonIdx)...])
        } else {
            sessions[sessionId]?.itermSessionId = ses
        }
    }
    if sessions[sessionId]?.kittyWindowId == nil,
       let kitty = env["KITTY_WINDOW_ID"], !kitty.isEmpty {
        sessions[sessionId]?.kittyWindowId = kitty
    }
    if sessions[sessionId]?.tmuxEnv == nil,
       let tmux = env["TMUX"], !tmux.isEmpty {
        sessions[sessionId]?.tmuxEnv = tmux
    }
    if sessions[sessionId]?.tmuxPane == nil,
       let pane = env["TMUX_PANE"], !pane.isEmpty {
        sessions[sessionId]?.tmuxPane = pane
    }
    if sessions[sessionId]?.adeckSurfaceId == nil,
       let surface = env["ADECK_SURFACE_ID"], !surface.isEmpty {
        sessions[sessionId]?.adeckSurfaceId = surface
    }
    if sessions[sessionId]?.cmuxSurfaceId == nil,
       let surface = env["CMUX_SURFACE_ID"], !surface.isEmpty {
        sessions[sessionId]?.cmuxSurfaceId = surface
    }
    if sessions[sessionId]?.cmuxWorkspaceId == nil,
       let workspace = env["CMUX_WORKSPACE_ID"], !workspace.isEmpty {
        sessions[sessionId]?.cmuxWorkspaceId = workspace
    }
    if sessions[sessionId]?.zellijPaneId == nil,
       let pane = env["ZELLIJ_PANE_ID"], !pane.isEmpty {
        sessions[sessionId]?.zellijPaneId = pane
    }
    if sessions[sessionId]?.zellijSessionName == nil,
       let name = env["ZELLIJ_SESSION_NAME"], !name.isEmpty {
        sessions[sessionId]?.zellijSessionName = name
    }
    if sessions[sessionId]?.weztermPaneId == nil,
       let pane = env["WEZTERM_PANE"], !pane.isEmpty {
        sessions[sessionId]?.weztermPaneId = pane
    }
    if sessions[sessionId]?.supersetWorkspaceId == nil,
       let workspace = env["SUPERSET_WORKSPACE_ID"], !workspace.isEmpty {
        sessions[sessionId]?.supersetWorkspaceId = workspace
    }
    if sessions[sessionId]?.supersetPaneId == nil,
       let pane = env["SUPERSET_PANE_ID"] ?? env["SUPERSET_TERMINAL_ID"], !pane.isEmpty {
        sessions[sessionId]?.supersetPaneId = pane
    }
}

public func extractMetadata(into sessions: inout [String: SessionSnapshot], sessionId: String, event: HookEvent) {
    // Prefer the terminal pane's live directory (`_adeck_cwd` / surface
    // cache) over the agent process cwd. Cursor Task children and other
    // helpers often report `~/.claude` as their own cwd.
    if let terminalCwd = event.rawJSON["_adeck_cwd"] as? String, !terminalCwd.isEmpty {
        sessions[sessionId]?.cwd = terminalCwd
    } else if let cwd = event.rawJSON["cwd"] as? String, !cwd.isEmpty {
        sessions[sessionId]?.cwd = cwd
    } else if sessions[sessionId]?.cwd == nil,
              let roots = event.rawJSON["workspace_roots"] as? [String],
              let first = roots.first, !first.isEmpty {
        sessions[sessionId]?.cwd = first
    } else if sessions[sessionId]?.cwd == nil,
              let tp = event.rawJSON["transcript_path"] as? String, !tp.isEmpty {
        // Cursor: extract project dir from transcript_path
        // e.g. ~/.cursor/projects/<project>/agent-transcripts/... → ~/.cursor/projects/<project>
        let parts = tp.split(separator: "/")
        if let idx = parts.firstIndex(of: "projects"), idx + 1 < parts.count {
            let projectName = String(parts[idx + 1])
            sessions[sessionId]?.cwd = "/\(parts[...idx].joined(separator: "/"))/\(projectName)"
        }
    }
    if let model = event.rawJSON["model"] as? String, !model.isEmpty {
        sessions[sessionId]?.model = model
    }
    if let mode = event.rawJSON["permission_mode"] as? String {
        sessions[sessionId]?.permissionMode = mode
    }
    // Hooks frequently include the absolute transcript path — capture it so the tailer
    // can attach to live appends without needing a filesystem scan to rediscover it.
    if let transcriptPath = event.rawJSON["transcript_path"] as? String, !transcriptPath.isEmpty {
        sessions[sessionId]?.transcriptPath = transcriptPath
    }
    // Terminal info (injected by hook script)
    if let app = event.rawJSON["_term_app"] as? String, !app.isEmpty, app != "unknown" {
        sessions[sessionId]?.termApp = app
    }
    if let ses = event.rawJSON["_iterm_session"] as? String, !ses.isEmpty {
        sessions[sessionId]?.itermSessionId = ses
    }
    if let tty = event.rawJSON["_tty"] as? String, !tty.isEmpty {
        sessions[sessionId]?.ttyPath = tty
    }
    // Extended terminal info (from native bridge binary)
    if let kitty = event.rawJSON["_kitty_window"] as? String, !kitty.isEmpty {
        sessions[sessionId]?.kittyWindowId = kitty
    }
    if let pane = event.rawJSON["_tmux_pane"] as? String, !pane.isEmpty {
        sessions[sessionId]?.tmuxPane = pane
    }
    if let tmuxTty = event.rawJSON["_tmux_client_tty"] as? String, !tmuxTty.isEmpty {
        sessions[sessionId]?.tmuxClientTty = tmuxTty
    }
    if let tmux = event.rawJSON["_tmux"] as? String, !tmux.isEmpty {
        sessions[sessionId]?.tmuxEnv = tmux
    }
    if let bundle = event.rawJSON["_term_bundle"] as? String, !bundle.isEmpty {
        sessions[sessionId]?.termBundleId = bundle
    }
    // Fallback: extract terminal/multiplexer info from _env sub-object (direct plugin format)
    if let env = event.rawJSON["_env"] as? [String: String] {
        applyEnvMetadata(into: &sessions, sessionId: sessionId, env: env)
    }
    if let remoteHostId = event.rawJSON["_remote_host_id"] as? String, !remoteHostId.isEmpty {
        sessions[sessionId]?.remoteHostId = remoteHostId
    }
    if let remoteHostName = event.rawJSON["_remote_host_name"] as? String, !remoteHostName.isEmpty {
        sessions[sessionId]?.remoteHostName = remoteHostName
    }
    if sessions[sessionId]?.isRemote == true {
        // Remote hooks report the remote machine's PID; storing it as cliPid
        // would cause local macOS PID liveness checks to reap the live session.
        sessions[sessionId]?.cliPid = nil
        sessions[sessionId]?.cliStartTime = nil
        sessions[sessionId]?.hooksFromAppServerDaemon = false
    } else {
        if event.rawJSON["_ppid"] != nil {
            sessions[sessionId]?.hooksFromAppServerDaemon =
                event.rawJSON[SessionSnapshot.appServerDaemonKey] as? Bool == true
        }
        if let ppid = event.rawJSON["_ppid"] as? Int, ppid > 0 {
            let newPid = pid_t(ppid)
            if sessions[sessionId]?.cliPid != newPid {
                sessions[sessionId]?.cliPid = newPid
                sessions[sessionId]?.cliStartTime = nil
            }
        }
    }
    if let source = SessionSnapshot.normalizedSupportedSource(event.rawJSON["_source"] as? String) {
        sessions[sessionId]?.source = source
    }
    // Adeck terminal surface id (injected by Adeck into every terminal surface)
    if let surface = event.rawJSON["_adeck_surface_id"] as? String, !surface.isEmpty {
        sessions[sessionId]?.adeckSurfaceId = surface
    }
    // cmux surface / workspace (normalized by HookServer from transport metadata)
    if let surface = event.rawJSON["_cmux_surface_id"] as? String, !surface.isEmpty {
        sessions[sessionId]?.cmuxSurfaceId = surface
    }
    if let workspace = event.rawJSON["_cmux_workspace_id"] as? String, !workspace.isEmpty {
        sessions[sessionId]?.cmuxWorkspaceId = workspace
    }
    // Zellij multiplexer pane / session (normalized by HookServer)
    if let zellijPane = event.rawJSON["_zellij_pane_id"] as? String, !zellijPane.isEmpty {
        sessions[sessionId]?.zellijPaneId = zellijPane
    }
    if let zellijSession = event.rawJSON["_zellij_session_name"] as? String, !zellijSession.isEmpty {
        sessions[sessionId]?.zellijSessionName = zellijSession
    }
    // WezTerm / Kaku pane id (normalized by HookServer)
    if let weztermPane = event.rawJSON["_wezterm_pane"] as? String, !weztermPane.isEmpty {
        sessions[sessionId]?.weztermPaneId = weztermPane
    }
    // Superset workspace / pane (injected by bridge from SUPERSET_* env vars). Presence routes
    // activation to com.superset.desktop instead of the spoofed kitty TERM_PROGRAM. (#213)
    if let supersetWs = event.rawJSON["_superset_workspace_id"] as? String, !supersetWs.isEmpty {
        sessions[sessionId]?.supersetWorkspaceId = supersetWs
    }
    if let supersetPane = event.rawJSON["_superset_pane_id"] as? String, !supersetPane.isEmpty {
        sessions[sessionId]?.supersetPaneId = supersetPane
    }
    if sessions[sessionId]?.isRemote == true,
       let providerSessionId = event.rawJSON["session_id"] as? String,
       !providerSessionId.isEmpty {
        sessions[sessionId]?.providerSessionId = providerSessionId
    }
    if let sessionTitle = event.rawJSON["session_title"] as? String,
       !sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        sessions[sessionId]?.sessionTitle = sessionTitle
    }
}

private func firstStringFromDict(_ dict: [String: Any], keys: [String]) -> String? {
    for key in keys {
        if let value = dict[key] as? String {
            // Trim only to detect empty / whitespace-only payloads; return the
            // original value so callers preserve any leading/trailing
            // whitespace inside code-snippet prompts and multi-line content.
            if !value.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty {
                return value
            }
        }
    }
    return nil
}

private func firstStringFromEvent(_ event: HookEvent, keys: [String], includeNested: Bool) -> String? {
    if let value = firstStringFromDict(event.rawJSON, keys: keys) {
        return value
    }
    if includeNested {
        for containerKey in ["payload", "data"] {
            if let nested = event.rawJSON[containerKey] as? [String: Any],
               let value = firstStringFromDict(nested, keys: keys) {
                return value
            }
        }
    }
    return nil
}

private func isVisibleUserPrompt(_ prompt: String, event: HookEvent) -> Bool {
    var hasProvenance = false
    for dict in provenanceDictionaries(event) {
        switch JSONLTailer.userPromptProvenance(from: dict) {
        case .nonHuman:
            return false
        case .human:
            hasProvenance = true
        case .unspecified:
            break
        }
    }
    return hasProvenance || !JSONLTailer.isInternalUserText(prompt)
}

private func provenanceDictionaries(_ event: HookEvent) -> [[String: Any]] {
    var dictionaries = [event.rawJSON]
    for key in ["payload", "data"] {
        if let nested = event.rawJSON[key] as? [String: Any] {
            dictionaries.append(nested)
        }
    }
    return dictionaries
}

public func isPermissionPromptNotification(event: HookEvent) -> Bool {
    guard let notificationType = firstStringFromEvent(
        event,
        keys: ["notification_type", "notificationType"],
        includeNested: true
    ) else {
        return false
    }
    let normalized = notificationType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return normalized == "permission_prompt"
        || normalized == "toolpermission"
        || normalized == "tool_permission"
}

public func isElicitationNotification(event: HookEvent) -> Bool {
    guard let notificationType = firstStringFromEvent(
        event,
        keys: ["notification_type", "notificationType"],
        includeNested: true
    ) else {
        return false
    }
    let normalized = notificationType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return normalized == "elicitation_dialog" || normalized == "elicitation"
}

public func isIdlePromptNotification(event: HookEvent, message: String? = nil) -> Bool {
    // Cursor's `afterAgentThought` carries internal model reasoning text, never
    // a host idle prompt — prevent reasoning prose from falsely idling a turn.
    if event.eventName == "afterAgentThought" {
        return false
    }
    if let notificationType = firstStringFromEvent(
        event,
        keys: ["notification_type", "notificationType"],
        includeNested: true
    ) {
        let normalizedType = notificationType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalizedType == "idle_prompt"
    }
    let resolvedMessage = message ?? firstStringFromEvent(
        event,
        keys: ["message", "text", "summary", "status", "detail"],
        includeNested: true
    )
    guard let resolvedMessage else { return false }
    let normalized = resolvedMessage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return normalized == "waiting for your input"
        || normalized.hasSuffix(" is waiting for your input")
}

private func recordStoppedSubagent(
    in sessions: inout [String: SessionSnapshot],
    sessionId: String,
    agentId: String,
    now: Date
) {
    sessions[sessionId]?.stoppedSubagentIds[agentId] = now
    if let existing = sessions[sessionId]?.stoppedSubagentIds, existing.count > 64 {
        let cutoff = now.addingTimeInterval(-3600)
        sessions[sessionId]?.stoppedSubagentIds = existing.filter { $0.value > cutoff }
    }
}

private func archiveCompletedSubagent(
    in sessions: inout [String: SessionSnapshot],
    sessionId: String,
    subagent: SubagentState,
    now: Date
) {
    var archived = subagent
    archived.status = .idle
    archived.currentTool = nil
    archived.endedAt = archived.endedAt ?? now
    if archived.lastActivity < now {
        archived.lastActivity = now
    }
    sessions[sessionId]?.completedSubagents[archived.agentId] = archived
    if let existing = sessions[sessionId]?.completedSubagents, existing.count > 100 {
        let kept = existing.values
            .sorted { ($0.endedAt ?? $0.lastActivity) > ($1.endedAt ?? $1.lastActivity) }
            .prefix(100)
        sessions[sessionId]?.completedSubagents = Dictionary(
            uniqueKeysWithValues: kept.map { ($0.agentId, $0) }
        )
    }
}

/// Prune subagents that have finished on disk or exceeded their inactivity timeout.
/// Returns `.enqueueCompletion` when pruning the final subagent resolves a deferred parent Stop.
public func reconcileStaleSubagents(
    in sessions: inout [String: SessionSnapshot],
    sessionId: String,
    diskStates: [String: SubagentDiskState],
    now: Date = Date()
) -> [SideEffect] {
    guard let session = sessions[sessionId], !session.subagents.isEmpty else {
        return []
    }

    var removedAny = false
    for (agentId, subagent) in session.subagents {
        let diskState = diskStates[agentId] ?? .unknown
        var latestActivity = subagent.lastActivity
        if case .active(let lastModified) = diskState,
           let lastModified,
           lastModified > latestActivity {
            sessions[sessionId]?.subagents[agentId]?.lastActivity = lastModified
            latestActivity = lastModified
        }

        let inactivity = max(0, now.timeIntervalSince(latestActivity))
        if AgentLifecyclePolicy.shouldPruneSubagent(
            diskState: diskState,
            completionDeferredForSubagents: session.completionDeferredForSubagents,
            subagentInactivity: inactivity
        ) {
            if let removed = sessions[sessionId]?.subagents.removeValue(forKey: agentId) {
                archiveCompletedSubagent(in: &sessions, sessionId: sessionId, subagent: removed, now: now)
            }
            if diskState == .finished {
                recordStoppedSubagent(in: &sessions, sessionId: sessionId, agentId: agentId, now: now)
            }
            removedAny = true
        }
    }

    guard removedAny, sessions[sessionId]?.subagents.isEmpty == true else {
        return []
    }

    if sessions[sessionId]?.completionDeferredForSubagents == true {
        sessions[sessionId]?.completionDeferredForSubagents = false
        sessions[sessionId]?.status = .idle
        sessions[sessionId]?.currentTool = nil
        sessions[sessionId]?.toolDescription = nil
        sessions[sessionId]?.turnStartedAt = nil
        sessions[sessionId]?.turnEndedAt = now
        return [.enqueueCompletion(sessionId: sessionId)]
    }

    if sessions[sessionId]?.turnEndedAt != nil || sessions[sessionId]?.turnStartedAt == nil {
        sessions[sessionId]?.status = .idle
        sessions[sessionId]?.currentTool = nil
        sessions[sessionId]?.toolDescription = nil
        sessions[sessionId]?.turnStartedAt = nil
    } else if sessions[sessionId]?.status == .running
        && (sessions[sessionId]?.currentTool == "Agent" || sessions[sessionId]?.currentTool == nil) {
        sessions[sessionId]?.status = .processing
        sessions[sessionId]?.currentTool = nil
        sessions[sessionId]?.toolDescription = nil
    }
    return []
}

private func subagentType(from event: HookEvent) -> String {
    firstStringFromEvent(
        event,
        keys: ["agent_type", "agentType", "subagent_type", "subagentType"],
        includeNested: false
    ) ?? "Agent"
}

private func subagentParentId(from event: HookEvent) -> String? {
    firstStringFromEvent(
        event,
        keys: ["parent_agent_id", "parentAgentId", "parent_subagent_id", "parentSubagentId"],
        includeNested: false
    )
}

private func subagentDescription(from event: HookEvent) -> String? {
    if let desc = firstStringFromEvent(
        event,
        keys: ["description", "task_description", "taskDescription", "agent_description", "name"],
        includeNested: false
    ) {
        return desc.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let prompt = firstStringFromEvent(event, keys: ["prompt", "task"], includeNested: false) {
        let firstLine = prompt
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
        if let firstLine {
            return firstLine.count > 120 ? String(firstLine.prefix(119)) + "…" : firstLine
        }
    }
    return nil
}

private func subagentTranscriptPath(from event: HookEvent) -> String? {
    firstStringFromEvent(
        event,
        keys: ["agent_transcript_path", "agentTranscriptPath", "subagent_transcript_path"],
        includeNested: false
    )
}

private func ensureSubagent(
    sessions: inout [String: SessionSnapshot],
    sessionId: String,
    agentId: String,
    event: HookEvent,
    now: Date
) {
    if sessions[sessionId]?.subagents[agentId] == nil {
        sessions[sessionId]?.subagents[agentId] = SubagentState(
            agentId: agentId,
            agentType: subagentType(from: event),
            startTime: now,
            lastActivity: now,
            parentAgentId: subagentParentId(from: event),
            taskDescription: subagentDescription(from: event),
            transcriptPath: subagentTranscriptPath(from: event)
        )
    } else {
        if sessions[sessionId]?.subagents[agentId]?.parentAgentId == nil,
           let parentId = subagentParentId(from: event) {
            sessions[sessionId]?.subagents[agentId]?.parentAgentId = parentId
        }
        if sessions[sessionId]?.subagents[agentId]?.taskDescription == nil,
           let desc = subagentDescription(from: event) {
            sessions[sessionId]?.subagents[agentId]?.taskDescription = desc
        }
        if sessions[sessionId]?.subagents[agentId]?.transcriptPath == nil,
           let path = subagentTranscriptPath(from: event) {
            sessions[sessionId]?.subagents[agentId]?.transcriptPath = path
        }
    }
}

/// Handle subagent events. Returns true if the event was consumed.
private func handleSubagentEvent(
    sessions: inout [String: SessionSnapshot],
    sessionId: String,
    agentId: String,
    eventName: String,
    event: HookEvent,
    maxHistory: Int,
    now: Date,
    effects: inout [SideEffect]
) -> Bool {
    // Guard against out-of-order hooks arriving after SubagentStop.
    let stopRaceWindow: TimeInterval = 5
    if let stoppedAt = sessions[sessionId]?.stoppedSubagentIds[agentId] {
        switch eventName {
        case "SubagentStart", "SessionStart", "UserPromptSubmit":
            sessions[sessionId]?.stoppedSubagentIds.removeValue(forKey: agentId)
        case "SubagentStop", "Stop", "SessionEnd":
            recordStoppedSubagent(in: &sessions, sessionId: sessionId, agentId: agentId, now: now)
            return true
        case "PreToolUse":
            if now.timeIntervalSince(stoppedAt) <= stopRaceWindow {
                return true
            }
            sessions[sessionId]?.stoppedSubagentIds.removeValue(forKey: agentId)
        default:
            return true
        }
    }

    let activeEvents: Set<String> = [
        "SubagentStart", "SessionStart", "UserPromptSubmit", "PreToolUse",
    ]
    if activeEvents.contains(eventName), sessions[sessionId]?.turnEndedAt != nil {
        sessions[sessionId]?.turnEndedAt = nil
        sessions[sessionId]?.completionDeferredForSubagents = true
        effects.append(.cancelCompletion(sessionId: sessionId))
    }

    switch eventName {
    case "SubagentStart", "SessionStart":
        let agentType = subagentType(from: event)
        sessions[sessionId]?.completedSubagents.removeValue(forKey: agentId)
        sessions[sessionId]?.subagents[agentId] = SubagentState(
            agentId: agentId,
            agentType: agentType,
            startTime: now,
            lastActivity: now,
            parentAgentId: subagentParentId(from: event),
            taskDescription: subagentDescription(from: event),
            transcriptPath: subagentTranscriptPath(from: event)
        )
        // Subagent spawned — parent session is actively processing
        if sessions[sessionId]?.status == .idle || sessions[sessionId]?.status == .errored || sessions[sessionId]?.status == .processing {
            sessions[sessionId]?.status = .running
            sessions[sessionId]?.currentTool = "Agent"
            sessions[sessionId]?.toolDescription = agentType
        }
        sessions[sessionId]?.lastActivity = now
        effects.append(.setActiveSession(sessionId: sessionId))
        return true

    case "UserPromptSubmit":
        ensureSubagent(sessions: &sessions, sessionId: sessionId, agentId: agentId, event: event, now: now)
        sessions[sessionId]?.subagents[agentId]?.status = .processing
        sessions[sessionId]?.subagents[agentId]?.lastActivity = now
        if sessions[sessionId]?.status != .waitingApproval && sessions[sessionId]?.status != .waitingQuestion {
            let agentType = sessions[sessionId]?.subagents[agentId]?.agentType
            sessions[sessionId]?.status = .running
            sessions[sessionId]?.currentTool = "Agent"
            sessions[sessionId]?.toolDescription = agentType
        }
        sessions[sessionId]?.lastActivity = now
        effects.append(.setActiveSession(sessionId: sessionId))
        return true

    case "SubagentStop", "Stop", "SessionEnd":
        if var removed = sessions[sessionId]?.subagents.removeValue(forKey: agentId) {
            if removed.transcriptPath == nil, let path = subagentTranscriptPath(from: event) {
                removed.transcriptPath = path
            }
            if removed.taskDescription == nil, let desc = subagentDescription(from: event) {
                removed.taskDescription = desc
            }
            archiveCompletedSubagent(in: &sessions, sessionId: sessionId, subagent: removed, now: now)
        }
        recordStoppedSubagent(in: &sessions, sessionId: sessionId, agentId: agentId, now: now)
        if sessions[sessionId]?.subagents.isEmpty == true {
            if sessions[sessionId]?.completionDeferredForSubagents == true {
                sessions[sessionId]?.completionDeferredForSubagents = false
                sessions[sessionId]?.status = .idle
                sessions[sessionId]?.currentTool = nil
                sessions[sessionId]?.toolDescription = nil
                sessions[sessionId]?.turnStartedAt = nil
                sessions[sessionId]?.turnEndedAt = now
                effects.append(.enqueueCompletion(sessionId: sessionId))
            } else if sessions[sessionId]?.turnEndedAt != nil || sessions[sessionId]?.turnStartedAt == nil {
                // Either the child started after the parent's completion hook was
                // already handled, or the parent never had an active turn of its
                // own (e.g. an idle session that was elevated to `.running` only
                // while this subagent worked). Return the parent to `.idle` so it
                // cannot stay stuck in `.processing` waiting for a parent Stop
                // that will never arrive.
                sessions[sessionId]?.status = .idle
                sessions[sessionId]?.currentTool = nil
                sessions[sessionId]?.toolDescription = nil
                sessions[sessionId]?.turnStartedAt = nil
            } else if sessions[sessionId]?.status == .running
                && (sessions[sessionId]?.currentTool == "Agent" || sessions[sessionId]?.currentTool == nil) {
                sessions[sessionId]?.status = .processing
                sessions[sessionId]?.currentTool = nil
                sessions[sessionId]?.toolDescription = nil
            }
        }
        sessions[sessionId]?.lastActivity = now
        return true

    case "PreToolUse":
        ensureSubagent(sessions: &sessions, sessionId: sessionId, agentId: agentId, event: event, now: now)
        sessions[sessionId]?.subagents[agentId]?.status = .running
        sessions[sessionId]?.subagents[agentId]?.currentTool = event.toolName
        sessions[sessionId]?.subagents[agentId]?.currentToolUseId = event.toolUseId
        sessions[sessionId]?.subagents[agentId]?.toolDescription = event.toolDescription
        sessions[sessionId]?.subagents[agentId]?.lastActivity = now
        // Keep parent session showing as active while subagents work
        if sessions[sessionId]?.status != .waitingApproval && sessions[sessionId]?.status != .waitingQuestion {
            if sessions[sessionId]?.status == .idle || sessions[sessionId]?.status == .errored || sessions[sessionId]?.status == .processing {
                let fallbackTool = sessions[sessionId]?.currentTool ?? "Agent"
                let fallbackDesc = sessions[sessionId]?.toolDescription
                    ?? sessions[sessionId]?.subagents[agentId]?.agentType
                sessions[sessionId]?.currentTool = fallbackTool
                sessions[sessionId]?.toolDescription = fallbackDesc
            }
            sessions[sessionId]?.status = .running
        }
        sessions[sessionId]?.lastActivity = now
        return true

    case "PostToolUse", "PostToolUseFailure":
        let success = eventName == "PostToolUse"
        ensureSubagent(sessions: &sessions, sessionId: sessionId, agentId: agentId, event: event, now: now)
        let agentType = sessions[sessionId]?.subagents[agentId]?.agentType
        if sessions[sessionId]?.subagents[agentId]?.finishesAnotherToolUse(event) == true {
            if let tool = event.toolName {
                sessions[sessionId]?.recordTool(
                    tool,
                    description: event.toolDescription,
                    success: success,
                    agentType: agentType,
                    maxHistory: maxHistory
                )
            }
            sessions[sessionId]?.subagents[agentId]?.lastActivity = now
            sessions[sessionId]?.lastActivity = now
            return true
        }
        if let tool = sessions[sessionId]?.subagents[agentId]?.currentTool {
            let desc = sessions[sessionId]?.subagents[agentId]?.toolDescription
            sessions[sessionId]?.recordTool(tool, description: desc, success: success, agentType: agentType, maxHistory: maxHistory)
        }
        sessions[sessionId]?.subagents[agentId]?.status = .processing
        sessions[sessionId]?.subagents[agentId]?.currentTool = nil
        sessions[sessionId]?.subagents[agentId]?.toolDescription = nil
        sessions[sessionId]?.subagents[agentId]?.lastActivity = now
        sessions[sessionId]?.lastActivity = now
        return true

    case "AfterAgentResponse", "Notification":
        // Cursor Task children emit afterAgentResponse with no Stop until the
        // whole child finishes. Keep the parent card active without merging
        // the child's report text into the parent's preview.
        ensureSubagent(sessions: &sessions, sessionId: sessionId, agentId: agentId, event: event, now: now)
        sessions[sessionId]?.subagents[agentId]?.lastActivity = now
        sessions[sessionId]?.lastActivity = now
        return true

    default:
        return false  // Fall through to normal session handling
    }
}
