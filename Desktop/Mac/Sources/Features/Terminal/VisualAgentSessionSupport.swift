#if os(macOS)
import AppKit
import AdeckCore
import AdeckHUD
import Foundation
import OSLog

// MARK: - Presentation & Launch Models

/// Pre-launch configuration edited in a tab's visual Agent creation canvas.
struct VisualAgentCreationDraft: Equatable, Sendable {
    var workingDirectory: String
    /// Canonical `ALAgent.id` (e.g. `"claude"`, `"codex"`, `"traeCli"`, `"agy"`).
    var selectedAgentID: String
    /// Optional explicit model ID. `nil` or empty leaves the CLI on its configured default.
    var selectedModelID: String? = nil
    /// Optional reasoning effort for agents that support launch-time effort flags.
    var selectedEffort: ALAgentReasoningEffort? = nil
    /// Launch-time permission / execution mode. `.defaultMode` passes no override flag.
    var selectedPermissionMode: AgentLivePermissionMode = .defaultMode
    /// When `true`, launches in headless streaming mode via `adeck-daemon` (live token
    /// deltas in this tab; switching back to Terminal is permanently disabled for the session).
    var streamingOutputEnabled: Bool = false

    var normalizedWorkingDirectory: String {
        let trimmed = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return FileManager.default.homeDirectoryForCurrentUser.path
        }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }

    var workspaceDisplayName: String {
        let path = normalizedWorkingDirectory
        let leaf = URL(fileURLWithPath: path).lastPathComponent
        return leaf.isEmpty ? path : leaf
    }
}

/// Active live Agent session bound to a tab's full-page visual canvas.
struct VisualAgentSessionBinding: Equatable {
    var record: AgentSessionRecord
    var workingDirectory: String?
    var initialSearchQuery: String = ""
    var initialSearchOptions: AgentSessionSearchOptions = AgentSessionSearchOptions()
    var initialScrollToTurnID: String? = nil
    var initialScrollToTurnToken: Int = 0
    /// First prompt submitted from the creation canvas, delivered once the CLI TUI is ready.
    var pendingInitialPrompt: String? = nil
    /// True while the CLI process is still booting inside the hidden backing PTY.
    var isBootstrapping: Bool = false
    /// Incremented if automatic initial-prompt delivery is skipped (e.g. a blocking
    /// trust/login dialog appeared or the CLI did not reach foreground in time).
    var initialPromptSkippedToken: Int = 0
}

/// Active headless streaming Agent session bound to a tab's full-page visual canvas.
/// Runs via `adeck-daemon`'s direct `stream-json` endpoint with no interactive PTY TUI,
/// so switching back to Terminal is permanently disallowed for this tab.
struct VisualAgentStreamingSessionBinding: Equatable, Sendable {
    var sessionID: String
    /// Canonical `ALAgent.id` (e.g. `"claude"`, `"codex"`, `"traeCli"`, `"agy"`).
    var agentID: String
    /// Canonical `AgentSource` ID (e.g. `"claude"`, `"codex"`, `"traecli"`, `"agy"`).
    var sourceID: String
    var displayName: String
    var workingDirectory: String
    var selectedModelID: String? = nil
    var selectedEffort: ALAgentReasoningEffort? = nil
    var selectedPermissionMode: AgentLivePermissionMode = .defaultMode
    var initialPrompt: String? = nil
    var cliSessionID: String? = nil
    var title: String? = nil
    var isRunning: Bool = false

    var workspaceDisplayName: String {
        let leaf = URL(fileURLWithPath: workingDirectory).lastPathComponent
        return leaf.isEmpty ? workingDirectory : leaf
    }
}

/// Center workspace visual Agent presentation mode for a `TerminalController` tab.
/// When non-nil, the tab hides its native terminal canvas and renders the full-page
/// visual Agent experience while keeping the backing PTY alive and sized (except for
/// `.streamingSession`, which runs headlessly via `adeck-daemon` and never exposes Terminal).
enum TerminalVisualAgentPresentation: Equatable {
    case creating(VisualAgentCreationDraft)
    case session(VisualAgentSessionBinding)
    case streamingSession(VisualAgentStreamingSessionBinding)

    var isCreating: Bool {
        if case .creating = self { return true }
        return false
    }

    var isSession: Bool {
        if case .session = self { return true }
        return false
    }

    var isStreamingSession: Bool {
        if case .streamingSession = self { return true }
        return false
    }

    var allowsSwitchingToTerminal: Bool {
        switch self {
        case .streamingSession:
            return false
        case .creating, .session:
            return true
        }
    }

    var creationDraft: VisualAgentCreationDraft? {
        if case .creating(let draft) = self { return draft }
        return nil
    }

    var sessionBinding: VisualAgentSessionBinding? {
        if case .session(let binding) = self { return binding }
        return nil
    }

    var streamingSessionBinding: VisualAgentStreamingSessionBinding? {
        if case .streamingSession(let binding) = self { return binding }
        return nil
    }
}

/// Tracks a visual Agent launch that was just injected into a tab's interactive shell
/// before the CLI process finishes spawning and before its first hook fires.
struct PendingVisualAgentLaunch: Equatable, Sendable {
    let sourceID: String
    let surfaceID: String
    let workingDirectory: String
    let startedAt: Date
    let initialPermissionMode: String?
    let initialLaunchArguments: [String]
    let initialExecutableOverride: String?

    init(
        sourceID: String,
        surfaceID: String,
        workingDirectory: String,
        startedAt: Date,
        initialPermissionMode: String?,
        initialLaunchArguments: [String] = [],
        initialExecutableOverride: String? = nil
    ) {
        self.sourceID = sourceID
        self.surfaceID = surfaceID
        self.workingDirectory = workingDirectory
        self.startedAt = startedAt
        self.initialPermissionMode = initialPermissionMode
        self.initialLaunchArguments = initialLaunchArguments
        self.initialExecutableOverride = initialExecutableOverride
    }

    var isExpired: Bool {
        Date().timeIntervalSince(startedAt) > 20.0
    }
}

/// Conditional titlebar toggle state synchronized for the active tab window.
enum VisualAgentTitlebarToggleMode: Equatable, Sendable {
    /// Ordinary shell tab (or pre-launch creation canvas without a bound Agent): no titlebar toggle.
    case hidden
    /// Live Agent running in native terminal mode: offer one-click switch to Visual Agent View.
    case canSwitchToVisual
    /// Tab is showing a live Visual Agent session: offer one-click switch to Terminal View.
    case canSwitchToTerminal
}

/// Natural close policy when clicking the visual header `×` button or pressing `Esc`.
enum VisualAgentDismissDisposition: Equatable, Sendable {
    /// Close the entire tab directly (idle creation canvas or live visual tab whose
    /// terminal canvas was never revealed by the user).
    case closeTab
    /// Hide the visual canvas and return directly to the live terminal canvas.
    case returnToTerminal
}

enum VisualAgentClosePolicy {
    /// Determines what closing the visual canvas (`×`) should do so interaction feels natural:
    /// - Unbound creation canvas -> always closes the tab directly (and shows no Terminal button).
    /// - Live visual session whose terminal was NEVER revealed -> closes the entire tab directly.
    /// - Live visual session whose terminal HAS been revealed (including tabs that started as
    ///   normal terminals) -> closes the visual canvas and returns to the terminal.
    static func headerCloseDisposition(
        for presentation: TerminalVisualAgentPresentation?,
        hasRevealedTerminalCanvas: Bool
    ) -> VisualAgentDismissDisposition {
        guard let presentation else { return .returnToTerminal }
        switch presentation {
        case .creating, .streamingSession:
            return .closeTab
        case .session:
            return hasRevealedTerminalCanvas ? .returnToTerminal : .closeTab
        }
    }

    /// Layered `Esc` only returns to the terminal when the user has already used the
    /// terminal canvas in this tab. It never closes an entire tab or reveals a terminal
    /// the user has never opened, and never escapes a streaming-only session.
    static func allowsEscapeToReturnToTerminal(
        for presentation: TerminalVisualAgentPresentation?,
        hasRevealedTerminalCanvas: Bool
    ) -> Bool {
        guard case .session = presentation else { return false }
        return hasRevealedTerminalCanvas
    }

