import Foundation

public enum CLIProcessResolver {
    public struct CurrentAgentResolution: Equatable, Sendable {
        public let source: String
        public let hookSessionMatchesForeground: Bool

        public init(source: String, hookSessionMatchesForeground: Bool) {
            self.source = source
            self.hookSessionMatchesForeground = hookSessionMatchesForeground
        }
    }

    public static func sourceMatchesExecutablePath(_ path: String, source: String?) -> Bool {
        guard let normalizedSource = SessionSnapshot.normalizedSupportedSource(source) else { return false }
        return sourceMatchesLowercasedExecutablePath(path.lowercased(), canonicalSource: normalizedSource)
    }

    private static func sourceMatchesLowercasedExecutablePath(
        _ lowercasedPath: String,
        canonicalSource normalizedSource: String
    ) -> Bool {
        switch normalizedSource {
        case "traecli":
            // traecli often symlinks to traex; proc_pidpath returns the real binary.
            return lowercasedPath.hasSuffix("/traecli")
                || lowercasedPath.hasSuffix("/traex")
                || lowercasedPath.contains("/traecli ")
                || lowercasedPath.contains("/traex ")
                || lowercasedPath.contains("/.trae/tmp/arg0/traecli")
        case "codex":
            return lowercasedPath.hasSuffix("/codex")
                || lowercasedPath.contains("/codex ")
                || lowercasedPath.contains("/@openai/codex/")
                || lowercasedPath.contains("openai-codex")
        case "claude":
            return lowercasedPath.hasSuffix("/claude")
                || lowercasedPath.contains("/claude ")
                || lowercasedPath.contains("/.local/share/claude/versions/")
                || lowercasedPath.contains("@anthropic-ai/claude-code")
        case "qwen":
            return lowercasedPath.hasSuffix("/qwen")
                || lowercasedPath.hasSuffix("/qwen-code")
                || lowercasedPath.contains("/qwen ")
                || lowercasedPath.contains("/qwen-code ")
        case "gemini":
            return lowercasedPath.hasSuffix("/gemini") || lowercasedPath.contains("/gemini ")
                || lowercasedPath.contains("/@google/gemini-cli/")
        case "cursor-cli":
            // Cursor's CLI agent installs to ~/.local/share/cursor-agent/versions/<v>/cursor-agent
            // and is also referenced by /cursor-agent/index.js when invoked via Node.
            return lowercasedPath.contains("/cursor-agent")
        case "qoder-cli":
            // npm @qoder-ai/qodercli installs as `qodercli` in PATH (Homebrew/npm-global)
            return lowercasedPath.hasSuffix("/qodercli")
                || lowercasedPath.contains("/qodercli ")
                || lowercasedPath.contains("/@qoder-ai/qodercli")
        case "google-antigravity":
            return lowercasedPath.hasSuffix("/agy")
                || lowercasedPath.contains("/agy ")
                || lowercasedPath.contains("/google-antigravity")
                || lowercasedPath.contains("/antigravity-cli")
        case "copilot":
            return lowercasedPath.hasSuffix("/copilot")
                || lowercasedPath.hasSuffix("/github-copilot-cli")
                || lowercasedPath.contains("/copilot ")
                || lowercasedPath.contains("/github-copilot-cli ")
                || lowercasedPath.contains("/@github/copilot")
        case "droid":
            return lowercasedPath.hasSuffix("/droid")
                || lowercasedPath.hasSuffix("/factory")
                || lowercasedPath.contains("/droid ")
                || lowercasedPath.contains("/@factory/")
        case "kiro":
            return lowercasedPath.hasSuffix("/kiro")
                || lowercasedPath.hasSuffix("/kiro-cli")
                || lowercasedPath.contains("/kiro ")
                || lowercasedPath.contains("/kiro-cli ")
        case "kimi":
            return lowercasedPath.hasSuffix("/kimi")
                || lowercasedPath.hasSuffix("/kimi-cli")
                || lowercasedPath.contains("/kimi ")
                || lowercasedPath.contains("/kimi-cli ")
        case "pi":
            return lowercasedPath.hasSuffix("/pi")
                || lowercasedPath.hasSuffix("/omp")
                || lowercasedPath.contains("/pi ")
                || lowercasedPath.contains("/omp ")
                || lowercasedPath.contains("/pi/")
                || lowercasedPath.contains("/omp/")
        case "amp":
            return lowercasedPath.hasSuffix("/amp")
                || lowercasedPath.contains("/amp ")
                || lowercasedPath.contains("/@sourcegraph/amp")
                || lowercasedPath.contains("/@ampcode/")
        case "auggie":
            return lowercasedPath.hasSuffix("/auggie")
                || lowercasedPath.contains("/auggie ")
                || lowercasedPath.contains("/@augmentcode/")
        case "goose":
            return lowercasedPath.hasSuffix("/goose")
                || lowercasedPath.contains("/goose ")
        case "crush":
            return lowercasedPath.hasSuffix("/crush")
                || lowercasedPath.contains("/crush ")
        case "aider":
            return lowercasedPath.hasSuffix("/aider")
                || lowercasedPath.contains("/aider ")
                || lowercasedPath.contains("aider-chat")
                || lowercasedPath.contains("-m aider")
        default:
            // Match a whole path component or basename, never a bare prefix:
            // short sources such as `pi` must not claim unrelated paths like
            // `.../pipeline-cache/...` or `.../api/...`.
            return lowercasedPath.hasSuffix("/\(normalizedSource)")
                || lowercasedPath.contains("/\(normalizedSource) ")
                || lowercasedPath.contains("/\(normalizedSource)/")
        }
    }

