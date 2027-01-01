import Foundation

/// How a prompt submitted while the Agent is actively generating should be queued.
public enum AgentBusyQueueStrategy: String, Codable, Sendable, Equatable {
    /// Inject into the terminal and submit with Enter (e.g. Antigravity, Claude Code).
    case enter = "enter"
    /// Inject into the terminal and submit with Tab (e.g. Codex, TraeCli).
    case tab = "tab"
    /// Stage in the Mac Host queue and deliver once the Agent returns to idle.
    case hostQueue = "host_queue"
}

/// How an explicit immediate Steer (lightning button) injects into a running Agent.
public enum AgentBusySteerStrategy: String, Codable, Sendable, Equatable {
    /// Inject into the terminal and trigger Alt+M (e.g. Antigravity).
    case altM = "alt+m"
    /// Inject into the terminal and submit with Enter (e.g. Codex, TraeCli).
    case enter = "enter"
    /// Native live steering is not supported; hide the lightning button in UI.
    case none = "none"
}

/// Caller's intent when submitting a prompt to a live terminal Agent.
public enum AgentDeliveryMode: String, Codable, Sendable, Equatable {
    /// Standard submission (uses Enter when idle; follows `busyQueue` when active).
    case normal = "normal"
    /// Explicitly queue a follow-up (follows `busyQueue` when active; Enter when idle).
    case queue = "queue"
    /// Explicitly jump the queue / steer mid-turn (follows `busySteer` when active).
    case steer = "steer"
}

/// Concrete terminal keystroke used to submit pasted text into a CLI Agent.
public enum AgentSubmitKey: String, Codable, Sendable, Equatable {
    case enter = "enter"
    case tab = "tab"
    case altM = "alt+m"
}

/// Declarative per-Agent interactive terminal input policy loaded from
/// `agent-manifest.json` / `AgentCapabilities.json`.
public struct AgentInteractiveInputPolicy: Codable, Sendable, Equatable {
    public var busyQueue: AgentBusyQueueStrategy
    public var busySteer: AgentBusySteerStrategy
    public var mainComposerMarkers: [String]
    public var overlayMarkers: [String]

    public init(
        busyQueue: AgentBusyQueueStrategy = .hostQueue,
        busySteer: AgentBusySteerStrategy = .none,
        mainComposerMarkers: [String] = AgentInteractiveInputPolicy.defaultMainComposerMarkers,
        overlayMarkers: [String] = []
    ) {
        self.busyQueue = busyQueue
        self.busySteer = busySteer
        self.mainComposerMarkers = mainComposerMarkers
        self.overlayMarkers = overlayMarkers
    }

    enum CodingKeys: String, CodingKey {
        case busyQueue
        case busySteer
        case mainComposerMarkers
        case overlayMarkers
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.busyQueue = try container.decodeIfPresent(AgentBusyQueueStrategy.self, forKey: .busyQueue) ?? .hostQueue
        self.busySteer = try container.decodeIfPresent(AgentBusySteerStrategy.self, forKey: .busySteer) ?? .none
        self.mainComposerMarkers = try container.decodeIfPresent([String].self, forKey: .mainComposerMarkers)
            ?? Self.defaultMainComposerMarkers
        self.overlayMarkers = try container.decodeIfPresent([String].self, forKey: .overlayMarkers) ?? []
    }

    /// Whether the UI should display the lightning Steer action for this Agent.
    public var supportsNativeSteer: Bool {
        busySteer != .none
    }

    /// Whether follow-up messages submitted while busy can be sent directly into
    /// the CLI's native terminal queue instead of waiting in the Mac Host queue.
    public var supportsTerminalBusyQueue: Bool {
        busyQueue != .hostQueue
    }

    /// Whether a message already sitting in the CLI's native terminal queue can
    /// be promoted/steered mid-turn by sending a standalone keystroke (e.g.
    /// Antigravity's `alt+m to send immediately` after queuing with Enter).
    public var supportsTerminalQueuePromote: Bool {
        busyQueue == .enter && busySteer == .altM
    }

    /// Standalone keystroke used to promote an already-queued terminal message
    /// without re-pasting its text, if supported by this Agent CLI.
    public var terminalQueuePromoteKey: AgentSubmitKey? {
        supportsTerminalQueuePromote ? .altM : nil
    }

    /// Resolves the terminal submit key for the given Agent activity state and
    /// requested delivery mode, or `nil` when the message must be staged in the
    /// Mac Host queue until the Agent becomes idle.
    public func submitKey(isBusy: Bool, mode: AgentDeliveryMode) -> AgentSubmitKey? {
        guard isBusy else { return .enter }
        switch mode {
        case .steer:
            switch busySteer {
            case .altM: return .altM
            case .enter: return .enter
            case .none:
                // Fall back to the busy queue key if a non-UI caller (e.g. +ctl --force)
                // forces delivery while busy on an agent without native steer.
                return submitKey(isBusy: true, mode: .queue)
            }
        case .normal, .queue:
            switch busyQueue {
            case .enter: return .enter
            case .tab: return .tab
            case .hostQueue: return nil
            }
        }
    }