    /// Pre-launch creation canvas and headless streaming sessions have no switchable
    /// terminal view and always hide the `Terminal` toggle button.
    static func showsTerminalButton(
        for presentation: TerminalVisualAgentPresentation?
    ) -> Bool {
        guard case .session = presentation else { return false }
        return true
    }
}

// MARK: - Preferences & Agent Normalization

enum VisualAgentPreferences {
    static let lastSelectedAgentIDKey = "VisualAgent.lastSelectedAgentID"
    static let streamingOutputEnabledKey = VisualAgentSettings.streamingOutputEnabledKey

    static func preferredStreamingOutputEnabled(defaults: UserDefaults = .standard) -> Bool {
        if let stored = defaults.object(forKey: streamingOutputEnabledKey) as? Bool {
            return stored
        }
        return VisualAgentSettings.streamingOutputEnabledDefault
    }

    static func recordStreamingOutputEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: streamingOutputEnabledKey)
    }

    static func installedAgents() -> [ALAgent] {
        ALAgentCatalog.all.filter { ALAgentCatalog.resolveBinary($0) != nil }
    }

    static func catalogAgent(forAnyID rawID: String) -> ALAgent? {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = ALAgentCatalog.agent(id: trimmed) {
            return exact
        }
        switch trimmed.lowercased() {
        case "claude", "claude-code":
            return ALAgentCatalog.claude
        case "codex":
            return ALAgentCatalog.codex
        case "cursor", "cursor-cli", "cursor-agent":
            return ALAgentCatalog.cursor
        case "traecli", "traex", "trae", "traecn":
            return ALAgentCatalog.traeCli
        case "agy", "antigravity", "antigravity-cli", "google-antigravity":
            return ALAgentCatalog.agy
        case "opencode", "open-code":
            return ALAgentCatalog.openCode
        case "gemini", "gemini-cli":
            return ALAgentCatalog.gemini
        default:
            return nil
        }
    }

    static func canonicalSource(for agent: ALAgent) -> AgentSource {
        let sourceID: String = switch agent.kind {
        case .traeCli: "traecli"
        case .openCode: "opencode"
        default: agent.id
        }
        return AgentSessionRecord.source(forSessionSource: sourceID)
    }

    static func preferredAgentID(
        explicit: String? = nil,
        installed: [ALAgent]? = nil,
        defaults: UserDefaults = .standard
    ) -> String {
        let available = installed ?? installedAgents()
        if let explicit, let matched = catalogAgent(forAnyID: explicit) {
            if available.isEmpty || available.contains(where: { $0.id == matched.id }) {
                return matched.id
            }
        }
        if let saved = defaults.string(forKey: lastSelectedAgentIDKey),
           let matched = catalogAgent(forAnyID: saved),
           available.contains(where: { $0.id == matched.id }) {
            return matched.id
        }
        return available.first?.id ?? ALAgentCatalog.claude.id
    }

    static func recordSelectedAgentID(_ agentID: String, defaults: UserDefaults = .standard) {
        guard let normalized = catalogAgent(forAnyID: agentID)?.id else { return }
        defaults.set(normalized, forKey: lastSelectedAgentIDKey)
    }

    static func selectablePermissionModes(for agent: ALAgent) -> [AgentLivePermissionMode] {
        switch agent.kind {
        case .claude:
            return [.defaultMode, .acceptEdits, .plan, .fullAccess]
        case .codex, .traeCli:
            return [.defaultMode, .acceptEdits, .plan, .fullAccess]
        case .cursor:
            return [.defaultMode, .acceptEdits, .plan, .fullAccess]
        case .agy:
            return [.defaultMode, .acceptEdits, .plan, .fullAccess]
        case .gemini:
            return [.defaultMode, .acceptEdits, .plan, .fullAccess]
        case .openCode:
            return [.defaultMode, .plan, .fullAccess]
        }
    }
}

// MARK: - Launch Command Builder

enum VisualAgentLaunchCommandBuilder {
    /// Builds the interactive shell command line to run inside the tab's real login shell.
    /// Returns the shell-quoted command plus the optional normalized permission mode hint
    /// so `AgentDrawerComposerView` reflects the launch mode immediately on frame 0.
    static func buildCommand(
        agent: ALAgent,
        executableToken: String,
        workingDirectory: String,
        modelID: String? = nil,
        reasoningEffort: ALAgentReasoningEffort? = nil,
        permissionMode: AgentLivePermissionMode = .defaultMode
    ) -> (command: String, permissionHint: String?) {
        let cleanedModel: String? = {
            guard let modelID else { return nil }
            let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.caseInsensitiveCompare("default") == .orderedSame {
                return nil
            }
            return trimmed
        }()

        let validEffort: ALAgentReasoningEffort? = {
            guard let reasoningEffort,
                  agent.supports(reasoningEffort: reasoningEffort, model: cleanedModel) else {
                return nil
            }
            return reasoningEffort
        }()

        let executionMode = mappedExecutionMode(for: agent.kind, permissionMode: permissionMode)
        var args: [String]
        if let validEffort,
           let managed = try? agent.managedInteractiveArguments(
               model: cleanedModel,
               resumeSessionID: nil,
               executionMode: executionMode,
               reasoningEffort: validEffort,
               trustedWorkspace: workingDirectory
           ) {
            args = managed
        } else {
            args = agent.interactiveArguments(
                model: cleanedModel,
                resumeSessionID: nil,
                executionMode: executionMode,
                trustedWorkspace: workingDirectory
            )
        }

        // Preserve Claude Code's native `acceptEdits` interactive mode cleanly
        // (distinct from `ChannelAgentExecutionMode.managed` which maps to `dontAsk`).
        if agent.kind == .claude, permissionMode == .acceptEdits {
            args = ["--permission-mode", "acceptEdits"] + args
        }

        let quotedBinary = needsShellQuoting(executableToken)
            ? Ghostty.Shell.quote(executableToken)
            : executableToken
        let allTokens = [quotedBinary] + args.map(Ghostty.Shell.quote)
        let command = allTokens.joined(separator: " ")

        let hint: String? = switch permissionMode {
        case .defaultMode: nil
        case .acceptEdits: "acceptEdits"
        case .plan: "plan"
        case .fullAccess: "bypassPermissions"
        case .readOnly: "readOnly"
        }
        return (command, hint)
    }

    static func resolveExecutableToken(for agent: ALAgent) -> String? {
        if let interactive = WorkspaceProjectActions.interactiveCommand(for: agent) {
            return interactive
        }
        return ALAgentCatalog.resolveBinary(agent)
    }

    /// Pre-trusts the workspace directory off the main thread for CLIs that otherwise
    /// block on an interactive folder-trust prompt before accepting messages.
    nonisolated static func persistWorkspaceTrustIfNeeded(
        for kind: ALAgent.Kind,
        workingDirectory: String
    ) {
        let canonical = ALAgentCatalog.canonicalWorkspacePath(workingDirectory)
        do {
            switch kind {
            case .claude:
                try ALAgentCatalog.persistClaudeWorkspaceTrust(canonical)
            case .codex:
                try ALAgentCatalog.persistCodexWorkspaceTrust(canonical)
            case .traeCli:
                try ALAgentCatalog.persistTraeWorkspaceTrust(canonical)
            case .cursor, .agy, .openCode, .gemini:
                break
            }
        } catch {
            // Best effort; if trust fails the user can still resolve any prompt in the
            // composer card or via the live terminal.
        }
    }

    private static func mappedExecutionMode(
        for kind: ALAgent.Kind,
        permissionMode: AgentLivePermissionMode
    ) -> ChannelAgentExecutionMode? {
        switch permissionMode {
        case .defaultMode:
            return nil
        case .acceptEdits:
            // Claude's `.acceptEdits` is injected directly as `--permission-mode acceptEdits`.
            return kind == .claude ? nil : .managed
        case .plan, .readOnly:
            return .plan
        case .fullAccess:
            return .autonomous
        }
    }