    /// True when a running process is an interactive Codex CLI (or Codex app)
    /// process rather than a shared `codex app-server` / `mcp-server` /
    /// `exec-server` daemon.
    public static func isCodexCLIProcess(
        executablePath: String,
        arguments: [String]? = nil
    ) -> Bool {
        let pathLower = executablePath.lowercased()
        let args = arguments ?? []
        if pathLower.contains("/app-server-daemon/")
            || runsCodexServer(args)
            || isCodexAppServerDaemon(arguments: args) {
            return false
        }
        if pathLower.hasSuffix("/codex") {
            return true
        }
        if pathLower.hasSuffix("/node") {
            return args.contains(where: {
                let lower = $0.lowercased()
                return lower.contains("@openai/codex") || lower.contains("openai-codex")
            })
        }
        return false
    }

    /// Server subcommands that `codex` can run, none of which is a single
    /// terminal session's TUI process.
    public static let codexServerSubcommands: Set<String> = [
        "app-server", "mcp-server", "exec-server",
    ]

    /// Whether a `codex` invocation runs one of `codexServerSubcommands` before
    /// `--`, skipping `-C`/`--cd` directory values so a folder named after a
    /// subcommand is not misread.
    public static func runsCodexServer(_ arguments: [String]) -> Bool {
        var index = 1
        while index < arguments.count, arguments[index] != "--" {
            let argument = arguments[index]
            if codexServerSubcommands.contains(argument) { return true }
            index += (argument == "-C" || argument == "--cd") ? 2 : 1
        }
        return false
    }

    /// Codex CLI 0.157+'s shared background app-server daemon
    /// (`codex app-server --listen unix:// ... [--managed-daemon]`).
    /// Serves every connected terminal TUI and outlives the TUI that spawned it,
    /// so it must never be bound as a session's own process or SIGTERMed as an
    /// orphan. An app-server over stdio (single client) returns `false`.
    public static func isCodexAppServerDaemon(arguments: [String]) -> Bool {
        var hasAppServer = false
        var index = 1
        while index < arguments.count, arguments[index] != "--" {
            let argument = arguments[index]
            if argument == "app-server" {
                hasAppServer = true
                break
            }
            index += (argument == "-C" || argument == "--cd") ? 2 : 1
        }
        guard hasAppServer else { return false }

        for (argIndex, argument) in arguments.enumerated() {
            if argument == "--managed-daemon" || argument == "--remote-control" {
                return true
            }
            let listen: String?
            if argument == "--listen" {
                listen = arguments.indices.contains(argIndex + 1) ? arguments[argIndex + 1] : nil
            } else if argument.hasPrefix("--listen=") {
                listen = String(argument.dropFirst("--listen=".count))
            } else {
                listen = nil
            }
            if let listen, !listen.lowercased().hasPrefix("stdio") {
                return true
            }
        }
        return false
    }

    /// TRAE CLI 2.0's shared `traex app-server` daemon. Runs conversations from
    /// multiple terminals and outlives the TUI that started it, so it must never
    /// be tracked as a single session's process or terminated by orphan cleanup.
    public static func isTraeCliAppServer(arguments: [String]) -> Bool {
        arguments.dropFirst().contains("app-server")
    }