    public static let defaultMainComposerMarkers: [String] = [
        "❯", "›", "? for shortcuts", "esc to interrupt", "esc to cancel",
        "shift+tab", "add context", "@ to mention",
    ]

    public static func normalizedAgentID(_ rawID: String) -> String {
        switch rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "agy", "antigravity", "antigravity-cli", "google-antigravity", "googleantigravity":
            return "agy"
        case "claude", "claude-code", "claudecode":
            return "claude"
        case "codex", "openai-codex", "codex-cli":
            return "codex"
        case "traecli", "trae-cli", "trae", "traex", "coco":
            return "traecli"
        case "cursor", "cursor-agent", "cursor-cli":
            return "cursor"
        case "gemini", "gemini-cli":
            return "gemini"
        case "opencode", "open-code":
            return "opencode"
        default:
            return rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }

    public static func defaultPolicy(for rawAgentID: String) -> AgentInteractiveInputPolicy {
        switch normalizedAgentID(rawAgentID) {
        case "agy":
            return AgentInteractiveInputPolicy(
                busyQueue: .enter,
                busySteer: .altM,
                mainComposerMarkers: [
                    "❯", "? for shortcuts", "esc to interrupt", "esc to cancel", "alt+m",
                ],
                overlayMarkers: []
            )
        case "codex":
            return AgentInteractiveInputPolicy(
                busyQueue: .tab,
                busySteer: .enter,
                mainComposerMarkers: [
                    "›", "❯", "? for shortcuts", "to queue message", "esc to interrupt", "context left",
                ],
                overlayMarkers: []
            )
        case "traecli":
            return AgentInteractiveInputPolicy(
                busyQueue: .tab,
                busySteer: .enter,
                mainComposerMarkers: [
                    "›", "❯", "? for shortcuts", "to queue message", "esc to interrupt", "context left",
                ],
                overlayMarkers: []
            )
        case "claude":
            return AgentInteractiveInputPolicy(
                busyQueue: .enter,
                busySteer: .none,
                mainComposerMarkers: [
                    "❯", "? for shortcuts", "shift+tab", "esc to interrupt", "ctrl+c",
                ],
                overlayMarkers: []
            )
        case "cursor":
            return AgentInteractiveInputPolicy(
                busyQueue: .hostQueue,
                busySteer: .none,
                mainComposerMarkers: [
                    "❯", "›", "@ to mention", "add context", "? for shortcuts",
                ],
                overlayMarkers: []
            )
        case "gemini":
            return AgentInteractiveInputPolicy(
                busyQueue: .hostQueue,
                busySteer: .none,
                mainComposerMarkers: [
                    "❯", "›", "type your message", "? for shortcuts", "esc to cancel",
                ],
                overlayMarkers: []
            )
        case "opencode":
            return AgentInteractiveInputPolicy(
                busyQueue: .hostQueue,
                busySteer: .none,
                mainComposerMarkers: [
                    "❯", "›", "ask anything", "ctrl+p", "? for shortcuts",
                ],
                overlayMarkers: []
            )
        default:
            return AgentInteractiveInputPolicy(
                busyQueue: .hostQueue,
                busySteer: .none,
                mainComposerMarkers: Self.defaultMainComposerMarkers,
                overlayMarkers: []
            )
        }
    }
}

/// Thread-safe runtime registry populated from `AgentCapabilityStore` so both
/// `AdeckCore` / `AdeckHUD` (`ChannelCoordinator`) and the macOS app read the
/// exact same manifest-backed `AgentInteractiveInputPolicy`.
public enum AgentInteractiveInputPolicyRegistry {
    private static let lock = NSLock()
    private static var overrides: [String: AgentInteractiveInputPolicy] = [:]

    public static func replaceAll(_ entries: [String: AgentInteractiveInputPolicy]) {
        var normalized: [String: AgentInteractiveInputPolicy] = [:]
        normalized.reserveCapacity(entries.count)
        for (rawID, policy) in entries {
            normalized[AgentInteractiveInputPolicy.normalizedAgentID(rawID)] = policy
        }
        lock.withLock {
            overrides = normalized
        }
    }

    public static func policy(for rawAgentID: String) -> AgentInteractiveInputPolicy {
        let key = AgentInteractiveInputPolicy.normalizedAgentID(rawAgentID)
        let registered = lock.withLock { overrides[key] }
        return registered ?? AgentInteractiveInputPolicy.defaultPolicy(for: key)
    }
}

