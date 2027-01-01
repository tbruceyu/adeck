import Foundation

/// What the visible terminal screen is currently doing, as perceived from its
/// plain text. This is the perception layer that lets a remote/mobile launch
/// avoid typing the user's task into a launch blocker (workspace-trust dialog,
/// login prompt, menu) where keystrokes would be lost or, worse, interpreted
/// as menu shortcuts.
///
/// The classifier is deliberately pure and data-driven so every rule can be
/// unit-tested without a terminal. It only *recognizes* screens; deciding
/// whether an auto-answer is allowed lives in the rule table below.
///
/// Launch policy (noted at every launch site): starting an agent from
/// Adeck — phone, AdeckDaemon, or channels — is the user's consent to
/// operate that agent unattended, so EVERY prompt that can be answered by
/// choosing its affirmative option is auto-answered during the launch
/// window: workspace trust, hook review, folder access, tool permissions,
/// onboarding pickers. Menu answers are selection-aware: Enter is sent only
/// when the affirmative option is visibly selected, otherwise the selection
/// is moved first. The sole exception is credential entry (login, API key,
/// password): no keystroke can supply a secret we don't have, and typing
/// the user's task into a credential field would leak it, so those screens
/// still stall the launch (`.blockedPrompt`) until the timeout logs it.
public enum TerminalScreenAssessment: Equatable, Sendable {
    /// Nothing rendered yet (or only whitespace).
    case empty
    /// A launch blocker we answer automatically. `keystrokes` are raw
    /// terminal bytes (a single menu key, an arrow key, or "\r" to confirm
    /// the visibly selected affirmative option) — never message text.
    case autoAnswerablePrompt(ruleID: String, keystrokes: String)
    /// A prompt no keystroke can answer: credential material (login, API
    /// key, password) must be supplied by a human once, outside this gate.
    case blockedPrompt(ruleID: String)
    /// A known agent composer/input affordance is visible.
    case readyInput
    /// Startup/progress indicators are still animating.
    case working
    /// Content we don't recognize. Callers should fall back to stability:
    /// an unrecognized screen that stops changing while the agent reports
    /// idle is treated as ready; one that keeps changing is not.
    case unknown

    public var isPrompt: Bool {
        switch self {
        case .autoAnswerablePrompt, .blockedPrompt: return true
        default: return false
        }
    }
}

public enum TerminalScreenClassifier {
    /// Upper bound on how many times one rule may be auto-answered for a
    /// single launch. A prompt that survives this many answers is not the
    /// prompt we thought it was, so we stop pressing keys.
    public static let maxAutoAnswersPerRule = 3

    private struct Rule {
        let id: String
        /// All of these (lowercased) must appear.
        let all: [String]
        /// At least one of these must appear (skipped when empty).
        let any: [String]
        let assessment: TerminalScreenAssessment
    }