    /// When the caller passed `--source cursor` or `--source qoder` but the
    /// process ancestry actually came from the CLI agent rather than the
    /// desktop IDE (both write to the same hooks file — see issue #134),
    /// promote the source to its `-cli` variant so AdeckHUD renders it
    /// as "Cursor CLI" / "Qoder CLI" and routes terminal jumps correctly.
    public static func cliVariantOverride(
        declaredSource: String?,
        ancestry: [(pid: Int32, executablePath: String?)]
    ) -> String? {
        guard let normalized = SessionSnapshot.normalizedSupportedSource(declaredSource) else {
            return nil
        }
        switch normalized {
        case "cursor":
            if ancestry.contains(where: { sourceMatchesExecutablePath($0.executablePath ?? "", source: "cursor-cli") }) {
                return "cursor-cli"
            }
        case "qoder":
            if ancestry.contains(where: { sourceMatchesExecutablePath($0.executablePath ?? "", source: "qoder-cli") }) {
                return "qoder-cli"
            }
        default:
            break
        }
        return nil
    }

    public static func resolvedTrackedPID(
        immediateParentPID: Int32,
        source: String?,
        ancestry: [(pid: Int32, executablePath: String?)]
    ) -> Int32 {
        guard immediateParentPID > 0 else { return immediateParentPID }

        if let directMatch = ancestry.first(where: {
            sourceMatchesExecutablePath($0.executablePath ?? "", source: source)
        }) {
            return directMatch.pid
        }

        return immediateParentPID
    }

    /// Stable per-session PID for fallback session_id generation. Walks the
    /// ancestry from root downward and picks the *highest* binary matching
    /// the source, so sub-agent processes spawned by the same parent CLI
    /// (e.g. Cursor IDE running multiple parallel agent subprocesses, #148)
    /// collapse onto a single session card instead of fanning out into one
    /// card per sub-agent ppid.
    ///
    /// Falls back to `immediateParentPID` when no source-matching binary is
    /// in the ancestry — preserves prior behavior for everything else.
    public static func resolvedSessionPID(
        immediateParentPID: Int32,
        source: String?,
        ancestry: [(pid: Int32, executablePath: String?)]
    ) -> Int32 {
        guard immediateParentPID > 0 else { return immediateParentPID }

        if let rootMatch = ancestry.last(where: {
            sourceMatchesExecutablePath($0.executablePath ?? "", source: source)
        }) {
            return rootMatch.pid
        }

        return immediateParentPID
    }

    private static let inferSourceOrder: [String] = {
        let all = SessionSnapshot.supportedSources.subtracting(SessionSnapshot.ideHostSources)
        return all.filter { $0.hasSuffix("-cli") }.sorted()
            + all.filter { !$0.hasSuffix("-cli") }.sorted()
    }()

    private static let interactiveShellNames: Set<String> = [
        "sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "nu",
    ]

    /// Walk the process ancestry and return the first known CLI source whose binary
    /// appears along the chain. Used when a hook event reaches the bridge without a
    /// `--source` tag (e.g. omo plugin firing Claude hooks from inside OpenCode), so
    /// we can recover the real source instead of letting the event default to Claude.
    public static func inferSource(ancestry: [(pid: Int32, executablePath: String?)]) -> String? {
        // Try `-cli` variants first so `cursor-agent` doesn't get mis-attributed
        // to the desktop `cursor` source (see issue #134).
        //
        // Exclude desktop-IDE *host* sources entirely: their GUI host/helper
        // processes appear in the ancestry of any CLI run from the IDE's
        // integrated terminal and would be greedily matched by the loose
        // `/<source>` substring rule, mis-attributing e.g. Claude Code run in
        // Cursor's terminal to "cursor". Desktop IDEs always report themselves
        // via `--source`, so they never need ancestry inference. (#220)
        for entry in ancestry {
            guard let path = entry.executablePath, !path.isEmpty else { continue }
            let lowercasedPath = path.lowercased()
            for source in inferSourceOrder {
                if sourceMatchesLowercasedExecutablePath(lowercasedPath, canonicalSource: source) {
                    return source
                }
            }
        }
        return nil
    }