// MARK: - 4-Layer Terminal Input Guard

/// Why a message cannot be safely injected into the live Agent PTY right now
/// and must be staged in the Mac Host queue instead.
public enum TerminalInputBlockReason: String, Codable, Sendable, Equatable {
    /// A TUI overlay/modal (such as `/tasks`, `/model`, `/diff`, `/config`, `/help`) is open.
    case overlayOpen = "overlay_open"
    /// An interactive approval, question wizard, trust, or login prompt is active.
    case interactivePrompt = "interactive_prompt"
    /// The bottom of the terminal viewport does not show the Agent's main prompt composer.
    case notAtMainComposer = "not_at_main_composer"
    /// The user has unsent non-placeholder draft text in the terminal's own prompt line.
    case userDraftPresent = "user_draft_present"
    /// The Agent is busy and configured with `busyQueue = host_queue`.
    case agentBusyHostQueue = "agent_busy_host_queue"
    /// The Agent is still starting up (pending initial launch task).
    case pendingLaunch = "pending_launch"

    /// Whether offering an explicit user-confirmed "Dismiss overlay (Esc) & send"
    /// action is safe and appropriate.
    public var canDismissWithEscape: Bool {
        switch self {
        case .overlayOpen, .notAtMainComposer:
            return true
        case .interactivePrompt, .userDraftPresent, .agentBusyHostQueue, .pendingLaunch:
            return false
        }
    }
}

public enum TerminalInputReadiness: Equatable, Sendable {
    case ready
    case blocked(TerminalInputBlockReason, detail: String?)
}

/// Pure, data-driven screen perception guard preventing blind keystroke injection
/// into TUI overlays (like `/tasks`), interactive prompts, or user-typed drafts.
public enum TerminalInputGuard {
    /// Footer/header markers indicating a modal panel or sub-view is open instead
    /// of the main prompt composer. Deliberately excludes normal main-composer
    /// status hints such as `esc to interrupt` and `esc to cancel`.
    private static let universalOverlayMarkers: [String] = [
        "esc to close",
        "esc to go back",
        "esc to dismiss",
        "esc to exit",
        "esc: close",
        "esc: back",
        "press esc to close",
        "press esc to return",
        "press esc to go back",
        "q to quit",
        "q to close",
        "↑↓ to navigate",
        "↑/↓ to navigate",
        "j/k to navigate",
        "enter to select",
        "enter to open",
        "enter to inspect",
        "space to toggle",
        "tab to switch",
        "background tasks",
        "running tasks",
        "artifact review",
        "rewind conversation",
        "select a model",
        "choose a model",
        "keyboard shortcuts",
    ]

    /// Interactive confirmation/menu footer markers that indicate a choice dialog
    /// rather than free-text prompt input.
    private static let interactiveMenuMarkers: [String] = [
        "enter to confirm",
        "tab/enter to confirm",
        "space to select",
        "(y/n)",
        "[y/n]",
        "[y/n/a]",
        "allow once",
        "allow always",
        "deny this",
    ]

    /// Known placeholder strings rendered inside an empty CLI prompt line.
    private static let placeholderPrefixes: [String] = [
        "try \"",
        "type a message",
        "type your message",
        "ask anything",
        "ask a follow-up",
        "add a follow-up",
        "send a message",
        "queue a message",
        "queue follow-up",
        "what would you like",
        "message ",
        "write a prompt",
        "enter to ",
        "tab to ",
        "press enter",
        "use /",
    ]

    private static let promptLeadChars: Set<Character> = ["❯", "›"]
    private static let boxBorderChars: Set<Character> = ["│", "┃", "║", "|", "╭", "╰", "├", "└"]