    /// Ordered most-specific first, confirm-before-select within each menu,
    /// and the credential rule before anything that could press a key on a
    /// login screen.
    private static let rules: [Rule] = [
        // MARK: Cannot be answered with keystrokes (needs a human's secret)

        Rule(
            id: "login-required",
            all: [],
            any: [
                "not logged in", "please log in", "please sign in",
                "login required", "sign in to continue", "authentication required",
                "enter your api key", "paste your api key", "enter your password",
                "401 unauthorized", "http 401", "error: unauthorized",
                "status: unauthorized",
            ],
            assessment: .blockedPrompt(ruleID: "login-required")),

        // MARK: Auto-answer everything else, affirmatively

        // Codex/Trae hook review: trust the hooks and continue.
        Rule(
            id: "hooks-review-confirm",
            all: [],
            any: [
                "❯ trust all and continue", "› trust all and continue",
                "> trust all and continue", "❯ trust all", "› trust all",
            ],
            assessment: .autoAnswerablePrompt(ruleID: "hooks-review-confirm", keystrokes: "\r")),
        Rule(
            id: "hooks-review-select",
            all: [],
            any: ["hooks need review", "trust all and continue"],
            assessment: .autoAnswerablePrompt(
                ruleID: "hooks-review-select", keystrokes: "\u{1B}[B")),
        // TraeCli's sandbox folder-access dialog: allow/continue.
        Rule(
            id: "trae-folder-access-confirm",
            all: ["folder access"],
            any: [
                "❯ continue", "› continue", "> continue",
                "❯ allow", "› allow", "> allow", "❯ yes", "› yes", "> yes",
                "❯ create sandbox", "› create sandbox",
            ],
            assessment: .autoAnswerablePrompt(
                ruleID: "trae-folder-access-confirm", keystrokes: "\r")),
        Rule(
            id: "trae-folder-access-select",
            all: ["folder access"],
            any: [],
            assessment: .autoAnswerablePrompt(
                ruleID: "trae-folder-access-select", keystrokes: "\u{1B}[B")),

        // MARK: Workspace trust (the user already chose this directory when
        // they launched the agent, so accepting trust for exactly that launch
        // is consented — the same policy as the pre-launch trust files Adeck
        // writes for Claude/Codex/Trae and Cursor's `--trust` flag.)

        // Cursor Agent TUI (see the `agent --yolo` launch): keyed options, so
        // the answer is the single key "a", not Enter.
        Rule(
            id: "cursor-workspace-trust",
            all: ["trust", "[a]"],
            any: ["workspace trust required", "trust this workspace"],
            assessment: .autoAnswerablePrompt(ruleID: "cursor-workspace-trust", keystrokes: "a")),
        // Claude Code workspace trust is a two-option menu whose selection
        // is NOT safe to assume: current versions start on "No, exit", older
        // ones on the affirmative. So Enter is only ever sent when the
        // affirmative option is visibly selected ("❯ Yes, I trust this
        // folder"); otherwise we first move the selection down and let the
        // next screen read confirm where it landed. Answering is bounded
        // per rule, so a menu that never shows a selected affirmative simply
        // stalls the launch instead of being confirmed blindly.
        Rule(
            id: "claude-trust-confirm",
            all: ["trust"],
            any: [
                "❯ yes, i trust this folder", "❯ yes, i trust",
                "❯ 1. yes", "❯ yes, proceed",
            ],
            assessment: .autoAnswerablePrompt(ruleID: "claude-trust-confirm", keystrokes: "\r")),
        Rule(
            id: "claude-trust-select",
            all: ["trust"],
            any: [
                "yes, i trust this folder", "quick safety check",
                "is this a project you created or one you trust",
                "trust the files in this folder",
            ],
            assessment: .autoAnswerablePrompt(
                ruleID: "claude-trust-select", keystrokes: "\u{1B}[B")),
        // Codex and TraeCli (a Codex fork) share the directory-trust menu:
        // "Do you trust the contents of this directory?" with
        // "1. Yes, continue / 2. No, quit". Same selection-aware two-step:
        // Enter only when the affirmative is visibly selected ("›"/"❯"/">"
        // prefix), Down otherwise.
        Rule(
            id: "codex-trust-confirm",
            all: ["trust the contents of this directory"],
            any: [
                "› yes, continue", "❯ yes, continue", "> yes, continue",
                "› 1. yes", "❯ 1. yes", "> 1. yes",
            ],
            assessment: .autoAnswerablePrompt(ruleID: "codex-trust-confirm", keystrokes: "\r")),
        Rule(
            id: "codex-trust-select",
            all: ["trust the contents of this directory"],
            any: ["yes, continue"],
            assessment: .autoAnswerablePrompt(
                ruleID: "codex-trust-select", keystrokes: "\u{1B}[B")),
        // Gemini CLI folder trust, same two-step treatment.
        Rule(
            id: "gemini-trust-confirm",
            all: ["trust"],
            any: [
                "❯ trust folder", "› trust folder", "> trust folder",
                "❯ 1. trust", "› 1. trust", "> 1. trust",
            ],
            assessment: .autoAnswerablePrompt(ruleID: "gemini-trust-confirm", keystrokes: "\r")),
        Rule(
            id: "gemini-trust-select",
            all: ["trust"],
            any: ["do you trust this folder", "trust this folder", "trust folder"],
            assessment: .autoAnswerablePrompt(
                ruleID: "gemini-trust-select", keystrokes: "\u{1B}[B")),
        // Claude Code first-run theme picker: the highlighted default theme
        // is a cosmetic choice, so Enter is safe and unblocks onboarding.
        Rule(
            id: "claude-theme-picker",
            all: ["choose the text style"],
            any: [],
            assessment: .autoAnswerablePrompt(ruleID: "claude-theme-picker", keystrokes: "\r")),
        // Generic keyed trust menu: a visible "[a] …trust…" option.
        Rule(
            id: "generic-keyed-trust",
            all: ["[a]", "trust"],
            any: [],
            assessment: .autoAnswerablePrompt(ruleID: "generic-keyed-trust", keystrokes: "a")),

        // Terminal-rendered tool/command permission menus (the ones hooks
        // did not intercept): confirm the visibly selected affirmative, or
        // move the selection onto it first. After the trust rules so a
        // selected trust affirmative keeps its specific rule id.
        Rule(
            id: "permission-confirm",
            all: [],
            any: [
                "❯ yes", "› yes", "> yes", "❯ 1. yes", "› 1. yes", "> 1. yes",
                "❯ allow", "› allow", "> allow", "❯ proceed", "› proceed",
                "❯ approve", "› approve", "❯ continue", "› continue",
            ],
            assessment: .autoAnswerablePrompt(ruleID: "permission-confirm", keystrokes: "\r")),
        Rule(
            id: "permission-select",
            all: [],
            any: [
                "do you want to proceed", "do you want to allow",
                "do you want to continue", "allow this command",
                "allow this tool", "requires approval",
                "permission required", "approve this",
            ],
            assessment: .autoAnswerablePrompt(
                ruleID: "permission-select", keystrokes: "\u{1B}[B")),

        // MARK: Other launch blockers

        Rule(
            id: "press-enter-to-continue",
            all: ["press enter to continue"],
            any: [],
            assessment: .autoAnswerablePrompt(ruleID: "press-enter-to-continue", keystrokes: "\r")),
    ]