    /// Resolve the agent that currently owns a terminal pane's foreground
    /// process group. The PTY is authoritative: a hook session can outlive its
    /// CLI briefly, so its source is only used when its tracked PID belongs to
    /// the foreground process group.
    public static func currentAgentResolution(
        activeHookSource: String?,
        activeHookPID: Int32?,
        activeHookPGID: Int32? = nil,
        foregroundPID: Int?,
        foregroundExecutablePath: String?,
        foregroundArguments: [String] = []
    ) -> CurrentAgentResolution? {
        guard let foregroundPID, foregroundPID > 0 else { return nil }

        // Fast-path bare interactive shells (no command arguments): they never
        // match an agent binary and must never inherit a stale hook session.
        if foregroundArguments.isEmpty,
           let path = foregroundExecutablePath,
           isInteractiveShell(path) {
            return nil
        }

        let hookSource = SessionSnapshot.normalizedSupportedSource(activeHookSource)
        let hookMatchesPID = activeHookPID.map(Int.init) == foregroundPID
            || activeHookPGID.map(Int.init) == foregroundPID
        let foregroundCommand = foregroundArguments.isEmpty
            ? (foregroundExecutablePath ?? "")
            : ([foregroundExecutablePath].compactMap { $0 } + foregroundArguments).joined(separator: " ")
        let foregroundSource = foregroundCommand.isEmpty ? nil : inferSource(
            ancestry: [(pid: Int32(clamping: foregroundPID), executablePath: foregroundCommand)])

        if let foregroundSource {
            return CurrentAgentResolution(
                source: foregroundSource,
                hookSessionMatchesForeground: hookMatchesPID && hookSource == foregroundSource
            )
        }

        // Never let a stale hook turn the interactive shell itself into an
        // agent. Generic runtimes such as node/python are still accepted below
        // when the exact hook PID owns the PTY foreground process group.
        if let path = foregroundExecutablePath, isInteractiveShell(path) {
            return nil
        }

        guard hookMatchesPID, let hookSource else { return nil }
        return CurrentAgentResolution(
            source: hookSource,
            hookSessionMatchesForeground: true
        )
    }

    /// Convenience wrapper for call sites that only need the source label.
    public static func currentAgentSource(
        activeHookSource: String?,
        activeHookPID: Int32? = nil,
        foregroundPID: Int? = nil,
        foregroundExecutablePath: String?,
        foregroundArguments: [String] = []
    ) -> String? {
        currentAgentResolution(
            activeHookSource: activeHookSource,
            activeHookPID: activeHookPID,
            foregroundPID: foregroundPID,
            foregroundExecutablePath: foregroundExecutablePath,
            foregroundArguments: foregroundArguments
        )?.source
    }

    public static func isInteractiveShell(_ executablePath: String) -> Bool {
        let name = (executablePath as NSString).lastPathComponent.lowercased()
        return interactiveShellNames.contains(name)
    }
}

/// Live prompt, rename, and execution-status context for the foreground agent
/// session attached to a terminal pane, used to format window titlebars and tabs.
public struct AgentTerminalTitleContext: Equatable, Sendable {
    public let userPrompt: String?
    public let renamedTitle: String?
    public let renameSupersedesPrompt: Bool
    public let isRemote: Bool
    public let sessionTitle: String?
    public let status: AgentStatus
    public let source: String?

    public init(
        userPrompt: String?,
        renamedTitle: String? = nil,
        renameSupersedesPrompt: Bool = false,
        isRemote: Bool = false,
        sessionTitle: String? = nil,
        status: AgentStatus = .idle,
        source: String? = nil
    ) {
        self.userPrompt = userPrompt
        self.renamedTitle = renamedTitle
        self.renameSupersedesPrompt = renameSupersedesPrompt
        self.isRemote = isRemote
        self.sessionTitle = sessionTitle
        self.status = status
        self.source = source
    }
}