    /// Layer 1 + Layer 2 readiness gate evaluated immediately before injecting
    /// any text or keystrokes into a live Agent surface.
    public static func assessReadiness(
        viewportText: String?,
        policy: AgentInteractiveInputPolicy,
        agentStatus: AgentStatus,
        hasActiveHookPrompt: Bool
    ) -> TerminalInputReadiness {
        // Layer 1: Hook & lifecycle hard guard.
        if hasActiveHookPrompt || agentStatus == .waitingApproval || agentStatus == .waitingQuestion {
            return .blocked(.interactivePrompt, detail: "Waiting for approval or question response")
        }

        // If screen capture is unavailable (e.g. headless remote host), fall back
        // gracefully to hook status checks only.
        guard let rawViewport = viewportText else {
            return .ready
        }

        let lines = nonEmptyTrimmedLines(from: rawViewport)
        guard !lines.isEmpty else {
            return .blocked(.notAtMainComposer, detail: "Terminal screen is empty")
        }

        // Layer 2a: Blacklist — blocking prompts recognized by TerminalScreenClassifier.
        let classifierResult = TerminalScreenClassifier.assess(screenText: rawViewport)
        if classifierResult.isPrompt {
            return .blocked(.interactivePrompt, detail: "Interactive confirmation prompt is open")
        }

        let bottomWindow = Array(lines.suffix(12))
        let bottomText = bottomWindow.joined(separator: "\n").lowercased()
        let footerWindow = Array(lines.suffix(6))
        let footerText = footerWindow.joined(separator: "\n").lowercased()

        // Layer 2b: Blacklist — interactive choice/approval menu footer.
        if interactiveMenuMarkers.contains(where: { footerText.contains($0) }) {
            return .blocked(.interactivePrompt, detail: "Interactive choice menu is open")
        }

        // Layer 2c: Blacklist — modal/overlay panels (e.g. /tasks, /model, /diff, /help).
        let overlayMarkers = universalOverlayMarkers + policy.overlayMarkers.map { $0.lowercased() }
        if let hit = overlayMarkers.first(where: { bottomText.contains($0) }) {
            return .blocked(.overlayOpen, detail: "Terminal overlay is open (\(hit))")
        }

        // Layer 2d: Whitelist — require visible main composer markers near the bottom.
        let whitelist = policy.mainComposerMarkers.isEmpty
            ? AgentInteractiveInputPolicy.defaultMainComposerMarkers
            : policy.mainComposerMarkers
        let hasMainComposer = whitelist.contains { marker in
            let needle = marker.lowercased()
            return !needle.isEmpty && bottomText.contains(needle)
        }
        if !hasMainComposer {
            return .blocked(.notAtMainComposer, detail: "Main prompt input is not visible")
        }

        // Layer 2e: User draft protection — check if the prompt input line already
        // contains non-placeholder text typed manually in the terminal.
        if let draft = extractUncommittedTerminalDraft(from: bottomWindow) {
            return .blocked(.userDraftPresent, detail: "Unsent draft in terminal: \(draft.prefix(40))")
        }

        return .ready
    }

    /// Layer 4 post-send verification: inspects the bottom viewport after sending
    /// the submit key (`Enter` / `Tab` / `Alt+M`) to detect whether the pasted text
    /// is still sitting unsubmitted in the prompt line (indicating a swallowed key).
    public static func didSubmitConsumeText(
        afterViewport: String?,
        submittedText: String
    ) -> Bool {
        guard let afterViewport else { return true }
        let probe = submittedText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        guard probe.count >= 2 else { return true }

        let probePrefix = String(probe.prefix(24)).lowercased()
        let bottomLines = Array(nonEmptyTrimmedLines(from: afterViewport).suffix(8))
        guard let promptDraft = extractPromptLineRemainder(from: bottomLines) else {
            return true
        }
        let loweredDraft = promptDraft.lowercased()
        // If the active prompt input line itself still begins with the text we
        // just pasted, the submit key was not consumed by the TUI.
        return !loweredDraft.hasPrefix(probePrefix)
    }

    // MARK: - Helpers

    private static func nonEmptyTrimmedLines(from text: String) -> [String] {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Returns the raw text following the bottom-most prompt cursor (`❯` or `›`)
    /// in the bottom viewport window, stripping leading box borders and any
    /// right-aligned status column separated by >= 4 spaces.
    private static func extractPromptLineRemainder(from bottomLines: [String]) -> String? {
        for rawLine in bottomLines.reversed() {
            var line = rawLine
            while let first = line.first, boxBorderChars.contains(first) || first.isWhitespace {
                line.removeFirst()
            }
            guard let first = line.first, promptLeadChars.contains(first) else { continue }
            var remainder = String(line.dropFirst())
            // Strip trailing box border if the composer is framed.
            while let last = remainder.last, boxBorderChars.contains(last) || last.isWhitespace {
                remainder.removeLast()
            }
            // Strip right-aligned status text (e.g. `❯                  auto · model`).
            if let gap = remainder.range(of: "    ") {
                remainder = String(remainder[..<gap.lowerBound])
            }
            return remainder.trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private static func extractUncommittedTerminalDraft(from bottomLines: [String]) -> String? {
        guard let remainder = extractPromptLineRemainder(from: bottomLines),
              !remainder.isEmpty else {
            return nil
        }
        let lowered = remainder.lowercased()
        // Ignore pure cursor blocks or decorative characters.
        if remainder.allSatisfy({ $0 == "█" || $0 == "▏" || $0 == "▎" || $0 == "▌" || $0 == "_" || $0.isWhitespace }) {
            return nil
        }
        if placeholderPrefixes.contains(where: { lowered.hasPrefix($0) }) {
            return nil
        }
        return remainder
    }
}