    private static func needsShellQuoting(_ token: String) -> Bool {
        if token.isEmpty { return true }
        return token.contains(where: { ch in
            !(ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == "."))
        })
    }
}

// MARK: - Prompt-Aware Launch & First-Prompt Delivery Scheduler

/// Injects an interactive Agent CLI launch command into a freshly opened shell surface
/// without polluting shell history, then optionally delivers the user's first prompt once
/// the Agent CLI becomes the live foreground process and renders its TUI.
@MainActor
final class VisualAgentLaunchScheduler {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "VisualAgentLaunchScheduler"
    )

    enum State: Equatable, Sendable {
        case idle
        case waitingForShellPrompt
        case waitingForAgentReady
        case completed
        case cancelled
    }

    struct Hooks {
        var isSurfaceAlive: @MainActor () -> Bool
        var isAtEmptyPrompt: @MainActor () -> Bool
        var isWaitingForInput: @MainActor () -> Bool
        var foregroundExecutableName: @MainActor () -> String?
        var isExpectedAgentForeground: @MainActor () -> Bool
        var visibleViewportText: @MainActor () -> String
        var suppressNextCommandHistory: @MainActor (String) -> Void = { _ in }
        var sendText: @MainActor (String) -> Void
        var sendEnter: @MainActor () -> Void
        var onCommandInjected: @MainActor () -> Void = {}
        var onAgentReady: @MainActor () -> Void = {}
        var onInitialPromptSent: @MainActor () -> Void = {}
        var onInitialPromptSkipped: @MainActor () -> Void = {}
    }

    private(set) var state: State = .idle
    private var task: Task<Void, Never>?

    private let pollIntervalNanoseconds: UInt64
    private let shellPromptTimeout: TimeInterval
    private let agentReadyTimeout: TimeInterval
    private let postTextEnterDelayNanoseconds: UInt64
    private let tuiSettleDelayNanoseconds: UInt64

    init(
        pollInterval: TimeInterval = 0.12,
        shellPromptTimeout: TimeInterval = 3.0,
        agentReadyTimeout: TimeInterval = 12.0,
        postTextEnterDelay: TimeInterval = 0.055,
        tuiSettleDelay: TimeInterval = 0.45
    ) {
        self.pollIntervalNanoseconds = UInt64(max(0.01, pollInterval) * 1_000_000_000)
        self.shellPromptTimeout = max(0.05, shellPromptTimeout)
        self.agentReadyTimeout = max(0.2, agentReadyTimeout)
        self.postTextEnterDelayNanoseconds = UInt64(max(0.01, postTextEnterDelay) * 1_000_000_000)
        self.tuiSettleDelayNanoseconds = UInt64(max(0.01, tuiSettleDelay) * 1_000_000_000)
    }

    deinit {
        task?.cancel()
    }

    func cancel() {
        task?.cancel()
        task = nil
        if state != .completed {
            state = .cancelled
        }
    }

    func start(
        surface: Ghostty.SurfaceView,
        expectedSource: AgentSource,
        command: String,
        initialPrompt: String?,
        isRemoteSSH: Bool = false,
        onAgentReady: @escaping @MainActor () -> Void = {},
        onInitialPromptSent: @escaping @MainActor () -> Void = {},
        onInitialPromptSkipped: @escaping @MainActor () -> Void = {}
    ) {
        let hooks = Hooks(
            isSurfaceAlive: { [weak surface] in
                guard let surface else { return false }
                return surface.surface != nil && !surface.processExited
            },
            isAtEmptyPrompt: { [weak surface] in
                surface?.surfaceModel?.isAtEmptyPrompt == true
            },
            isWaitingForInput: { [weak surface] in
                surface?.surfaceModel?.isWaitingForInput == true
            },
            foregroundExecutableName: { [weak surface] in
                guard let path = surface?.surfaceModel?.foregroundExecutablePath else { return nil }
                return (path as NSString).lastPathComponent.lowercased()
            },
            isExpectedAgentForeground: { [weak surface] in
                guard let surface, let model = surface.surfaceModel else { return false }
                if isRemoteSSH {
                    guard let path = model.foregroundExecutablePath else { return false }
                    return !CLIProcessResolver.isInteractiveShell(path)
                }
                let resolution = CLIProcessResolver.currentAgentResolution(
                    activeHookSource: nil,
                    activeHookPID: nil,
                    foregroundPID: model.foregroundPID,
                    foregroundExecutablePath: model.foregroundExecutablePath
                )
                guard let fgSource = resolution?.source else { return false }
                return AgentSessionRecord.source(forSessionSource: fgSource) == expectedSource
            },
            visibleViewportText: { [weak surface] in
                surface?.visibleContentsSnapshot() ?? ""
            },
            suppressNextCommandHistory: { [weak surface] cmd in
                surface?.surfaceModel?.suppressNextCommandHistory(cmd)
            },
            sendText: { [weak surface] text in
                surface?.surfaceModel?.sendText(text)
            },
            sendEnter: { [weak surface] in
                surface?.surfaceModel?.sendKeyEvent(.init(key: .enter))
            },
            onAgentReady: onAgentReady,
            onInitialPromptSent: onInitialPromptSent,
            onInitialPromptSkipped: onInitialPromptSkipped
        )
        start(command: command, initialPrompt: initialPrompt, hooks: hooks)
    }

    func start(
        command: String,
        initialPrompt: String?,
        hooks: Hooks
    ) {
        cancel()
        let cleanedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedCommand.isEmpty,
              !Ghostty.Shell.containsControlCharacters(cleanedCommand) else {
            state = .cancelled
            return
        }
        let cleanedPrompt = initialPrompt?
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let promptToSend = (cleanedPrompt?.isEmpty == false) ? cleanedPrompt : nil

        state = .waitingForShellPrompt
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.run(command: cleanedCommand, initialPrompt: promptToSend, hooks: hooks)
        }
    }

    private func run(
        command: String,
        initialPrompt: String?,
        hooks: Hooks
    ) async {
        // Phase 1: Wait until the backing login shell reaches its prompt.
        let shellDeadline = Date().addingTimeInterval(shellPromptTimeout)
        while !Task.isCancelled {
            guard hooks.isSurfaceAlive() else {
                state = .cancelled
                return
            }
            if hooks.isAtEmptyPrompt() {
                break
            }
            if Date() >= shellDeadline {
                let fgName = hooks.foregroundExecutableName()
                let isPlainShell = fgName.map { AgentAutoResumeScheduler.knownShellNames.contains($0) } ?? false
                if hooks.isWaitingForInput() || isPlainShell {
                    Self.logger.info("Shell prompt mark timed out; injecting visual Agent command into idle shell (\(fgName ?? "unknown", privacy: .public))")
                    break
                }
                Self.logger.warning("Aborting visual Agent launch because foreground process is busy (\(fgName ?? "unknown", privacy: .public))")
                state = .cancelled
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        guard !Task.isCancelled, hooks.isSurfaceAlive() else {
            state = .cancelled
            return
        }

        // Inject launch command with a leading space so interactive shells skip history.
        hooks.sendText(AgentAutoResumeScheduler.historyIgnoredCommand(command))
        try? await Task.sleep(nanoseconds: postTextEnterDelayNanoseconds)
        guard !Task.isCancelled, hooks.isSurfaceAlive() else {
            state = .cancelled
            return
        }
        hooks.suppressNextCommandHistory(command)
        hooks.sendEnter()
        hooks.onCommandInjected()

        // Phase 2: Wait for the Agent CLI process to take the foreground and paint its TUI.
        state = .waitingForAgentReady
        let agentDeadline = Date().addingTimeInterval(agentReadyTimeout)
        var detectedForeground = false
        while !Task.isCancelled {
            guard hooks.isSurfaceAlive() else {
                state = .cancelled
                return
            }
            if hooks.isExpectedAgentForeground() {
                let viewport = hooks.visibleViewportText()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !viewport.isEmpty || initialPrompt == nil {
                    detectedForeground = true
                    break
                }
            }
            if Date() >= agentDeadline {
                break
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        guard !Task.isCancelled, hooks.isSurfaceAlive() else {
            state = .cancelled
            return
        }

        if detectedForeground, initialPrompt != nil {
            try? await Task.sleep(nanoseconds: tuiSettleDelayNanoseconds)
            guard !Task.isCancelled, hooks.isSurfaceAlive() else {
                state = .cancelled
                return
            }
        }

        hooks.onAgentReady()

        // Phase 3: Deliver the optional initial prompt submitted from the creation canvas.
        if let initialPrompt {
            if detectedForeground {
                // Avoid pushing a prompt blindly into an interactive trust/login dialog.
                let viewport = hooks.visibleViewportText()
                if AgentTerminalPromptParser.parse(viewportText: viewport) == nil {
                    hooks.sendText(initialPrompt)
                    try? await Task.sleep(nanoseconds: postTextEnterDelayNanoseconds)
                    guard !Task.isCancelled, hooks.isSurfaceAlive() else {
                        state = .cancelled
                        return
                    }
                    hooks.sendEnter()
                    hooks.onInitialPromptSent()
                } else {
                    hooks.onInitialPromptSkipped()
                }
            } else {
                hooks.onInitialPromptSkipped()
            }
        }

        state = .completed
        task = nil
    }
}

// MARK: - Candidate Workspace Directory Ranking

/// One candidate workspace directory shown in the Visual Agent creation picker,
/// enriched with its historical Agent session count from the canonical
/// `AgentCommonProjectDirectories` aggregator.
struct VisualAgentDirectoryCandidate: Identifiable, Equatable, Sendable {
    let url: URL
    /// Clean canonical filesystem path without a trailing slash (except `"/"`).
    let path: String
    /// Precomputed normalized comparison key so UI rendering performs zero filesystem stats.
    let canonicalKey: String
    /// Total Agent sessions recorded for this directory across all CLI providers.
    let sessionCount: Int
    /// Whether this directory currently backs an open Adeck terminal tab.
    let isOpenTab: Bool

    init(
        url: URL,
        path: String,
        canonicalKey: String? = nil,
        sessionCount: Int,
        isOpenTab: Bool
    ) {
        self.url = url
        self.path = path
        self.canonicalKey = canonicalKey ?? CwdMatch.normalize(path)
        self.sessionCount = sessionCount
        self.isOpenTab = isOpenTab
    }

    var id: String { path }

    var displayName: String {
        let leaf = URL(fileURLWithPath: path).lastPathComponent
        return leaf.isEmpty ? path : leaf
    }

    func abbreviatedPath(homePath: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        let cleanHome = Self.normalizedPath(homePath)
        if path == cleanHome { return "~" }
        if path.hasPrefix(cleanHome + "/") {
            return "~/" + path.dropFirst(cleanHome.count + 1)
        }
        return path
    }

    static func normalizedPath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return FileManager.default.homeDirectoryForCurrentUser.path
        }
        var cleaned = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        while cleaned.count > 1 && cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        return cleaned
    }

    static func canonicalKey(for rawPath: String, resolvingSymlinks: Bool = true) -> String {
        let standardized = URL(fileURLWithPath: normalizedPath(rawPath)).standardizedFileURL
        let resolvedPath = resolvingSymlinks
            ? standardized.resolvingSymlinksInPath().path
            : standardized.path
        return CwdMatch.normalize(resolvedPath)
    }

    /// Disambiguates candidate folder names whenever multiple candidates share the
    /// same leaf directory name by appending distinguishing parent components.
    static func disambiguatedLabels(
        for candidates: [VisualAgentDirectoryCandidate]
    ) -> [String: String] {
        var countsByLeaf: [String: Int] = [:]
        for candidate in candidates {
            countsByLeaf[candidate.displayName.lowercased(), default: 0] += 1
        }

        // First pass: unique leaf names keep bare displayName; collisions add immediate parent.
        var initialLabels: [String: String] = [:]
        var labelCounts: [String: Int] = [:]
        for candidate in candidates {
            let leaf = candidate.displayName
            let label: String
            if (countsByLeaf[leaf.lowercased()] ?? 0) <= 1 {
                label = leaf
            } else {
                let parent = URL(fileURLWithPath: candidate.path)
                    .deletingLastPathComponent()
                    .lastPathComponent
                if !parent.isEmpty && parent != "/" {
                    label = "\(leaf) · \(parent)"
                } else {
                    label = leaf
                }
            }
            initialLabels[candidate.path] = label
            labelCounts[label.lowercased(), default: 0] += 1
        }

        // Second pass: if two collisions still share the same parent name, include grandparent.
        var finalLabels = initialLabels
        for candidate in candidates {
            guard let label = initialLabels[candidate.path],
                  (labelCounts[label.lowercased()] ?? 0) > 1 else { continue }
            let components = URL(fileURLWithPath: candidate.path).pathComponents
                .filter { $0 != "/" }
            if components.count >= 3 {
                let context = components.dropLast().suffix(2).joined(separator: "/")
                finalLabels[candidate.path] = "\(candidate.displayName) · \(context)"
            } else {
                finalLabels[candidate.path] = candidate.abbreviatedPath()
            }
        }
        return finalLabels
    }
}

/// Bounded in-memory TTL cache for canonical `AgentCommonProjectDirectories` rankings so
/// opening multiple Visual Agent creation canvases avoids redundant provider scans.
@MainActor
final class VisualAgentDirectoryRankCache {
    static let shared = VisualAgentDirectoryRankCache()

    static let maxRankedDirectories = 100
    static let refreshTTL: TimeInterval = 60

    private(set) var directories: [AgentCommonProjectDirectory] = []
    private var lastLiveRefreshAt: Date?
    private var inFlightCachedTask: Task<[AgentCommonProjectDirectory], Never>?
    private var inFlightLiveTask: Task<[AgentCommonProjectDirectory], Never>?

    var hasFreshLiveSnapshot: Bool {
        guard let lastLiveRefreshAt else { return false }
        return Date().timeIntervalSince(lastLiveRefreshAt) < Self.refreshTTL
    }

    func invalidate() {
        lastLiveRefreshAt = nil
    }

    func loadCachedIfNeeded() async -> [AgentCommonProjectDirectory] {
        if !directories.isEmpty {
            return directories
        }
        if let existing = inFlightCachedTask {
            return await existing.value
        }
        let task = Task.detached(priority: .userInitiated) {
            let cached = AgentSessionScanner.cachedSessionHistory()
            return AgentCommonProjectDirectories.ranked(
                from: cached,
                limit: VisualAgentDirectoryRankCache.maxRankedDirectories
            )
        }
        inFlightCachedTask = task
        let ranked = await task.value
        inFlightCachedTask = nil
        if directories.isEmpty, !ranked.isEmpty {
            directories = ranked
        }
        return directories
    }

    func refreshFromProviders(force: Bool = false) async -> [AgentCommonProjectDirectory] {
        if !force, hasFreshLiveSnapshot {
            return directories
        }
        if let existing = inFlightLiveTask {
            return await existing.value
        }
        let task = Task.detached(priority: .utility) {
            let records = AgentSessionScanner.sessionHistory()
            return AgentCommonProjectDirectories.ranked(
                from: records,
                limit: VisualAgentDirectoryRankCache.maxRankedDirectories
            )
        }
        inFlightLiveTask = task
        let ranked = await task.value
        inFlightLiveTask = nil
        if !ranked.isEmpty || directories.isEmpty {
            directories = ranked
        }
        lastLiveRefreshAt = Date()
        return directories
    }
}

// MARK: - Visual Agent Session Launcher

/// Canonical entry point for creating visual Agent tabs, launching Agents into hidden
/// backing terminals, and switching working directories on pre-launch creation canvases.
@MainActor
enum VisualAgentSessionLauncher {
    /// Resolves the best default working directory for a newly created Agent session.
    static func defaultWorkingDirectory(anchorWindow: NSWindow? = nil) -> String {
        if let controller = resolveAnchorController(anchorWindow: anchorWindow),
           let surface = controller.focusedSurface ?? controller.surfaceTree.first,
           let local = WorkspaceTargetResolver.canonicalLocalDirectoryURL(
               for: surface,
               deferredWorkingDirectory: (controller as? TerminalController)?.deferredWorkingDirectory
           ) {
            return VisualAgentDirectoryCandidate.normalizedPath(local.path(percentEncoded: false))
        }
        if let recent = ALDirectoryHistory.all().first, !recent.isEmpty {
            return VisualAgentDirectoryCandidate.normalizedPath(recent)
        }
        if let topRanked = VisualAgentDirectoryRankCache.shared.directories.first?.path,
           !topRanked.isEmpty {
            return VisualAgentDirectoryCandidate.normalizedPath(topRanked)
        }
        return VisualAgentDirectoryCandidate.normalizedPath(
            FileManager.default.homeDirectoryForCurrentUser.path
        )
    }

    /// Merges canonical Agent-session-ranked directories with fallback local sources
    /// (`currentDirectory`, configured sub-projects, open tabs, and recent launcher history),
    /// deduplicated by canonical path and ordered strictly by Agent session count descending.
    nonisolated static func rankedCandidateDirectories(
        currentDirectory: String,
        rankedAgentDirectories: [AgentCommonProjectDirectory],
        subProjectDirectories: [String] = [],
        openTabDirectories: [String] = [],
        recentDirectories: [String] = [],
        limit: Int = VisualAgentDirectoryRankCache.maxRankedDirectories,
        resolvingSymlinks: Bool = true,
        directoryExists: (String) -> Bool = { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
    ) -> [VisualAgentDirectoryCandidate] {
        guard limit > 0 else { return [] }

        let openTabKeys = Set(
            openTabDirectories
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .map { VisualAgentDirectoryCandidate.canonicalKey(for: $0, resolvingSymlinks: resolvingSymlinks) }
        )

        var seen = Set<String>()
        var sessionBacked: [(candidate: VisualAgentDirectoryCandidate, originalIndex: Int)] = []

        func resolveCandidatePath(_ rawPath: String) -> (path: String, key: String)? {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let standardized = URL(fileURLWithPath: VisualAgentDirectoryCandidate.normalizedPath(trimmed))
                .standardizedFileURL
            let resolvedURL = resolvingSymlinks ? standardized.resolvingSymlinksInPath() : standardized
            let cleanPath = VisualAgentDirectoryCandidate.normalizedPath(resolvedURL.path)
            guard directoryExists(cleanPath) else { return nil }
            let key = CwdMatch.normalize(cleanPath)
            return (cleanPath, key)
        }

        // 1. Canonical Agent-session-backed directories (sorted by sessionCount descending;
        // ties preserve the canonical recency/path order produced by AgentCommonProjectDirectories).
        for (index, item) in rankedAgentDirectories.enumerated() where item.runCount > 0 {
            guard let resolved = resolveCandidatePath(item.path) else { continue }
            guard seen.insert(resolved.key).inserted else { continue }
            let candidate = VisualAgentDirectoryCandidate(
                url: URL(fileURLWithPath: resolved.path, isDirectory: true),
                path: resolved.path,
                canonicalKey: resolved.key,
                sessionCount: item.runCount,
                isOpenTab: openTabKeys.contains(resolved.key)
            )
            sessionBacked.append((candidate, index))
        }

        sessionBacked.sort { lhs, rhs in
            if lhs.candidate.sessionCount != rhs.candidate.sessionCount {
                return lhs.candidate.sessionCount > rhs.candidate.sessionCount
            }
            return lhs.originalIndex < rhs.originalIndex
        }

        var result: [VisualAgentDirectoryCandidate] = sessionBacked.map(\.candidate)

        // 2. Fallback directories with zero recorded sessions (current directory first,
        // followed by configured sub-projects, open tabs, and launcher LRU history).
        let fallbackSources = [currentDirectory]
            + subProjectDirectories
            + openTabDirectories
            + recentDirectories
        for rawPath in fallbackSources {
            guard let resolved = resolveCandidatePath(rawPath) else { continue }
            guard seen.insert(resolved.key).inserted else { continue }
            result.append(VisualAgentDirectoryCandidate(
                url: URL(fileURLWithPath: resolved.path, isDirectory: true),
                path: resolved.path,
                canonicalKey: resolved.key,
                sessionCount: 0,
                isOpenTab: openTabKeys.contains(resolved.key)
            ))
        }

        if result.count <= limit {
            return result
        }

        var bounded = Array(result.prefix(limit))
        // Ensure the currently selected directory stays reachable even when >limit
        // historical workspaces exist.
        if let currentResolved = resolveCandidatePath(currentDirectory),
           !bounded.contains(where: { CwdMatch.normalize($0.path) == currentResolved.key }),
           let currentCandidate = result.first(where: { CwdMatch.normalize($0.path) == currentResolved.key }) {
            bounded[bounded.count - 1] = currentCandidate
        }
        return bounded
    }

    /// Collects the current immediate candidate directories (combining any cached Agent
    /// session counts with local workspace sources) without blocking the main thread.
    static func immediateCandidateDirectories(
        currentDirectory: String,
        rankedAgentDirectories: [AgentCommonProjectDirectory]? = nil
    ) -> [VisualAgentDirectoryCandidate] {
        let normalizedCurrent = VisualAgentDirectoryCandidate.normalizedPath(currentDirectory)
        let currentURL = URL(fileURLWithPath: normalizedCurrent, isDirectory: true)
        let subProjects = WorkspaceProjectConfigCache.shared
            .config(for: currentURL)
            .subProjects
            .filter(\.exists)
            .map { VisualAgentDirectoryCandidate.normalizedPath($0.url.path) }

        let openTabs: [String] = TerminalController.all.compactMap { controller in
            guard let path = WorkspaceTargetResolver.canonicalLocalDirectoryPath(
                for: controller.focusedSurface ?? controller.surfaceTree.first,
                deferredWorkingDirectory: controller.deferredWorkingDirectory
            ) else { return nil }
            return VisualAgentDirectoryCandidate.normalizedPath(path)
        }

        let recent = ALDirectoryHistory.all().map(VisualAgentDirectoryCandidate.normalizedPath)

        return rankedCandidateDirectories(
            currentDirectory: normalizedCurrent,
            rankedAgentDirectories: rankedAgentDirectories ?? VisualAgentDirectoryRankCache.shared.directories,
            subProjectDirectories: subProjects,
            openTabDirectories: openTabs,
            recentDirectories: recent
        )
    }

    /// Legacy convenience returning candidate directory URLs in canonical session-ranked order.
    static func candidateDirectories(currentDirectory: String) -> [URL] {
        immediateCandidateDirectories(currentDirectory: currentDirectory).map(\.url)
    }

    /// Opens a new tab presenting the in-tab Visual Agent Creation Canvas (`.creating`),
    /// hiding the backing terminal canvas from frame 0.
    @discardableResult
    static func openCreationCanvas(
        in workingDirectory: URL? = nil,
        preferredAgentID: String? = nil,
        ghostty: Ghostty.App? = nil,
        anchorWindow: NSWindow? = nil
    ) -> TerminalController? {
        guard let app = ghostty ?? (NSApp.delegate as? AppDelegate)?.ghostty else {
            return nil
        }

        let anchor = resolveAnchorWindow(anchorWindow)
        AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: anchor)

        let directory = workingDirectory.map {
            VisualAgentDirectoryCandidate.normalizedPath($0.standardizedFileURL.path)
        } ?? defaultWorkingDirectory(anchorWindow: anchor)
        let agentID = VisualAgentPreferences.preferredAgentID(explicit: preferredAgentID)
        let draft = VisualAgentCreationDraft(
            workingDirectory: directory,
            selectedAgentID: agentID,
            streamingOutputEnabled: VisualAgentPreferences.preferredStreamingOutputEnabled()
        )

        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = directory

        let parent = (anchor?.windowController is TerminalController ? anchor : nil)
            ?? TerminalController.parent(forWorkingDirectory: directory)?.window
            ?? TerminalController.preferredParent?.window

        if let parent {
            return TerminalController.newTab(
                app,
                from: parent,
                withBaseConfig: config,
                initialVisualAgentPresentation: .creating(draft)
            )
        }
        return TerminalController.newWindow(
            app,
            withBaseConfig: config,
            initialVisualAgentPresentation: .creating(draft)
        )
    }

    /// Creates a new tab in `workingDirectory` and immediately boots `agent` in Visual Agent Mode
    /// (terminal canvas hidden by default, `hasRevealedTerminalCanvas == false`).
    @discardableResult
    static func launchInNewVisualTab(
        agent: ALAgent,
        workingDirectory: URL,
        modelID: String? = nil,
        reasoningEffort: ALAgentReasoningEffort? = nil,
        permissionMode: AgentLivePermissionMode = .defaultMode,
        initialPrompt: String? = nil,
        ghostty: Ghostty.App? = nil,
        anchorWindow: NSWindow? = nil
    ) -> TerminalController? {
        guard let app = ghostty ?? (NSApp.delegate as? AppDelegate)?.ghostty else {
            return nil
        }
        guard let executableToken = VisualAgentLaunchCommandBuilder.resolveExecutableToken(for: agent) else {
            return nil
        }

        let anchor = resolveAnchorWindow(anchorWindow)
        AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: anchor)

        let directory = VisualAgentDirectoryCandidate.normalizedPath(
            workingDirectory.standardizedFileURL.path
        )
        VisualAgentPreferences.recordSelectedAgentID(agent.id)
        ALDirectoryHistory.record(directory)
        VisualAgentDirectoryRankCache.shared.invalidate()

        let source = VisualAgentPreferences.canonicalSource(for: agent)
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = directory

        // Use a temporary placeholder binding so frame 0 opens directly in visual mode
        // without flashing the raw terminal canvas; immediately bind the created surface ID.
        let placeholderRecord = AgentSessionRecord.pendingLiveSurface(
            source: source,
            surfaceID: "__launching__"
        )
        let initialBinding = VisualAgentSessionBinding(
            record: placeholderRecord,
            workingDirectory: directory,
            pendingInitialPrompt: initialPrompt,
            isBootstrapping: true
        )

        let parent = (anchor?.windowController is TerminalController ? anchor : nil)
            ?? TerminalController.parent(forWorkingDirectory: directory)?.window
            ?? TerminalController.preferredParent?.window

        let controller: TerminalController?
        if let parent {
            controller = TerminalController.newTab(
                app,
                from: parent,
                withBaseConfig: config,
                initialVisualAgentPresentation: .session(initialBinding)
            )
        } else {
            controller = TerminalController.newWindow(
                app,
                withBaseConfig: config,
                initialVisualAgentPresentation: .session(initialBinding)
            )
        }

        guard let controller,
              let surface = controller.focusedSurface ?? controller.surfaceTree.first else {
            return controller
        }

        startAgentInController(
            controller,
            surface: surface,
            agent: agent,
            executableToken: executableToken,
            workingDirectory: directory,
            modelID: modelID,
            reasoningEffort: reasoningEffort,
            permissionMode: permissionMode,
            initialPrompt: initialPrompt
        )
        return controller
    }

    /// Creates a new tab in Visual Agent Mode and immediately resumes an existing
    /// session (`record`) inside its hidden backing terminal, preserving the
    /// session's recorded permissions and safe launch arguments.
    ///
    /// If the session is already actively running in an existing tab, focuses that
    /// tab and switches it to Visual Agent View instead of launching a duplicate.
    @discardableResult
    static func resumeInNewVisualTab(
        record: AgentSessionRecord,
        workingDirectory: String?,
        remoteEndpoint: RemoteWorkspaceEndpoint? = nil,
        command: String,
        profile: AgentSessionLaunchProfile? = nil,
        ghostty: Ghostty.App? = nil,
        anchorWindow: NSWindow? = nil
    ) -> TerminalController? {
        if let liveSurface = AgentSessionActions.liveSurface(
            agentID: record.source.id,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID
        ) {
            if let existingController = liveSurface.window?.windowController as? TerminalController {
                if let window = liveSurface.window {
                    NSApp.activate(ignoringOtherApps: true)
                    if let tabGroup = window.tabGroup, tabGroup.selectedWindow != window {
                        tabGroup.selectedWindow = window
                    }
                    window.makeKeyAndOrderFront(nil)
                }
                if !existingController.isShowingVisualSession(forSurfaceID: liveSurface.id) {
                    existingController.presentVisualAgentSession(
                        record: record.withLiveSurfaceID(liveSurface.id.uuidString, isRunning: true),
                        workingDirectory: record.isRemote ? nil : workingDirectory,
                        targetSurfaceID: liveSurface.id
                    )
                } else if existingController.focusedSurface !== liveSurface {
                    existingController.focusedSurfaceDidChange(to: liveSurface)
                }
                return existingController
            }
            liveSurface.presentAndFocus()
            return nil
        }

        guard let app = ghostty ?? (NSApp.delegate as? AppDelegate)?.ghostty else {
            return nil
        }

        let effectiveRemote = remoteEndpoint ?? record.remoteEndpoint
        let isRemote = effectiveRemote != nil || record.isRemote
        let normalizedLocalDir: String? = {
            guard !isRemote else { return nil }
            if let workingDirectory, !workingDirectory.isEmpty {
                return VisualAgentDirectoryCandidate.normalizedPath(workingDirectory)
            }
            return defaultWorkingDirectory(anchorWindow: anchorWindow)
        }()

        let anchor = resolveAnchorWindow(anchorWindow)
        AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: anchor)

        if let normalizedLocalDir {
            ALDirectoryHistory.record(normalizedLocalDir)
            VisualAgentDirectoryRankCache.shared.invalidate()
        }

        var config = Ghostty.SurfaceConfiguration()
        if let normalizedLocalDir {
            config.workingDirectory = normalizedLocalDir
        }

        let initialRecord = record.withLiveSurfaceID("__launching__", isRunning: false)
        let initialBinding = VisualAgentSessionBinding(
            record: initialRecord,
            workingDirectory: isRemote ? nil : normalizedLocalDir,
            isBootstrapping: true
        )

        let parent = (anchor?.windowController is TerminalController ? anchor : nil)
            ?? (normalizedLocalDir.flatMap { TerminalController.parent(forWorkingDirectory: $0)?.window })
            ?? TerminalController.preferredParent?.window

        let controller: TerminalController?
        if let parent {
            controller = TerminalController.newTab(
                app,
                from: parent,
                withBaseConfig: config,
                initialVisualAgentPresentation: .session(initialBinding)
            )
        } else {
            controller = TerminalController.newWindow(
                app,
                withBaseConfig: config,
                initialVisualAgentPresentation: .session(initialBinding)
            )
        }

        guard let controller,
              let surface = controller.focusedSurface ?? controller.surfaceTree.first else {
            return controller
        }

        let surfaceID = surface.id.uuidString
        controller.pendingVisualAgentLaunch = PendingVisualAgentLaunch(
            sourceID: record.source.id,
            surfaceID: surfaceID,
            workingDirectory: normalizedLocalDir ?? effectiveRemote?.remotePath ?? "",
            startedAt: Date(),
            initialPermissionMode: profile?.permissionMode,
            initialLaunchArguments: profile?.launchArguments ?? [],
            initialExecutableOverride: profile?.executableOverride
        )

        if !isRemote,
           let restored = TerminalRestoredAgentSession(
               agentID: record.source.id,
               sessionID: record.id,
               title: record.title,
               wasAgentRunningAtSave: true,
               launchArguments: profile?.launchArguments ?? [],
               executableOverride: profile?.executableOverride,
               permissionMode: profile?.permissionMode
           ) {
            surface.setResumedAgentSession(restored)
        }

        controller.presentVisualAgentSession(
            record: record.withLiveSurfaceID(surfaceID, isRunning: false),
            workingDirectory: isRemote ? nil : normalizedLocalDir,
            isBootstrapping: true
        )

        let effectiveCommand: String
        if let effectiveRemote {
            effectiveCommand = AgentSessionActions.remoteSSHCommand(
                command,
                endpoint: effectiveRemote,
                remoteDirectory: workingDirectory ?? effectiveRemote.remotePath
            )
        } else if let normalizedLocalDir {
            let currentSurfaceKey = surface.effectivePwd.map {
                VisualAgentDirectoryCandidate.canonicalKey(for: $0)
            }
            let targetKey = VisualAgentDirectoryCandidate.canonicalKey(for: normalizedLocalDir)
            if currentSurfaceKey != targetKey {
                effectiveCommand = "cd -- \(Ghostty.Shell.quote(normalizedLocalDir)) && \(command)"
            } else {
                effectiveCommand = command
            }
        } else {
            effectiveCommand = command
        }

        let scheduler = VisualAgentLaunchScheduler()
        controller.replaceVisualAgentLaunchScheduler(scheduler)

        let source = record.source
        let catalogKind = VisualAgentPreferences.catalogAgent(forAnyID: source.id)?.kind
        Task.detached(priority: .userInitiated) {
            if !isRemote, let catalogKind, let normalizedLocalDir {
                VisualAgentLaunchCommandBuilder.persistWorkspaceTrustIfNeeded(
                    for: catalogKind,
                    workingDirectory: normalizedLocalDir
                )
            }
            await MainActor.run { [weak controller, weak surface, weak scheduler] in
                guard let controller,
                      let surface,
                      let scheduler,
                      !controller.isClosingWindow,
                      !surface.processExited,
                      controller.isActiveVisualAgentLaunchScheduler(scheduler) else {
                    return
                }
                scheduler.start(
                    surface: surface,
                    expectedSource: source,
                    command: effectiveCommand,
                    initialPrompt: nil,
                    isRemoteSSH: isRemote,
                    onAgentReady: { [weak controller] in
                        controller?.markVisualAgentBootstrapCompleted(clearPendingPrompt: true)
                    }
                )
            }
        }

        return controller
    }

    /// Creates a new tab in Visual Agent Mode and immediately forks an existing
    /// session inside its hidden backing terminal, preserving the original
    /// session's permissions and safe launch arguments.
    @discardableResult
    static func forkInNewVisualTab(
        agentID: String,
        workingDirectory: String?,
        remoteEndpoint: RemoteWorkspaceEndpoint? = nil,
        command: String,
        profile: AgentSessionLaunchProfile? = nil,
        ghostty: Ghostty.App? = nil,
        anchorWindow: NSWindow? = nil
    ) -> TerminalController? {
        guard let app = ghostty ?? (NSApp.delegate as? AppDelegate)?.ghostty else {
            return nil
        }

        let source = AgentSessionRecord.source(forSessionSource: agentID)
        let isRemote = remoteEndpoint != nil
        let normalizedLocalDir: String? = {
            guard !isRemote else { return nil }
            if let workingDirectory, !workingDirectory.isEmpty {
                return VisualAgentDirectoryCandidate.normalizedPath(workingDirectory)
            }
            return defaultWorkingDirectory(anchorWindow: anchorWindow)
        }()

        let anchor = resolveAnchorWindow(anchorWindow)
        AdeckDaemonRailWorkspaceStore.shared.exitAdeckDaemonView(for: anchor)

        if let normalizedLocalDir {
            ALDirectoryHistory.record(normalizedLocalDir)
            VisualAgentDirectoryRankCache.shared.invalidate()
        }

        var config = Ghostty.SurfaceConfiguration()
        if let normalizedLocalDir {
            config.workingDirectory = normalizedLocalDir
        }

        let placeholderRecord = AgentSessionRecord.pendingLiveSurface(
            source: source,
            surfaceID: "__launching__"
        )
        let initialBinding = VisualAgentSessionBinding(
            record: placeholderRecord,
            workingDirectory: isRemote ? nil : normalizedLocalDir,
            isBootstrapping: true
        )

        let parent = (anchor?.windowController is TerminalController ? anchor : nil)
            ?? (normalizedLocalDir.flatMap { TerminalController.parent(forWorkingDirectory: $0)?.window })
            ?? TerminalController.preferredParent?.window

        let controller: TerminalController?
        if let parent {
            controller = TerminalController.newTab(
                app,
                from: parent,
                withBaseConfig: config,
                initialVisualAgentPresentation: .session(initialBinding)
            )
        } else {
            controller = TerminalController.newWindow(
                app,
                withBaseConfig: config,
                initialVisualAgentPresentation: .session(initialBinding)
            )
        }

        guard let controller,
              let surface = controller.focusedSurface ?? controller.surfaceTree.first else {
            return controller
        }

        let surfaceID = surface.id.uuidString
        controller.pendingVisualAgentLaunch = PendingVisualAgentLaunch(
            sourceID: source.id,
            surfaceID: surfaceID,
            workingDirectory: normalizedLocalDir ?? remoteEndpoint?.remotePath ?? "",
            startedAt: Date(),
            initialPermissionMode: profile?.permissionMode,
            initialLaunchArguments: profile?.launchArguments ?? [],
            initialExecutableOverride: profile?.executableOverride
        )

        let pendingRecord = AgentSessionRecord.pendingLiveSurface(
            source: source,
            surfaceID: surfaceID
        )
        controller.presentVisualAgentSession(
            record: pendingRecord,
            workingDirectory: isRemote ? nil : normalizedLocalDir,
            isBootstrapping: true
        )

        let effectiveCommand: String
        if let remoteEndpoint {
            effectiveCommand = AgentSessionActions.remoteSSHCommand(
                command,
                endpoint: remoteEndpoint,
                remoteDirectory: workingDirectory ?? remoteEndpoint.remotePath
            )
        } else if let normalizedLocalDir {
            let currentSurfaceKey = surface.effectivePwd.map {
                VisualAgentDirectoryCandidate.canonicalKey(for: $0)
            }
            let targetKey = VisualAgentDirectoryCandidate.canonicalKey(for: normalizedLocalDir)
            if currentSurfaceKey != targetKey {
                effectiveCommand = "cd -- \(Ghostty.Shell.quote(normalizedLocalDir)) && \(command)"
            } else {
                effectiveCommand = command
            }
        } else {
            effectiveCommand = command
        }

        let scheduler = VisualAgentLaunchScheduler()
        controller.replaceVisualAgentLaunchScheduler(scheduler)

        let catalogKind = VisualAgentPreferences.catalogAgent(forAnyID: source.id)?.kind
        Task.detached(priority: .userInitiated) {
            if !isRemote, let catalogKind, let normalizedLocalDir {
                VisualAgentLaunchCommandBuilder.persistWorkspaceTrustIfNeeded(
                    for: catalogKind,
                    workingDirectory: normalizedLocalDir
                )
            }
            await MainActor.run { [weak controller, weak surface, weak scheduler] in
                guard let controller,
                      let surface,
                      let scheduler,
                      !controller.isClosingWindow,
                      !surface.processExited,
                      controller.isActiveVisualAgentLaunchScheduler(scheduler) else {
                    return
                }
                scheduler.start(
                    surface: surface,
                    expectedSource: source,
                    command: effectiveCommand,
                    initialPrompt: nil,
                    isRemoteSSH: isRemote,
                    onAgentReady: { [weak controller] in
                        controller?.markVisualAgentBootstrapCompleted(clearPendingPrompt: true)
                    }
                )
            }
        }

        return controller
    }

    /// Launches the chosen Agent inside an existing `.creating` tab and seamlessly upgrades
    /// its presentation in-place into `.session(...)` or `.streamingSession(...)`.
    static func launchInCreationTab(
        controller: TerminalController,
        draft: VisualAgentCreationDraft,
        initialPrompt: String?
    ) {
        guard let agent = VisualAgentPreferences.catalogAgent(forAnyID: draft.selectedAgentID) else {
            return
        }

        let directory = draft.normalizedWorkingDirectory
        VisualAgentPreferences.recordSelectedAgentID(agent.id)
        ALDirectoryHistory.record(directory)
        VisualAgentDirectoryRankCache.shared.invalidate()

        let streamingOutputEnabled = VisualAgentPreferences.preferredStreamingOutputEnabled()
        if streamingOutputEnabled {
            let source = VisualAgentPreferences.canonicalSource(for: agent)
            let cleanedPrompt = initialPrompt?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let initialTitle = cleanedPrompt.flatMap { text -> String? in
                guard !text.isEmpty else { return nil }
                let firstLine = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first
                    .map(String.init) ?? text
                return String(firstLine.prefix(60))
            }
            let binding = VisualAgentStreamingSessionBinding(
                sessionID: "visual-stream-\(UUID().uuidString.lowercased())",
                agentID: agent.id,
                sourceID: source.id,
                displayName: agent.displayName,
                workingDirectory: directory,
                selectedModelID: draft.selectedModelID,
                selectedEffort: draft.selectedEffort,
                selectedPermissionMode: draft.selectedPermissionMode,
                initialPrompt: cleanedPrompt?.isEmpty == false ? cleanedPrompt : nil,
                cliSessionID: nil,
                title: initialTitle,
                isRunning: cleanedPrompt?.isEmpty == false
            )
            controller.hasRevealedTerminalCanvas = false
            controller.visualAgentPresentation = .streamingSession(binding)
            return
        }

        guard let executableToken = VisualAgentLaunchCommandBuilder.resolveExecutableToken(for: agent),
              let surface = controller.focusedSurface ?? controller.surfaceTree.first else {
            return
        }

        startAgentInController(
            controller,
            surface: surface,
            agent: agent,
            executableToken: executableToken,
            workingDirectory: directory,
            modelID: draft.selectedModelID,
            reasoningEffort: draft.selectedEffort,
            permissionMode: draft.selectedPermissionMode,
            initialPrompt: initialPrompt
        )
    }

    /// Updates a pre-launch `.creating` tab's working directory and keeps the hidden idle
    /// shell, Left Tab Rail project group, and Right Sidebar in sync immediately.
    static func updateCreationDirectory(
        _ newPath: String,
        in controller: TerminalController
    ) {
        let normalized = VisualAgentDirectoryCandidate.normalizedPath(newPath)
        guard case .creating(var draft) = controller.visualAgentPresentation else { return }
        guard draft.normalizedWorkingDirectory != normalized else { return }

        draft.workingDirectory = normalized
        controller.visualAgentPresentation = .creating(draft)

        guard let surface = controller.focusedSurface ?? controller.surfaceTree.first else { return }
        surface.pwd = normalized
        AdeckHUDManager.shared.updateSurfaceWorkingDirectory(
            normalized,
            forSurfaceId: surface.id.uuidString
        )

        if let model = surface.surfaceModel, !surface.processExited {
            let cdCommand = "cd -- \(Ghostty.Shell.quote(normalized))"
            model.suppressNextCommandHistory(cdCommand)
            model.sendText(AgentAutoResumeScheduler.historyIgnoredCommand(cdCommand))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) { [weak surface] in
                guard let surface, !surface.processExited else { return }
                surface.surfaceModel?.sendKeyEvent(.init(key: .enter))
            }
        }
    }

    private static func startAgentInController(
        _ controller: TerminalController,
        surface: Ghostty.SurfaceView,
        agent: ALAgent,
        executableToken: String,
        workingDirectory: String,
        modelID: String?,
        reasoningEffort: ALAgentReasoningEffort?,
        permissionMode: AgentLivePermissionMode,
        initialPrompt: String?
    ) {
        let source = VisualAgentPreferences.canonicalSource(for: agent)
        let surfaceID = surface.id.uuidString
        let built = VisualAgentLaunchCommandBuilder.buildCommand(
            agent: agent,
            executableToken: executableToken,
            workingDirectory: workingDirectory,
            modelID: modelID,
            reasoningEffort: reasoningEffort,
            permissionMode: permissionMode
        )

        controller.pendingVisualAgentLaunch = PendingVisualAgentLaunch(
            sourceID: source.id,
            surfaceID: surfaceID,
            workingDirectory: workingDirectory,
            startedAt: Date(),
            initialPermissionMode: built.permissionHint,
            initialLaunchArguments: [],
            initialExecutableOverride: executableToken
        )

        let pendingRecord = AgentSessionRecord.pendingLiveSurface(
            source: source,
            surfaceID: surfaceID
        )
        controller.presentVisualAgentSession(
            record: pendingRecord,
            workingDirectory: workingDirectory,
            pendingInitialPrompt: initialPrompt,
            isBootstrapping: true
        )

        // Ensure cwd matches before launching if the directory was changed on the canvas.
        let effectiveLaunchCommand: String
        let currentSurfaceKey = surface.effectivePwd.map {
            VisualAgentDirectoryCandidate.canonicalKey(for: $0)
        }
        let targetKey = VisualAgentDirectoryCandidate.canonicalKey(for: workingDirectory)
        if currentSurfaceKey != targetKey {
            effectiveLaunchCommand = "cd -- \(Ghostty.Shell.quote(workingDirectory)) && \(built.command)"
        } else {
            effectiveLaunchCommand = built.command
        }

        let scheduler = VisualAgentLaunchScheduler()
        controller.replaceVisualAgentLaunchScheduler(scheduler)

        // Pre-trust the workspace and extract safe launch arguments off the main thread
        // before injecting the CLI command so no synchronous daemon IPC touches the UI thread.
        let agentKind = agent.kind
        let rawBuiltCommand = built.command
        let permissionHint = built.permissionHint
        Task.detached(priority: .userInitiated) {
            VisualAgentLaunchCommandBuilder.persistWorkspaceTrustIfNeeded(
                for: agentKind,
                workingDirectory: workingDirectory
            )
            let extractedArgs = AgentLaunchFlagsExtractor.extract(fromShellCommand: rawBuiltCommand)?.safeArguments ?? []
            await MainActor.run { [weak controller, weak surface, weak scheduler] in
                guard let controller,
                      let surface,
                      let scheduler,
                      !controller.isClosingWindow,
                      !surface.processExited,
                      controller.isActiveVisualAgentLaunchScheduler(scheduler) else {
                    return
                }
                if !extractedArgs.isEmpty,
                   let pending = controller.pendingVisualAgentLaunch,
                   pending.surfaceID == surfaceID {
                    controller.pendingVisualAgentLaunch = PendingVisualAgentLaunch(
                        sourceID: pending.sourceID,
                        surfaceID: pending.surfaceID,
                        workingDirectory: pending.workingDirectory,
                        startedAt: pending.startedAt,
                        initialPermissionMode: permissionHint,
                        initialLaunchArguments: extractedArgs,
                        initialExecutableOverride: executableToken
                    )
                }
                scheduler.start(
                    surface: surface,
                    expectedSource: source,
                    command: effectiveLaunchCommand,
                    initialPrompt: initialPrompt,
                    onAgentReady: { [weak controller] in
                        controller?.markVisualAgentBootstrapCompleted(clearPendingPrompt: false)
                    },
                    onInitialPromptSent: { [weak controller] in
                        controller?.markVisualAgentBootstrapCompleted(clearPendingPrompt: true)
                    },
                    onInitialPromptSkipped: { [weak controller] in
                        controller?.markVisualAgentInitialPromptSkipped()
                    }
                )
            }
        }
    }

    private static func resolveAnchorWindow(_ explicit: NSWindow?) -> NSWindow? {
        explicit ?? NSApp.currentEvent?.window ?? NSApp.keyWindow ?? TerminalController.preferredParent?.window
    }

    private static func resolveAnchorController(anchorWindow: NSWindow?) -> BaseTerminalController? {
        let candidates = [
            anchorWindow,
            NSApp.currentEvent?.window,
            NSApp.keyWindow,
            TerminalController.preferredParent?.window,
        ].compactMap { $0 }
        for window in candidates {
            if let controller = window.windowController as? BaseTerminalController {
                return controller
            }
        }
        return TerminalController.all.first
    }
}
#endif