/// Selects the agent session that represents the CLI currently attached to a
/// terminal pane. An idle status means only that the latest turn completed;
/// AppState removes the session when the CLI process or surface actually exits.
public enum TerminalAgentSessionResolver {
    public static func currentSession(
        forSurfaceId surfaceId: String,
        sessions: [SessionSnapshot],
        foregroundPID: Int? = nil,
        foregroundExecutablePath: String? = nil,
        requireForegroundMatch: Bool = false,
        processGroupIDForPID: ((Int32) -> Int32?)? = nil
    ) -> SessionSnapshot? {
        sessions
            .filter { session in
                guard session.adeckSurfaceId == surfaceId,
                      SessionSnapshot.normalizedSupportedSource(session.source) != nil else {
                    return false
                }
                guard requireForegroundMatch else { return true }
                if session.isRemote {
                    guard let foregroundPID, foregroundPID > 0 else { return false }
                    if let path = foregroundExecutablePath,
                       CLIProcessResolver.isInteractiveShell(path) {
                        return false
                    }
                    return true
                }
                let hookPGID = session.cliPid.flatMap { processGroupIDForPID?($0) }
                return CLIProcessResolver.currentAgentResolution(
                    activeHookSource: session.source,
                    activeHookPID: session.cliPid,
                    activeHookPGID: hookPGID,
                    foregroundPID: foregroundPID,
                    foregroundExecutablePath: foregroundExecutablePath
                )?.hookSessionMatchesForeground == true
            }
            .max { lhs, rhs in
                let lhsPriority = priority(lhs.status)
                let rhsPriority = priority(rhs.status)
                if lhsPriority != rhsPriority {
                    return lhsPriority < rhsPriority
                }
                return lhs.lastActivity < rhs.lastActivity
            }
    }

    /// Returns the normalized single-line user prompt for the live agent session
    /// currently occupying the foreground of the given terminal surface.
    public static func currentUserPrompt(
        forSurfaceId surfaceId: String,
        sessions: [SessionSnapshot],
        foregroundPID: Int?,
        foregroundExecutablePath: String?,
        processGroupIDForPID: ((Int32) -> Int32?)? = nil
    ) -> String? {
        currentTitleContext(
            forSurfaceId: surfaceId,
            sessions: sessions,
            foregroundPID: foregroundPID,
            foregroundExecutablePath: foregroundExecutablePath,
            processGroupIDForPID: processGroupIDForPID
        )?.userPrompt
    }

    /// Returns the live prompt and explicit rename context for the agent session
    /// currently occupying the foreground of the given terminal surface.
    public static func currentTitleContext(
        forSurfaceId surfaceId: String,
        sessions: [SessionSnapshot],
        foregroundPID: Int?,
        foregroundExecutablePath: String?,
        processGroupIDForPID: ((Int32) -> Int32?)? = nil
    ) -> AgentTerminalTitleContext? {
        guard let session = currentSession(
            forSurfaceId: surfaceId,
            sessions: sessions,
            foregroundPID: foregroundPID,
            foregroundExecutablePath: foregroundExecutablePath,
            requireForegroundMatch: true,
            processGroupIDForPID: processGroupIDForPID
        ) else { return nil }
        let userPrompt = SessionCardPreview(session: session).userPrompt
        let isExplicitRename = session.sessionTitleSource == .claudeCustomTitle
            || session.sessionTitleSource == .codexThreadName
            || session.sessionTitleSource == .antigravityTitle
        let trimmedTitle = session.sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyTitle = trimmedTitle?.isEmpty == false ? trimmedTitle : nil
        let renamedTitle = isExplicitRename ? nonEmptyTitle : nil
        let renameSupersedesPrompt = renamedTitle != nil && session.customTitleSupersedesPrompt
        return AgentTerminalTitleContext(
            userPrompt: userPrompt,
            renamedTitle: renamedTitle,
            renameSupersedesPrompt: renameSupersedesPrompt,
            isRemote: session.isRemote,
            sessionTitle: nonEmptyTitle,
            status: session.status,
            source: session.source
        )
    }

    private static func priority(_ status: AgentStatus) -> Int {
        switch status {
        case .waitingApproval, .waitingQuestion: return 4
        case .running: return 3
        case .processing: return 2
        case .errored: return 1
        case .idle: return 0
        }
    }
}

/// Resolves the compact title rendered beside a terminal's agent mascot. The
/// surface id is the ownership boundary: titles from another pane are never
/// considered, even when both panes share a working directory.
public enum TerminalAgentTitleResolver {
    public static func displayTitle(
        forSurfaceId surfaceId: String,
        sessions: [SessionSnapshot],
        fallback: String
    ) -> String {
        let session = TerminalAgentSessionResolver.currentSession(
            forSurfaceId: surfaceId,
            sessions: sessions
        )
        return displayTitle(for: session, fallback: fallback)
    }