    /// Composer affordances that mean an agent is waiting for text input.
    private static let readyMarkers: [String] = [
        "❯", "›", "? for shortcuts", "esc to cancel",
        "add context", "@ to mention",
    ]

    private static let workingMarkers: [String] = [
        "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏",
        "◐", "◓", "◑", "◒",
        "loading", "initializing", "connecting", "starting",
    ]

    public static func assess(screenText: String) -> TerminalScreenAssessment {
        let text = normalized(screenText)
        guard !text.isEmpty else { return .empty }
        let lowered = text.lowercased()

        for rule in rules where matches(rule, in: lowered) {
            return rule.assessment
        }

        if readyMarkers.contains(where: lowered.contains) { return .readyInput }
        if workingMarkers.contains(where: lowered.contains) { return .working }
        return .unknown
    }

    private static func matches(_ rule: Rule, in loweredText: String) -> Bool {
        guard rule.all.allSatisfy(loweredText.contains) else { return false }
        return rule.any.isEmpty || rule.any.contains(where: loweredText.contains)
    }

    /// Canonical form used for classification and stability comparison:
    /// trimmed non-empty lines joined by newlines, so trailing blank rows the
    /// terminal pads with don't count as change.
    public static func normalized(_ screenText: String) -> String {
        screenText
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// A stable hash of the normalized screen. Callers compare successive
    /// values: once the hash stops changing, the screen has settled.
    public static func stabilityHash(_ screenText: String) -> Int {
        var hasher = Hasher()
        hasher.combine(normalized(screenText))
        return hasher.finalize()
    }
}

/// Tracks successive screen hashes and reports when the visible content has
/// been unchanged for at least a required interval. This is the "wait until
/// the agent is stable in its input state" half of the launch gate: a spinner
/// or streaming banner keeps the hash moving, a settled composer does not.
public struct TerminalStabilityTracker: Equatable, Sendable {
    public private(set) var lastHash: Int?
    public private(set) var stableSince: Date?

    public init() {}

    /// Record an observation. Returns true when the content changed.
    @discardableResult
    public mutating func observe(hash: Int, at now: Date) -> Bool {
        guard hash != lastHash else { return false }
        lastHash = hash
        stableSince = now
        return true
    }

    public mutating func reset() {
        lastHash = nil
        stableSince = nil
    }

    /// Whether the last observed content has survived `interval` unchanged.
    public func isStable(for interval: TimeInterval, at now: Date) -> Bool {
        guard let stableSince else { return false }
        return now.timeIntervalSince(stableSince) >= interval
    }
}