    public static func displayTitle(
        for session: SessionSnapshot?,
        fallback: String
    ) -> String {
        guard let session,
              SessionSnapshot.normalizedSupportedSource(session.source) == "traecli" else {
            return fallback
        }
        if let summary = compact(session.sessionTitle) {
            return summary
        }
        if let prompt = compact(session.lastUserPrompt) {
            return prompt
        }
        return fallback
    }

    private static func compact(_ value: String?) -> String? {
        guard let value else { return nil }
        let firstLine = value
            .components(separatedBy: .newlines)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let firstLine, !firstLine.isEmpty else { return nil }
        return firstLine.count > 80 ? String(firstLine.prefix(80)) + "…" : firstLine
    }
}

public enum AgentStatus: Sendable {
    case idle
    case processing
    case running
    case waitingApproval
    case waitingQuestion
    case errored

    /// True while the agent is actively thinking, running a tool, or waiting
    /// for user approval/input. False when settled (`.idle` or `.errored`).
    public var isActive: Bool {
        switch self {
        case .processing, .running, .waitingApproval, .waitingQuestion:
            return true
        case .idle, .errored:
            return false
        }
    }
}

public struct AgentStatusDisplaySortKey: Comparable, Sendable {
    private let bucket: Int
    private let promptSubmittedAt: Date
    private let sessionId: String

    public init(
        sessionId: String,
        status: AgentStatus,
        promptSubmittedAt: Date,
        turnEndedAt: Date?,
        lastViewedTurnEndedAt: Date?
    ) {
        self.sessionId = sessionId
        self.promptSubmittedAt = promptSubmittedAt

        if status.isActive {
            bucket = 1
        } else if let turnEndedAt,
                  lastViewedTurnEndedAt.map({ $0 < turnEndedAt }) ?? true {
            bucket = 0
        } else if status == .errored {
            bucket = 0
        } else {
            bucket = 2
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.bucket != rhs.bucket { return lhs.bucket < rhs.bucket }
        if lhs.promptSubmittedAt != rhs.promptSubmittedAt {
            return lhs.promptSubmittedAt < rhs.promptSubmittedAt
        }
        return lhs.sessionId < rhs.sessionId
    }
}

public struct HookEvent {
    public let eventName: String
    public let sessionId: String?
    public let toolName: String?
    public let toolUseId: String?
    public let agentId: String?
    public let toolInput: [String: Any]?
    public let runContext: AgentRunContext?
    public let rawJSON: [String: Any]  // Full payload for event-specific fields

    public init?(from data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let eventName = HookEvent.firstString(in: json, keys: ["hook_event_name", "hookEventName", "event_name", "eventName", "agent_action_name", "event"]) else {
            return nil
        }
        self.eventName = eventName
        let rawSessionId = HookEvent.firstString(in: json, keys: ["session_id", "sessionId", "trajectory_id", "conversation_id", "conversationId"])
        if let rawSessionId,
           let remoteHostId = json["_remote_host_id"] as? String,
           !remoteHostId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.sessionId = "remote:\(remoteHostId):\(rawSessionId)"
        } else {
            self.sessionId = rawSessionId
        }
        self.toolName = HookEvent.firstString(in: json, keys: ["tool_name", "toolName", "tool", "name"])
            ?? HookEvent.firstString(inNestedDictionary: json, containerKeys: ["tool", "tool_info", "payload", "data"], keys: ["name", "tool_name", "toolName", "mcp_tool_name"])
            ?? HookEvent.firstString(inNestedDictionary: json, containerKeys: ["toolCall"], keys: ["name"])
        self.toolUseId = HookEvent.firstString(in: json, keys: ["tool_use_id", "toolUseId"])
            ?? HookEvent.firstString(inNestedDictionary: json, containerKeys: ["tool", "tool_use", "toolUse", "payload", "data"], keys: ["id", "tool_use_id", "toolUseId"])
        self.toolInput = HookEvent.firstDictionary(in: json, keys: ["tool_input", "toolInput", "tool_info", "input", "arguments", "args", "params"])
            ?? HookEvent.firstDictionary(inNestedDictionary: json, containerKeys: ["tool", "payload", "data"], keys: ["input", "tool_input", "toolInput", "arguments", "args", "params"])
            ?? HookEvent.firstDictionary(inNestedDictionary: json, containerKeys: ["toolCall"], keys: ["args"])
        self.agentId = HookEvent.firstString(in: json, keys: ["agent_id", "agentId", "subagent_id", "subagentId"])
        self.runContext = AgentRunContext.decode(from: json)
        self.rawJSON = json
    }

    public var toolDescription: String? {
        if let input = toolInput {
            switch toolName {
            case "Bash", "execute_command", "run_command":
                let desc = HookEvent.normalizedMultilineString(input["description"])
                let cmd = HookEvent.normalizedMultilineString(input["CommandLine"] ?? input["command"] ?? input["command_line"])
                if let desc, let cmd {
                    if desc == cmd || desc.contains(cmd) {
                        return desc
                    }
                    return "\(desc)\nCommand:\n\(cmd)"
                }
                if let desc { return desc }
                if let cmd { return cmd }
            case "Read", "read_file", "view_file":
                if let fp = (input["Path"] ?? input["AbsolutePath"] ?? input["file_path"]) as? String {
                    let name = (fp as NSString).lastPathComponent
                    if let start = input["StartLine"] as? Int, let end = input["EndLine"] as? Int {
                        return "\(name):\(start)-\(end)"
                    }
                    if let offset = input["offset"] as? Int {
                        return "\(name):\(offset)"
                    }
                    return name
                }
            case "Edit", "edit_file", "apply_diff", "replace_file_content", "multi_replace_file_content":
                if let fp = (input["Path"] ?? input["TargetFile"] ?? input["file_path"]) as? String {
                    return (fp as NSString).lastPathComponent
                }
            case "Write", "write_file", "write_to_file":
                if let fp = (input["Path"] ?? input["TargetFile"] ?? input["file_path"]) as? String {
                    return (fp as NSString).lastPathComponent
                }
            case "Grep", "search_files", "grep_search":
                if let pattern = (input["Query"] ?? input["pattern"]) as? String {
                    let path = ((input["SearchPath"] ?? input["path"]) as? String).map { " in \(($0 as NSString).lastPathComponent)" } ?? ""
                    return "\(pattern)\(path)"
                }
            case "Glob":
                if let pattern = input["pattern"] as? String { return pattern }
            case "WebSearch", "search_web":
                if let query = (input["query"] ?? input["Query"]) as? String { return query }
            case "WebFetch":
                if let url = input["url"] as? String {
                    // Show domain only
                    if let host = URL(string: url)?.host { return host }
                    return String(url.prefix(40))
                }
            case "Task", "Agent", "invoke_subagent":
                if let role = input["Role"] as? String, !role.isEmpty { return role }
                if let desc = input["description"] as? String, !desc.isEmpty { return desc }
                if let prompt = (input["Prompt"] ?? input["prompt"]) as? String { return String(prompt.prefix(40)) }
            case "TodoWrite":
                return "Updating tasks"
            case "ask_question", "AskUserQuestion", "AskQuestion", "request_user_input", "ask_user", "question":
                if let questions = input["questions"] as? [[String: Any]] {
                    let texts = questions.compactMap { item -> String? in
                        HookEvent.firstString(in: item, keys: ["question", "prompt"])
                    }
                    if let first = texts.first {
                        return texts.count > 1 ? "\(first) (+\(texts.count - 1))" : first
                    }
                }
                if let question = HookEvent.firstString(in: input, keys: ["question", "prompt"]) {
                    return question
                }
            default:
                // Generic: try common fields
                if let fp = (input["file_path"] ?? input["path"]) as? String { return (fp as NSString).lastPathComponent }
                if let pattern = input["pattern"] as? String { return pattern }
                if let command = (input["command_line"] ?? input["command"]) as? String { return String(command.prefix(60)) }
                if let prompt = input["prompt"] as? String { return String(prompt.prefix(40)) }
            }
        }
        // Fall back to top-level fields
        if let msg = HookEvent.firstString(in: rawJSON, keys: ["message", "text", "summary", "status", "detail", "content"]) {
            return msg
        }
        if let msg = HookEvent.firstString(inNestedDictionary: rawJSON, containerKeys: ["payload", "data"], keys: ["message", "text", "summary", "status", "detail", "content"]) {
            return msg
        }
        if let agentType = rawJSON["agent_type"] as? String { return agentType }
        if let prompt = rawJSON["prompt"] as? String { return String(prompt.prefix(40)) }
        return nil
    }

    /// Returns true when the given tool name represents an interactive
    /// user-question prompt (such as Antigravity `ask_question`, Claude Code
    /// `AskUserQuestion`, or Codex `request_user_input`).
    public static func isQuestionToolName(_ name: String?) -> Bool {
        guard let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return false
        }
        switch raw.lowercased() {
        case "ask_question", "askquestion", "askuserquestion", "request_user_input", "ask_user", "question":
            return true
        default:
            return false
        }
    }

    private static func normalizedMultilineString(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func firstString(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func firstDictionary(in dict: [String: Any], keys: [String]) -> [String: Any]? {
        for key in keys {
            if let value = dict[key] as? [String: Any] { return value }
        }
        return nil
    }

    private static func firstString(
        inNestedDictionary dict: [String: Any],
        containerKeys: [String],
        keys: [String]
    ) -> String? {
        for containerKey in containerKeys {
            if let nested = dict[containerKey] as? [String: Any],
               let value = firstString(in: nested, keys: keys) {
                return value
            }
        }
        return nil
    }

    private static func firstDictionary(
        inNestedDictionary dict: [String: Any],
        containerKeys: [String],
        keys: [String]
    ) -> [String: Any]? {
        for containerKey in containerKeys {
            if let nested = dict[containerKey] as? [String: Any],
               let value = firstDictionary(in: nested, keys: keys) {
                return value
            }
        }
        return nil
    }
}

public struct SubagentState: Sendable {
    public let agentId: String
    public let agentType: String
    public var status: AgentStatus = .running
    public var currentTool: String? {
        didSet { if currentTool != oldValue { currentToolUseId = nil } }
    }
    /// The `tool_use_id` that put up `currentTool`, cleared whenever
    /// `currentTool` changes.
    public var currentToolUseId: String?
    public var toolDescription: String?
    public var startTime: Date = Date()
    public var lastActivity: Date = Date()
    public var parentAgentId: String? = nil
    public var taskDescription: String? = nil
    public var endedAt: Date? = nil
    public var transcriptPath: String? = nil

    public init(
        agentId: String,
        agentType: String,
        startTime: Date = Date(),
        lastActivity: Date? = nil,
        parentAgentId: String? = nil,
        taskDescription: String? = nil,
        endedAt: Date? = nil,
        transcriptPath: String? = nil
    ) {
        self.agentId = agentId
        self.agentType = agentType
        self.startTime = startTime
        self.lastActivity = lastActivity ?? startTime
        self.parentAgentId = parentAgentId
        self.taskDescription = taskDescription
        self.endedAt = endedAt
        self.transcriptPath = transcriptPath
    }

    public func finishesAnotherToolUse(_ event: HookEvent) -> Bool {
        SessionSnapshot.isStep(event, ofAnotherToolUseThan: currentToolUseId, showing: currentTool)
    }
}

public struct ToolHistoryEntry: Identifiable, Sendable {
    public let id = UUID()
    public let tool: String
    public let description: String?
    public let timestamp: Date
    public let success: Bool
    public let agentType: String?  // nil = main thread

    public init(tool: String, description: String?, timestamp: Date, success: Bool, agentType: String?) {
        self.tool = tool
        self.description = description
        self.timestamp = timestamp
        self.success = success
        self.agentType = agentType
    }
}

public struct ChatMessage: Identifiable, Sendable {
    public let id = UUID()
    public let isUser: Bool
    public let text: String

    public init(isUser: Bool, text: String) {
        self.isUser = isUser
        self.text = text
    }

    public func matches(isUser: Bool, text: String) -> Bool {
        self.isUser == isUser && self.text == text
    }
}

public struct QuestionPayload {
    public let question: String
    public let options: [String]?
    public let descriptions: [String]?
    public let header: String?
    /// When true the answer is sensitive (e.g. a Codex `isSecret` plan-mode
    /// prompt).
    public let isSecret: Bool

    public init(
        question: String,
        options: [String]?,
        descriptions: [String]? = nil,
        header: String? = nil,
        isSecret: Bool = false
    ) {
        self.question = question
        self.options = options
        self.descriptions = descriptions
        self.header = header
        self.isSecret = isSecret
    }

    /// Try to extract question from a Notification hook event
    public static func from(event: HookEvent) -> QuestionPayload? {
        if let question = event.rawJSON["question"] as? String {
            let options = event.rawJSON["options"] as? [String]
            return QuestionPayload(question: question, options: options)
        }
        // Don't use "?" heuristic — normal status text like "Should I update tests?"
        // would be misclassified as a blocking question, stalling the hook.
        return nil
    }
}
