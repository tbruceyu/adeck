import AppKit
import AdeckCore
import AdeckHUD
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Live session state observed by `AgentSessionDetailView` for its bottom composer.
struct AgentDrawerLiveState: Equatable {
    let status: AgentStatus
    let liveModel: String?
    let permissionMode: String?
    let waitingDetail: String?

    init(
        status: AgentStatus,
        liveModel: String?,
        permissionMode: String? = nil,
        waitingDetail: String? = nil
    ) {
        self.status = status
        self.liveModel = liveModel
        self.permissionMode = permissionMode
        let trimmed = waitingDetail?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.waitingDetail = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    var isBusy: Bool {
        status == .processing || status == .running
    }

    var isWaitingAttention: Bool {
        status == .waitingApproval || status == .waitingQuestion
    }
}

/// Interactive permission / execution mode shown in the composer's Codex-style
/// mode pill (e.g. "Full access", "Plan mode", "Accept edits", "Default permissions").
enum AgentLivePermissionMode: String, CaseIterable, Identifiable, Hashable {
    case defaultMode
    case acceptEdits
    case plan
    case fullAccess
    case readOnly

    var id: String { rawValue }

    init?(rawModeValue: String?) {
        guard let rawModeValue else { return nil }
        switch rawModeValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "default", "ask", "normal", "on-request", "workspace-write", "dontask":
            self = .defaultMode
        case "acceptedits", "accept_edits", "accept-edits", "auto", "autoedit":
            self = .acceptEdits
        case "plan", "planmode", "plan_mode", "plan-mode":
            self = .plan
        case "bypasspermissions", "bypass_permissions", "bypass-permissions",
             "fullaccess", "full_access", "full-access", "danger-full-access", "never":
            self = .fullAccess
        case "readonly", "read_only", "read-only":
            self = .readOnly
        default:
            return nil
        }
    }

    var localizedTitle: String {
        switch self {
        case .defaultMode: return String(localized: "Default permissions")
        case .acceptEdits: return String(localized: "Accept edits")
        case .plan: return String(localized: "Plan mode")
        case .fullAccess: return String(localized: "Full access")
        case .readOnly: return String(localized: "Read only")
        }
    }

    var iconName: String {
        switch self {
        case .defaultMode: return "shield"
        case .acceptEdits: return "checkmark.shield"
        case .plan: return "map"
        case .fullAccess: return "exclamationmark.shield"
        case .readOnly: return "eye"
        }
    }

    var isWarningTint: Bool {
        self == .fullAccess
    }

    var traecliPermissionsArgument: String? {
        switch self {
        case .defaultMode: return "default"
        case .acceptEdits: return "auto"
        case .fullAccess: return "full-access"
        case .readOnly: return "read-only"
        case .plan: return nil
        }
    }

    static func selectableModes(for agentID: String) -> [AgentLivePermissionMode] {
        switch AgentComposerCapabilities.forAgent(agentID).modeSwitching {
        case let .shiftTabCycle(modes, _), let .traecliDirectPermissions(modes):
            return modes
        case .codexPlanAndPermissions:
            return [.plan]
        case .unsupported:
            return []
        }
    }

    /// Detects the active mode rendered in the live terminal status/footer area
    /// (for example Claude Code's `bypass permissions on`, `plan mode on`,
    /// `accept edits on`, Codex's `YOLO mode` / `full access` / `read-only`,
    /// TraeCLI's `Workspace Edit` / `Auto Mode` / `Full Access` / `Plan on`, or
    /// Agy's `auto ·` / `plan ·` / `accept-edits ·` status footer).
    static func detectFromViewport(_ viewportText: String) -> AgentLivePermissionMode? {
        detectFromViewport(viewportText, explicitOnly: false)
    }

    /// Pass `explicitOnly: true` when using viewport detection to override an
    /// explicit startup argv flag so the weak `? for shortcuts` default fallback
    /// never clears a live CLI's startup permission flag.
    static func detectFromViewport(
        _ viewportText: String,
        explicitOnly: Bool
    ) -> AgentLivePermissionMode? {
        let nonEmptyLines = viewportText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard !nonEmptyLines.isEmpty else { return nil }
        let tail = nonEmptyLines.suffix(8).map { $0.lowercased() }

        for line in tail.reversed() {
            let isNumberedChoice = line.contains("1.") || line.contains("2.")
            if line.contains("bypass permissions on")
                || line.contains("danger-full-access")
                || line.contains("permissions: yolo mode") {
                return .fullAccess
            }
            if line.contains("plan mode on")
                || line.contains("⏸ plan mode")
                || line.contains("plan on⏸")
                || (line.contains("plan on") && line.contains("shift+tab"))
                || matchesAgyFooterModeToken(line, modeToken: "plan") {
                return .plan
            }
            if line.contains("accept edits on")
                || (line.contains("auto mode") && !isNumberedChoice)
                || matchesAgyFooterModeToken(line, modeToken: "accept-edits")
                || matchesAgyFooterModeToken(line, modeToken: "accept edits") {
                return .acceptEdits
            }
            if line.contains("full access") && !isNumberedChoice {
                return .fullAccess
            }
            if (line.contains("read-only") || line.contains("read only")) && !isNumberedChoice {
                return .readOnly
            }
            if line.contains("workspace edit") && !isNumberedChoice {
                return .defaultMode
            }
            if matchesAgyFooterModeToken(line, modeToken: "auto") {
                return .defaultMode
            }
        }

        // Claude Code hides the mode banner when in Default mode while still
        // showing its prompt input bar or shift+tab hint.
        if !explicitOnly,
           tail.contains(where: { $0.contains("shift+tab to cycle") || $0.contains("? for shortcuts") }) {
            return .defaultMode
        }

        return nil
    }

    /// Matches Agy's bottom-right status strip tokens such as
    /// `? for shortcuts   auto · Gemini 4 Neon · high` or `plan · Gemini 4 Neon · high`.
    private static func matchesAgyFooterModeToken(_ lowercasedLine: String, modeToken: String) -> Bool {
        let needle = "\(modeToken) ·"
        guard let range = lowercasedLine.range(of: needle) else { return false }
        if range.lowerBound == lowercasedLine.startIndex {
            return true
        }
        let preceding = lowercasedLine[lowercasedLine.index(before: range.lowerBound)]
        return preceding.isWhitespace || preceding == "·" || preceding == "|"
    }
}

/// Explicit per-agent composer capability matrix. Controls whose underlying CLI
/// does not support a reliable runtime command are hidden instead of showing
/// broken or misleading UI.
struct AgentComposerCapabilities: Equatable {
    enum ModelSwitching: Equatable {
        case searchableCatalog
        case terminalPickerOnly(command: String)
        case unsupported
    }

    enum EffortSwitching: Equatable {
        case directEffortCommand
        case modelReasoningFlag
        case unsupported
    }

    enum ModeSwitching: Equatable {
        case shiftTabCycle(modes: [AgentLivePermissionMode], planSlashFallback: Bool)
        case codexPlanAndPermissions
        case traecliDirectPermissions(modes: [AgentLivePermissionMode])
        case unsupported
    }

    let modelSwitching: ModelSwitching
    let effortSwitching: EffortSwitching
    let modeSwitching: ModeSwitching
    let skillPrefix: String?
    /// Built-in slash command for context compaction when fully supported by the CLI.
    let compactCommand: String?

    static func forAgent(_ rawID: String) -> AgentComposerCapabilities {
        switch AgentLiveModelCatalogLoader.normalizedID(rawID) {
        case "claude":
            return AgentComposerCapabilities(
                modelSwitching: .searchableCatalog,
                effortSwitching: .directEffortCommand,
                modeSwitching: .shiftTabCycle(
                    modes: [.defaultMode, .acceptEdits, .plan, .fullAccess],
                    planSlashFallback: true
                ),
                skillPrefix: "/",
                compactCommand: "/compact"
            )
        case "codex":
            return AgentComposerCapabilities(
                modelSwitching: .searchableCatalog,
                effortSwitching: .modelReasoningFlag,
                modeSwitching: .codexPlanAndPermissions,
                skillPrefix: "$",
                compactCommand: "/compact"
            )
        case "traecli", "traex":
            return AgentComposerCapabilities(
                modelSwitching: .searchableCatalog,
                effortSwitching: .modelReasoningFlag,
                modeSwitching: .traecliDirectPermissions(
                    modes: [.defaultMode, .acceptEdits, .plan, .fullAccess, .readOnly]
                ),
                skillPrefix: "/",
                compactCommand: "/compact"
            )
        case "cursor", "cursor-cli":
            return AgentComposerCapabilities(
                modelSwitching: .terminalPickerOnly(command: "/model"),
                effortSwitching: .unsupported,
                modeSwitching: .unsupported,
                skillPrefix: "/",
                compactCommand: nil
            )
        case "agy", "google-antigravity", "antigravity-cli":
            return AgentComposerCapabilities(
                modelSwitching: .terminalPickerOnly(command: "/model"),
                effortSwitching: .unsupported,
                modeSwitching: .shiftTabCycle(
                    modes: [.defaultMode, .acceptEdits, .plan],
                    planSlashFallback: true
                ),
                skillPrefix: "/",
                compactCommand: "/compact"
            )
        case "gemini":
            return AgentComposerCapabilities(
                modelSwitching: .unsupported,
                effortSwitching: .unsupported,
                modeSwitching: .unsupported,
                skillPrefix: nil,
                compactCommand: "/compact"
            )
        default:
            return AgentComposerCapabilities(
                modelSwitching: .unsupported,
                effortSwitching: .unsupported,
                modeSwitching: .unsupported,
                skillPrefix: nil,
                compactCommand: nil
            )
        }
    }
}

/// Interactive confirmation or choice prompt currently displayed in the live
/// terminal viewport (for example Antigravity's `ask_question` picker, Claude
/// Code's `AskUserQuestion` / "Switch model?" dialog, or a tool approval menu).
/// Layered `Esc` coordinator shared between `AgentSessionDetailView`'s
/// `AgentSessionDrawerFocusBridge` and `AgentDrawerComposerView` so `Esc`
/// dismisses the deepest interactive prompt layer first (interrupt confirmation
/// -> inline Write-in input -> Review view -> custom model input) without
/// accidentally interrupting the session or closing Visual Agent mode.
@MainActor
final class AgentComposerEscapeCoordinator {
    var handleEscape: (() -> Bool)?
}

struct AgentTerminalPrompt: Equatable {
    struct Option: Identifiable, Equatable {
        let id: Int
        let number: Int
        let label: String
        let detail: String?
        let isSelected: Bool
        let opensFreeTextInput: Bool
        let isChecked: Bool?

        init(
            id: Int,
            number: Int,
            label: String,
            detail: String? = nil,
            isSelected: Bool,
            opensFreeTextInput: Bool,
            isChecked: Bool? = nil
        ) {
            self.id = id
            self.number = number
            self.label = label
            self.detail = detail
            self.isSelected = isSelected
            self.opensFreeTextInput = opensFreeTextInput
            self.isChecked = isChecked
        }
    }

    struct QuestionProgress: Equatable {
        let current: Int
        let total: Int
    }

    struct NavigationHints: Equatable {
        var canGoPrevious: Bool = false
        var canGoNext: Bool = false
        var canReview: Bool = false
        var isMultiSelect: Bool = false
        var escapeSkipsQuestion: Bool = false
    }

    enum Kind: Equatable {
        case numberedChoice(options: [Option], selectedIndex: Int)
        case yesNo(defaultYes: Bool)
        case review(summaryLines: [String], canSubmitAll: Bool, exitUsesCtrlR: Bool)
    }

    let title: String
    let details: [String]
    let kind: Kind
    let footerHint: String
    let canCancelWithEscape: Bool
    let navigationHints: NavigationHints
    let questionProgress: QuestionProgress?

    init(
        title: String,
        details: [String],
        kind: Kind,
        footerHint: String,
        canCancelWithEscape: Bool,
        navigationHints: NavigationHints = .init(),
        questionProgress: QuestionProgress? = nil
    ) {
        self.title = title
        self.details = details
        self.kind = kind
        self.footerHint = footerHint
        self.canCancelWithEscape = canCancelWithEscape
        self.navigationHints = navigationHints
        self.questionProgress = questionProgress
    }
}

/// Parses interactive TUI confirmation dialogs from a terminal viewport text
/// snapshot while rejecting ordinary scrollback and large searchable pickers.
enum AgentTerminalPromptParser {
    private static let cursorCharacters: Set<Character> = ["❯", "›", "▸", ">", "●"]

    /// Action required to auto-confirm a multi-question TUI's final Review/Submit
    /// confirmation screen after all individual questions have been answered.
    enum FinalSubmitAction: Equatable, Sendable {
        /// A Review screen (e.g. Antigravity `[Review]` with `enter Submit All`)
        /// where a single Enter confirms and submits all answers.
        case pressEnter
        /// A numbered confirmation menu (e.g. Claude Code's `Submit` tab showing
        /// `1. Submit answers` / `2. Cancel`) where moving the cursor to
        /// `targetIndex` and pressing Enter submits all answers.
        case selectNumberedOption(targetIndex: Int, currentIndex: Int)
    }

    static func parse(viewportText: String, expectingReview: Bool = false) -> AgentTerminalPrompt? {
        let rawLines = viewportText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { trimTrailingWhitespace($0) }

        guard let lastNonEmpty = rawLines.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return nil
        }

        let lines = Array(rawLines[...lastNonEmpty])

        if let explicitReview = parseReviewPrompt(from: lines, expectingReview: false) {
            return explicitReview
        }
        if let numbered = parseNumberedPrompt(from: lines) {
            return numbered
        }
        if expectingReview, let review = parseReviewPrompt(from: lines, expectingReview: true) {
            return review
        }
        return parseYesNoPrompt(from: lines)
    }

    private static func parseNumberedPrompt(from lines: [String]) -> AgentTerminalPrompt? {
        // Look within the last 6 non-empty lines for an interactive footer hint
        // (Claude statusLine plugins and Antigravity's status bar may render 1-2
        // lines beneath the prompt).
        var nonEmptyIndices: [Int] = []
        for idx in lines.indices.reversed() where !lines[idx].trimmingCharacters(in: .whitespaces).isEmpty {
            nonEmptyIndices.append(idx)
            if nonEmptyIndices.count >= 6 { break }
        }

        guard let primaryMatchOffset = nonEmptyIndices.firstIndex(where: { isConfirmationFooter(lines[$0]) }) else {
            return nil
        }

        var footerIdx = nonEmptyIndices[primaryMatchOffset]
        var footerText = extractFooterHint(from: lines[footerIdx])
        var combinedFooterLower = footerText.lowercased()

        // When a bottom status bar carries a bare "esc to cancel" and the line
        // immediately above carries rich prompt controls (such as Antigravity's
        // "↑/↓ Navigate · → Next · enter Select · esc Skip · ctrl+r Review"),
        // anchor option scanning at the richer key-hint line while merging both
        // footers' escape/navigation hints.
        if primaryMatchOffset + 1 < nonEmptyIndices.count {
            let aboveIdx = nonEmptyIndices[primaryMatchOffset + 1]
            if footerIdx - aboveIdx <= 2, isConfirmationFooter(lines[aboveIdx]) {
                let aboveHint = extractFooterHint(from: lines[aboveIdx])
                footerIdx = aboveIdx
                footerText = aboveHint
                combinedFooterLower = "\(aboveHint.lowercased()) \(combinedFooterLower)"
            }
        }

        let canCancel = combinedFooterLower.contains("esc") || combinedFooterLower.contains("cancel")

        // Scan upward from the footer to collect contiguous numbered options,
        // preserving wrapped multi-line option labels and indented descriptions.
        struct ParsedOptionLine {
            let lineIndex: Int
            let number: Int
            let label: String
            let detail: String?
            let hasCursor: Bool
            let isChecked: Bool?
        }

        var parsedOptions: [ParsedOptionLine] = []
        var pendingContinuations: [ContinuationLine] = []
        var scanIdx = footerIdx - 1
        let minScanIdx = max(0, footerIdx - 40)
        var skippedNonOptionsAfterFooter = 0
        var pendingBlankLines = 0
        var unnumberedCheckboxMode = false

        while scanIdx >= minScanIdx {
            let rawLine = lines[scanIdx]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                if !parsedOptions.isEmpty {
                    if !unnumberedCheckboxMode && parsedOptions.last?.number == 1 { break }
                    pendingBlankLines += 1
                    if pendingBlankLines > 1 { break }
                }
                scanIdx -= 1
                continue
            }

            if isHorizontalDivider(trimmed) {
                break
            }

            // Exclude searchable model pickers (e.g. Claude `/model` list with "↓ 107 more").
            let lower = trimmed.lowercased()
            if lower.contains("search models") || (lower.hasPrefix("↓ ") && lower.contains(" more")) {
                return nil
            }

            if !unnumberedCheckboxMode, let parsed = parseOptionLine(rawLine) {
                if let lastOption = parsedOptions.last, parsed.number != lastOption.number - 1 {
                    break
                }
                let attached = attachContinuations(
                    baseLabel: parsed.label,
                    labelStartColumn: parsed.labelStartColumn,
                    continuations: Array(pendingContinuations.reversed())
                )
                pendingContinuations.removeAll(keepingCapacity: true)
                pendingBlankLines = 0
                parsedOptions.append(ParsedOptionLine(
                    lineIndex: scanIdx,
                    number: parsed.number,
                    label: attached.label,
                    detail: attached.detail,
                    hasCursor: parsed.hasCursor,
                    isChecked: parsed.isChecked
                ))
                if parsed.number == 1 {
                    break
                }
            } else if (parsedOptions.isEmpty || unnumberedCheckboxMode),
                      let checkboxParsed = parseUnnumberedCheckboxOptionLine(rawLine) {
                // Cursor CLI `ask-question-form.tsx` renders options as unnumbered
                // checkbox rows (`› [ ] Option`, `  [x] Option`, `  [ ] Other: (type to answer)`).
                unnumberedCheckboxMode = true
                let attached = attachContinuations(
                    baseLabel: checkboxParsed.label,
                    labelStartColumn: checkboxParsed.labelStartColumn,
                    continuations: Array(pendingContinuations.reversed())
                )
                pendingContinuations.removeAll(keepingCapacity: true)
                pendingBlankLines = 0
                parsedOptions.append(ParsedOptionLine(
                    lineIndex: scanIdx,
                    number: 0,
                    label: attached.label,
                    detail: attached.detail,
                    hasCursor: checkboxParsed.hasCursor,
                    isChecked: checkboxParsed.isChecked
                ))
            } else if !parsedOptions.isEmpty {
                // In unnumbered checkbox mode, a numbered question line like
                // `1. Which platforms? (multi-select)` belongs to the header, not an option.
                if unnumberedCheckboxMode && parseOptionLine(rawLine) != nil {
                    break
                }
                // Only lines between option N and option N-1 can be continuations
                // or indented descriptions of option N-1.
                if (!unnumberedCheckboxMode && parsedOptions.last?.number == 1)
                    || pendingContinuations.count >= 6
                    || isQuestionHeaderLine(trimmed)
                    || isConfirmationFooter(rawLine) {
                    break
                }
                pendingContinuations.append(ContinuationLine(
                    text: trimmed,
                    indent: leadingSpacesCount(rawLine)
                ))
            } else {
                // Before we find the last option, accept indented wrapped lines
                // belonging to that last option, or up to 2 hint lines above footer.
                if isConfirmationFooter(rawLine) {
                    pendingContinuations.removeAll(keepingCapacity: true)
                    skippedNonOptionsAfterFooter += 1
                    if skippedNonOptionsAfterFooter > 2 { break }
                } else {
                    let indent = leadingSpacesCount(rawLine)
                    if indent >= 2 && pendingContinuations.count < 5 && !isQuestionHeaderLine(trimmed) {
                        pendingContinuations.append(ContinuationLine(text: trimmed, indent: indent))
                    } else {
                        pendingContinuations.removeAll(keepingCapacity: true)
                        skippedNonOptionsAfterFooter += 1
                        if skippedNonOptionsAfterFooter > 2 { break }
                    }
                }
            }
            scanIdx -= 1
        }

        guard parsedOptions.count >= 2 && parsedOptions.count <= 8 else { return nil }
        parsedOptions.reverse()

        if unnumberedCheckboxMode {
            parsedOptions = parsedOptions.enumerated().map { idx, item in
                ParsedOptionLine(
                    lineIndex: item.lineIndex,
                    number: idx + 1,
                    label: item.label,
                    detail: item.detail,
                    hasCursor: item.hasCursor,
                    isChecked: item.isChecked
                )
            }
        } else {
            // Require sequential numbering starting at 1.
            for (idx, item) in parsedOptions.enumerated() where item.number != idx + 1 {
                return nil
            }
        }

        let cursorMatches = parsedOptions.enumerated().filter { $0.element.hasCursor }
        let selectedIndex: Int
        if cursorMatches.count == 1 {
            selectedIndex = cursorMatches[0].offset
        } else if cursorMatches.isEmpty,
                  combinedFooterLower.contains("enter to confirm")
                    || combinedFooterLower.contains("esc to cancel")
                    || combinedFooterLower.contains("esc to skip")
                    || combinedFooterLower.contains("esc to dismiss")
                    || combinedFooterLower.contains("enter select")
                    || combinedFooterLower.contains("enter to select")
                    || combinedFooterLower.contains("enter submit")
                    || combinedFooterLower.contains("enter to submit")
                    || combinedFooterLower.contains("enter next/submit")
                    || combinedFooterLower.contains("to submit answer")
                    || combinedFooterLower.contains("to submit all") {
            selectedIndex = 0
        } else {
            return nil
        }

        // Collect title & explanatory lines above Option 1 until hitting a
        // horizontal divider or moving beyond a reasonable dialog block.
        let firstOptionLine = parsedOptions[0].lineIndex
        var rawHeaderLines: [(lineIndex: Int, text: String)] = []
        var headerIdx = firstOptionLine - 1
        let minHeaderIdx = max(0, firstOptionLine - 12)

        while headerIdx >= minHeaderIdx {
            let trimmed = lines[headerIdx].trimmingCharacters(in: .whitespaces)
            if isHorizontalDivider(trimmed) {
                break
            }
            if !trimmed.isEmpty {
                let lower = trimmed.lowercased()
                if lower.contains("search models") || lower == "select model" {
                    return nil
                }
                rawHeaderLines.append((headerIdx, trimmed))
            }
            headerIdx -= 1
        }
        rawHeaderLines.reverse()

        // Merge wrapped continuation lines of a "Question N/M: ..." header so
        // narrow terminals still render one unbroken question title.
        var headerLines: [String] = []
        if let first = rawHeaderLines.first, isQuestionHeaderLine(first.text) {
            var mergedTitle = first.text
            var lastIdx = first.lineIndex
            var consumed = 1
            while consumed < rawHeaderLines.count {
                let next = rawHeaderLines[consumed]
                if next.lineIndex == lastIdx + 1 && !isQuestionHeaderLine(next.text) {
                    mergedTitle = joinContinuationText(mergedTitle, next.text)
                    lastIdx = next.lineIndex
                    consumed += 1
                } else {
                    break
                }
            }
            headerLines.append(mergedTitle)
            if consumed < rawHeaderLines.count {
                headerLines.append(contentsOf: rawHeaderLines[consumed...].map(\.text))
            }
        } else {
            headerLines = rawHeaderLines.map(\.text)
        }

        let title = headerLines.first ?? String(localized: "Confirmation Required")
        let details = headerLines.count > 1 ? Array(headerLines.dropFirst()) : []
        let questionProgress = parseQuestionProgress(in: headerLines)
        let hasCheckboxes = parsedOptions.contains { $0.isChecked != nil }
        let headerTextLower = headerLines.joined(separator: " ").lowercased()
        let navigationHints = parseNavigationHints(
            from: combinedFooterLower,
            hasCheckboxes: hasCheckboxes,
            unnumberedCheckboxMode: unnumberedCheckboxMode,
            questionProgress: questionProgress,
            headerTextLower: headerTextLower
        )

        let options = parsedOptions.enumerated().map { idx, item in
            AgentTerminalPrompt.Option(
                id: item.number,
                number: item.number,
                label: item.label,
                detail: item.detail,
                isSelected: idx == selectedIndex,
                opensFreeTextInput: isFreeTextOption(item.label),
                isChecked: item.isChecked
            )
        }

        return AgentTerminalPrompt(
            title: title,
            details: details,
            kind: .numberedChoice(options: options, selectedIndex: selectedIndex),
            footerHint: footerText,
            canCancelWithEscape: canCancel,
            navigationHints: navigationHints,
            questionProgress: questionProgress
        )
    }

    private static func parseReviewPrompt(
        from lines: [String],
        expectingReview: Bool
    ) -> AgentTerminalPrompt? {
        let nonEmptyLines = lines
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !nonEmptyLines.isEmpty else { return nil }

        let tailSlice = Array(nonEmptyLines.suffix(18))
        let tailLower = tailSlice.joined(separator: "\n").lowercased()

        let hasReviewHeader = tailLower.contains("[review]")
            || tailLower.contains("review answers")
            || tailLower.contains("review your answers")
            || tailLower.contains("artifact review")
            || (tailLower.contains("submit with ") && tailLower.contains("unanswered"))
            || tailLower.contains("submit with unanswered questions")
        let hasReviewControl = tailLower.contains("submit all")
            || tailLower.contains("enter submit")
            || tailLower.contains("enter to submit")
            || tailLower.contains("press enter to submit")
            || tailLower.contains("to submit all")
            || tailLower.contains("to submit answer")
            || tailLower.contains("ctrl+r")
            || tailLower.contains("esc back")
            || tailLower.contains("esc close")
            || tailLower.contains("esc return")
            || tailLower.contains("esc to cancel")
            || tailLower.contains("esc to dismiss")

        guard expectingReview || (hasReviewHeader && hasReviewControl) else {
            return nil
        }

        // Extract the dialog block below the last horizontal divider when present.
        let contentStart: Int = {
            if let dividerIdx = lines.lastIndex(where: { isHorizontalDivider($0.trimmingCharacters(in: .whitespaces)) }),
               dividerIdx + 1 < lines.count {
                return dividerIdx + 1
            }
            return max(0, lines.count - 16)
        }()

        let blockLines = lines[contentStart...]
            .map { extractFooterHint(from: $0) }
            .filter { !$0.isEmpty && !isHorizontalDivider($0) }

        let footerHint = blockLines.last(where: { line in
            let lower = line.lowercased()
            return lower.contains("esc") || lower.contains("ctrl+r") || lower.contains("submit")
        }) ?? ""
        let lowerFooter = footerHint.lowercased()
        let blockLower = blockLines.joined(separator: "\n").lowercased()

        let canSubmitAll = blockLower.contains("submit all")
            || lowerFooter.contains("enter submit")
            || lowerFooter.contains("enter to submit")
            || blockLower.contains("press enter to submit")
            || blockLower.contains("to submit all")
            || blockLower.contains("to submit answer")
            || (blockLower.contains("submit with ") && blockLower.contains("unanswered"))
            || blockLower.contains("submit with unanswered questions")

        // Antigravity's `ctrl+r` opens Review as a toggle while its bottom bar
        // still shows `esc to cancel` (which aborts the AskQuestion turn). Only
        // use Esc to exit Review when the Review footer explicitly declares an
        // Esc back/close/return binding without being a bare cancel bar.
        let explicitEscBack = (lowerFooter.contains("esc back")
            || lowerFooter.contains("esc close")
            || lowerFooter.contains("esc return")
            || lowerFooter.contains("esc dismiss"))
            && !lowerFooter.contains("esc to cancel")
        let exitUsesCtrlR = !explicitEscBack

        let summaryLines = blockLines.filter { line in
            let lower = line.lowercased()
            if line == footerHint { return false }
            if lower == "esc to cancel" { return false }
            if isConfirmationFooter(line) && !lower.contains("question") { return false }
            return true
        }

        return AgentTerminalPrompt(
            title: String(localized: "Review Answers"),
            details: [],
            kind: .review(
                summaryLines: Array(summaryLines.prefix(12)),
                canSubmitAll: canSubmitAll,
                exitUsesCtrlR: exitUsesCtrlR
            ),
            footerHint: footerHint,
            canCancelWithEscape: true,
            navigationHints: .init(canReview: true)
        )
    }

    private static func parseQuestionProgress(in lines: [String]) -> AgentTerminalPrompt.QuestionProgress? {
        let pattern = #"(?i)(?:question\s+|\()(\d{1,2})\s*(?:/|of)\s*(\d{1,2})"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        for line in lines {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = regex.firstMatch(in: line, range: range),
                  match.numberOfRanges >= 3,
                  let currentRange = Range(match.range(at: 1), in: line),
                  let totalRange = Range(match.range(at: 2), in: line),
                  let current = Int(line[currentRange]),
                  let total = Int(line[totalRange]),
                  total >= 2, total <= 20,
                  current >= 1, current <= total else {
                continue
            }
            return AgentTerminalPrompt.QuestionProgress(current: current, total: total)
        }
        return nil
    }

    /// Detects whether `viewportText` is showing a final multi-question Review or
    /// Submit confirmation screen (such as Antigravity's `[Review]` with
    /// `enter Submit All` or Claude Code's `Submit` tab with `1. Submit answers`
    /// / `2. Cancel`) and returns the exact keystroke action needed to submit.
    static func finalSubmitAction(in viewportText: String) -> FinalSubmitAction? {
        guard let prompt = parse(viewportText: viewportText) else { return nil }
        switch prompt.kind {
        case .review(_, let canSubmitAll, _):
            return canSubmitAll ? .pressEnter : nil

        case .numberedChoice(let options, let selectedIndex):
            // Never treat an ordinary question page (free-text "Other" / "Type something"
            // option or multi-select checkboxes) as a final submit confirmation screen.
            guard !options.isEmpty,
                  !options.contains(where: \.opensFreeTextInput),
                  !options.contains(where: { $0.isChecked != nil }) else {
                return nil
            }

            let headerLower = ([prompt.title] + prompt.details)
                .joined(separator: " ")
                .lowercased()
            let hasCancelOrBackOption = options.contains { isCancelOrBackOptionLabel($0.label) }
            let isUnansweredConfirmHeader = headerLower.contains("submit with ") && headerLower.contains("unanswered")
                || headerLower.contains("submit with unanswered questions")

            for (idx, option) in options.enumerated() {
                let normalized = normalizeConfirmationOptionLabel(option.label)
                if isExplicitFinalSubmitLabel(normalized) {
                    return .selectNumberedOption(targetIndex: idx, currentIndex: selectedIndex)
                }
                if isUnansweredConfirmHeader,
                   (normalized == "yes" || normalized == "submit" || normalized.hasPrefix("submit")) {
                    return .selectNumberedOption(targetIndex: idx, currentIndex: selectedIndex)
                }
                if isShortFinalSubmitLabel(normalized),
                   options.count <= 3,
                   hasCancelOrBackOption
                    || headerLower.contains("submit")
                    || headerLower.contains("review")
                    || headerLower.contains("✓") {
                    return .selectNumberedOption(targetIndex: idx, currentIndex: selectedIndex)
                }
            }
            return nil

        case .yesNo:
            return nil
        }
    }

    /// Returns the index of a trailing action row (such as `"Next"` or `"Submit"`)
    /// in a multi-select numbered prompt when the CLI requires selecting that row
    /// with Enter to advance rather than pressing Enter on a checkbox item.
    static func multiSelectConfirmOptionIndex(in prompt: AgentTerminalPrompt?) -> Int? {
        guard case let .numberedChoice(options, _)? = prompt?.kind,
              options.contains(where: { $0.isChecked != nil }) else {
            return nil
        }
        return options.lastIndex { option in
            guard option.isChecked == nil, !option.opensFreeTextInput else { return false }
            let normalized = normalizeConfirmationOptionLabel(option.label)
            return normalized == "next"
                || normalized == "continue"
                || normalized == "done"
                || normalized == "confirm"
                || normalized == "submit"
                || isExplicitFinalSubmitLabel(normalized)
        }
    }

    private static func normalizeConfirmationOptionLabel(_ label: String) -> String {
        label
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".…!。！"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func isExplicitFinalSubmitLabel(_ normalized: String) -> Bool {
        switch normalized {
        case "submit answers",
             "submit answer",
             "submit all",
             "submit all answers",
             "submit response",
             "submit responses",
             "confirm & submit",
             "confirm and submit",
             "confirm answers",
             "提交回答",
             "提交答案",
             "提交全部",
             "确认提交":
            return true
        default:
            return normalized.hasPrefix("submit answers")
                || normalized.hasPrefix("submit all")
        }
    }

    private static func isShortFinalSubmitLabel(_ normalized: String) -> Bool {
        normalized == "submit" || normalized == "提交"
    }

    private static func isCancelOrBackOptionLabel(_ label: String) -> Bool {
        let normalized = normalizeConfirmationOptionLabel(label)
        switch normalized {
        case "cancel",
             "back",
             "go back",
             "edit",
             "edit answers",
             "review",
             "discard",
             "取消",
             "返回",
             "修改":
            return true
        default:
            return normalized.hasPrefix("cancel") || normalized.hasPrefix("go back")
        }
    }

    private static func parseYesNoPrompt(from lines: [String]) -> AgentTerminalPrompt? {
        guard let lastLine = lines.last?.trimmingCharacters(in: .whitespaces), !lastLine.isEmpty else {
            return nil
        }
        let pattern = #"(?:\[(Y/n|y/N|y/n)\]|\((Y/n|y/N|y/n)\))\s*[:?]?\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: lastLine,
                range: NSRange(lastLine.startIndex..<lastLine.endIndex, in: lastLine)
              ) else {
            return nil
        }

        let matchedToken: String
        if let range = Range(match.range, in: lastLine) {
            matchedToken = String(lastLine[range])
        } else {
            matchedToken = "[Y/n]"
        }
        let defaultYes = matchedToken.contains("Y/n")
        let cleanedTitle = lastLine
            .replacingOccurrences(of: matchedToken, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return AgentTerminalPrompt(
            title: cleanedTitle.isEmpty ? lastLine : cleanedTitle,
            details: [],
            kind: .yesNo(defaultYes: defaultYes),
            footerHint: matchedToken.trimmingCharacters(in: .whitespaces),
            canCancelWithEscape: false
        )
    }

    /// Strips right-aligned terminal status bars separated by a wide whitespace
    /// gap (for example Antigravity's `"esc to cancel       auto · Gemini Neon"`).
    private static func extractFooterHint(from line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if let wideGap = trimmed.range(of: #" {5,}"#, options: .regularExpression) {
            let left = String(trimmed[..<wideGap.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !left.isEmpty {
                return left
            }
        }
        return trimmed
    }

    private static func isConfirmationFooter(_ line: String) -> Bool {
        let hint = extractFooterHint(from: line)
        let lower = hint.lowercased()
        guard !lower.isEmpty, lower.count <= 160 else { return false }
        if lower.contains("enter to confirm") { return true }
        if lower.contains("esc to cancel")
            || lower.contains("escape to cancel")
            || lower.contains("esc to dismiss") {
            return true
        }
        if lower.contains("press enter") && (lower.contains("confirm") || lower.contains("select") || lower.contains("submit")) {
            return true
        }
        if lower.contains("to select") && (lower.contains("cancel") || lower.contains("navigate") || lower.contains("↑/↓")) {
            return true
        }
        if lower.contains("tab to amend") && lower.contains("cancel") { return true }
        // Codex / TraeCLI `request_user_input` footers:
        // e.g. "enter to submit answer", "enter to submit all", "space to toggle",
        // "Optionally, add details in notes (tab)"
        if lower.contains("to submit answer")
            || lower.contains("to submit all")
            || lower.contains("to next question")
            || lower.contains("space to toggle")
            || lower.contains("enter next/submit") {
            return true
        }
        // Antigravity CLI `ask_question`, Cursor CLI `askQuestion`, and similar compact key-hint footers:
        // e.g. "↑/↓ Navigate · → Next · enter Select · esc Skip · ctrl+r Review"
        // e.g. "↑/↓ option · ←/→ question · Space select · Enter next/submit · Esc to skip"
        let hasNavigation = lower.contains("↑/↓") || lower.contains("navigate")
        let hasEnterAction = lower.contains("enter select")
            || lower.contains("enter confirm")
            || lower.contains("enter submit")
            || lower.contains("enter to submit")
            || lower.contains("enter to select")
            || lower.contains("enter next/submit")
            || lower.contains("space toggle")
            || lower.contains("space select")
        let hasEscapeOrReview = lower.contains("esc skip")
            || lower.contains("esc to skip")
            || lower.contains("esc cancel")
            || lower.contains("esc back")
            || (lower.contains("ctrl+r") && lower.contains("review"))
        if hasNavigation && (hasEnterAction || hasEscapeOrReview) {
            return true
        }
        if hasEnterAction && hasEscapeOrReview {
            return true
        }
        return false
    }

    private static func parseNavigationHints(
        from lowerFooter: String,
        hasCheckboxes: Bool = false,
        unnumberedCheckboxMode: Bool = false,
        questionProgress: AgentTerminalPrompt.QuestionProgress? = nil,
        headerTextLower: String = ""
    ) -> AgentTerminalPrompt.NavigationHints {
        let footerPrev = (lowerFooter.contains("←")
            && (lowerFooter.contains("prev")
                || lowerFooter.contains("back")
                || lowerFooter.contains("←/→")
                || lowerFooter.contains("switch")
                || lowerFooter.contains("question")))
            || lowerFooter.contains("shift+tab")
        let footerNext = (lowerFooter.contains("→")
            && (lowerFooter.contains("next")
                || lowerFooter.contains("forward")
                || lowerFooter.contains("←/→")
                || lowerFooter.contains("switch")
                || lowerFooter.contains("question")))
        let canPrev = footerPrev || (questionProgress.map { $0.current > 1 } ?? false)
        let canNext = footerNext || (questionProgress.map { $0.current < $0.total } ?? false)
        let canReview = lowerFooter.contains("ctrl+r") && lowerFooter.contains("review")
        let footerMultiSelect = lowerFooter.contains("space")
            && (lowerFooter.contains("toggle")
                || lowerFooter.contains("check")
                || lowerFooter.contains("mark")
                || (lowerFooter.contains("select") && !unnumberedCheckboxMode))
        // Cursor CLI renders `[ ]` checkboxes even for single-select questions and
        // marks multi-select explicitly with `(multi-select)` in the question header.
        let isMultiSelect: Bool
        if unnumberedCheckboxMode {
            isMultiSelect = headerTextLower.contains("multi-select")
                || headerTextLower.contains("select all")
                || footerMultiSelect
        } else {
            isMultiSelect = hasCheckboxes
                || footerMultiSelect
                || headerTextLower.contains("select all")
                || headerTextLower.contains("multi-select")
        }
        let escapeSkips = lowerFooter.contains("esc skip") || lowerFooter.contains("esc to skip")
        return AgentTerminalPrompt.NavigationHints(
            canGoPrevious: canPrev,
            canGoNext: canNext,
            canReview: canReview,
            isMultiSelect: isMultiSelect,
            escapeSkipsQuestion: escapeSkips
        )
    }

    /// Parses an unnumbered checkbox option line rendered by Cursor CLI's
    /// `ask-question-form.tsx` (e.g. `"  › [ ] Option A"` or `"    [x] Other: (type to answer)"`).
    private static func parseUnnumberedCheckboxOptionLine(
        _ rawLine: String
    ) -> (label: String, hasCursor: Bool, isChecked: Bool, labelStartColumn: Int)? {
        let leadingSpaces = leadingSpacesCount(rawLine)
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        var rest = Substring(trimmed)
        var hasCursor = false

        if let first = rest.first, cursorCharacters.contains(first) {
            hasCursor = true
            rest = rest.dropFirst().drop(while: { $0.isWhitespace })
        }

        let uncheckedPrefixes = ["[ ] ", "( ) ", "☐ ", "□ ", "◯ ", "○ "]
        let checkedPrefixes = ["[x] ", "[X] ", "[✓] ", "[✔] ", "[●] ", "(x) ", "(●) ", "☑ ", "☒ ", "■ ", "◉ "]
        let isChecked: Bool
        if let prefix = uncheckedPrefixes.first(where: { rest.hasPrefix($0) }) {
            isChecked = false
            rest = rest.dropFirst(prefix.count)
        } else if let prefix = checkedPrefixes.first(where: { rest.hasPrefix($0) }) {
            isChecked = true
            rest = rest.dropFirst(prefix.count)
        } else {
            return nil
        }

        let offsetInTrimmed = trimmed.distance(from: trimmed.startIndex, to: rest.startIndex)
        let labelStartColumn = leadingSpaces + offsetInTrimmed
        let label = rest.trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty else { return nil }
        return (label, hasCursor, isChecked, labelStartColumn)
    }

    private static func parseOptionLine(
        _ rawLine: String
    ) -> (number: Int, label: String, hasCursor: Bool, isChecked: Bool?, labelStartColumn: Int)? {
        let leadingSpaces = leadingSpacesCount(rawLine)
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        var rest = Substring(trimmed)
        var hasCursor = false

        if let first = rest.first, cursorCharacters.contains(first) {
            hasCursor = true
            rest = rest.dropFirst().drop(while: { $0.isWhitespace })
        }

        let digits = rest.prefix(while: { $0.isNumber })
        guard !digits.isEmpty, digits.count <= 2, let number = Int(digits) else { return nil }
        rest = rest.dropFirst(digits.count)
        guard rest.first == "." else { return nil }
        rest = rest.dropFirst()
        guard let next = rest.first, next.isWhitespace else { return nil }
        rest = rest.drop(while: { $0.isWhitespace })

        let offsetInTrimmed = trimmed.distance(from: trimmed.startIndex, to: rest.startIndex)
        let labelStartColumn = leadingSpaces + offsetInTrimmed

        var isChecked: Bool?
        let uncheckedPrefixes = ["[ ] ", "( ) ", "☐ ", "□ ", "◯ ", "○ "]
        let checkedPrefixes = ["[x] ", "[X] ", "[✓] ", "[✔] ", "[●] ", "(x) ", "(●) ", "☑ ", "☒ ", "■ ", "◉ "]
        if let prefix = uncheckedPrefixes.first(where: { rest.hasPrefix($0) }) {
            isChecked = false
            rest = rest.dropFirst(prefix.count)
        } else if let prefix = checkedPrefixes.first(where: { rest.hasPrefix($0) }) {
            isChecked = true
            rest = rest.dropFirst(prefix.count)
        }

        let label = rest.trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty else { return nil }
        return (number, label, hasCursor, isChecked, labelStartColumn)
    }

    private struct ContinuationLine {
        let text: String
        let indent: Int
    }

    private static func attachContinuations(
        baseLabel: String,
        labelStartColumn: Int,
        continuations: [ContinuationLine]
    ) -> (label: String, detail: String?) {
        guard !continuations.isEmpty else { return (baseLabel, nil) }

        // Distinguish an indented option description (such as Claude Code
        // `AskUserQuestion` short option titles with deeper-indented helper text)
        // from terminal soft-wrapping of a long single option sentence.
        let baseWidth = displayColumnWidth(baseLabel)
        let endsMidPhrase: Bool = {
            guard let last = baseLabel.last else { return false }
            return "→,-—–/:：、，(（[「『".contains(last)
        }()

        if let first = continuations.first,
           baseWidth <= 48,
           !endsMidPhrase,
           first.indent >= max(4, labelStartColumn) {
            let detail = continuations.reduce("") { acc, line in
                acc.isEmpty ? line.text : joinContinuationText(acc, line.text)
            }
            return (baseLabel, detail.isEmpty ? nil : detail)
        }

        var merged = baseLabel
        for line in continuations {
            merged = joinContinuationText(merged, line.text)
        }
        return (merged, nil)
    }

    private static func isQuestionHeaderLine(_ trimmed: String) -> Bool {
        let lower = trimmed.lowercased()
        if lower.hasPrefix("question ") || lower == "question" || lower.hasPrefix("question:") {
            return true
        }
        return false
    }

    private static func leadingSpacesCount(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " {
                count += 1
            } else if ch == "\t" {
                count += 4
            } else {
                break
            }
        }
        return count
    }

    private static func displayColumnWidth(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { acc, scalar in
            acc + (isCJKOrFullwidth(scalar) ? 2 : 1)
        }
    }

    private static func isCJKOrFullwidth(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x115F,
             0x2E80...0x303E,
             0x3041...0x33FF,
             0x3400...0x4DBF,
             0x4E00...0xA4CF,
             0xAC00...0xD7A3,
             0xF900...0xFAFF,
             0xFE10...0xFE6F,
             0xFF00...0xFF60,
             0xFFE0...0xFFE6:
            return true
        default:
            return false
        }
    }

    private static func joinContinuationText(_ base: String, _ continuation: String) -> String {
        guard !base.isEmpty else { return continuation }
        guard !continuation.isEmpty else { return base }
        if let last = base.unicodeScalars.last, let first = continuation.unicodeScalars.first {
            if isCJKOrFullwidth(last) && isCJKOrFullwidth(first) {
                return base + continuation
            }
            if "「『（【《〈".unicodeScalars.contains(last)
                || "」』）】》〉，。、；：！？".unicodeScalars.contains(first) {
                return base + continuation
            }
        }
        return "\(base) \(continuation)"
    }

    private static func isHorizontalDivider(_ trimmed: String) -> Bool {
        guard trimmed.count >= 8 else { return false }
        let dividerChars: Set<Character> = ["─", "━", "═", "-", "_", "╭", "╮", "┌", "┐", "├", "┤"]
        let matchCount = trimmed.filter { dividerChars.contains($0) }.count
        return Double(matchCount) / Double(trimmed.count) >= 0.75
    }

    private static func isFreeTextOption(_ label: String) -> Bool {
        let lower = label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return lower.hasPrefix("type here")
            || lower.hasPrefix("type something")
            || lower.hasPrefix("type your")
            || lower.hasPrefix("enter custom")
            || lower.hasPrefix("write-in")
            || lower.hasPrefix("write in")
            || lower == "none of the above"
            || lower.hasPrefix("none of the above")
            || lower.hasPrefix("other:")
            || lower == "other"
            || lower == "other..."
            || lower == "other…"
            || lower == "other (type to answer)"
            || lower == "其他..."
            || lower == "其他…"
            || lower.hasPrefix("自定义")
            || lower.hasPrefix("手动输入")
            || (lower.contains("tell ") && lower.contains("what to"))
    }

    /// Returns `true` once a live multi-question terminal screen has genuinely
    /// advanced past `previousPrompt` (ignoring cosmetic status-bar clock or
    /// spinner ticks that alter raw screen text while the same question remains).
    static func hasPromptTransitioned(
        from previousPrompt: AgentTerminalPrompt?,
        previousScreen: String,
        to currentPrompt: AgentTerminalPrompt?,
        currentScreen: String,
        expectedNextQuestion: Int
    ) -> Bool {
        if let prev = previousPrompt {
            guard let curr = currentPrompt else {
                // Prompt cleared or transitioned into an intermediate paint / submit state.
                return currentScreen != previousScreen
            }
            if let currProgress = curr.questionProgress,
               currProgress.current >= expectedNextQuestion {
                return true
            }
            if curr.title != prev.title {
                return true
            }
            if case .review = curr.kind, case .numberedChoice = prev.kind {
                return true
            }
            // Same title and same question progress: only a status-bar timer/spinner tick.
            return false
        }
        return currentScreen != previousScreen
    }

    /// Returns whether focusing a free-text option row requires pressing `Enter`
    /// first to open the text input before sending characters.
    ///
    /// - Claude Code (`"Type something."` / `"Type here..."`) and Cursor CLI
    ///   (`"Other: (type to answer)"`) accept typing immediately on focus;
    ///   sending an activation Enter would submit empty or skip the question.
    /// - Antigravity (`"Write-in..."`), Codex/TraeCLI (`"None of the above"`),
    ///   and generic `"Other..."` rows open an inline reply field on Enter.
    static func freeTextOptionNeedsEnterToOpen(_ label: String) -> Bool {
        let lower = label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if lower.hasPrefix("type here")
            || lower.hasPrefix("type something")
            || lower.hasPrefix("other:")
            || lower.contains("(type to answer)") {
            return false
        }
        return true
    }

    /// Cross-references a parsed terminal prompt against structured question tool
    /// payloads (`ask_question` / `AskUserQuestion`) from the live transcript so
    /// multi-select checkboxes and multi-question Prev/Next navigation remain
    /// 100% accurate even when a narrow terminal truncates footer hints.
    static func enrichPrompt(
        _ prompt: AgentTerminalPrompt,
        with fallbackQuestions: [AgentParsedQuestionItem]
    ) -> AgentTerminalPrompt {
        guard case let .numberedChoice(options, selectedIndex) = prompt.kind,
              !fallbackQuestions.isEmpty else {
            return prompt
        }

        var progress = prompt.questionProgress
        var matchedQuestion: AgentParsedQuestionItem?

        if let progress,
           progress.current >= 1,
           progress.current <= fallbackQuestions.count {
            matchedQuestion = fallbackQuestions[progress.current - 1]
        } else {
            let normalizedTitle = normalizedQuestionText(prompt.title)
            if let foundIndex = fallbackQuestions.firstIndex(where: { item in
                let normalizedItem = normalizedQuestionText(item.question)
                guard !normalizedItem.isEmpty, !normalizedTitle.isEmpty else { return false }
                return normalizedTitle.contains(normalizedItem) || normalizedItem.contains(normalizedTitle)
            }) {
                matchedQuestion = fallbackQuestions[foundIndex]
                if progress == nil, fallbackQuestions.count > 1 {
                    progress = AgentTerminalPrompt.QuestionProgress(
                        current: foundIndex + 1,
                        total: fallbackQuestions.count
                    )
                }
            } else if fallbackQuestions.count == 1 {
                matchedQuestion = fallbackQuestions[0]
            }
        }

        var nav = prompt.navigationHints
        if matchedQuestion?.isMultiSelect == true {
            nav.isMultiSelect = true
        }
        if let progress {
            if progress.current > 1 {
                nav.canGoPrevious = true
            }
            if progress.current < progress.total {
                nav.canGoNext = true
            }
        }

        guard nav != prompt.navigationHints || progress != prompt.questionProgress else {
            return prompt
        }

        return AgentTerminalPrompt(
            title: prompt.title,
            details: prompt.details,
            kind: .numberedChoice(options: options, selectedIndex: selectedIndex),
            footerHint: prompt.footerHint,
            canCancelWithEscape: prompt.canCancelWithEscape,
            navigationHints: nav,
            questionProgress: progress
        )
    }

    private static func normalizedQuestionText(_ raw: String) -> String {
        let stripped = raw.replacingOccurrences(
            of: #"(?i)^question\s+\d+\s*(?:/|of)\s*\d+\s*[:：]?\s*"#,
            with: "",
            options: .regularExpression
        )
        return stripped
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func trimTrailingWhitespace(_ line: String) -> String {
        var end = line.endIndex
        while end > line.startIndex {
            let prev = line.index(before: end)
            if line[prev] == " " || line[prev] == "\t" {
                end = prev
            } else {
                break
            }
        }
        return String(line[..<end])
    }
}

/// Model option discovered from local agent configuration/cache or curated defaults.
struct AgentLiveModelOption: Identifiable, Hashable {
    enum Group: Hashable {
        case primary
        case gateway
    }

    let id: String
    let displayName: String
    let subtitle: String?
    let group: Group
    /// Per-model supported reasoning effort levels when declared by the CLI's
    /// local model cache (`nil` means unspecified; `[]` means no effort control).
    let supportedEfforts: [AgentLiveEffortOption]?

    init(
        id: String,
        displayName: String,
        subtitle: String? = nil,
        group: Group = .primary,
        supportedEfforts: [AgentLiveEffortOption]? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.subtitle = subtitle
        self.group = group
        self.supportedEfforts = supportedEfforts
    }
}

struct AgentLiveModelCatalogSnapshot: Equatable {
    let options: [AgentLiveModelOption]
    let configuredModelID: String?
    let configuredDisplayName: String?
    let configuredEffort: AgentLiveEffortOption?
    let modelEfforts: [String: AgentLiveEffortOption]

    init(
        options: [AgentLiveModelOption],
        configuredModelID: String?,
        configuredDisplayName: String? = nil,
        configuredEffort: AgentLiveEffortOption?,
        modelEfforts: [String: AgentLiveEffortOption]
    ) {
        self.options = options
        self.configuredModelID = configuredModelID
        self.configuredDisplayName = configuredDisplayName
        self.configuredEffort = configuredEffort
        self.modelEfforts = modelEfforts
    }

    static let empty = AgentLiveModelCatalogSnapshot(
        options: [],
        configuredModelID: nil,
        configuredDisplayName: nil,
        configuredEffort: nil,
        modelEfforts: [:]
    )

    var primaryOptions: [AgentLiveModelOption] {
        options.filter { $0.group == .primary }
    }

    var gatewayOptions: [AgentLiveModelOption] {
        options.filter { $0.group == .gateway }
    }

    func matchingOption(for rawModel: String?) -> AgentLiveModelOption? {
        guard let rawModel = rawModel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawModel.isEmpty else { return nil }
        let leaf = rawModel.split(separator: "/").last.map(String.init) ?? rawModel
        if let exact = options.first(where: {
            $0.id.caseInsensitiveCompare(rawModel) == .orderedSame
                || $0.id.caseInsensitiveCompare(leaf) == .orderedSame
        }) {
            return exact
        }
        if let byDisplay = options.first(where: {
            $0.displayName.caseInsensitiveCompare(rawModel) == .orderedSame
                || $0.displayName.caseInsensitiveCompare(leaf) == .orderedSame
        }) {
            return byDisplay
        }
        let lower = leaf.lowercased()
        for family in ["opus", "fable", "sonnet", "haiku"] where lower.contains(family) {
            if let familyExact = options.first(where: { $0.id.lowercased() == family }) {
                return familyExact
            }
        }
        return nil
    }
}

struct AgentLiveModelResolution: Equatable {
    let modelID: String?
    let displayName: String?
    let effort: AgentLiveEffortOption?
    let permissionMode: AgentLivePermissionMode?

    init(
        modelID: String?,
        displayName: String?,
        effort: AgentLiveEffortOption?,
        permissionMode: AgentLivePermissionMode? = nil
    ) {
        self.modelID = modelID
        self.displayName = displayName
        self.effort = effort
        self.permissionMode = permissionMode
    }
}

enum AgentLiveEffortOption: String, CaseIterable, Identifiable {
    case low
    case medium
    case high
    case xhigh
    case max

    var id: String { rawValue }

    init?(rawConfigValue: String?) {
        guard let rawConfigValue else { return nil }
        switch rawConfigValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "low": self = .low
        case "medium", "med": self = .medium
        case "high": self = .high
        case "xhigh", "extra_high", "extra-high": self = .xhigh
        case "max": self = .max
        default: return nil
        }
    }

    var localizedTitle: String {
        switch self {
        case .low: return String(localized: "Low")
        case .medium: return String(localized: "Medium")
        case .high: return String(localized: "High")
        case .xhigh: return String(localized: "XHigh")
        case .max: return String(localized: "Max")
        }
    }
}

/// Loads live model catalogs from local CLI configuration and caches
/// (such as `~/.claude/settings.json`, `~/.claude/cache/gateway-models.json`,
/// `~/.codex/config.toml`, and `~/.codex/models_cache.json`).
enum AgentLiveModelCatalogLoader {
    static func normalizedID(_ rawID: String) -> String {
        rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func load(
        agentID: String,
        workingDirectory: String?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AgentLiveModelCatalogSnapshot {
        guard let raw = AdeckDaemonAgentClient.loadLiveModelCatalogSync(
            agentID: agentID,
            workingDirectory: workingDirectory,
            homeDirectory: homeDirectory
        ) else {
            return .empty
        }
        return convertSnapshot(raw)
    }

    static func loadAsync(
        agentID: String,
        workingDirectory: String?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) async -> AgentLiveModelCatalogSnapshot {
        guard let raw = try? await AdeckDaemonAgentClient.shared.loadLiveModelCatalog(
            agentID: agentID,
            workingDirectory: workingDirectory,
            homeDirectory: homeDirectory
        ) else {
            return .empty
        }
        return convertSnapshot(raw)
    }

    static func loadGeminiCatalog(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AgentLiveModelCatalogSnapshot {
        load(agentID: "gemini", workingDirectory: nil, homeDirectory: homeDirectory)
    }

    static func loadOpenCodeCatalog(
        workingDirectory: String?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AgentLiveModelCatalogSnapshot {
        load(agentID: "opencode", workingDirectory: workingDirectory, homeDirectory: homeDirectory)
    }

    static func loadAgyCatalog(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AgentLiveModelCatalogSnapshot {
        load(agentID: "agy", workingDirectory: nil, homeDirectory: homeDirectory)
    }

    static func loadClaudeCatalog(
        workingDirectory: String?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AgentLiveModelCatalogSnapshot {
        load(agentID: "claude", workingDirectory: workingDirectory, homeDirectory: homeDirectory)
    }

    static func loadCodexCatalog(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AgentLiveModelCatalogSnapshot {
        load(agentID: "codex", workingDirectory: nil, homeDirectory: homeDirectory)
    }

    static func loadTraeCliCatalog(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AgentLiveModelCatalogSnapshot {
        load(agentID: "traecli", workingDirectory: nil, homeDirectory: homeDirectory)
    }

    static func loadCursorCatalog(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AgentLiveModelCatalogSnapshot {
        load(agentID: "cursor", workingDirectory: nil, homeDirectory: homeDirectory)
    }

    static func staticPresets(for agentID: String) -> [AgentLiveModelOption] {
        AdeckDaemonAgentClient.staticModelPresetsSync(agentID: agentID).map(convertOption)
    }

    static func formatClaudeModelDisplayName(_ rawID: String) -> String {
        AdeckDaemonAgentClient.formatClaudeModelDisplayNameSync(rawID)
    }

    private static func convertOption(_ raw: AdeckDaemonAgentClient.RawLiveModelOption) -> AgentLiveModelOption {
        let displayName = raw.id == "default" ? String(localized: "Default") : raw.displayName
        let group: AgentLiveModelOption.Group = raw.group == "gateway" ? .gateway : .primary
        let efforts: [AgentLiveEffortOption]? = raw.supportedEfforts.map { list in
            list.compactMap { AgentLiveEffortOption(rawConfigValue: $0) }
        }
        return AgentLiveModelOption(
            id: raw.id,
            displayName: displayName,
            subtitle: raw.subtitle,
            group: group,
            supportedEfforts: efforts
        )
    }

    private static func convertSnapshot(
        _ raw: AdeckDaemonAgentClient.RawLiveModelCatalogSnapshot
    ) -> AgentLiveModelCatalogSnapshot {
        var efforts: [String: AgentLiveEffortOption] = [:]
        for (key, value) in raw.modelEfforts {
            if let eff = AgentLiveEffortOption(rawConfigValue: value) {
                efforts[key] = eff
            }
        }
        return AgentLiveModelCatalogSnapshot(
            options: raw.options.map(convertOption),
            configuredModelID: raw.configuredModelId,
            configuredDisplayName: raw.configuredDisplayName,
            configuredEffort: AgentLiveEffortOption(rawConfigValue: raw.configuredEffort),
            modelEfforts: efforts
        )
    }
}

/// Resolves the live session's active model, effort level, and permission mode
/// by combining recent transcript events, hook snapshots, and CLI settings.
enum AgentLiveModelResolver {
    struct ClaudeTranscriptSignals: Equatable {
        var modelID: String?
        var displayLabel: String?
        var effort: AgentLiveEffortOption?
        var permissionMode: AgentLivePermissionMode?
    }

    static func resolve(
        agentID: String,
        catalog: AgentLiveModelCatalogSnapshot,
        liveModel: String?,
        tokenUsageModel: String?,
        sessionFilePath: String?,
        livePermissionMode: String? = nil
    ) -> AgentLiveModelResolution {
        let normalizedAgent = AgentLiveModelCatalogLoader.normalizedID(agentID)

        if normalizedAgent == "claude" {
            let transcriptSignal = latestClaudeTranscriptSignals(at: sessionFilePath)
            let rawTranscriptID = sanitizeModelID(transcriptSignal?.modelID)
            let effectiveTranscriptID = rawTranscriptID?.caseInsensitiveCompare("default") == .orderedSame
                ? nil
                : rawTranscriptID

            let chosenRawID = effectiveTranscriptID
                ?? sanitizeModelID(liveModel)
                ?? sanitizeModelID(catalog.configuredModelID)
                ?? sanitizeModelID(tokenUsageModel)

            let chosenRawLabel = transcriptSignal?.displayLabel
            let matched = catalog.matchingOption(for: chosenRawLabel)
                ?? catalog.matchingOption(for: chosenRawID)

            let finalID = matched?.id ?? chosenRawID
            let finalDisplay: String?
            if let label = chosenRawLabel, !label.isEmpty {
                finalDisplay = label
            } else if let matched {
                finalDisplay = matched.displayName
            } else if let finalID {
                finalDisplay = AgentLiveModelCatalogLoader.formatClaudeModelDisplayName(finalID)
            } else {
                finalDisplay = nil
            }

            let effort: AgentLiveEffortOption? = {
                if let transcriptEffort = transcriptSignal?.effort {
                    return transcriptEffort
                }
                if let finalID, let perModel = catalog.modelEfforts[finalID.lowercased()] {
                    return perModel
                }
                if let chosenRawID, let perModel = catalog.modelEfforts[chosenRawID.lowercased()] {
                    return perModel
                }
                return catalog.configuredEffort
            }()

            let mode = transcriptSignal?.permissionMode
                ?? AgentLivePermissionMode(rawModeValue: livePermissionMode)

            return AgentLiveModelResolution(
                modelID: finalID,
                displayName: finalDisplay,
                effort: effort,
                permissionMode: mode
            )
        }

        if normalizedAgent == "codex"
            || normalizedAgent == "traecli"
            || normalizedAgent == "traex" {
            let rolloutSignal = latestCodexLikeTranscriptSignals(at: sessionFilePath)
            let chosenRaw = sanitizeModelID(rolloutSignal?.modelID)
                ?? sanitizeModelID(liveModel)
                ?? sanitizeModelID(tokenUsageModel)
                ?? sanitizeModelID(catalog.configuredModelID)
            let matched = catalog.matchingOption(for: chosenRaw)
            return AgentLiveModelResolution(
                modelID: matched?.id ?? chosenRaw,
                displayName: matched?.displayName ?? compactLeaf(chosenRaw),
                effort: rolloutSignal?.effort ?? catalog.configuredEffort,
                permissionMode: rolloutSignal?.permissionMode
                    ?? AgentLivePermissionMode(rawModeValue: livePermissionMode)
            )
        }

        if normalizedAgent == "cursor" || normalizedAgent == "cursor-cli" {
            let chosenRaw = sanitizeModelID(liveModel)
                ?? sanitizeModelID(tokenUsageModel)
                ?? sanitizeModelID(catalog.configuredModelID)
            let display: String? = {
                if let configuredDisplay = catalog.configuredDisplayName,
                   !configuredDisplay.isEmpty {
                    guard let chosenRaw, let configuredID = catalog.configuredModelID else {
                        return configuredDisplay
                    }
                    let lowerRaw = chosenRaw.lowercased()
                    let lowerConfigured = configuredID.lowercased()
                    if lowerRaw == lowerConfigured || lowerRaw.hasPrefix(lowerConfigured + "-") {
                        return configuredDisplay
                    }
                }
                return catalog.matchingOption(for: chosenRaw)?.displayName ?? compactLeaf(chosenRaw)
            }()
            return AgentLiveModelResolution(
                modelID: chosenRaw ?? catalog.configuredModelID,
                displayName: display,
                effort: nil,
                permissionMode: nil
            )
        }

        let chosenRaw = sanitizeModelID(liveModel)
            ?? sanitizeModelID(tokenUsageModel)
            ?? sanitizeModelID(catalog.configuredModelID)
        let matched = catalog.matchingOption(for: chosenRaw)
        return AgentLiveModelResolution(
            modelID: matched?.id ?? chosenRaw,
            displayName: matched?.displayName ?? compactLeaf(chosenRaw),
            effort: catalog.configuredEffort,
            permissionMode: AgentLivePermissionMode(rawModeValue: livePermissionMode)
        )
    }

    /// Scans the tail of a Codex or TraeCLI rollout JSONL for the latest
    /// `turn_context` model, reasoning effort, and permission/collaboration mode.
    static func latestCodexLikeTranscriptSignals(at path: String?) -> ClaudeTranscriptSignals? {
        guard let path, !path.isEmpty,
              let raw = AdeckDaemonAgentClient.latestCodexSignalsSync(atPath: path) else {
            return nil
        }
        return convertSignals(raw)
    }

    static func parseLatestCodexLikeTranscriptSignals(fromJSONL text: String) -> ClaudeTranscriptSignals? {
        guard let raw = AdeckDaemonAgentClient.parseLatestCodexSignalsSync(fromJSONL: text) else {
            return nil
        }
        return convertSignals(raw)
    }

    /// Scans the tail of a Claude Code session JSONL for the chronologically
    /// latest confirmed model, effort level, and permission mode.
    static func latestClaudeTranscriptSignals(at path: String?) -> ClaudeTranscriptSignals? {
        guard let path, !path.isEmpty,
              let raw = AdeckDaemonAgentClient.latestClaudeSignalsSync(atPath: path) else {
            return nil
        }
        return convertSignals(raw)
    }

    static func parseLatestClaudeTranscriptModel(fromJSONL text: String) -> (modelID: String?, displayLabel: String?)? {
        guard let signals = parseLatestClaudeTranscriptSignals(fromJSONL: text),
              signals.modelID != nil || signals.displayLabel != nil else {
            return nil
        }
        return (signals.modelID, signals.displayLabel)
    }

    static func parseLatestClaudeTranscriptSignals(fromJSONL text: String) -> ClaudeTranscriptSignals? {
        guard let raw = AdeckDaemonAgentClient.parseLatestClaudeSignalsSync(fromJSONL: text) else {
            return nil
        }
        return convertSignals(raw)
    }

    private static func convertSignals(_ raw: AdeckDaemonAgentClient.RawTranscriptSignals) -> ClaudeTranscriptSignals {
        ClaudeTranscriptSignals(
            modelID: raw.modelId,
            displayLabel: raw.displayLabel,
            effort: AgentLiveEffortOption(rawConfigValue: raw.effort),
            permissionMode: AgentLivePermissionMode(rawModeValue: raw.permissionMode)
        )
    }

    private static func sanitizeModelID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "<synthetic>" else { return nil }
        return trimmed
    }

    private static func compactLeaf(_ raw: String?) -> String? {
        guard let raw = sanitizeModelID(raw) else { return nil }
        return raw.split(separator: "/").last.map(String.init) ?? raw
    }
}

/// Maps each supported CLI agent to its slash commands and interactive
/// model-switching syntax.
enum AgentLiveComposerCatalog {
    static func normalizedID(_ rawID: String) -> String {
        AgentLiveModelCatalogLoader.normalizedID(rawID)
    }

    static func modelSwitchCommand(for agentID: String, modelID: String) -> String {
        switch AgentComposerCapabilities.forAgent(agentID).modelSwitching {
        case .searchableCatalog:
            return "/model \(modelID)"
        case let .terminalPickerOnly(command):
            return command
        case .unsupported:
            return "/model"
        }
    }

    static func interactiveModelPickerCommand(for agentID: String) -> String {
        switch AgentComposerCapabilities.forAgent(agentID).modelSwitching {
        case let .terminalPickerOnly(command):
            return command
        case .searchableCatalog, .unsupported:
            return "/model"
        }
    }

    static func effortSwitchCommand(
        for agentID: String,
        effort: AgentLiveEffortOption,
        activeModelID: String?
    ) -> String? {
        switch AgentComposerCapabilities.forAgent(agentID).effortSwitching {
        case .directEffortCommand:
            return "/effort \(effort.rawValue)"
        case .modelReasoningFlag:
            guard let modelID = activeModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !modelID.isEmpty else {
                return nil
            }
            return "/model \(modelID) --reasoning=\(effort.rawValue)"
        case .unsupported:
            return nil
        }
    }

    static func skillPrefix(for agentID: String) -> String {
        AgentComposerCapabilities.forAgent(agentID).skillPrefix ?? "/"
    }
}

/// Shared `@MainActor` state & action controller backing both
/// `AgentDrawerComposerView` and `AdeckDaemonComposerView` through
/// `AgentComposerBaseView`. Owns attachments, clipboard paste, drag-drop,
/// pin annotation sheet state, `@`/`/`/skill inline completions, prompt
/// history navigation, focus/caret coordination, and transient feedback
/// banners from a single source of truth.
@MainActor
final class AgentComposerController: ObservableObject {
    @Published var inputHeight: CGFloat = 34
    @Published var isInputFocused = false
    @Published var isComposingIME = false
    @Published var focusInputTrigger = 0
    @Published var caretUTF16: Int = 0
    @Published var requestedCaretUTF16: Int?
    @Published var attachments: [AgentComposerAttachment] = []
    @Published var isDropTargeted = false
    @Published var activeTrigger: AgentComposerTrigger?
    @Published var completionSelectedIndex = 0
    @Published var workspaceFiles: [String] = []
    @Published var isShowingImageAnnotator = false
    @Published var annotatingAttachment: AgentComposerAttachment?
    @Published var feedbackMessage: String?
    @Published var feedbackIsError = false

    private let sessionStore: AgentComposerSessionStateStore
    private var historyNavigator = AgentComposerHistoryNavigator()
    private var workspaceFilesLoadedForDir: String?
    private var workspaceIndexTask: Task<Void, Never>?
    private var feedbackTask: Task<Void, Never>?

    private(set) var agentID: String = ""
    private(set) var sessionID: String = ""
    private(set) var workingDirectory: String?
    private(set) var persistsDraft: Bool = false

    init(sessionStore: AgentComposerSessionStateStore = .shared) {
        self.sessionStore = sessionStore
    }

    private var normalizedWorkingDirectory: String? {
        guard let workingDirectory else { return nil }
        let trimmed = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func bind(
        agentID: String,
        sessionID: String,
        workingDirectory: String?,
        persistsDraft: Bool
    ) {
        self.agentID = agentID
        self.sessionID = sessionID
        self.workingDirectory = workingDirectory
        self.persistsDraft = persistsDraft
    }

    func updateWorkingDirectory(_ workingDirectory: String?) {
        self.workingDirectory = workingDirectory
    }

    func restorePersistedState(
        draftText: Binding<String>,
        focusAfterRestore: Bool = false
    ) {
        let saved = sessionStore.state(agentID: agentID, sessionID: sessionID)
        if persistsDraft, draftText.wrappedValue.isEmpty, !saved.draftText.isEmpty {
            draftText.wrappedValue = saved.draftText
        }
        attachments = saved.attachments
        activeTrigger = nil
        completionSelectedIndex = 0
        isComposingIME = false
        historyNavigator.reset()
        if focusAfterRestore {
            focusInputTrigger &+= 1
        }
    }

    func syncDraftToStore(_ text: String) {
        guard persistsDraft else { return }
        sessionStore.setDraft(text, agentID: agentID, sessionID: sessionID)
    }

    func hasSubmittableContent(draftText: String) -> Bool {
        !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    func composePayload(draftText: String) -> (trimmedText: String, payload: String) {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = AgentComposerAttachmentFormatter.composePrompt(
            text: trimmed,
            attachments: attachments,
            workingDirectory: normalizedWorkingDirectory
        )
        return (trimmed, payload)
    }

    func recordSentAndClear(trimmedText: String, draftText: Binding<String>) {
        if !trimmedText.isEmpty {
            sessionStore.recordSentPrompt(trimmedText, agentID: agentID, sessionID: sessionID)
        }
        clearDraftAndAttachments(draftText: draftText)
    }

    func clearDraftAndAttachments(draftText: Binding<String>) {
        draftText.wrappedValue = ""
        attachments = []
        if persistsDraft {
            sessionStore.setDraft("", agentID: agentID, sessionID: sessionID)
        }
        sessionStore.setAttachments([], agentID: agentID, sessionID: sessionID)
        activeTrigger = nil
        completionSelectedIndex = 0
        isComposingIME = false
        historyNavigator.reset()
    }

    func loadDraftAndAttachments(
        text: String,
        attachments newAttachments: [AgentComposerAttachment],
        draftText: Binding<String>
    ) {
        draftText.wrappedValue = text
        attachments = newAttachments
        if persistsDraft {
            sessionStore.setDraft(text, agentID: agentID, sessionID: sessionID)
        }
        sessionStore.setAttachments(newAttachments, agentID: agentID, sessionID: sessionID)
        isComposingIME = false
        requestFocus(caretToEndOf: text)
    }

    func requestFocus(caretToEndOf text: String? = nil) {
        if let text {
            let end = (text as NSString).length
            caretUTF16 = end
            requestedCaretUTF16 = end
        }
        focusInputTrigger &+= 1
    }

    func showFeedback(_ message: String, isError: Bool = false) {
        feedbackTask?.cancel()
        withAnimation(.easeOut(duration: 0.14)) {
            feedbackMessage = message
            feedbackIsError = isError
        }
        feedbackTask = Task {
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                feedbackMessage = nil
            }
        }
    }

    func cancelTasks() {
        feedbackTask?.cancel()
        feedbackTask = nil
        workspaceIndexTask?.cancel()
        workspaceIndexTask = nil
    }

    // MARK: - Attachments, Clipboard Paste & Drag-Drop

    func appendAttachment(_ item: AgentComposerAttachment) {
        guard attachments.count < AgentComposerAttachmentStore.maxAttachments else {
            showFeedback(
                String(
                    format: String(localized: "Maximum %lld attachments reached"),
                    Int64(AgentComposerAttachmentStore.maxAttachments)
                ),
                isError: true
            )
            return
        }
        if !attachments.contains(where: { $0.fileURL == item.fileURL && $0.isAnnotated == item.isAnnotated }) {
            attachments.append(item)
            sessionStore.setAttachments(attachments, agentID: agentID, sessionID: sessionID)
        }
    }

    func replaceAttachment(id: UUID, with replacement: AgentComposerAttachment) {
        guard let idx = attachments.firstIndex(where: { $0.id == id }) else { return }
        attachments[idx] = replacement
        sessionStore.setAttachments(attachments, agentID: agentID, sessionID: sessionID)
    }

    func removeAttachment(id: UUID) {
        attachments.removeAll { $0.id == id }
        sessionStore.setAttachments(attachments, agentID: agentID, sessionID: sessionID)
    }

    func attachFileURLs(_ urls: [URL]) {
        let valid = urls.compactMap { AgentComposerAttachmentStore.resolveExistingFileURL($0) }
        guard !valid.isEmpty else { return }
        var added = 0
        for url in valid {
            guard attachments.count < AgentComposerAttachmentStore.maxAttachments else { break }
            appendAttachment(
                AgentComposerAttachmentStore.attachment(
                    for: url,
                    workingDirectory: normalizedWorkingDirectory
                )
            )
            added += 1
        }
        if added > 0 {
            showFeedback(
                added == 1
                    ? String(format: String(localized: "Attached %@"), valid[0].lastPathComponent)
                    : String(format: String(localized: "Attached %lld items"), Int64(added))
            )
        }
    }

    func attachPastedImage(_ pngData: Data) {
        guard attachments.count < AgentComposerAttachmentStore.maxAttachments else {
            showFeedback(
                String(
                    format: String(localized: "Maximum %lld attachments reached"),
                    Int64(AgentComposerAttachmentStore.maxAttachments)
                ),
                isError: true
            )
            return
        }
        Task {
            let savedURL = await Task.detached(priority: .userInitiated) {
                AgentComposerAttachmentStore.materializePastedImage(pngData)
            }.value
            guard let savedURL else {
                showFeedback(String(localized: "Could not paste image from clipboard"), isError: true)
                return
            }
            appendAttachment(AgentComposerAttachment(kind: .image(url: savedURL, annotationPrompt: nil)))
            showFeedback(String(localized: "Pasted image from clipboard"))
        }
    }

    func attachPastedImages(_ pngList: [Data], hasPromptText: Bool = false) {
        guard !pngList.isEmpty else { return }
        let remaining = AgentComposerAttachmentStore.maxAttachments - attachments.count
        guard remaining > 0 else {
            showFeedback(
                String(
                    format: String(localized: "Maximum %lld attachments reached"),
                    Int64(AgentComposerAttachmentStore.maxAttachments)
                ),
                isError: true
            )
            return
        }
        let batch = Array(pngList.prefix(remaining))
        Task {
            let savedURLs = await Task.detached(priority: .userInitiated) {
                batch.compactMap { AgentComposerAttachmentStore.materializePastedImage($0) }
            }.value
            guard !savedURLs.isEmpty else {
                showFeedback(String(localized: "Could not paste image from clipboard"), isError: true)
                return
            }
            for savedURL in savedURLs {
                appendAttachment(AgentComposerAttachment(kind: .image(url: savedURL, annotationPrompt: nil)))
            }
            if hasPromptText {
                showFeedback(
                    savedURLs.count == 1
                        ? String(localized: "Pasted prompt and 1 image")
                        : String(format: String(localized: "Pasted prompt and %lld images"), Int64(savedURLs.count))
                )
            } else {
                showFeedback(
                    savedURLs.count == 1
                        ? String(localized: "Pasted image from clipboard")
                        : String(format: String(localized: "Pasted %lld images from clipboard"), Int64(savedURLs.count))
                )
            }
        }
    }

    func attachPromptBundleAttachments(
        fileURLs: [URL],
        imagePNGs: [Data],
        hasPromptText: Bool
    ) {
        let validURLs = fileURLs.compactMap { AgentComposerAttachmentStore.resolveExistingFileURL($0) }
        var addedURLs = 0
        for url in validURLs {
            guard attachments.count < AgentComposerAttachmentStore.maxAttachments else { break }
            appendAttachment(
                AgentComposerAttachmentStore.attachment(
                    for: url,
                    workingDirectory: normalizedWorkingDirectory
                )
            )
            addedURLs += 1
        }
        if !imagePNGs.isEmpty {
            attachPastedImages(imagePNGs, hasPromptText: hasPromptText)
            return
        }
        if addedURLs > 0 {
            if hasPromptText {
                showFeedback(
                    addedURLs == 1
                        ? String(localized: "Pasted prompt and 1 image")
                        : String(format: String(localized: "Pasted prompt and %lld images"), Int64(addedURLs))
                )
            } else {
                showFeedback(
                    addedURLs == 1
                        ? String(format: String(localized: "Attached %@"), validURLs[0].lastPathComponent)
                        : String(format: String(localized: "Attached %lld items"), Int64(addedURLs))
                )
            }
        }
    }

    func pasteFromClipboardMenu(draftText: Binding<String>) {
        switch AgentComposerAttachmentStore.preferredPastePayload(from: .general) {
        case .promptBundle(let text, let urls, let pngs):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if draftText.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    draftText.wrappedValue = trimmed
                } else {
                    draftText.wrappedValue += "\n\n\(trimmed)"
                }
                requestFocus(caretToEndOf: draftText.wrappedValue)
            }
            attachPromptBundleAttachments(
                fileURLs: urls,
                imagePNGs: pngs,
                hasPromptText: !trimmed.isEmpty
            )
        case .fileURLs(let urls):
            attachFileURLs(urls)
        case .imagePNG(let png):
            attachPastedImage(png)
        case .plainText:
            if let urls = Optional(AgentComposerAttachmentStore.fileURLs(from: .general)), !urls.isEmpty {
                attachFileURLs(urls)
            } else if let png = AgentComposerAttachmentStore.pngData(from: .general) {
                attachPastedImage(png)
            }
        }
    }

    func openFileAttachmentPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if let cwd = normalizedWorkingDirectory {
            panel.directoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        }
        panel.begin { [weak self] response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            let urls = panel.urls
            Task { @MainActor [weak self] in
                self?.attachFileURLs(urls)
            }
        }
    }

    func handleDropProviders(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                accepted = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { [weak self] item, _ in
                    let resolvedURL: URL?
                    if let data = item as? Data {
                        resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
                    } else if let url = item as? URL {
                        resolvedURL = url
                    } else {
                        resolvedURL = nil
                    }
                    guard let resolvedURL else { return }
                    Task { @MainActor [weak self] in
                        self?.attachFileURLs([resolvedURL])
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                accepted = true
                provider.loadDataRepresentation(forTypeIdentifier: UTType.png.identifier) { [weak self] data, _ in
                    if let data, !data.isEmpty {
                        Task { @MainActor [weak self] in
                            self?.attachPastedImage(data)
                        }
                    }
                }
            }
        }
        return accepted
    }

    // MARK: - Inline Triggers, Completions & Prompt History

    func insertTriggerToken(
        _ token: String,
        draftText: Binding<String>,
        allowSlashCommands: Bool,
        skillPrefix: String?,
        onNeedSkills: (() -> Void)?,
        onNeedBots: (() -> Void)? = nil
    ) {
        if draftText.wrappedValue.isEmpty {
            draftText.wrappedValue = token
        } else if draftText.wrappedValue.hasSuffix(" ") || draftText.wrappedValue.hasSuffix("\n") {
            draftText.wrappedValue += token
        } else {
            draftText.wrappedValue += " \(token)"
        }
        let end = (draftText.wrappedValue as NSString).length
        caretUTF16 = end
        requestedCaretUTF16 = end
        focusInputTrigger &+= 1
        updateInlineTrigger(
            text: draftText.wrappedValue,
            caret: end,
            allowSlashCommands: allowSlashCommands,
            skillPrefix: skillPrefix,
            onNeedSkills: onNeedSkills,
            onNeedBots: onNeedBots
        )
    }

    func updateInlineTrigger(
        text: String,
        caret: Int,
        allowSlashCommands: Bool,
        skillPrefix: String?,
        onNeedSkills: (() -> Void)?,
        onNeedBots: (() -> Void)? = nil
    ) {
        let rawDetected = AgentComposerTriggerParser.detect(
            in: text,
            caretUTF16: caret,
            skillPrefix: skillPrefix
        )
        let detected: AgentComposerTrigger?
        switch rawDetected {
        case .fileMention:
            detected = rawDetected
        case .slashCommand:
            detected = (allowSlashCommands || skillPrefix == "/") ? rawDetected : nil
        case .skillMention:
            detected = skillPrefix != nil ? rawDetected : nil
        case .none:
            detected = nil
        }

        if detected != activeTrigger {
            activeTrigger = detected
            completionSelectedIndex = 0
        }
        if case .fileMention = detected {
            onNeedBots?()
            ensureWorkspaceFilesIndexed()
        } else if case .slashCommand = detected, skillPrefix == "/" {
            onNeedSkills?()
        } else if case .skillMention = detected {
            onNeedSkills?()
        }
    }

    func ensureWorkspaceFilesIndexed() {
        guard let cwd = normalizedWorkingDirectory else { return }
        if workspaceFilesLoadedForDir == cwd, !workspaceFiles.isEmpty { return }
        workspaceIndexTask?.cancel()
        workspaceIndexTask = Task { [weak self] in
            let files = await AgentWorkspaceFileIndex.shared.files(for: cwd)
            guard !Task.isCancelled else { return }
            self?.workspaceFiles = files
            self?.workspaceFilesLoadedForDir = cwd
        }
    }

    func completionItems(
        allowSlashCommands: Bool,
        skillPrefix: String?,
        availableSkills: [ALSkill],
        availableBots: [AgentComposerBotMention] = [],
        botLimit: Int = 8,
        fileLimit: Int = 10
    ) -> [AgentComposerCompletionItem] {
        guard let trigger = activeTrigger else { return [] }
        switch trigger {
        case .fileMention(_, let query):
            let matchedBots = AgentComposerBotMention.search(
                query: query,
                in: availableBots,
                limit: botLimit
            )
            let botItems = matchedBots.map { bot in
                AgentComposerCompletionItem(
                    id: "bot::\(bot.id)",
                    title: "@\(bot.handle)",
                    subtitle: bot.subtitle,
                    iconName: "sparkles",
                    kind: .bot(id: bot.id, handle: bot.handle)
                )
            }
            let matches = AgentWorkspaceFileIndex.search(query: query, in: workspaceFiles, limit: fileLimit)
            let fileItems = matches.map { relPath in
                let name = (relPath as NSString).lastPathComponent
                let dir = (relPath as NSString).deletingLastPathComponent
                return AgentComposerCompletionItem(
                    id: "file::\(relPath)",
                    title: name,
                    subtitle: (dir.isEmpty || dir == ".") ? nil : dir,
                    iconName: "doc.text",
                    kind: .file(relativePath: relPath)
                )
            }
            return botItems + fileItems

        case .slashCommand(_, let query):
            guard allowSlashCommands || skillPrefix == "/" else { return [] }
            let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            var seenNames = Set<String>()
            var scored: [(score: Int, order: Int, item: AgentComposerCompletionItem)] = []
            var nextOrder = 0

            if allowSlashCommands {
                for cmd in AgentComposerSlashCommand.defaults(for: agentID) {
                    let key = cmd.name.lowercased()
                    guard seenNames.insert(key).inserted else { continue }
                    if let score = AgentComposerSlashCommand.matchScore(
                        query: trimmedQuery,
                        name: cmd.name,
                        description: cmd.description
                    ) {
                        scored.append((
                            score: score,
                            order: nextOrder,
                            item: AgentComposerCompletionItem(
                                id: "cmd::\(cmd.name)",
                                title: "/\(cmd.name)",
                                subtitle: cmd.description,
                                iconName: "command",
                                kind: .slashCommand(name: cmd.name, insertsSpace: cmd.insertsSpace)
                            )
                        ))
                        nextOrder += 1
                    }
                }
            }
            if skillPrefix == "/" {
                for skill in availableSkills {
                    let key = skill.name.lowercased()
                    guard seenNames.insert(key).inserted else { continue }
                    if let score = AgentComposerSlashCommand.matchScore(
                        query: trimmedQuery,
                        name: skill.name,
                        description: skill.description
                    ) {
                        scored.append((
                            score: score,
                            order: nextOrder,
                            item: AgentComposerCompletionItem(
                                id: "skill::/\(skill.name)",
                                title: "/\(skill.name)",
                                subtitle: skill.description.isEmpty ? nil : skill.description,
                                iconName: "puzzlepiece.extension",
                                kind: .skill(name: skill.name, prefix: "/")
                            )
                        ))
                        nextOrder += 1
                    }
                }
            }
            if !trimmedQuery.isEmpty {
                scored.sort { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    return lhs.order < rhs.order
                }
            }
            return Array(scored.prefix(80).map(\.item))

        case .skillMention(_, let query):
            let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = skillPrefix ?? "$"
            var scored: [(score: Int, order: Int, item: AgentComposerCompletionItem)] = []
            for (idx, skill) in availableSkills.enumerated() {
                if let score = AgentComposerSlashCommand.matchScore(
                    query: trimmedQuery,
                    name: skill.name,
                    description: skill.description
                ) {
                    scored.append((
                        score: score,
                        order: idx,
                        item: AgentComposerCompletionItem(
                            id: "skill::\(prefix)\(skill.name)",
                            title: "\(prefix)\(skill.name)",
                            subtitle: skill.description.isEmpty ? nil : skill.description,
                            iconName: "puzzlepiece.extension",
                            kind: .skill(name: skill.name, prefix: prefix)
                        )
                    ))
                }
            }
            if !trimmedQuery.isEmpty {
                scored.sort { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    return lhs.order < rhs.order
                }
            }
            return Array(scored.prefix(80).map(\.item))
        }
    }

    func moveCompletionSelection(by delta: Int, count: Int) {
        guard count > 0 else { return }
        completionSelectedIndex = (completionSelectedIndex + delta + count) % count
    }

    func acceptSelectedCompletion(
        items: [AgentComposerCompletionItem],
        draftText: Binding<String>
    ) {
        guard let trigger = activeTrigger, !items.isEmpty else { return }
        let idx = min(max(0, completionSelectedIndex), items.count - 1)
        let chosen = items[idx]
        let replaced = AgentComposerTriggerParser.replacing(
            trigger: trigger,
            in: draftText.wrappedValue,
            with: chosen.insertionText
        )
        activeTrigger = nil
        draftText.wrappedValue = replaced.text
        caretUTF16 = replaced.caretUTF16
        requestedCaretUTF16 = replaced.caretUTF16
        focusInputTrigger &+= 1
    }

    func handleHistoryUp(draftText: Binding<String>) -> Bool {
        let trimmed = draftText.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty || historyNavigator.isBrowsing else { return false }
        let history = sessionStore.state(agentID: agentID, sessionID: sessionID).promptHistory
        guard let recalled = historyNavigator.stepBackward(
            currentDraft: draftText.wrappedValue,
            history: history
        ) else { return false }
        draftText.wrappedValue = recalled
        let end = (recalled as NSString).length
        caretUTF16 = end
        requestedCaretUTF16 = end
        return true
    }

    func handleHistoryDown(draftText: Binding<String>) -> Bool {
        guard historyNavigator.isBrowsing else { return false }
        let history = sessionStore.state(agentID: agentID, sessionID: sessionID).promptHistory
        guard let next = historyNavigator.stepForward(history: history) else {
            return false
        }
        draftText.wrappedValue = next
        let end = (next as NSString).length
        caretUTF16 = end
        requestedCaretUTF16 = end
        return true
    }
}

/// Shared Codex-style visual composer shell reused directly by both
/// `AgentDrawerComposerView` (terminal Agent sessions) and
/// `AdeckDaemonComposerView` (Bot / AdeckDaemon sessions).
///
/// Centralizes the rounded composer card, `AgentComposerTextInput`, attachment
/// chip strip, image/file clipboard paste & drag-drop, `ImagePinAnnotationSheet`,
/// `+` attachment/trigger menu, inline completion popup, prompt history recall,
/// and transient feedback banner so both composers always stay in lockstep.
/// Shared layout constants for the bottom Agent/Bot prompt composer.
enum AgentComposerLayout {
    /// Caps the floating composer width slightly wider than the 820pt reading
    /// column (`WincConversationDocument.maxColumnWidth`) so it stays centered
    /// and balanced on ultra-wide windows, matching Doubao's proportions.
    static let maxWidth: CGFloat = 860
}

struct AgentComposerBaseView<
    TopContent: View,
    LeadingControls: View,
    TrailingControls: View
>: View {
    @ObservedObject var controller: AgentComposerController
    let agentID: String
    let sessionID: String
    let workingDirectory: String?
    let placeholder: String
    let palette: CodexThreadPalette
    let outerBackground: Color
    var outerPadding: EdgeInsets = EdgeInsets(top: 12, leading: 20, bottom: 16, trailing: 20)
    var maxWidth: CGFloat? = AgentComposerLayout.maxWidth
    var isInteractiveInputMounted: Bool = true
    var persistsDraft: Bool = false
    var autoFocusOnSessionChange: Bool = false
    var allowSlashCommands: Bool = false
    var skillPrefix: String? = nil
    var availableSkills: [ALSkill] = []
    var availableBots: [AgentComposerBotMention] = []
    var onNeedSkills: (() -> Void)? = nil
    var onNeedBots: (() -> Void)? = nil
    var onPreviewImages: (([ConversationImageLightboxItem], Int) -> Void)? = nil
    @Binding var draftText: String
    let onSubmit: (Bool) -> Void
    var onOptionM: (() -> Bool)? = nil
    @ViewBuilder let topContent: () -> TopContent
    @ViewBuilder let leadingControls: () -> LeadingControls
    @ViewBuilder let trailingControls: () -> TrailingControls

    private var sessionIdentity: String {
        "\(agentID)::\(sessionID)"
    }

    var body: some View {
        let items = controller.completionItems(
            allowSlashCommands: allowSlashCommands,
            skillPrefix: skillPrefix,
            availableSkills: availableSkills,
            availableBots: availableBots
        )

        VStack(alignment: .leading, spacing: 6) {
            topContent()

            if let feedbackMessage = controller.feedbackMessage, controller.feedbackIsError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.orange)
                    Text(feedbackMessage)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 4)
                .transition(.opacity)
            }

            if controller.activeTrigger != nil, !items.isEmpty {
                inlineCompletionPopup(items: items)
                    .transition(.opacity)
            }

            VStack(alignment: .leading, spacing: 6) {
                if !controller.attachments.isEmpty {
                    attachmentStrip
                        .padding(.horizontal, 10)
                        .padding(.top, 8)
                }

                ZStack(alignment: .topLeading) {
                    if draftText.isEmpty && !controller.isComposingIME {
                        Text(placeholder)
                            .font(.system(size: 13))
                            .foregroundStyle(palette.textDim)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 6)
                            .allowsHitTesting(false)
                    } else if !isInteractiveInputMounted {
                        Text(draftText)
                            .font(.system(size: 13))
                            .foregroundStyle(palette.textPrimary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .allowsHitTesting(false)
                    }

                    // Keep the drawer slide-in/out 100% pure SwiftUI so AppKit's
                    // NSScrollView never jumps ahead of the panel transition.
                    if isInteractiveInputMounted {
                        AgentComposerTextInput(
                            text: $draftText,
                            measuredHeight: $controller.inputHeight,
                            isFocused: $controller.isInputFocused,
                            isComposingIME: $controller.isComposingIME,
                            caretUTF16: $controller.caretUTF16,
                            requestedCaretUTF16: $controller.requestedCaretUTF16,
                            focusRequestTrigger: controller.focusInputTrigger,
                            isDark: palette.isDark,
                            isCompletionActive: controller.activeTrigger != nil && !items.isEmpty,
                            onSubmit: { forceImmediate in
                                if controller.activeTrigger != nil, !items.isEmpty {
                                    controller.acceptSelectedCompletion(items: items, draftText: $draftText)
                                } else {
                                    onSubmit(forceImmediate)
                                }
                            },
                            onOptionM: onOptionM,
                            onCompletionMove: { delta in
                                controller.moveCompletionSelection(by: delta, count: items.count)
                            },
                            onCompletionAccept: {
                                controller.acceptSelectedCompletion(items: items, draftText: $draftText)
                            },
                            onCompletionDismiss: {
                                controller.activeTrigger = nil
                            },
                            onHistoryUp: {
                                controller.handleHistoryUp(draftText: $draftText)
                            },
                            onHistoryDown: {
                                controller.handleHistoryDown(draftText: $draftText)
                            },
                            onPasteImageData: { pngData in
                                controller.attachPastedImage(pngData)
                            },
                            onPasteFileURLs: { urls in
                                controller.attachFileURLs(urls)
                            },
                            onPastePromptBundle: { hasText, urls, pngs in
                                controller.attachPromptBundleAttachments(
                                    fileURLs: urls,
                                    imagePNGs: pngs,
                                    hasPromptText: hasText
                                )
                            }
                        )
                        .frame(height: controller.inputHeight)
                    } else {
                        Color.clear
                            .frame(height: controller.inputHeight)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, controller.attachments.isEmpty ? 8 : 2)

                HStack(spacing: 6) {
                    composerPlusMenu
                    leadingControls()
                    Spacer(minLength: 4)
                    trailingControls()
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.cardBg)
                    .shadow(
                        color: Color.black.opacity(palette.isDark ? 0.34 : 0.08),
                        radius: palette.isDark ? 14 : 12,
                        x: 0,
                        y: palette.isDark ? 5 : 4
                    )
                    .shadow(
                        color: Color.black.opacity(palette.isDark ? 0.22 : 0.05),
                        radius: 3,
                        x: 0,
                        y: 1
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(
                        controller.isDropTargeted
                            ? AdeckHighlight.accent
                            : (controller.isInputFocused ? AdeckHighlight.accent.opacity(0.55) : palette.border),
                        lineWidth: controller.isDropTargeted ? 1.5 : 1
                    )
            )
            .onDrop(of: [.fileURL, .image], isTargeted: $controller.isDropTargeted) { providers in
                controller.handleDropProviders(providers)
            }
        }
        .frame(maxWidth: maxWidth)
        .padding(outerPadding)
        .frame(maxWidth: .infinity)
        .background(outerBackground)
        .sheet(isPresented: $controller.isShowingImageAnnotator) {
            ImagePinAnnotationSheet { savedURL, annotations in
                let formatted = ImagePinAnnotationPromptFormatter.format(
                    imagePath: savedURL.path,
                    annotations: annotations
                )
                controller.appendAttachment(AgentComposerAttachment(
                    kind: .image(url: savedURL, annotationPrompt: formatted)
                ))
                controller.showFeedback(String(localized: "Added annotated image to draft"))
            }
        }
        .sheet(item: $controller.annotatingAttachment) { target in
            if let nsImage = NSImage(contentsOf: target.fileURL) {
                ImagePinAnnotationSheet(initialImage: nsImage) { savedURL, annotations in
                    let formatted = ImagePinAnnotationPromptFormatter.format(
                        imagePath: savedURL.path,
                        annotations: annotations
                    )
                    controller.replaceAttachment(
                        id: target.id,
                        with: AgentComposerAttachment(
                            id: target.id,
                            kind: .image(url: savedURL, annotationPrompt: formatted)
                        )
                    )
                    controller.showFeedback(String(localized: "Updated annotated image"))
                }
            }
        }
        .onAppear {
            controller.bind(
                agentID: agentID,
                sessionID: sessionID,
                workingDirectory: workingDirectory,
                persistsDraft: persistsDraft
            )
            controller.restorePersistedState(
                draftText: $draftText,
                focusAfterRestore: autoFocusOnSessionChange
            )
        }
        .onChange(of: sessionIdentity) { _, _ in
            controller.bind(
                agentID: agentID,
                sessionID: sessionID,
                workingDirectory: workingDirectory,
                persistsDraft: persistsDraft
            )
            controller.restorePersistedState(
                draftText: $draftText,
                focusAfterRestore: autoFocusOnSessionChange
            )
        }
        .onChange(of: workingDirectory) { _, newDirectory in
            controller.updateWorkingDirectory(newDirectory)
        }
        .onChange(of: draftText) { _, newValue in
            controller.syncDraftToStore(newValue)
            controller.updateInlineTrigger(
                text: newValue,
                caret: controller.caretUTF16,
                allowSlashCommands: allowSlashCommands,
                skillPrefix: skillPrefix,
                onNeedSkills: onNeedSkills,
                onNeedBots: onNeedBots
            )
        }
        .onChange(of: controller.caretUTF16) { _, newCaret in
            controller.updateInlineTrigger(
                text: draftText,
                caret: newCaret,
                allowSlashCommands: allowSlashCommands,
                skillPrefix: skillPrefix,
                onNeedSkills: onNeedSkills,
                onNeedBots: onNeedBots
            )
        }
        .onDisappear {
            controller.cancelTasks()
        }
    }

    private var composerPlusMenu: some View {
        Menu {
            Button {
                controller.openFileAttachmentPanel()
            } label: {
                Label(String(localized: "Attach Files or Images…"), systemImage: "paperclip")
            }
            .disabled(controller.attachments.count >= AgentComposerAttachmentStore.maxAttachments)

            if AgentComposerAttachmentStore.canPasteAttachment() {
                Button {
                    controller.pasteFromClipboardMenu(draftText: $draftText)
                } label: {
                    Label(String(localized: "Paste Image from Clipboard"), systemImage: "doc.on.clipboard")
                }
                .disabled(controller.attachments.count >= AgentComposerAttachmentStore.maxAttachments)
            }

            Button {
                controller.isShowingImageAnnotator = true
            } label: {
                Label(String(localized: "Annotate Image with Pins…"), systemImage: "mappin.and.ellipse")
            }
            .disabled(controller.attachments.count >= AgentComposerAttachmentStore.maxAttachments)

            Divider()

            Button {
                controller.insertTriggerToken(
                    "@",
                    draftText: $draftText,
                    allowSlashCommands: allowSlashCommands,
                    skillPrefix: skillPrefix,
                    onNeedSkills: onNeedSkills,
                    onNeedBots: onNeedBots
                )
            } label: {
                Label(
                    availableBots.isEmpty
                        ? String(localized: "Mention File (@)")
                        : String(localized: "Mention Bot or File (@)"),
                    systemImage: "at"
                )
            }

            if allowSlashCommands {
                Button {
                    controller.insertTriggerToken(
                        "/",
                        draftText: $draftText,
                        allowSlashCommands: allowSlashCommands,
                        skillPrefix: skillPrefix,
                        onNeedSkills: onNeedSkills
                    )
                } label: {
                    Label(String(localized: "Slash Commands (/)"), systemImage: "command")
                }
            }

            if let skillPrefix {
                Button {
                    controller.insertTriggerToken(
                        skillPrefix,
                        draftText: $draftText,
                        allowSlashCommands: allowSlashCommands,
                        skillPrefix: skillPrefix,
                        onNeedSkills: onNeedSkills
                    )
                } label: {
                    Label(String(localized: "Insert Skill"), systemImage: "puzzlepiece.extension")
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.textSecondary)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(palette.hoverBg.opacity(0.65))
                )
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Attach files, paste image, or insert mention"))
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(controller.attachments) { item in
                    attachmentChip(item)
                }
            }
        }
    }

    private func previewComposerImage(_ item: AgentComposerAttachment) {
        guard let onPreviewImages else {
            AgentMarkdownHostActions.presentFilePreview(item.fileURL)
            return
        }
        let imageAttachments = controller.attachments.filter(\.isImage)
        let galleryItems = imageAttachments.enumerated().map { idx, att in
            ConversationImageLightboxItem.fromFileURL(
                att.fileURL,
                id: att.id.uuidString,
                title: att.displayName,
                ordinal: imageAttachments.count > 1 ? idx + 1 : nil,
                supportsAnnotate: true
            )
        }
        let selectedIndex = imageAttachments.firstIndex(where: { $0.id == item.id }) ?? 0
        onPreviewImages(galleryItems, selectedIndex)
    }

    private func attachmentChip(_ item: AgentComposerAttachment) -> some View {
        HStack(spacing: 6) {
            if item.isImage, let image = NSImage(contentsOf: item.fileURL) {
                Button {
                    previewComposerImage(item)
                } label: {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 30, height: 30)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(String(localized: "Preview image"))
            } else {
                Button {
                    AgentMarkdownHostActions.presentFilePreview(item.fileURL)
                } label: {
                    Image(systemName: item.fileURL.hasDirectoryPath ? "folder.fill" : "doc.text.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(AdeckHighlight.foreground)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Preview File"))
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(item.displayName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                if let subtitle = item.subtitle {
                    Text(subtitle)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(item.isAnnotated ? AdeckHighlight.foreground : palette.textDim)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: 140, alignment: .leading)

            if item.isImage {
                Button {
                    controller.annotatingAttachment = item
                } label: {
                    Image(systemName: "mappin.and.ellipse")
                        .font(.system(size: 10))
                        .foregroundStyle(item.isAnnotated ? AdeckHighlight.foreground : palette.textSecondary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Annotate image with numbered pins & boxes"))
            }

            Button {
                controller.removeAttachment(id: item.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.textDim)
            }
            .buttonStyle(.plain)
            .help(String(localized: "Remove attachment"))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.hoverBg.opacity(0.85))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
        .contextMenu {
            if item.isImage {
                Button {
                    previewComposerImage(item)
                } label: {
                    Label(String(localized: "Open Image"), systemImage: "eye")
                }

                Button {
                    if AdeckImageClipboard.copyImage(at: item.fileURL) {
                        controller.showFeedback(String(localized: "Copied image"))
                    }
                } label: {
                    Label(String(localized: "Copy Image"), systemImage: "doc.on.doc")
                }

                Button {
                    controller.annotatingAttachment = item
                } label: {
                    Label(String(localized: "Annotate Image…"), systemImage: "mappin.and.ellipse")
                }
            } else {
                Button {
                    AgentMarkdownHostActions.presentFilePreview(item.fileURL)
                } label: {
                    Label(String(localized: "Preview File"), systemImage: "doc.text.magnifyingglass")
                }
            }

            Divider()

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([item.fileURL])
            } label: {
                Label(String(localized: "Reveal in Finder"), systemImage: "folder")
            }

            Button {
                AgentSessionClipboard.copy(item.fileURL.path(percentEncoded: false))
                controller.showFeedback(String(localized: "Copied path"))
            } label: {
                Label(String(localized: "Copy Path"), systemImage: "link")
            }

            Divider()

            Button(role: .destructive) {
                controller.removeAttachment(id: item.id)
            } label: {
                Label(String(localized: "Remove"), systemImage: "trash")
            }
        }
    }

    private func inlineCompletionPopup(items: [AgentComposerCompletionItem]) -> some View {
        let safeSelection = min(max(0, controller.completionSelectedIndex), max(0, items.count - 1))
        let hasBots = items.contains(where: \.isBot)
        let hasFiles = items.contains(where: \.isFile)
        let showGroupLabels = hasBots && hasFiles
        let firstFileIndex = items.firstIndex(where: \.isFile)

        let headerTitle: String = switch controller.activeTrigger {
        case .fileMention:
            if hasBots && hasFiles {
                String(localized: "Bots & Files")
            } else if hasBots {
                String(localized: "Bots")
            } else {
                String(localized: "Workspace Files")
            }
        case .slashCommand: String(localized: "Commands & Skills")
        case .skillMention: String(localized: "Skills")
        case .none: ""
        }

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(headerTitle)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.textDim)
                Spacer(minLength: 4)
                Text(String(localized: "↑↓ navigate · ↩/⇥ insert · Esc dismiss"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(palette.textDim)
            }
            .padding(.horizontal, 8)
            .padding(.top, 5)
            .padding(.bottom, 2)

            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                            if showGroupLabels && idx == 0 && item.isBot {
                                Text(String(localized: "Bots"))
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(palette.textDim)
                                    .padding(.horizontal, 8)
                                    .padding(.top, 3)
                                    .padding(.bottom, 1)
                            } else if showGroupLabels && idx == firstFileIndex {
                                Text(String(localized: "Workspace Files"))
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(palette.textDim)
                                    .padding(.horizontal, 8)
                                    .padding(.top, 6)
                                    .padding(.bottom, 1)
                            }

                            let selected = idx == safeSelection
                            Button {
                                controller.completionSelectedIndex = idx
                                controller.acceptSelectedCompletion(items: items, draftText: $draftText)
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: item.iconName)
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(
                                            selected
                                                ? AdeckHighlight.foreground
                                                : (item.isBot ? AdeckHighlight.accent : palette.textDim)
                                        )
                                        .frame(width: 14)
                                    Text(item.title)
                                        .font(.system(size: 11.5, weight: selected ? .semibold : .medium, design: .monospaced))
                                        .foregroundStyle(palette.textPrimary)
                                        .lineLimit(1)
                                    if let subtitle = item.subtitle, !subtitle.isEmpty {
                                        Text(subtitle)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(palette.textDim)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer(minLength: 4)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(selected ? AdeckHighlight.accent.opacity(0.15) : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(item.id)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.bottom, 5)
                }
                .frame(maxHeight: 224)
                .onChange(of: safeSelection) { _, idx in
                    guard items.indices.contains(idx) else { return }
                    proxy.scrollTo(items[idx].id)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(palette.isDark ? 0.35 : 0.10), radius: 10, y: 3)
    }
}

extension AgentComposerBaseView where TopContent == EmptyView {
    init(
        controller: AgentComposerController,
        agentID: String,
        sessionID: String,
        workingDirectory: String?,
        placeholder: String,
        palette: CodexThreadPalette,
        outerBackground: Color,
        outerPadding: EdgeInsets = EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16),
        isInteractiveInputMounted: Bool = true,
        persistsDraft: Bool = false,
        autoFocusOnSessionChange: Bool = false,
        allowSlashCommands: Bool = false,
        skillPrefix: String? = nil,
        availableSkills: [ALSkill] = [],
        availableBots: [AgentComposerBotMention] = [],
        onNeedSkills: (() -> Void)? = nil,
        onNeedBots: (() -> Void)? = nil,
        draftText: Binding<String>,
        onSubmit: @escaping (Bool) -> Void,
        @ViewBuilder leadingControls: @escaping () -> LeadingControls,
        @ViewBuilder trailingControls: @escaping () -> TrailingControls
    ) {
        self.init(
            controller: controller,
            agentID: agentID,
            sessionID: sessionID,
            workingDirectory: workingDirectory,
            placeholder: placeholder,
            palette: palette,
            outerBackground: outerBackground,
            outerPadding: outerPadding,
            isInteractiveInputMounted: isInteractiveInputMounted,
            persistsDraft: persistsDraft,
            autoFocusOnSessionChange: autoFocusOnSessionChange,
            allowSlashCommands: allowSlashCommands,
            skillPrefix: skillPrefix,
            availableSkills: availableSkills,
            availableBots: availableBots,
            onNeedSkills: onNeedSkills,
            onNeedBots: onNeedBots,
            draftText: draftText,
            onSubmit: onSubmit,
            topContent: { EmptyView() },
            leadingControls: leadingControls,
            trailingControls: trailingControls
        )
    }
}

/// Payload snapshot emitted immediately on submit so `AgentSessionDetailView`
/// can render the user's message optimistically before the CLI writes to disk.
struct AgentOptimisticSubmission: Equatable {
    let payload: String
    let trimmedText: String
    let attachments: [AgentComposerAttachment]
}

/// Restores composer draft text and attachments cleanly after a failed send,
/// preserving any new content the user may have begun typing during an async failure.
enum AgentComposerDraftRestoration {
    struct RestoredState: Equatable {
        let draftText: String
        let attachments: [AgentComposerAttachment]
    }

    static func restore(
        originalDraft: String,
        originalAttachments: [AgentComposerAttachment],
        currentDraft: String,
        currentAttachments: [AgentComposerAttachment]
    ) -> RestoredState {
        let restoredDraft: String = {
            if currentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return originalDraft
            }
            if originalDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || currentDraft == originalDraft {
                return currentDraft
            }
            return "\(originalDraft)\n\(currentDraft)"
        }()

        var mergedAttachments = originalAttachments
        for existing in currentAttachments {
            if !mergedAttachments.contains(where: {
                $0.fileURL == existing.fileURL && $0.isAnnotated == existing.isAnnotated
            }) {
                mergedAttachments.append(existing)
            }
        }
        return RestoredState(draftText: restoredDraft, attachments: mergedAttachments)
    }
}

/// Codex-inspired bottom composer docked inside `AgentSessionDetailView` when
/// inspecting a live running Agent session. Sends prompts, model switches,
/// effort adjustments, slash commands, and interactive terminal confirmation
/// responses directly into the bound terminal pane.
struct AgentDrawerComposerView: View {
    let record: AgentSessionRecord
    let workingDirectory: String?
    let liveState: AgentDrawerLiveState
    let detectedModel: String?
    let tokenUsage: AgentTokenUsage?
    var pendingQuestionFallback: [AgentParsedQuestionItem] = []
    var escapeCoordinator: AgentComposerEscapeCoordinator?
    let isInteractiveInputMounted: Bool
    let palette: CodexThreadPalette
    @Binding var draftText: String
    var onOpenTerminal: (() -> Void)? = nil
    var onPreviewImages: (([ConversationImageLightboxItem], Int) -> Void)? = nil
    var hasTerminalQueuedPrompt: Bool = false
    var onOptimisticMessageSubmitted: ((AgentOptimisticSubmission) -> String?)? = nil
    var onOptimisticMessageTerminalQueued: ((String?) -> Void)? = nil
    var onOptimisticMessageDismissed: ((String?) -> Void)? = nil
    var onOptimisticMessageFailed: ((String?, String) -> Void)? = nil
    var onPromoteTerminalQueued: (() -> Void)? = nil
    var onConversationReset: (() -> Void)? = nil
    var isSideChatEnabled: Bool = false
    var onSubmitSideChat: ((AgentSideChatSlashCommand) -> Void)? = nil
    let onMessageSent: () -> Void
    let onSessionEnded: () -> Void

    @ObservedObject private var sessionStore = AgentComposerSessionStateStore.shared
    @ObservedObject private var hostQueueStore = HostAgentInputQueueStore.shared
    @ObservedObject private var adeckDaemonStore = AdeckDaemonStore.shared
    @StateObject private var composer = AgentComposerController()

    @State private var previousBusyState = false
    @State private var autoFlushQueueTask: Task<Void, Never>?
    @State private var catalog = AgentLiveModelCatalogSnapshot.empty
    @State private var resolvedModel = AgentLiveModelResolution(modelID: nil, displayName: nil, effort: nil)
    @State private var selectedEffortOverride: AgentLiveEffortOption?
    @State private var viewportPermissionMode: AgentLivePermissionMode?
    @State private var isShowingModelPicker = false
    @State private var modelSearchQuery = ""
    @State private var isShowingSkillsPicker = false
    @State private var skillSearchQuery = ""
    @State private var availableSkills: [ALSkill] = []
    @State private var isLoadingSkills = false
    @State private var hasLoadedSkills = false
    @State private var isShowingCustomModelInput = false
    @State private var customModelDraft = ""
    @State private var activeTerminalPrompt: AgentTerminalPrompt?
    @State private var isReviewingPrompt = false
    @State private var preReviewPromptSnapshot: AgentTerminalPrompt?
    @State private var promptTransitionGraceUntil: Date?
    @State private var waitingAttentionSince: Date?
    @State private var activeWriteInOptionID: Int?
    @State private var writeInDraft = ""
    @State private var writeInFocusTrigger = 0
    @State private var isSubmittingWriteIn = false
    @State private var isConfirmingPromptInterrupt = false
    @State private var promptPollTask: Task<Void, Never>?
    @State private var rapidCheckTask: Task<Void, Never>?
    @State private var modeSwitchTask: Task<Void, Never>?
    @State private var skillsLoadTask: Task<Void, Never>?
    @State private var catalogReloadToken = 0
    @State private var customModelFocusTrigger = 0
    @FocusState private var isCustomModelFocused: Bool
    @FocusState private var isModelSearchFocused: Bool
    @FocusState private var isSkillSearchFocused: Bool
    @FocusState private var isWriteInFocused: Bool

    private static let fullAccessAmber = Color(red: 0.90, green: 0.68, blue: 0.16)

    private var agentID: String { record.source.id }

    private var sessionState: AgentComposerSessionStateStore.SessionState {
        sessionStore.state(agentID: agentID, sessionID: record.id)
    }

    private var queuedMessages: [AgentComposerQueuedItem] {
        sessionState.queuedMessages
    }

    private var capabilities: AgentComposerCapabilities {
        AgentComposerCapabilities.forAgent(agentID)
    }

    private var interactiveInputPolicy: AgentInteractiveInputPolicy {
        AgentInteractiveInputPolicyRegistry.policy(for: agentID)
    }

    private var hostQueueSnapshot: HostAgentQueueSnapshot? {
        guard let surfaceID = record.boundLiveSurfaceID else { return nil }
        guard let snapshot = hostQueueStore.snapshot(forSurfaceID: surfaceID),
              !snapshot.items.isEmpty else {
            return nil
        }
        return snapshot
    }

    private var availableEffortOptions: [AgentLiveEffortOption] {
        switch capabilities.effortSwitching {
        case .directEffortCommand:
            return AgentLiveEffortOption.allCases
        case .modelReasoningFlag:
            if let matched = catalog.matchingOption(for: activeModelID ?? resolvedModel.displayName),
               let supported = matched.supportedEfforts {
                return supported
            }
            return [.low, .medium, .high, .xhigh]
        case .unsupported:
            return []
        }
    }

    private var canSendDraft: Bool {
        composer.hasSubmittableContent(draftText: draftText)
    }

    private var composerPlaceholder: String {
        if liveState.isBusy {
            if interactiveInputPolicy.busySteer == .altM {
                return String(localized: "Queue a follow-up… (Enter to queue, ⌘↩ or ⌥M to steer)")
            }
            if interactiveInputPolicy.supportsNativeSteer {
                return String(localized: "Queue a follow-up… (Enter to queue, ⌘↩ to steer)")
            }
            return String(localized: "Queue a follow-up… (Enter to queue)")
        }
        return String(
            format: String(localized: "Message %@… (@ files, / commands, ⌘V paste image)"),
            record.source.displayName
        )
    }

    private var activeModelLabel: String {
        if let display = resolvedModel.displayName, !display.isEmpty {
            return display
        }
        if let id = resolvedModel.modelID, !id.isEmpty {
            return id
        }
        return String(localized: "Model")
    }

    private var activeModelID: String? {
        resolvedModel.modelID
    }

    private var activeEffort: AgentLiveEffortOption? {
        selectedEffortOverride ?? resolvedModel.effort
    }

    private var activePermissionMode: AgentLivePermissionMode {
        viewportPermissionMode
            ?? resolvedModel.permissionMode
            ?? AgentLivePermissionMode(rawModeValue: liveState.permissionMode)
            ?? .defaultMode
    }

    private var isCurrentPromptReview: Bool {
        if case .review? = activeTerminalPrompt?.kind {
            return true
        }
        return false
    }

    private var isInteractivePromptActive: Bool {
        activeTerminalPrompt != nil || isReviewingPrompt || liveState.isWaitingAttention
    }

    private var canInterruptSession: Bool {
        liveState.isBusy || isInteractivePromptActive
    }

    private var isWithinPromptTransitionGrace: Bool {
        guard let until = promptTransitionGraceUntil else { return false }
        return Date() < until
    }

    private var shouldShowPendingQuestionFallback: Bool {
        guard liveState.isWaitingAttention,
              !pendingQuestionFallback.isEmpty,
              activeTerminalPrompt == nil,
              !isReviewingPrompt,
              !isWithinPromptTransitionGrace else {
            return false
        }
        guard let since = waitingAttentionSince else { return false }
        return Date().timeIntervalSince(since) >= 0.9
    }

    var body: some View {
        AgentComposerBaseView(
            controller: composer,
            agentID: agentID,
            sessionID: record.id,
            workingDirectory: workingDirectory,
            placeholder: composerPlaceholder,
            palette: palette,
            outerBackground: palette.canvasBg,
            isInteractiveInputMounted: isInteractiveInputMounted,
            persistsDraft: true,
            autoFocusOnSessionChange: false,
            allowSlashCommands: true,
            skillPrefix: capabilities.skillPrefix,
            availableSkills: availableSkills,
            availableBots: adeckDaemonStore.bots
                .filter { $0.enabled && $0.deletedAt == nil }
                .map(AgentComposerBotMention.init(profile:)),
            onNeedSkills: {
                if !hasLoadedSkills {
                    loadSkillsAsync(forceRefresh: false)
                }
            },
            onNeedBots: {
                adeckDaemonStore.refreshBots()
            },
            onPreviewImages: onPreviewImages,
            draftText: $draftText,
            onSubmit: { forceImmediate in
                submitDraft(forceSteerImmediate: forceImmediate)
            },
            onOptionM: {
                guard liveState.isBusy, interactiveInputPolicy.busySteer == .altM else {
                    return false
                }
                if canSendDraft {
                    submitDraft(forceSteerImmediate: true)
                    return true
                }
                if hasTerminalQueuedPrompt, let onPromoteTerminalQueued {
                    onPromoteTerminalQueued()
                    return true
                }
                return false
            },
            topContent: {
                if isSideChatEnabled,
                   let armed = AgentSideChatSlashCommandParser.armedPrefix(for: draftText) {
                    HStack(spacing: 6) {
                        Image(systemName: "bubble.left.and.text.bubble.right.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(AdeckHighlight.foreground)
                        Text(String(format: String(localized: "%@ will open in ephemeral Side Chat without interrupting the main Agent"), armed))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AdeckHighlight.foreground)
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(AdeckHighlight.softFill)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(AdeckHighlight.softBorder, lineWidth: 1)
                    )
                    .padding(.bottom, 4)
                    .transition(.opacity)
                }

                if isReviewingPrompt || isCurrentPromptReview {
                    terminalReviewCard(activeTerminalPrompt)
                        .transition(.opacity)
                } else if let prompt = activeTerminalPrompt {
                    terminalPromptCard(AgentTerminalPromptParser.enrichPrompt(prompt, with: pendingQuestionFallback))
                        .transition(.opacity)
                } else if shouldShowPendingQuestionFallback {
                    pendingQuestionFallbackCard(pendingQuestionFallback)
                        .transition(.opacity)
                }

                if isShowingCustomModelInput, capabilities.modelSwitching == .searchableCatalog {
                    customModelInputRow
                }

                if let hostQueue = hostQueueSnapshot {
                    hostQueuedMessagesTray(hostQueue)
                        .transition(.opacity)
                }

                if !queuedMessages.isEmpty {
                    queuedMessagesTray
                        .transition(.opacity)
                }
            },
            leadingControls: {
                switch capabilities.modelSwitching {
                case .searchableCatalog:
                    modelSwitcherButton
                case let .terminalPickerOnly(pickerCmd):
                    terminalOnlyModelButton(command: pickerCmd)
                case .unsupported:
                    EmptyView()
                }

                if !availableEffortOptions.isEmpty {
                    effortSwitcherMenu
                }

                if capabilities.modeSwitching != .unsupported {
                    modeSwitcherMenu
                }

                if capabilities.skillPrefix != nil {
                    skillsPickerButton
                }
            },
            trailingControls: {
                AgentContextRingButton(
                    snapshot: AgentContextSnapshot.build(
                        usage: tokenUsage,
                        activeModelID: activeModelID ?? detectedModel,
                        activeModelDisplayName: activeModelLabel
                    ),
                    palette: palette,
                    isBusy: liveState.isBusy,
                    compactCommand: capabilities.compactCommand,
                    onCompact: capabilities.compactCommand != nil ? {
                        sendCompactContext()
                    } : nil
                )

                if canInterruptSession {
                    Button {
                        if isInteractivePromptActive {
                            isConfirmingPromptInterrupt.toggle()
                        } else if AgentSessionActions.interruptLiveSession(
                            agentID: agentID,
                            sessionID: record.id,
                            liveSurfaceID: record.boundLiveSurfaceID,
                            useCtrlC: false
                        ) {
                            scheduleRapidPromptAndModelRefresh()
                            onMessageSent()
                        } else {
                            handleSessionEnded()
                        }
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(Color.red.opacity(0.85)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(
                        isInteractivePromptActive
                            ? String(localized: "Interrupt session")
                            : String(localized: "Stop current generation")
                    )
                    .accessibilityIdentifier("agent-composer-stop-button")
                    .popover(isPresented: $isConfirmingPromptInterrupt, arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.octagon.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(Color.red)
                                Text(String(localized: "Interrupt current session?"))
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            Text(String(localized: "Stops the active prompt and interrupts this Agent turn."))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 8) {
                                Spacer(minLength: 0)
                                Button(String(localized: "Cancel")) {
                                    isConfirmingPromptInterrupt = false
                                }
                                .controlSize(.small)
                                Button(String(localized: "Interrupt"), role: .destructive) {
                                    performConfirmedPromptInterrupt()
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.red)
                                .controlSize(.small)
                            }
                        }
                        .padding(12)
                        .frame(width: 256)
                    }

                    if liveState.isBusy && canSendDraft && interactiveInputPolicy.supportsNativeSteer {
                        Button {
                            submitDraft(forceSteerImmediate: true)
                        } label: {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                                .frame(width: 26, height: 26)
                                .background(Circle().fill(palette.hoverBg))
                                .overlay(Circle().stroke(palette.border, lineWidth: 1))
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help(
                            interactiveInputPolicy.busySteer == .altM
                                ? String(localized: "Steer immediately (⌘↩ or ⌥M)")
                                : String(localized: "Steer immediately (⌘↩)")
                        )
                        .accessibilityIdentifier("agent-composer-steer-button")
                    }
                }

                Button {
                    submitDraft(forceSteerImmediate: false)
                } label: {
                    Image(systemName: liveState.isBusy ? "clock.arrow.circlepath" : "arrow.up")
                        .font(.system(size: liveState.isBusy ? 11.5 : 12, weight: .bold))
                        .foregroundStyle(canSendDraft ? (palette.isDark ? Color.black : Color.white) : palette.textDim)
                        .frame(width: 26, height: 26)
                        .background(
                            Circle().fill(
                                canSendDraft
                                    ? (palette.isDark ? Color.white : Color.primary)
                                    : palette.hoverBg
                            )
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canSendDraft)
                .help(
                    liveState.isBusy
                        ? String(localized: "Queue follow-up (Enter)")
                        : String(localized: "Send to terminal (Enter)")
                )
                .accessibilityIdentifier("agent-composer-send-button")
            }
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-composer-container")
        .task(id: "\(record.id)|\(detectedModel ?? "")|\(liveState.liveModel ?? "")|\(liveState.permissionMode ?? "")|\(catalogReloadToken)") {
            await refreshCatalogAndActiveModel()
        }
        .onAppear {
            previousBusyState = liveState.isBusy
            waitingAttentionSince = liveState.isWaitingAttention ? Date() : nil
            registerEscapeHandler()
            startTerminalPromptPolling()
            if capabilities.skillPrefix != nil {
                loadSkillsAsync(forceRefresh: false)
            }
        }
        .onChange(of: liveState.isBusy) { oldBusy, newBusy in
            if oldBusy && !newBusy {
                scheduleAutoFlushQueueIfIdle()
            }
            previousBusyState = newBusy
        }
        .onChange(of: liveState.status) { _, newStatus in
            if newStatus == .waitingApproval || newStatus == .waitingQuestion {
                if waitingAttentionSince == nil {
                    waitingAttentionSince = Date()
                }
                refreshTerminalPrompt(bypassCache: true)
            } else {
                waitingAttentionSince = nil
                if !isReviewingPrompt {
                    isConfirmingPromptInterrupt = false
                }
            }
            registerEscapeHandler()
        }
        .onChange(of: activeTerminalPrompt) { oldPrompt, newPrompt in
            if oldPrompt?.title != newPrompt?.title {
                activeWriteInOptionID = nil
                writeInDraft = ""
                isSubmittingWriteIn = false
            }
            if newPrompt == nil && !liveState.isBusy && !isReviewingPrompt {
                scheduleAutoFlushQueueIfIdle()
            }
            registerEscapeHandler()
        }
        .onChange(of: isReviewingPrompt) { _, _ in
            registerEscapeHandler()
        }
        .onChange(of: activeWriteInOptionID) { _, _ in
            registerEscapeHandler()
        }
        .onChange(of: isConfirmingPromptInterrupt) { _, _ in
            registerEscapeHandler()
        }
        .onDisappear {
            escapeCoordinator?.handleEscape = nil
            promptPollTask?.cancel()
            promptPollTask = nil
            rapidCheckTask?.cancel()
            rapidCheckTask = nil
            modeSwitchTask?.cancel()
            modeSwitchTask = nil
            skillsLoadTask?.cancel()
            skillsLoadTask = nil
            autoFlushQueueTask?.cancel()
            autoFlushQueueTask = nil
        }
    }

    // MARK: - Follow-Up Queue Tray

    private func hostQueuedMessagesTray(_ snapshot: HostAgentQueueSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: snapshot.canDismissOverlay ? "exclamationmark.triangle.fill" : "clock.arrow.circlepath")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(snapshot.canDismissOverlay ? Color.orange : AdeckHighlight.foreground)
                Text(hostQueueStatusTitle(for: snapshot))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if snapshot.canDismissOverlay {
                    Button {
                        _ = AdeckHUDManager.shared.dismissOverlayAndFlushHostQueue(
                            surfaceID: snapshot.surfaceID
                        )
                        showFeedback(String(localized: "Dismissing terminal overlay and sending…"))
                    } label: {
                        Text(String(localized: "Close Overlay & Send"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(AdeckHighlight.foreground)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(AdeckHighlight.accent.opacity(0.16))
                            )
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Send Esc to close the open terminal panel and deliver queued messages"))
                    .accessibilityIdentifier("agent-host-queue-dismiss-overlay-button")
                }
            }
            .padding(.horizontal, 4)

            ForEach(snapshot.items) { item in
                HStack(spacing: 7) {
                    if item.mode == .steer {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(AdeckHighlight.foreground)
                    }
                    Text(item.previewLine)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button {
                        _ = AdeckHUDManager.shared.removeHostQueuedItem(
                            surfaceID: snapshot.surfaceID,
                            id: item.id
                        )
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Remove queued message"))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(palette.cardBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(
                            snapshot.canDismissOverlay ? Color.orange.opacity(0.35) : palette.border,
                            lineWidth: 1
                        )
                )
            }
        }
    }

    private func hostQueueStatusTitle(for snapshot: HostAgentQueueSnapshot) -> String {
        switch snapshot.blockReason {
        case .overlayOpen, .notAtMainComposer:
            return String(localized: "Terminal panel is open · staged to avoid misdirected keys")
        case .userDraftPresent:
            return String(localized: "Unsent draft in terminal · waiting to send")
        case .interactivePrompt:
            return String(localized: "Waiting for terminal prompt · staged safely")
        case .pendingLaunch:
            return String(localized: "Agent starting up · will send automatically")
        case .agentBusyHostQueue, nil:
            return String(
                format: String(localized: "Queued (%lld) · sends automatically when idle"),
                Int64(snapshot.items.count)
            )
        }
    }

    private var queuedMessagesTray: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(AdeckHighlight.foreground)
                Text(String(
                    format: String(localized: "Queued (%lld) · sends automatically when idle"),
                    Int64(queuedMessages.count)
                ))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(palette.textSecondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)

            ForEach(queuedMessages) { item in
                HStack(spacing: 7) {
                    Text(item.previewLine)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !item.attachments.isEmpty {
                        Text("+\(item.attachments.count)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(AdeckHighlight.foreground)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(AdeckHighlight.accent.opacity(0.14)))
                    }
                    Spacer(minLength: 4)
                    if interactiveInputPolicy.supportsNativeSteer {
                        Button {
                            steerQueuedItemNow(item)
                        } label: {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(AdeckHighlight.foreground)
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Steer now"))
                    }

                    Button {
                        editQueuedItem(item)
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Edit in composer"))

                    Button {
                        _ = sessionStore.removeQueued(id: item.id, agentID: agentID, sessionID: record.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Remove queued message"))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(palette.cardBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(palette.border, lineWidth: 1)
                )
            }
        }
    }

    // MARK: - Interactive Terminal Confirmation Card

    private func focusPromptTerminal() {
        if let onOpenTerminal {
            onOpenTerminal()
        } else if !AgentSessionActions.focusLiveSessionInTerminal(
            agentID: agentID,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID
        ) {
            handleSessionEnded()
        }
    }

    private func copyPromptTextToClipboard(_ text: String, feedback: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        showFeedback(feedback)
    }

    private func promptFullCopyText(_ prompt: AgentTerminalPrompt) -> String {
        var lines: [String] = [prompt.title]
        lines.append(contentsOf: prompt.details)
        if case let .numberedChoice(options, _) = prompt.kind {
            for option in options {
                if let detail = option.detail, !detail.isEmpty {
                    lines.append("\(option.number). \(option.label) — \(detail)")
                } else {
                    lines.append("\(option.number). \(option.label)")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private func terminalPromptCard(_ prompt: AgentTerminalPrompt) -> some View {
        let nav = prompt.navigationHints
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.bubble.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.orange)
                    .padding(.top, 1.5)
                Text(prompt.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let progress = prompt.questionProgress {
                    Text("\(progress.current)/\(progress.total)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(palette.hoverBg))
                }
                Button {
                    focusPromptTerminal()
                } label: {
                    Image(systemName: "terminal")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.textDim)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Focus live terminal"))
            }

            if !prompt.details.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(prompt.details.prefix(4).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            switch prompt.kind {
            case let .numberedChoice(options, selectedIndex):
                let optionsStack = VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(options.enumerated()), id: \.element.id) { idx, option in
                        if option.opensFreeTextInput && activeWriteInOptionID == option.id {
                            inlineWriteInOptionRow(
                                prompt: prompt,
                                option: option,
                                targetIndex: idx,
                                currentIndex: selectedIndex
                            )
                        } else {
                            Button {
                                respondToNumberedPrompt(
                                    prompt: prompt,
                                    option: option,
                                    targetIndex: idx,
                                    currentIndex: selectedIndex
                                )
                            } label: {
                                let showCheckbox = nav.isMultiSelect && !option.opensFreeTextInput
                                let isChecked = option.isChecked ?? false
                                HStack(alignment: .top, spacing: 8) {
                                    Text("\(option.number).")
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle((option.isSelected || isChecked) ? AdeckHighlight.foreground : palette.textDim)
                                        .padding(.top, 0.5)
                                    if showCheckbox || option.isChecked != nil {
                                        Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(isChecked ? AdeckHighlight.foreground : palette.textDim)
                                            .padding(.top, 1)
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(option.label)
                                            .font(.system(size: 11.5, weight: (option.isSelected || isChecked) ? .semibold : .medium))
                                            .foregroundStyle(palette.textPrimary)
                                            .lineLimit(5)
                                            .multilineTextAlignment(.leading)
                                            .fixedSize(horizontal: false, vertical: true)
                                        if let detail = option.detail, !detail.isEmpty {
                                            Text(detail)
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(palette.textSecondary)
                                                .lineLimit(3)
                                                .multilineTextAlignment(.leading)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    if option.opensFreeTextInput {
                                        Image(systemName: "pencil")
                                            .font(.system(size: 10))
                                            .foregroundStyle(AdeckHighlight.foreground)
                                            .padding(.top, 2)
                                    } else if !nav.isMultiSelect && option.isSelected {
                                        Image(systemName: "return")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(AdeckHighlight.foreground)
                                            .padding(.top, 2)
                                    }
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(
                                            (isChecked || option.isSelected)
                                                ? AdeckHighlight.accent.opacity(isChecked ? 0.17 : 0.12)
                                                : palette.hoverBg.opacity(0.75)
                                        )
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .stroke(
                                            (isChecked || option.isSelected)
                                                ? AdeckHighlight.accent.opacity(0.45)
                                                : palette.border,
                                            lineWidth: 1
                                        )
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(
                                option.opensFreeTextInput
                                    ? String(localized: "Type your answer…")
                                    : (nav.isMultiSelect
                                        ? ShortcutTooltipFormatter.tooltip(String(localized: "Toggle option"), shortcut: "Space")
                                        : ShortcutTooltipFormatter.tooltip(String(localized: "Select option"), shortcut: "Enter"))
                            )
                            .contextMenu {
                                Button(String(localized: "Copy Option")) {
                                    let text = option.detail.map { "\(option.label) — \($0)" } ?? option.label
                                    copyPromptTextToClipboard(text, feedback: String(localized: "Copied option"))
                                }
                                Button(String(localized: "Copy Question")) {
                                    copyPromptTextToClipboard(promptFullCopyText(prompt), feedback: String(localized: "Copied question"))
                                }
                                Divider()
                                Button(String(localized: "Focus Live Terminal")) {
                                    focusPromptTerminal()
                                }
                            }
                        }
                    }
                }
                if options.count > 4 || options.contains(where: { $0.label.count > 90 || $0.detail != nil }) {
                    ScrollView(.vertical) {
                        optionsStack
                    }
                    .frame(maxHeight: 240)
                    .scrollIndicators(.automatic)
                } else {
                    optionsStack
                }

            case let .yesNo(defaultYes):
                HStack(spacing: 8) {
                    Button {
                        respondToYesNoPrompt(confirmed: true)
                    } label: {
                        Text(String(localized: "Confirm (Yes)"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(defaultYes ? Color.white : palette.textPrimary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(defaultYes ? AdeckHighlight.solidFill : palette.hoverBg)
                            )
                    }
                    .buttonStyle(.plain)

                    Button {
                        respondToYesNoPrompt(confirmed: false)
                    } label: {
                        Text(String(localized: "Decline (No)"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.textPrimary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(palette.hoverBg)
                            )
                    }
                    .buttonStyle(.plain)
                }

            case .review:
                EmptyView()
            }

            HStack(spacing: 6) {
                if nav.isMultiSelect {
                    Text(String(localized: "Select one or more, then confirm"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textDim)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if nav.canGoPrevious {
                    Button {
                        sendPromptNavigationKey(.arrowLeft)
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 9, weight: .semibold))
                            Text(String(localized: "Prev"))
                        }
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(palette.hoverBg)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(ShortcutTooltipFormatter.tooltip(String(localized: "Previous question"), shortcut: "←"))
                    .accessibilityIdentifier("agent-composer-prompt-prev-button")
                }
                if nav.canGoNext {
                    Button {
                        sendPromptNavigationKey(.arrowRight)
                    } label: {
                        HStack(spacing: 2) {
                            Text(String(localized: "Next"))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(palette.hoverBg)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(ShortcutTooltipFormatter.tooltip(String(localized: "Next question"), shortcut: "→"))
                    .accessibilityIdentifier("agent-composer-prompt-next-button")
                }
                if nav.isMultiSelect {
                    Button {
                        confirmMultiSelectPrompt(prompt: prompt)
                    } label: {
                        Text(String(localized: "Confirm"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(AdeckHighlight.solidFill)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(ShortcutTooltipFormatter.tooltip(String(localized: "Confirm selection"), shortcut: "Enter"))
                    .accessibilityIdentifier("agent-composer-prompt-confirm-button")
                }
                if nav.canReview {
                    Button {
                        openPromptReview(from: prompt)
                    } label: {
                        Text(String(localized: "Review"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(AdeckHighlight.foreground)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(AdeckHighlight.accent.opacity(0.14))
                            )
                    }
                    .buttonStyle(.plain)
                    .help(ShortcutTooltipFormatter.tooltip(String(localized: "Review answers"), shortcut: "⌃R"))
                    .accessibilityIdentifier("agent-composer-prompt-review-button")
                }
                if prompt.canCancelWithEscape {
                    let escapeLabel = nav.escapeSkipsQuestion
                        ? String(localized: "Skip (Esc)")
                        : String(localized: "Cancel (Esc)")
                    let escapeTooltip = nav.escapeSkipsQuestion
                        ? ShortcutTooltipFormatter.tooltip(String(localized: "Skip question"), shortcut: "Esc")
                        : ShortcutTooltipFormatter.tooltip(String(localized: "Cancel prompt"), shortcut: "Esc")
                    Button {
                        cancelTerminalPrompt(skipsQuestion: nav.escapeSkipsQuestion)
                    } label: {
                        Text(escapeLabel)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(palette.hoverBg)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(escapeTooltip)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.orange.opacity(0.45), lineWidth: 1)
        )
        .contextMenu {
            Button(String(localized: "Copy Question")) {
                copyPromptTextToClipboard(promptFullCopyText(prompt), feedback: String(localized: "Copied question"))
            }
            Button(String(localized: "Focus Live Terminal")) {
                focusPromptTerminal()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-composer-terminal-prompt-card")
    }

    private func inlineWriteInOptionRow(
        prompt: AgentTerminalPrompt,
        option: AgentTerminalPrompt.Option,
        targetIndex: Int,
        currentIndex: Int
    ) -> some View {
        let canSubmit = !writeInDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSubmittingWriteIn
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("\(option.number).")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(AdeckHighlight.foreground)
                Text(option.label)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }

            HStack(spacing: 6) {
                TextField(String(localized: "Type your answer…"), text: $writeInDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textPrimary)
                    .focused($isWriteInFocused)
                    .autoFocusOnAppear($isWriteInFocused, trigger: writeInFocusTrigger)
                    .onSubmit {
                        if canSubmit {
                            submitInlineWriteIn(
                                prompt: prompt,
                                option: option,
                                targetIndex: targetIndex,
                                currentIndex: currentIndex
                            )
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(palette.canvasBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(AdeckHighlight.accent.opacity(0.45), lineWidth: 1)
                    )

                Button(String(localized: "Cancel")) {
                    cancelInlineWriteIn()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(palette.textSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(palette.hoverBg)
                )

                Button {
                    submitInlineWriteIn(
                        prompt: prompt,
                        option: option,
                        targetIndex: targetIndex,
                        currentIndex: currentIndex
                    )
                } label: {
                    Text(String(localized: "Submit"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(canSubmit ? Color.white : palette.textDim)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(canSubmit ? AdeckHighlight.solidFill : palette.hoverBg)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(AdeckHighlight.accent.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(AdeckHighlight.accent.opacity(0.45), lineWidth: 1)
        )
        .accessibilityIdentifier("agent-composer-inline-writein-row")
    }

    private func terminalReviewCard(_ prompt: AgentTerminalPrompt?) -> some View {
        let summaryLines: [String]
        let canSubmitAll: Bool
        if case let .review(lines, submitAll, _)? = prompt?.kind {
            summaryLines = lines
            canSubmitAll = submitAll
        } else {
            summaryLines = []
            canSubmitAll = false
        }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(AdeckHighlight.foreground)
                Text(String(localized: "Review Answers"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Spacer(minLength: 4)
                Button {
                    focusPromptTerminal()
                } label: {
                    Image(systemName: "terminal")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.textDim)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Focus live terminal"))
            }

            if !summaryLines.isEmpty {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(summaryLines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 11))
                                .foregroundStyle(palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 190)
                .scrollIndicators(.automatic)
            } else {
                Text(String(localized: "Press Esc or click Back to return to the question options."))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 6) {
                Spacer(minLength: 4)
                Button {
                    exitPromptReview()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 9, weight: .semibold))
                        Text(String(localized: "Back to Options"))
                    }
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.textPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(palette.hoverBg)
                    )
                }
                .buttonStyle(.plain)
                .help(ShortcutTooltipFormatter.tooltip(String(localized: "Return to options"), shortcut: "Esc"))
                .accessibilityIdentifier("agent-composer-review-back-button")

                if canSubmitAll {
                    Button {
                        submitPromptReviewAll()
                    } label: {
                        Text(String(localized: "Submit All"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(AdeckHighlight.solidFill)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(ShortcutTooltipFormatter.tooltip(String(localized: "Submit All"), shortcut: "Enter"))
                    .accessibilityIdentifier("agent-composer-review-submit-button")
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(AdeckHighlight.accent.opacity(0.45), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-composer-terminal-review-card")
    }

    /// Structured fallback card rendered when the session is waiting for user
    /// input and the latest turn has a pending `ask_question` / `AskUserQuestion`
    /// tool call, but the live terminal viewport does not currently display the
    /// interactive TUI picker (e.g. scrolled scrollback or remote session).
    private func pendingQuestionFallbackCard(_ questions: [AgentParsedQuestionItem]) -> some View {
        let fullText = AgentQuestionToolParser.plainTextSummary(for: questions)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "exclamationmark.bubble.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.orange)
                Text(
                    questions.count > 1
                        ? String(format: String(localized: "Waiting for input (%lld questions)"), Int64(questions.count))
                        : String(localized: "Waiting for input")
                )
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
                Spacer(minLength: 4)
                Button {
                    focusPromptTerminal()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "terminal")
                            .font(.system(size: 10, weight: .medium))
                        Text(String(localized: "Answer in Terminal"))
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(AdeckHighlight.foreground)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(AdeckHighlight.accent.opacity(0.14))
                    )
                }
                .buttonStyle(.plain)
                .help(String(localized: "Focus live terminal"))
            }

            Text(String(localized: "Direct submission is unavailable for this prompt here. Open Terminal to answer."))
                .font(.system(size: 10.5))
                .foregroundStyle(palette.textDim)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(questions.enumerated()), id: \.offset) { qIdx, item in
                        VStack(alignment: .leading, spacing: 4) {
                            let prefix = questions.count > 1 ? "\(qIdx + 1)/\(questions.count) · " : ""
                            Text("\(prefix)\(item.question)")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)

                            if !item.options.isEmpty {
                                VStack(alignment: .leading, spacing: 3) {
                                    ForEach(Array(item.options.enumerated()), id: \.offset) { optIdx, opt in
                                        HStack(alignment: .top, spacing: 6) {
                                            Text("\(optIdx + 1).")
                                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(palette.textDim)
                                            VStack(alignment: .leading, spacing: 1.5) {
                                                Text(opt.label)
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(palette.textSecondary)
                                                    .fixedSize(horizontal: false, vertical: true)
                                                if let desc = opt.description, !desc.isEmpty {
                                                    Text(desc)
                                                        .font(.system(size: 10))
                                                        .foregroundStyle(palette.textDim)
                                                        .fixedSize(horizontal: false, vertical: true)
                                                }
                                            }
                                        }
                                    }
                                }
                                .padding(.leading, 4)
                            }
                        }
                        if qIdx + 1 < questions.count {
                            Divider()
                                .opacity(0.35)
                        }
                    }
                }
            }
            .frame(maxHeight: 220)
            .scrollIndicators(.automatic)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.orange.opacity(0.45), lineWidth: 1)
        )
        .contextMenu {
            Button(String(localized: "Copy Question")) {
                copyPromptTextToClipboard(fullText, feedback: String(localized: "Copied question"))
            }
            Button(String(localized: "Focus Live Terminal")) {
                focusPromptTerminal()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-composer-pending-question-fallback-card")
    }

    // MARK: - Custom Model Input Row

    private var customModelInputRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(.system(size: 10.5))
                .foregroundStyle(palette.textSecondary)
            TextField(
                String(localized: "Model ID (e.g. sonnet, gpt-5.4, opus[1m])"),
                text: $customModelDraft
            )
            .textFieldStyle(.plain)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(palette.textPrimary)
            .focused($isCustomModelFocused)
            .autoFocusOnAppear($isCustomModelFocused, trigger: customModelFocusTrigger)
            .onSubmit { applyCustomModel() }

            Button(String(localized: "Switch")) {
                applyCustomModel()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(AdeckHighlight.foreground)
            .disabled(customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Button {
                withAnimation(.easeOut(duration: 0.14)) {
                    isShowingCustomModelInput = false
                    customModelDraft = ""
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.textDim)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    // MARK: - Searchable Model Switcher Popover

    private func terminalOnlyModelButton(command: String) -> some View {
        Button {
            if AgentSessionActions.sendMessageToLiveSession(
                command,
                agentID: agentID,
                sessionID: record.id,
                liveSurfaceID: record.boundLiveSurfaceID,
                focusTerminal: true
            ) {
                showFeedback(String(
                    format: String(localized: "Opened terminal model picker (%@)"),
                    command
                ))
                scheduleRapidPromptAndModelRefresh()
            } else {
                handleSessionEnded()
            }
        } label: {
            composerPillLabel(
                icon: "sparkles",
                text: activeModelLabel,
                trailingIcon: "terminal",
                maxWidth: 210
            )
        }
        .buttonStyle(.plain)
        .help(String(format: String(localized: "Open Terminal Picker (%@)"), command))
    }

    private var modelSwitcherButton: some View {
        Button {
            modelSearchQuery = ""
            catalogReloadToken &+= 1
            isShowingModelPicker.toggle()
        } label: {
            composerPillLabel(
                icon: "sparkles",
                text: activeModelLabel,
                maxWidth: 185
            )
        }
        .buttonStyle(.plain)
        .help(String(localized: "Switch model in live terminal"))
        .popover(isPresented: $isShowingModelPicker, arrowEdge: .top) {
            modelPickerPopover
        }
    }

    private var modelPickerPopover: some View {
        let query = modelSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matches: (AgentLiveModelOption) -> Bool = { option in
            guard !query.isEmpty else { return true }
            return option.displayName.lowercased().contains(query)
                || option.id.lowercased().contains(query)
        }
        let primary = catalog.primaryOptions.filter(matches)
        let gateway = catalog.gatewayOptions.filter(matches)
        let pickerCmd = AgentLiveComposerCatalog.interactiveModelPickerCommand(for: agentID)
        let gatewaySectionTitle = AgentLiveComposerCatalog.normalizedID(agentID) == "claude"
            ? String(localized: "Gateway Models")
            : String(localized: "Available Models")

        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField(String(localized: "Search models…"), text: $modelSearchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($isModelSearchFocused)
                    .autoFocusOnAppear($isModelSearchFocused)
                if !modelSearchQuery.isEmpty {
                    Button {
                        modelSearchQuery = ""
                        isModelSearchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if let currentID = activeModelID,
                       !catalog.options.contains(where: { isCurrentModelOption($0) }),
                       query.isEmpty || currentID.lowercased().contains(query) || activeModelLabel.lowercased().contains(query) {
                        modelPickerRow(
                            option: AgentLiveModelOption(
                                id: currentID,
                                displayName: activeModelLabel,
                                subtitle: currentID
                            ),
                            isCurrent: true
                        )
                    }

                    if !primary.isEmpty {
                        modelSectionHeader(String(localized: "Recommended"))
                        ForEach(primary) { option in
                            modelPickerRow(option: option, isCurrent: isCurrentModelOption(option))
                        }
                    }

                    if !gateway.isEmpty {
                        modelSectionHeader("\(gatewaySectionTitle) (\(gateway.count))")
                        ForEach(gateway) { option in
                            modelPickerRow(option: option, isCurrent: isCurrentModelOption(option))
                        }
                    }

                    if primary.isEmpty && gateway.isEmpty {
                        Text(String(localized: "No matching models"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 16)
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 6)
            }
            .frame(maxHeight: 280)

            Divider()

            VStack(spacing: 2) {
                Button {
                    isShowingModelPicker = false
                    customModelDraft = activeModelID ?? ""
                    withAnimation(.easeOut(duration: 0.14)) {
                        isShowingCustomModelInput = true
                    }
                    customModelFocusTrigger &+= 1
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "pencil")
                            .font(.system(size: 11))
                        Text(String(localized: "Custom Model…"))
                            .font(.system(size: 11.5, weight: .medium))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    isShowingModelPicker = false
                    if AgentSessionActions.sendMessageToLiveSession(
                        pickerCmd,
                        agentID: agentID,
                        sessionID: record.id,
                        liveSurfaceID: record.boundLiveSurfaceID,
                        focusTerminal: true
                    ) {
                        showFeedback(String(
                            format: String(localized: "Opened terminal model picker (%@)"),
                            pickerCmd
                        ))
                    } else {
                        handleSessionEnded()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "terminal")
                            .font(.system(size: 11))
                        Text(String(format: String(localized: "Open Terminal Picker (%@)"), pickerCmd))
                            .font(.system(size: 11.5, weight: .medium))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(6)
        }
        .frame(width: 310)
    }

    private func modelSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }

    private func modelPickerRow(option: AgentLiveModelOption, isCurrent: Bool) -> some View {
        Button {
            isShowingModelPicker = false
            switchModel(to: option.id, displayName: option.displayName)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.displayName)
                        .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let subtitle = option.subtitle,
                       subtitle.caseInsensitiveCompare(option.displayName) != .orderedSame {
                        Text(subtitle)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 4)
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AdeckHighlight.foreground)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isCurrent ? AdeckHighlight.accent.opacity(0.12) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func isCurrentModelOption(_ option: AgentLiveModelOption) -> Bool {
        if let activeID = activeModelID,
           option.id.caseInsensitiveCompare(activeID) == .orderedSame {
            return true
        }
        if let display = resolvedModel.displayName,
           option.displayName.caseInsensitiveCompare(display) == .orderedSame {
            return true
        }
        return false
    }

    // MARK: - Effort & Slash Menus

    private var effortSwitcherMenu: some View {
        let options = availableEffortOptions
        let currentEffort = activeEffort.flatMap { options.contains($0) ? $0 : nil }
        let label = currentEffort?.localizedTitle ?? String(localized: "Effort")

        return Menu {
            ForEach(options) { option in
                Button {
                    sendEffort(option)
                } label: {
                    if currentEffort == option {
                        Label(option.localizedTitle, systemImage: "checkmark")
                    } else {
                        Text(option.localizedTitle)
                    }
                }
            }
        } label: {
            composerPillLabel(
                icon: "bolt",
                text: label,
                maxWidth: 96
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Adjust reasoning effort"))
    }

    private var modeSwitcherMenu: some View {
        let modeCapability = capabilities.modeSwitching
        let current = activePermissionMode
        let fgColor: Color = {
            if current.isWarningTint {
                return Self.fullAccessAmber
            }
            switch current {
            case .plan, .acceptEdits:
                return AdeckHighlight.foreground
            default:
                return palette.textSecondary
            }
        }()
        let bgColor: Color = {
            if current.isWarningTint {
                return Self.fullAccessAmber.opacity(palette.isDark ? 0.14 : 0.12)
            }
            if current == .plan || current == .acceptEdits {
                return AdeckHighlight.accent.opacity(palette.isDark ? 0.14 : 0.10)
            }
            return palette.hoverBg.opacity(0.65)
        }()

        return Menu {
            switch modeCapability {
            case let .shiftTabCycle(modes, _), let .traecliDirectPermissions(modes):
                ForEach(modes) { mode in
                    Button {
                        switchMode(to: mode)
                    } label: {
                        if current == mode {
                            Label(mode.localizedTitle, systemImage: "checkmark")
                        } else {
                            Label(mode.localizedTitle, systemImage: mode.iconName)
                        }
                    }
                }

                Divider()

                Button {
                    cycleModeOnce()
                } label: {
                    Label(String(localized: "Cycle Mode (Shift+Tab)"), systemImage: "arrow.triangle.2.circlepath")
                }

            case .codexPlanAndPermissions:
                Button {
                    switchMode(to: .plan)
                } label: {
                    if current == .plan {
                        Label(AgentLivePermissionMode.plan.localizedTitle, systemImage: "checkmark")
                    } else {
                        Label(AgentLivePermissionMode.plan.localizedTitle, systemImage: AgentLivePermissionMode.plan.iconName)
                    }
                }

                Divider()

                Button {
                    openCodexPermissionsPicker()
                } label: {
                    Label(String(localized: "Open Permissions (/permissions)"), systemImage: "terminal")
                }

            case .unsupported:
                EmptyView()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: current.iconName)
                    .font(.system(size: 11, weight: .semibold))
                Text(current.localizedTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .opacity(0.8)
            }
            .foregroundStyle(fgColor)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(bgColor)
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Switch permission mode"))
    }

    // MARK: - Skills Picker Popover

    private var skillsPickerButton: some View {
        Button {
            skillSearchQuery = ""
            if let cached = ALSkillCatalog.cached(workspace: workingDirectory) {
                availableSkills = cached
                hasLoadedSkills = true
            }
            isShowingSkillsPicker.toggle()
            if isShowingSkillsPicker {
                loadSkillsAsync(forceRefresh: true)
            }
        } label: {
            composerPillLabel(
                icon: "puzzlepiece.extension",
                text: String(localized: "Skills"),
                maxWidth: 92
            )
        }
        .buttonStyle(.plain)
        .help(String(localized: "Insert a skill"))
        .popover(isPresented: $isShowingSkillsPicker, arrowEdge: .top) {
            skillsPickerPopover
        }
    }

    private var skillsPickerPopover: some View {
        let query = skillSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = availableSkills.filter { skill in
            guard !query.isEmpty else { return true }
            return skill.name.lowercased().contains(query)
                || skill.description.lowercased().contains(query)
        }
        let workspaceSkills = filtered.filter { $0.scope == "workspace" }
        let globalSkills = filtered.filter { $0.scope != "workspace" }
        let prefix = AgentLiveComposerCatalog.skillPrefix(for: agentID)
        let showLoadingState = (!hasLoadedSkills || isLoadingSkills) && availableSkills.isEmpty

        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField(String(localized: "Search skills…"), text: $skillSearchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($isSkillSearchFocused)
                    .autoFocusOnAppear($isSkillSearchFocused)
                if !skillSearchQuery.isEmpty {
                    Button {
                        skillSearchQuery = ""
                        isSkillSearchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()

            if showLoadingState {
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(String(localized: "Loading skills…"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        if !workspaceSkills.isEmpty {
                            modelSectionHeader("\(String(localized: "Workspace Skills")) (\(workspaceSkills.count))")
                            ForEach(workspaceSkills) { skill in
                                skillPickerRow(skill: skill, prefix: prefix)
                            }
                        }

                        if !globalSkills.isEmpty {
                            modelSectionHeader("\(String(localized: "Global Skills")) (\(globalSkills.count))")
                            ForEach(globalSkills) { skill in
                                skillPickerRow(skill: skill, prefix: prefix)
                            }
                        }

                        if workspaceSkills.isEmpty && globalSkills.isEmpty {
                            Text(String(localized: "No matching skills"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 18)
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 6)
                }
                .frame(maxHeight: 300)
            }
        }
        .frame(width: 320)
    }

    private func skillPickerRow(skill: ALSkill, prefix: String) -> some View {
        let token = "\(prefix)\(skill.name)"
        return Button {
            insertSkill(skill, prefix: prefix)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(token)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !skill.description.isEmpty {
                    Text(skill.description)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.001))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func composerPillLabel(
        icon: String,
        text: String,
        trailingIcon: String = "chevron.down",
        maxWidth: CGFloat
    ) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .medium))
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: maxWidth, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            Image(systemName: trailingIcon)
                .font(.system(size: trailingIcon == "chevron.down" ? 8 : 9, weight: .semibold))
                .opacity(0.75)
        }
        .foregroundStyle(palette.textSecondary)
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(palette.hoverBg.opacity(0.65))
        )
        .contentShape(Rectangle())
    }

    // MARK: - Actions & Polling

    private func submitDraft(forceSteerImmediate: Bool) {
        if isSideChatEnabled,
           composer.attachments.isEmpty,
           let sideCmd = AgentSideChatSlashCommandParser.parse(draftText),
           let onSubmitSideChat {
            composer.clearDraftAndAttachments(draftText: $draftText)
            onSubmitSideChat(sideCmd)
            return
        }

        let composed = composer.composePayload(draftText: draftText)
        let trimmed = composed.trimmedText
        guard !trimmed.isEmpty || !composer.attachments.isEmpty else { return }

        let payload = composed.payload
        guard !payload.isEmpty else { return }

        let originalDraft = draftText
        let originalAttachments = composer.attachments
        let isBusy = liveState.isBusy
        let canSteer = forceSteerImmediate && isBusy && interactiveInputPolicy.supportsNativeSteer
        let deliveryMode: AgentDeliveryMode = canSteer
            ? .steer
            : (isBusy ? .queue : .normal)

        let optimisticID = onOptimisticMessageSubmitted?(
            AgentOptimisticSubmission(
                payload: payload,
                trimmedText: trimmed,
                attachments: originalAttachments
            )
        )
        composer.clearDraftAndAttachments(draftText: $draftText)

        let currentAgentID = agentID
        let currentSessionID = record.id
        let boundSurfaceID = record.boundLiveSurfaceID
        let workingDir = workingDirectory

        if let boundSurfaceID,
           originalAttachments.contains(where: \.isImage),
           RemoteWorkspaceFS.hasLiveRemoteUploadTransport(
               surfaceId: boundSurfaceID,
               endpoint: record.remoteEndpoint
           ) {
            let remoteEndpoint = record.remoteEndpoint
            Task { @MainActor in
                let rewritten = await Self.uploadComposerImagesToRemoteSSH(
                    attachments: originalAttachments,
                    surfaceId: boundSurfaceID,
                    endpoint: remoteEndpoint
                )
                let effectivePayload = AgentComposerAttachmentFormatter.composePrompt(
                    text: trimmed,
                    attachments: rewritten,
                    workingDirectory: workingDir
                )
                deliverDraftThroughHost(
                    payload: effectivePayload,
                    trimmed: trimmed,
                    originalDraft: originalDraft,
                    originalAttachments: originalAttachments,
                    optimisticID: optimisticID,
                    mode: deliveryMode,
                    isBusy: isBusy,
                    agentID: currentAgentID,
                    sessionID: currentSessionID,
                    boundSurfaceID: boundSurfaceID
                )
            }
            return
        }

        deliverDraftThroughHost(
            payload: payload,
            trimmed: trimmed,
            originalDraft: originalDraft,
            originalAttachments: originalAttachments,
            optimisticID: optimisticID,
            mode: deliveryMode,
            isBusy: isBusy,
            agentID: currentAgentID,
            sessionID: currentSessionID,
            boundSurfaceID: boundSurfaceID
        )
    }

    private func deliverDraftThroughHost(
        payload: String,
        trimmed: String,
        originalDraft: String,
        originalAttachments: [AgentComposerAttachment],
        optimisticID: String?,
        mode: AgentDeliveryMode,
        isBusy: Bool,
        agentID currentAgentID: String,
        sessionID currentSessionID: String,
        boundSurfaceID: String?
    ) {
        if let boundSurfaceID {
            let result = AdeckHUDManager.shared.deliverOrStageLocalAgentMessage(
                payload,
                surfaceID: boundSurfaceID,
                mode: mode
            )
            switch result {
            case .delivered(let delivery):
                if !trimmed.isEmpty {
                    sessionStore.recordSentPrompt(trimmed, agentID: currentAgentID, sessionID: currentSessionID)
                }
                if AgentConversationResetCommand.isConversationResetCommand(trimmed) {
                    onConversationReset?()
                }
                if delivery == "steered" {
                    showFeedback(String(localized: "Steered live session"))
                } else if delivery == "terminal_queued" {
                    onOptimisticMessageTerminalQueued?(optimisticID)
                    showFeedback(String(localized: "Sent to terminal queue"))
                }
                scheduleRapidPromptAndModelRefresh()
                onMessageSent()
                return
            case .staged(let reason, _, _):
                // Message is now visibly staged in the Mac Host queue tray;
                // remove the transient optimistic bubble so it does not double-show.
                onOptimisticMessageDismissed?(optimisticID)
                if !trimmed.isEmpty {
                    sessionStore.recordSentPrompt(trimmed, agentID: currentAgentID, sessionID: currentSessionID)
                }
                if reason.canDismissWithEscape {
                    showFeedback(String(localized: "Terminal panel is open — staged until dismissed"))
                } else if reason == .userDraftPresent {
                    showFeedback(String(localized: "Unsent draft in terminal — staged safely"))
                } else {
                    showFeedback(String(localized: "Queued on host — will send when ready"))
                }
                return
            case .rejected(let code) where code != "agent_not_found":
                let restored = AgentComposerDraftRestoration.restore(
                    originalDraft: originalDraft,
                    originalAttachments: originalAttachments,
                    currentDraft: draftText,
                    currentAttachments: composer.attachments
                )
                composer.loadDraftAndAttachments(
                    text: restored.draftText,
                    attachments: restored.attachments,
                    draftText: $draftText
                )
                let errorMsg = code == "host_queue_full"
                    ? String(localized: "Follow-up queue is full")
                    : String(localized: "Failed to send message: live agent terminal is no longer running")
                if let onOptimisticMessageFailed {
                    onOptimisticMessageFailed(optimisticID, errorMsg)
                } else {
                    showFeedback(errorMsg, isError: true)
                }
                if code != "host_queue_full" {
                    onSessionEnded()
                }
                return
            case .rejected:
                // Fall through to direct surface delivery when ChannelCoordinator
                // has not indexed a newly spawned surface yet.
                break
            }
        }

        let policy = AgentInteractiveInputPolicyRegistry.policy(for: currentAgentID)
        let submitKey = policy.submitKey(isBusy: isBusy, mode: mode) ?? .enter
        AgentSessionActions.sendMessageToLiveSession(
            payload,
            agentID: currentAgentID,
            sessionID: currentSessionID,
            liveSurfaceID: boundSurfaceID,
            focusTerminal: false,
            submitKey: submitKey
        ) { delivered in
            if delivered {
                if !trimmed.isEmpty {
                    sessionStore.recordSentPrompt(trimmed, agentID: currentAgentID, sessionID: currentSessionID)
                }
                if AgentConversationResetCommand.isConversationResetCommand(trimmed) {
                    if let boundSurfaceID {
                        AdeckHUDManager.shared.resetConversationOnSurface(boundSurfaceID)
                    }
                    onConversationReset?()
                }
                if mode == .steer && isBusy {
                    showFeedback(String(localized: "Steered live session"))
                } else if isBusy {
                    if policy.supportsTerminalQueuePromote {
                        onOptimisticMessageTerminalQueued?(optimisticID)
                    }
                    showFeedback(String(localized: "Sent to terminal queue"))
                }
                scheduleRapidPromptAndModelRefresh()
                onMessageSent()
            } else {
                let restored = AgentComposerDraftRestoration.restore(
                    originalDraft: originalDraft,
                    originalAttachments: originalAttachments,
                    currentDraft: draftText,
                    currentAttachments: composer.attachments
                )
                composer.loadDraftAndAttachments(
                    text: restored.draftText,
                    attachments: restored.attachments,
                    draftText: $draftText
                )
                let errorMsg = String(localized: "Failed to send message: live agent terminal is no longer running")
                if let onOptimisticMessageFailed {
                    onOptimisticMessageFailed(optimisticID, errorMsg)
                } else {
                    showFeedback(errorMsg, isError: true)
                }
                onSessionEnded()
            }
        }
    }

    private func steerQueuedItemNow(_ item: AgentComposerQueuedItem) {
        guard let removed = sessionStore.removeQueued(id: item.id, agentID: agentID, sessionID: record.id) else {
            return
        }
        deliverQueuedItem(removed, steered: true)
    }

    private func editQueuedItem(_ item: AgentComposerQueuedItem) {
        guard let removed = sessionStore.removeQueued(id: item.id, agentID: agentID, sessionID: record.id) else {
            return
        }
        composer.loadDraftAndAttachments(
            text: removed.text,
            attachments: removed.attachments,
            draftText: $draftText
        )
    }

    private func scheduleAutoFlushQueueIfIdle() {
        guard !queuedMessages.isEmpty, !liveState.isBusy, activeTerminalPrompt == nil else { return }
        autoFlushQueueTask?.cancel()
        autoFlushQueueTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled, !liveState.isBusy, activeTerminalPrompt == nil else { return }
            guard let next = sessionStore.popNextQueued(agentID: agentID, sessionID: record.id) else {
                return
            }
            deliverQueuedItem(next, steered: false)
        }
    }

    /// Uploads local image attachments over the bound surface's SSH
    /// ControlMaster socket (or opt-in reverse-SSH RPC channel) and rewrites
    /// attachment paths to their remote destinations so remote CLI agents can
    /// read them directly.
    private static func uploadComposerImagesToRemoteSSH(
        attachments: [AgentComposerAttachment],
        surfaceId: String,
        endpoint: RemoteWorkspaceEndpoint?
    ) async -> [AgentComposerAttachment] {
        var result: [AgentComposerAttachment] = []
        result.reserveCapacity(attachments.count)
        var batchBytes = 0

        for attachment in attachments {
            guard case .image(let localURL, let annotationPrompt) = attachment.kind else {
                result.append(attachment)
                continue
            }
            guard let data = try? Data(contentsOf: localURL),
                  !data.isEmpty,
                  data.count <= RemoteSSHChannelProtocol.maxSingleImageBytes,
                  batchBytes + data.count <= RemoteSSHChannelProtocol.maxBatchImageBytes,
                  let detectedExt = RemoteSSHChannelProtocol.detectImageExtension(from: data) else {
                result.append(attachment)
                continue
            }
            batchBytes += data.count
            let ext = localURL.pathExtension.isEmpty ? detectedExt : localURL.pathExtension.lowercased()
            do {
                let uploaded = try await RemoteWorkspaceFS.uploadImage(
                    data: data,
                    preferredExtension: ext,
                    surfaceId: surfaceId,
                    endpoint: endpoint
                )
                let localPath = localURL.path(percentEncoded: false)
                let updatedPrompt = annotationPrompt?.replacingOccurrences(of: localPath, with: uploaded.remotePath)
                result.append(
                    AgentComposerAttachment(
                        id: attachment.id,
                        kind: .image(
                            url: URL(fileURLWithPath: uploaded.remotePath),
                            annotationPrompt: updatedPrompt
                        )
                    )
                )
            } catch {
                result.append(attachment)
            }
        }
        return result
    }

    private func deliverQueuedItem(_ item: AgentComposerQueuedItem, steered: Bool) {
        let payload = AgentComposerAttachmentFormatter.composePrompt(
            text: item.text,
            attachments: item.attachments,
            workingDirectory: workingDirectory
        )
        guard !payload.isEmpty else { return }

        let optimisticID = onOptimisticMessageSubmitted?(
            AgentOptimisticSubmission(
                payload: payload,
                trimmedText: item.text,
                attachments: item.attachments
            )
        )

        let currentAgentID = agentID
        let currentSessionID = record.id
        let boundSurfaceID = record.boundLiveSurfaceID
        let workingDir = workingDirectory
        let policy = AgentInteractiveInputPolicyRegistry.policy(for: currentAgentID)
        let submitKey = policy.submitKey(isBusy: liveState.isBusy, mode: steered ? .steer : .queue) ?? .enter

        if let boundSurfaceID,
           item.attachments.contains(where: \.isImage),
           RemoteWorkspaceFS.hasLiveRemoteUploadTransport(
               surfaceId: boundSurfaceID,
               endpoint: record.remoteEndpoint
           ) {
            let remoteEndpoint = record.remoteEndpoint
            Task { @MainActor in
                let rewritten = await Self.uploadComposerImagesToRemoteSSH(
                    attachments: item.attachments,
                    surfaceId: boundSurfaceID,
                    endpoint: remoteEndpoint
                )
                let effectivePayload = AgentComposerAttachmentFormatter.composePrompt(
                    text: item.text,
                    attachments: rewritten,
                    workingDirectory: workingDir
                )
                AgentSessionActions.sendMessageToLiveSession(
                    effectivePayload,
                    agentID: currentAgentID,
                    sessionID: currentSessionID,
                    liveSurfaceID: boundSurfaceID,
                    focusTerminal: false,
                    submitKey: submitKey
                ) { delivered in
                    if delivered {
                        if !item.text.isEmpty {
                            sessionStore.recordSentPrompt(item.text, agentID: currentAgentID, sessionID: currentSessionID)
                        }
                        showFeedback(
                            steered
                                ? String(localized: "Steered live session")
                                : String(localized: "Sent queued follow-up")
                        )
                        scheduleRapidPromptAndModelRefresh()
                        onMessageSent()
                    } else {
                        let restored = AgentComposerDraftRestoration.restore(
                            originalDraft: item.text,
                            originalAttachments: item.attachments,
                            currentDraft: draftText,
                            currentAttachments: composer.attachments
                        )
                        composer.loadDraftAndAttachments(
                            text: restored.draftText,
                            attachments: restored.attachments,
                            draftText: $draftText
                        )
                        let errorMsg = String(localized: "Failed to send message: live agent terminal is no longer running")
                        if let onOptimisticMessageFailed {
                            onOptimisticMessageFailed(optimisticID, errorMsg)
                        } else {
                            showFeedback(errorMsg, isError: true)
                        }
                        onSessionEnded()
                    }
                }
            }
            return
        }

        AgentSessionActions.sendMessageToLiveSession(
            payload,
            agentID: currentAgentID,
            sessionID: currentSessionID,
            liveSurfaceID: record.boundLiveSurfaceID,
            focusTerminal: false,
            submitKey: submitKey
        ) { delivered in
            if delivered {
                if !item.text.isEmpty {
                    sessionStore.recordSentPrompt(item.text, agentID: currentAgentID, sessionID: currentSessionID)
                }
                if AgentConversationResetCommand.isConversationResetCommand(item.text) {
                    if let boundSurfaceID = record.boundLiveSurfaceID {
                        AdeckHUDManager.shared.resetConversationOnSurface(boundSurfaceID)
                    }
                    onConversationReset?()
                }
                showFeedback(
                    steered
                        ? String(localized: "Steered live session")
                        : String(localized: "Sent queued follow-up")
                )
                scheduleRapidPromptAndModelRefresh()
                onMessageSent()
            } else {
                let restored = AgentComposerDraftRestoration.restore(
                    originalDraft: item.text,
                    originalAttachments: item.attachments,
                    currentDraft: draftText,
                    currentAttachments: composer.attachments
                )
                composer.loadDraftAndAttachments(
                    text: restored.draftText,
                    attachments: restored.attachments,
                    draftText: $draftText
                )
                let errorMsg = String(localized: "Failed to send message: live agent terminal is no longer running")
                if let onOptimisticMessageFailed {
                    onOptimisticMessageFailed(optimisticID, errorMsg)
                } else {
                    showFeedback(errorMsg, isError: true)
                }
                onSessionEnded()
            }
        }
    }

    private func switchModel(to modelID: String, displayName: String) {
        let cmd = AgentLiveComposerCatalog.modelSwitchCommand(for: agentID, modelID: modelID)
        let focus: Bool = {
            if case .terminalPickerOnly = capabilities.modelSwitching {
                return true
            }
            return false
        }()
        if AgentSessionActions.sendMessageToLiveSession(
            cmd,
            agentID: agentID,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID,
            focusTerminal: focus
        ) {
            selectedEffortOverride = nil
            showFeedback(String(
                format: String(localized: "Sent model switch: %@"),
                displayName
            ))
            scheduleRapidPromptAndModelRefresh()
            onMessageSent()
        } else {
            handleSessionEnded()
        }
    }

    private func applyCustomModel() {
        let modelID = customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelID.isEmpty else { return }
        withAnimation(.easeOut(duration: 0.14)) {
            isShowingCustomModelInput = false
            customModelDraft = ""
        }
        switchModel(to: modelID, displayName: modelID)
    }

    private func sendEffort(_ effort: AgentLiveEffortOption) {
        guard let cmd = AgentLiveComposerCatalog.effortSwitchCommand(
            for: agentID,
            effort: effort,
            activeModelID: activeModelID
        ) else {
            let pickerCmd = AgentLiveComposerCatalog.interactiveModelPickerCommand(for: agentID)
            if AgentSessionActions.sendMessageToLiveSession(
                pickerCmd,
                agentID: agentID,
                sessionID: record.id,
                liveSurfaceID: record.boundLiveSurfaceID,
                focusTerminal: true
            ) {
                showFeedback(String(
                    format: String(localized: "Opened terminal selector (%@) to adjust reasoning effort"),
                    pickerCmd
                ))
                scheduleRapidPromptAndModelRefresh()
            } else {
                handleSessionEnded()
            }
            return
        }

        if AgentSessionActions.sendMessageToLiveSession(
            cmd,
            agentID: agentID,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID,
            focusTerminal: false
        ) {
            selectedEffortOverride = effort
            showFeedback(String(
                format: String(localized: "Sent reasoning effort: %@"),
                effort.localizedTitle
            ))
            scheduleRapidPromptAndModelRefresh()
            onMessageSent()
        } else {
            handleSessionEnded()
        }
    }

    private func sendCompactContext() {
        guard let cmd = capabilities.compactCommand, !liveState.isBusy else { return }
        if AgentSessionActions.sendMessageToLiveSession(
            cmd,
            agentID: agentID,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID,
            focusTerminal: false
        ) {
            showFeedback(String(
                format: String(localized: "Sent %@ to compact context"),
                cmd
            ))
            scheduleRapidPromptAndModelRefresh()
            onMessageSent()
        } else {
            handleSessionEnded()
        }
    }

    private func openCodexPermissionsPicker() {
        if AgentSessionActions.sendMessageToLiveSession(
            "/permissions",
            agentID: agentID,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID,
            focusTerminal: true
        ) {
            showFeedback(String(localized: "Opened permissions selector (/permissions)"))
            scheduleRapidPromptAndModelRefresh()
        } else {
            handleSessionEnded()
        }
    }

    private func switchMode(to target: AgentLivePermissionMode) {
        if activePermissionMode == target {
            showFeedback(String(
                format: String(localized: "Already in %@"),
                target.localizedTitle
            ))
            return
        }

        let planSlashFallback: Bool
        switch capabilities.modeSwitching {
        case .unsupported:
            return

        case .codexPlanAndPermissions:
            if target == .plan {
                if AgentSessionActions.sendMessageToLiveSession(
                    "/plan",
                    agentID: agentID,
                    sessionID: record.id,
                    liveSurfaceID: record.boundLiveSurfaceID,
                    focusTerminal: false
                ) {
                    persistSwitchedPermissionMode(target)
                    showFeedback(String(
                        format: String(localized: "Switched mode: %@"),
                        target.localizedTitle
                    ))
                    scheduleRapidPromptAndModelRefresh()
                    onMessageSent()
                } else {
                    handleSessionEnded()
                }
            } else {
                openCodexPermissionsPicker()
            }
            return

        case .traecliDirectPermissions:
            let command: String? = target == .plan
                ? "/plan"
                : target.traecliPermissionsArgument.map { "/permissions \($0)" }
            guard let command else { return }
            if AgentSessionActions.sendMessageToLiveSession(
                command,
                agentID: agentID,
                sessionID: record.id,
                liveSurfaceID: record.boundLiveSurfaceID,
                focusTerminal: false
            ) {
                viewportPermissionMode = target
                persistSwitchedPermissionMode(target)
                showFeedback(String(
                    format: String(localized: "Switched mode: %@"),
                    target.localizedTitle
                ))
                scheduleRapidPromptAndModelRefresh()
                onMessageSent()
            } else {
                handleSessionEnded()
            }
            return

        case let .shiftTabCycle(_, fallback):
            planSlashFallback = fallback
        }

        // For Claude Code, step through modes with Shift+Tab and live viewport
        // verification so we stop cleanly at the target mode without polluting
        // the conversation transcript.
        modeSwitchTask?.cancel()
        modeSwitchTask = Task { @MainActor in
            let initialViewport = AgentSessionActions.liveViewportText(
                agentID: agentID,
                sessionID: record.id,
                liveSurfaceID: record.boundLiveSurfaceID,
                bypassCache: true
            )
            let initialDetected = initialViewport.flatMap(AgentLivePermissionMode.detectFromViewport)
            if initialDetected == target {
                viewportPermissionMode = target
                return
            }

            var reached = false
            for step in 0..<5 {
                guard !Task.isCancelled else { return }
                guard AgentSessionActions.sendShiftTabToLiveSession(
                    agentID: agentID,
                    sessionID: record.id,
                    liveSurfaceID: record.boundLiveSurfaceID
                ) else {
                    handleSessionEnded()
                    return
                }
                try? await Task.sleep(for: .milliseconds(115))
                guard !Task.isCancelled else { return }
                if let viewport = AgentSessionActions.liveViewportText(
                    agentID: agentID,
                    sessionID: record.id,
                    liveSurfaceID: record.boundLiveSurfaceID,
                    bypassCache: true
                ),
                   let detected = AgentLivePermissionMode.detectFromViewport(viewport) {
                    viewportPermissionMode = detected
                    if detected == target {
                        reached = true
                        break
                    }
                    if step >= 1, let initialDetected, detected == initialDetected {
                        break
                    }
                }
            }

            if reached {
                persistSwitchedPermissionMode(target)
                showFeedback(String(
                    format: String(localized: "Switched mode: %@"),
                    target.localizedTitle
                ))
                scheduleRapidPromptAndModelRefresh()
            } else if target == .plan, planSlashFallback {
                if AgentSessionActions.sendMessageToLiveSession(
                    "/plan",
                    agentID: agentID,
                    sessionID: record.id,
                    liveSurfaceID: record.boundLiveSurfaceID,
                    focusTerminal: false
                ) {
                    persistSwitchedPermissionMode(target)
                    showFeedback(String(
                        format: String(localized: "Switched mode: %@"),
                        target.localizedTitle
                    ))
                    scheduleRapidPromptAndModelRefresh()
                } else {
                    handleSessionEnded()
                }
            } else {
                showFeedback(String(
                    format: String(localized: "Mode %@ is unavailable in this session"),
                    target.localizedTitle
                ), isError: true)
            }
        }
    }

    private func persistSwitchedPermissionMode(_ mode: AgentLivePermissionMode) {
        let remoteHostKey: String? = record.isRemote
            ? (record.remoteEndpoint?.hostKey ?? record.remoteEndpoint?.displayHost ?? "remote")
            : nil
        AgentSessionLaunchProfileStore.shared.updatePermissionMode(
            mode.rawValue,
            agentID: agentID,
            sessionID: record.id,
            remoteHostKey: remoteHostKey
        )
    }

    private func cycleModeOnce() {
        if AgentSessionActions.sendShiftTabToLiveSession(agentID: agentID, sessionID: record.id, liveSurfaceID: record.boundLiveSurfaceID) {
            showFeedback(String(localized: "Cycled mode (Shift+Tab)"))
            scheduleRapidPromptAndModelRefresh()
        } else {
            handleSessionEnded()
        }
    }

    private func loadSkillsAsync(forceRefresh: Bool) {
        let cwd = workingDirectory
        if !forceRefresh, let cached = ALSkillCatalog.cached(workspace: cwd) {
            availableSkills = cached
            hasLoadedSkills = true
            isLoadingSkills = false
            return
        }
        skillsLoadTask?.cancel()
        isLoadingSkills = true
        skillsLoadTask = Task { @MainActor in
            let discovered = await Task.detached(priority: .userInitiated) {
                ALSkillCatalog.scanDisk(workspace: cwd)
            }.value
            guard !Task.isCancelled else { return }
            ALSkillCatalog.store(discovered, for: cwd)
            availableSkills = discovered
            hasLoadedSkills = true
            isLoadingSkills = false
        }
    }

    private func insertSkill(_ skill: ALSkill, prefix: String) {
        let token = "\(prefix)\(skill.name)"
        isShowingSkillsPicker = false
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            draftText = "\(token) "
        } else if draftText.hasSuffix(" ") || draftText.hasSuffix("\n") {
            draftText += "\(token) "
        } else {
            draftText += " \(token) "
        }
        composer.requestFocus()
        showFeedback(String(format: String(localized: "Inserted %@"), token))
    }

    private func registerEscapeHandler() {
        escapeCoordinator?.handleEscape = {
            handleLayeredEscape()
        }
    }

    private func handleLayeredEscape() -> Bool {
        if composer.activeTrigger != nil {
            composer.activeTrigger = nil
            return true
        }
        if isConfirmingPromptInterrupt {
            isConfirmingPromptInterrupt = false
            return true
        }
        if activeWriteInOptionID != nil {
            cancelInlineWriteIn()
            return true
        }
        if isReviewingPrompt || isCurrentPromptReview {
            exitPromptReview()
            return true
        }
        if isShowingCustomModelInput {
            isShowingCustomModelInput = false
            return true
        }
        if activeTerminalPrompt != nil || liveState.isWaitingAttention {
            return true
        }
        return false
    }

    private func cancelInlineWriteIn() {
        activeWriteInOptionID = nil
        writeInDraft = ""
        isSubmittingWriteIn = false
    }

    private func submitInlineWriteIn(
        prompt: AgentTerminalPrompt,
        option: AgentTerminalPrompt.Option,
        targetIndex: Int,
        currentIndex: Int
    ) {
        let trimmed = writeInDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSubmittingWriteIn else { return }
        isSubmittingWriteIn = true
        promptTransitionGraceUntil = Date().addingTimeInterval(1.4)

        let staysInWizard = prompt.navigationHints.canGoNext
            || prompt.navigationHints.canReview
            || (prompt.questionProgress.map { $0.current < $0.total } ?? false)

        if AgentSessionActions.submitTerminalPromptFreeText(
            trimmed,
            agentID: agentID,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID,
            targetIndex: targetIndex,
            currentIndex: currentIndex,
            optionLabel: option.label,
            onComplete: { ok in
                isSubmittingWriteIn = false
                if ok {
                    activeWriteInOptionID = nil
                    writeInDraft = ""
                    if !staysInWizard {
                        withAnimation(.easeOut(duration: 0.14)) {
                            activeTerminalPrompt = nil
                        }
                    }
                    scheduleRapidPromptAndModelRefresh()
                    onMessageSent()
                } else {
                    handleSessionEnded()
                }
            }
        ) {
            return
        } else {
            isSubmittingWriteIn = false
            handleSessionEnded()
        }
    }

    private func respondToNumberedPrompt(
        prompt: AgentTerminalPrompt,
        option: AgentTerminalPrompt.Option,
        targetIndex: Int,
        currentIndex: Int
    ) {
        if option.opensFreeTextInput {
            activeWriteInOptionID = option.id
            writeInDraft = ""
            writeInFocusTrigger &+= 1
            return
        }

        let nav = prompt.navigationHints
        if nav.isMultiSelect {
            // Multi-select: optimistically toggle checkbox & cursor position and
            // send Space (never Enter) so the user can check multiple options
            // before clicking Confirm.
            if case let .numberedChoice(options, _) = prompt.kind {
                let updatedOptions = options.enumerated().map { idx, item in
                    AgentTerminalPrompt.Option(
                        id: item.id,
                        number: item.number,
                        label: item.label,
                        detail: item.detail,
                        isSelected: idx == targetIndex,
                        opensFreeTextInput: item.opensFreeTextInput,
                        isChecked: idx == targetIndex ? !(item.isChecked ?? false) : item.isChecked
                    )
                }
                activeTerminalPrompt = AgentTerminalPrompt(
                    title: prompt.title,
                    details: prompt.details,
                    kind: .numberedChoice(options: updatedOptions, selectedIndex: targetIndex),
                    footerHint: prompt.footerHint,
                    canCancelWithEscape: prompt.canCancelWithEscape,
                    navigationHints: nav,
                    questionProgress: prompt.questionProgress
                )
            }
            promptTransitionGraceUntil = Date().addingTimeInterval(0.65)
            if AgentSessionActions.selectTerminalPromptOption(
                agentID: agentID,
                sessionID: record.id,
                liveSurfaceID: record.boundLiveSurfaceID,
                targetIndex: targetIndex,
                currentIndex: currentIndex,
                focusOnly: false,
                confirmKey: .space
            ) {
                scheduleRapidPromptAndModelRefresh()
            } else {
                handleSessionEnded()
            }
            return
        }

        // Single-select / tool confirmation: 1-click immediate confirmation.
        let staysInWizard = nav.canGoNext
            || nav.canReview
            || (prompt.questionProgress.map { $0.current < $0.total } ?? false)
        promptTransitionGraceUntil = Date().addingTimeInterval(staysInWizard ? 1.2 : 0.6)
        if AgentSessionActions.selectTerminalPromptOption(
            agentID: agentID,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID,
            targetIndex: targetIndex,
            currentIndex: currentIndex,
            focusOnly: false,
            confirmKey: .enter
        ) {
            if !staysInWizard {
                withAnimation(.easeOut(duration: 0.14)) {
                    activeTerminalPrompt = nil
                }
            }
            scheduleRapidPromptAndModelRefresh()
            onMessageSent()
        } else {
            handleSessionEnded()
        }
    }

    private func confirmMultiSelectPrompt(prompt: AgentTerminalPrompt) {
        let staysInWizard = prompt.navigationHints.canGoNext
            || prompt.navigationHints.canReview
            || (prompt.questionProgress.map { $0.current < $0.total } ?? false)
        promptTransitionGraceUntil = Date().addingTimeInterval(staysInWizard ? 1.2 : 0.6)
        let delivered: Bool
        if let confirmIdx = AgentTerminalPromptParser.multiSelectConfirmOptionIndex(in: prompt),
           case let .numberedChoice(_, currentIndex) = prompt.kind {
            delivered = AgentSessionActions.selectTerminalPromptOption(
                agentID: agentID,
                sessionID: record.id,
                liveSurfaceID: record.boundLiveSurfaceID,
                targetIndex: confirmIdx,
                currentIndex: currentIndex
            )
        } else {
            delivered = AgentSessionActions.sendTerminalPromptKey(
                .enter,
                agentID: agentID,
                sessionID: record.id,
                liveSurfaceID: record.boundLiveSurfaceID
            )
        }
        if delivered {
            activeWriteInOptionID = nil
            writeInDraft = ""
            if !staysInWizard {
                withAnimation(.easeOut(duration: 0.14)) {
                    activeTerminalPrompt = nil
                }
            }
            scheduleRapidPromptAndModelRefresh()
            onMessageSent()
        } else {
            handleSessionEnded()
        }
    }

    private func sendPromptNavigationKey(_ key: Ghostty.Input.Key) {
        promptTransitionGraceUntil = Date().addingTimeInterval(1.1)
        activeWriteInOptionID = nil
        writeInDraft = ""
        if AgentSessionActions.sendTerminalPromptKey(
            key,
            agentID: agentID,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID
        ) {
            scheduleRapidPromptAndModelRefresh()
        } else {
            handleSessionEnded()
        }
    }

    private func openPromptReview(from prompt: AgentTerminalPrompt) {
        preReviewPromptSnapshot = prompt
        isReviewingPrompt = true
        activeWriteInOptionID = nil
        writeInDraft = ""
        promptTransitionGraceUntil = Date().addingTimeInterval(1.2)
        if AgentSessionActions.sendTerminalPromptKey(
            .r,
            mods: .ctrl,
            unshiftedCodepoint: UInt32(UnicodeScalar("r").value),
            agentID: agentID,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID
        ) {
            scheduleRapidPromptAndModelRefresh()
        } else {
            isReviewingPrompt = false
            handleSessionEnded()
        }
    }

    private func exitPromptReview() {
        let exitUsesCtrlR: Bool = {
            if case let .review(_, _, usesCtrlR)? = activeTerminalPrompt?.kind {
                return usesCtrlR
            }
            return true
        }()
        let restored = preReviewPromptSnapshot
        isReviewingPrompt = false
        preReviewPromptSnapshot = nil
        promptTransitionGraceUntil = Date().addingTimeInterval(1.1)
        if let restored {
            withAnimation(.easeOut(duration: 0.14)) {
                activeTerminalPrompt = restored
            }
        }
        let sent: Bool
        if exitUsesCtrlR {
            sent = AgentSessionActions.sendTerminalPromptKey(
                .r,
                mods: .ctrl,
                unshiftedCodepoint: UInt32(UnicodeScalar("r").value),
                agentID: agentID,
                sessionID: record.id,
                liveSurfaceID: record.boundLiveSurfaceID
            )
        } else {
            sent = AgentSessionActions.sendTerminalPromptKey(
                .escape,
                agentID: agentID,
                sessionID: record.id,
                liveSurfaceID: record.boundLiveSurfaceID
            )
        }
        if sent {
            scheduleRapidPromptAndModelRefresh()
        } else {
            handleSessionEnded()
        }
    }

    private func submitPromptReviewAll() {
        isReviewingPrompt = false
        preReviewPromptSnapshot = nil
        promptTransitionGraceUntil = Date().addingTimeInterval(0.8)
        if AgentSessionActions.sendTerminalPromptKey(
            .enter,
            agentID: agentID,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID
        ) {
            withAnimation(.easeOut(duration: 0.14)) {
                activeTerminalPrompt = nil
            }
            scheduleRapidPromptAndModelRefresh()
            onMessageSent()
        } else {
            handleSessionEnded()
        }
    }

    private func performConfirmedPromptInterrupt() {
        isConfirmingPromptInterrupt = false
        isReviewingPrompt = false
        preReviewPromptSnapshot = nil
        activeWriteInOptionID = nil
        writeInDraft = ""
        isSubmittingWriteIn = false
        promptTransitionGraceUntil = nil
        if AgentSessionActions.interruptLiveSession(
            agentID: agentID,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID,
            useCtrlC: true
        ) {
            withAnimation(.easeOut(duration: 0.14)) {
                activeTerminalPrompt = nil
            }
            scheduleRapidPromptAndModelRefresh()
            onMessageSent()
        } else {
            handleSessionEnded()
        }
    }

    private func respondToYesNoPrompt(confirmed: Bool) {
        if AgentSessionActions.sendTerminalYesNo(
            agentID: agentID,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID,
            confirmed: confirmed
        ) {
            withAnimation(.easeOut(duration: 0.14)) {
                activeTerminalPrompt = nil
            }
            scheduleRapidPromptAndModelRefresh()
            onMessageSent()
        } else {
            handleSessionEnded()
        }
    }

    private func cancelTerminalPrompt(skipsQuestion: Bool = false) {
        promptTransitionGraceUntil = Date().addingTimeInterval(skipsQuestion ? 1.1 : 0.6)
        activeWriteInOptionID = nil
        writeInDraft = ""
        if AgentSessionActions.interruptLiveSession(
            agentID: agentID,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID,
            useCtrlC: false
        ) {
            if !skipsQuestion {
                withAnimation(.easeOut(duration: 0.14)) {
                    activeTerminalPrompt = nil
                }
            }
            scheduleRapidPromptAndModelRefresh()
            onMessageSent()
        } else {
            handleSessionEnded()
        }
    }

    private func startTerminalPromptPolling() {
        promptPollTask?.cancel()
        promptPollTask = Task { @MainActor in
            refreshTerminalPrompt(bypassCache: true)
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled else { break }
                refreshTerminalPrompt(bypassCache: false)
                ticks += 1
                if case .terminalPickerOnly = capabilities.modelSwitching, ticks % 5 == 0 {
                    catalogReloadToken &+= 1
                }
            }
        }
    }

    private func scheduleRapidPromptAndModelRefresh() {
        rapidCheckTask?.cancel()
        rapidCheckTask = Task { @MainActor in
            for delayMs in [120, 280, 540, 1000, 1650] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled else { return }
                refreshTerminalPrompt(bypassCache: true)
                catalogReloadToken &+= 1
            }
        }
    }

    private func refreshTerminalPrompt(bypassCache: Bool) {
        if !bypassCache, isWithinPromptTransitionGrace {
            return
        }
        guard let viewport = AgentSessionActions.liveViewportText(
            agentID: agentID,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID,
            bypassCache: bypassCache
        ) else {
            if !isWithinPromptTransitionGrace {
                isReviewingPrompt = false
                preReviewPromptSnapshot = nil
                if activeTerminalPrompt != nil {
                    activeTerminalPrompt = nil
                }
            }
            return
        }
        let parsed = AgentTerminalPromptParser.parse(
            viewportText: viewport,
            expectingReview: isReviewingPrompt
        )
        if let parsed {
            if case .numberedChoice = parsed.kind, isReviewingPrompt, !isWithinPromptTransitionGrace {
                isReviewingPrompt = false
                preReviewPromptSnapshot = nil
            } else if case .review = parsed.kind {
                isReviewingPrompt = true
            }
            if activeTerminalPrompt != parsed {
                withAnimation(.easeOut(duration: 0.15)) {
                    activeTerminalPrompt = parsed
                }
            }
        } else if !isWithinPromptTransitionGrace {
            if isReviewingPrompt && !liveState.isWaitingAttention {
                isReviewingPrompt = false
                preReviewPromptSnapshot = nil
            }
            if activeTerminalPrompt != nil && !isReviewingPrompt {
                withAnimation(.easeOut(duration: 0.15)) {
                    activeTerminalPrompt = nil
                }
            }
        }
        if capabilities.modeSwitching != .unsupported,
           let mode = AgentLivePermissionMode.detectFromViewport(viewport),
           viewportPermissionMode != mode {
            viewportPermissionMode = mode
        }
    }

    private func refreshCatalogAndActiveModel() async {
        let agent = agentID
        let cwd = workingDirectory
        let liveModel = liveState.liveModel
        let livePermissionMode = liveState.permissionMode
        let tokenModel = detectedModel
        let sourcePath = record.transcriptPath

        async let loadedCatalog = AgentLiveModelCatalogLoader.loadAsync(
            agentID: agent,
            workingDirectory: cwd
        )
        let catalogSnapshot = await loadedCatalog
        guard !Task.isCancelled else { return }

        let resolved = await Task.detached(priority: .utility) {
            AgentLiveModelResolver.resolve(
                agentID: agent,
                catalog: catalogSnapshot,
                liveModel: liveModel,
                tokenUsageModel: tokenModel,
                sessionFilePath: sourcePath,
                livePermissionMode: livePermissionMode
            )
        }.value

        guard !Task.isCancelled else { return }
        if catalog != catalogSnapshot {
            catalog = catalogSnapshot
        }
        if resolvedModel != resolved {
            resolvedModel = resolved
            if resolved.effort != nil {
                selectedEffortOverride = nil
            }
        }
    }

    private func handleSessionEnded() {
        showFeedback(String(localized: "Live agent terminal is no longer running"), isError: true)
        onSessionEnded()
    }

    private func showFeedback(_ message: String, isError: Bool = false) {
        composer.showFeedback(message, isError: isError)
    }
}

/// Auto-growing multiline AppKit `NSTextView` with Enter-to-send/queue,
/// Cmd+Enter immediate steer, Shift+Enter newline, inline completion navigation,
/// prompt history recall, clipboard image/file paste, and CJK IME safety.
struct AgentComposerTextInput: NSViewRepresentable {
    @Binding var text: String
    @Binding var measuredHeight: CGFloat
    @Binding var isFocused: Bool
    @Binding var isComposingIME: Bool
    @Binding var caretUTF16: Int
    @Binding var requestedCaretUTF16: Int?
    let focusRequestTrigger: Int
    let isDark: Bool
    let isCompletionActive: Bool
    let onSubmit: (Bool) -> Void
    var onOptionM: (() -> Bool)? = nil
    let onCompletionMove: (Int) -> Void
    let onCompletionAccept: () -> Void
    let onCompletionDismiss: () -> Void
    let onHistoryUp: () -> Bool
    let onHistoryDown: () -> Bool
    let onPasteImageData: (Data) -> Void
    let onPasteFileURLs: ([URL]) -> Void
    var onPastePromptBundle: ((Bool, [URL], [Data]) -> Void)? = nil

    private static let minHeight: CGFloat = 34
    private static let maxHeight: CGFloat = 148

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    @MainActor
    static func makeConfiguredTextView(
        frame: NSRect = .zero,
        isDark: Bool,
        coordinator: Coordinator
    ) -> ComposerKeyTextView {
        let textView = ComposerKeyTextView(frame: frame)
        // Eagerly opt into TextKit 1 before any editing begins so height
        // measurement via `layoutManager` never triggers a lazy TextKit 2 -> 1
        // fallback mid-composition (which would clear active CJK IME marked text).
        _ = textView.layoutManager
        textView.delegate = coordinator
        textView.coordinator = coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.isEditable = true
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.font = NSFont.systemFont(ofSize: 13)
        let textColor = isDark ? NSColor.white.withAlphaComponent(0.92) : NSColor.labelColor
        textView.textColor = textColor
        textView.typingAttributes[.foregroundColor] = textColor
        textView.insertionPointColor = AdeckHighlight.nsAccent
        textView.textContainerInset = NSSize(width: 0, height: 6)
        textView.textContainer?.lineFragmentPadding = 4
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.registerForDraggedTypes([
            .fileURL,
            .png,
            .tiff,
            NSPasteboard.PasteboardType("NSFilenamesPboardType"),
        ])
        textView.setAccessibilityIdentifier("agent-composer-input")
        return textView
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        let textView = Self.makeConfiguredTextView(isDark: isDark, coordinator: context.coordinator)
        textView.string = text

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.lastSyncedText = text
        context.coordinator.lastIsDark = isDark
        context.coordinator.recalculateHeight()
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? ComposerKeyTextView else { return }
        applyState(to: textView, coordinator: context.coordinator)
    }

    @MainActor
    func applyState(to textView: ComposerKeyTextView, coordinator: Coordinator) {
        coordinator.parent = self
        textView.coordinator = coordinator

        let hasMarkedText = textView.hasMarkedText()
        if coordinator.lastIsDark != isDark {
            coordinator.lastIsDark = isDark
            let textColor = isDark ? NSColor.white.withAlphaComponent(0.92) : NSColor.labelColor
            if !hasMarkedText {
                textView.textColor = textColor
            }
            textView.typingAttributes[.foregroundColor] = textColor
        }

        // Preserve active IME pre-edit composition (e.g. Chinese Pinyin) across
        // SwiftUI re-renders. Only mutate `textView.string` when no marked text
        // is active, or when the bound draft genuinely changed externally (such
        // as clearing after submit or switching sessions).
        let externalTextChanged = text != coordinator.lastSyncedText
        if !hasMarkedText {
            if textView.string != text {
                coordinator.lastSyncedText = text
                textView.string = text
                coordinator.recalculateHeight()
            } else {
                coordinator.lastSyncedText = text
            }
        } else if externalTextChanged {
            textView.unmarkText()
            coordinator.lastSyncedText = text
            textView.string = text
            coordinator.setComposingIME(false)
            coordinator.recalculateHeight()
        }

        if let requested = requestedCaretUTF16, !textView.hasMarkedText() {
            let clamped = min(max(0, requested), (textView.string as NSString).length)
            textView.setSelectedRange(NSRange(location: clamped, length: 0))
            DispatchQueue.main.async {
                self.requestedCaretUTF16 = nil
            }
        }
        if coordinator.lastFocusRequestTrigger != focusRequestTrigger {
            coordinator.lastFocusRequestTrigger = focusRequestTrigger
            DispatchQueue.main.async { [weak textView] in
                guard let textView, let window = textView.window else { return }
                window.makeFirstResponder(textView)
                if self.requestedCaretUTF16 == nil, !textView.hasMarkedText() {
                    let end = (textView.string as NSString).length
                    textView.setSelectedRange(NSRange(location: end, length: 0))
                }
            }
        }
    }

    final class ComposerKeyTextView: NSTextView {
        weak var coordinator: Coordinator?

        override func becomeFirstResponder() -> Bool {
            let ok = super.becomeFirstResponder()
            if ok { coordinator?.setFocused(true) }
            return ok
        }

        override func resignFirstResponder() -> Bool {
            let ok = super.resignFirstResponder()
            if ok { coordinator?.setFocused(false) }
            return ok
        }

        override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            coordinator?.setComposingIME(hasMarkedText())
            coordinator?.recalculateHeight()
        }

        override func unmarkText() {
            super.unmarkText()
            coordinator?.setComposingIME(hasMarkedText())
            coordinator?.syncCommittedTextIfNeeded()
        }

        override func insertText(_ string: Any, replacementRange: NSRange) {
            super.insertText(string, replacementRange: replacementRange)
            coordinator?.setComposingIME(hasMarkedText())
            coordinator?.syncCommittedTextIfNeeded()
        }

        override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
            if item.action == #selector(paste(_:)),
               AgentComposerAttachmentStore.canPasteAttachment(from: .general) {
                return true
            }
            return super.validateUserInterfaceItem(item)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if window?.firstResponder === self {
                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                let key = event.charactersIgnoringModifiers?.lowercased()
                let isNonASCIIKey = key.map { !$0.unicodeScalars.allSatisfy(\.isASCII) } ?? true
                let isPasteKey = key == "v" || (isNonASCIIKey && event.keyCode == 9)
                if mods == [.command], isPasteKey {
                    paste(self)
                    return true
                }
            }
            return super.performKeyEquivalent(with: event)
        }

        override func paste(_ sender: Any?) {
            switch AgentComposerAttachmentStore.preferredPastePayload(from: .general) {
            case .promptBundle(let text, let urls, let pngs):
                let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if !text.isEmpty {
                    insertText(text, replacementRange: selectedRange())
                }
                if let onBundle = coordinator?.parent.onPastePromptBundle {
                    onBundle(hasText, urls, pngs)
                } else {
                    if !urls.isEmpty {
                        coordinator?.parent.onPasteFileURLs(urls)
                    }
                    for png in pngs {
                        coordinator?.parent.onPasteImageData(png)
                    }
                }
                return
            case .fileURLs(let urls):
                coordinator?.parent.onPasteFileURLs(urls)
                return
            case .imagePNG(let png):
                coordinator?.parent.onPasteImageData(png)
                return
            case .plainText:
                super.paste(sender)
            }
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            if AgentComposerAttachmentStore.canPasteAttachment(from: sender.draggingPasteboard) {
                return .copy
            }
            return super.draggingEntered(sender)
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            if AgentComposerAttachmentStore.canPasteAttachment(from: sender.draggingPasteboard) {
                return .copy
            }
            return super.draggingUpdated(sender)
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            let pb = sender.draggingPasteboard
            switch AgentComposerAttachmentStore.preferredPastePayload(from: pb) {
            case .promptBundle(let text, let urls, let pngs):
                let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if !text.isEmpty {
                    insertText(text, replacementRange: selectedRange())
                }
                if let onBundle = coordinator?.parent.onPastePromptBundle {
                    onBundle(hasText, urls, pngs)
                } else {
                    if !urls.isEmpty {
                        coordinator?.parent.onPasteFileURLs(urls)
                    }
                    for png in pngs {
                        coordinator?.parent.onPasteImageData(png)
                    }
                }
                return true
            case .fileURLs(let urls):
                coordinator?.parent.onPasteFileURLs(urls)
                return true
            case .imagePNG(let png):
                coordinator?.parent.onPasteImageData(png)
                return true
            case .plainText:
                return super.performDragOperation(sender)
            }
        }

        override func keyDown(with event: NSEvent) {
            if hasMarkedText() {
                super.keyDown(with: event)
                return
            }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isCompletion = coordinator?.parent.isCompletionActive == true

            // Inline completion keyboard handling (↑/↓/Tab/Enter/Esc)
            if isCompletion, mods.isEmpty {
                switch event.keyCode {
                case 126: // Up arrow
                    coordinator?.parent.onCompletionMove(-1)
                    return
                case 125: // Down arrow
                    coordinator?.parent.onCompletionMove(1)
                    return
                case 48: // Tab
                    coordinator?.parent.onCompletionAccept()
                    return
                case 53: // Escape
                    coordinator?.parent.onCompletionDismiss()
                    return
                default:
                    break
                }
            }

            // Option+M (`Alt+M`): trigger native steer / terminal-queue promotion
            // when supported by the active CLI (e.g. Antigravity) instead of
            // inserting macOS Option+M symbol (`µ`).
            if !isCompletion, mods == [.option], event.keyCode == 46 {
                if coordinator?.parent.onOptionM?() == true {
                    return
                }
            }

            // Return / Enter
            let isReturn = event.keyCode == 36 || event.keyCode == 76
            if isReturn {
                if mods.isEmpty {
                    coordinator?.parent.onSubmit(false)
                    return
                }
                if mods == [.command] {
                    coordinator?.parent.onSubmit(true)
                    return
                }
                if mods == [.shift] || mods == [.option] {
                    insertNewline(nil)
                    return
                }
            }

            // Prompt history recall with Up/Down when caret is at boundary
            if !isCompletion, mods.isEmpty {
                if event.keyCode == 126, isCaretOnFirstLine() {
                    if coordinator?.parent.onHistoryUp() == true {
                        return
                    }
                } else if event.keyCode == 125, isCaretOnLastLine() {
                    if coordinator?.parent.onHistoryDown() == true {
                        return
                    }
                }
            }

            super.keyDown(with: event)
        }

        private func isCaretOnFirstLine() -> Bool {
            let loc = selectedRange().location
            let ns = string as NSString
            guard loc <= ns.length else { return false }
            let prefix = ns.substring(to: loc)
            return !prefix.contains("\n")
        }

        private func isCaretOnLastLine() -> Bool {
            let loc = selectedRange().location
            let ns = string as NSString
            guard loc <= ns.length else { return false }
            let suffix = ns.substring(from: loc)
            return !suffix.contains("\n")
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AgentComposerTextInput
        weak var textView: ComposerKeyTextView?
        var lastFocusRequestTrigger = 0
        var lastSyncedText = ""
        var lastIsDark: Bool?

        init(_ parent: AgentComposerTextInput) {
            self.parent = parent
            self.lastSyncedText = parent.text
        }

        func setFocused(_ focused: Bool) {
            if parent.isFocused != focused {
                DispatchQueue.main.async {
                    self.parent.isFocused = focused
                }
            }
        }

        func setComposingIME(_ composing: Bool) {
            if parent.isComposingIME != composing {
                DispatchQueue.main.async {
                    self.parent.isComposingIME = composing
                }
            }
        }

        func syncCommittedTextIfNeeded() {
            guard let textView, !textView.hasMarkedText() else { return }
            let updated = textView.string
            let caret = textView.selectedRange().location
            lastSyncedText = updated
            if parent.text != updated {
                parent.text = updated
            }
            if parent.caretUTF16 != caret {
                parent.caretUTF16 = caret
            }
            recalculateHeight()
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            if textView.hasMarkedText() {
                setComposingIME(true)
                recalculateHeight()
                return
            }
            setComposingIME(false)
            syncCommittedTextIfNeeded()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView, !textView.hasMarkedText() else { return }
            let caret = textView.selectedRange().location
            if parent.caretUTF16 != caret {
                DispatchQueue.main.async {
                    self.parent.caretUTF16 = caret
                }
            }
        }

        func recalculateHeight() {
            guard let textView,
                  let layoutManager = textView.layoutManager,
                  let textContainer = textView.textContainer else { return }
            layoutManager.ensureLayout(for: textContainer)
            let usedRect = layoutManager.usedRect(for: textContainer)
            let inset = textView.textContainerInset.height * 2
            let desired = min(max(ceil(usedRect.height + inset), AgentComposerTextInput.minHeight), AgentComposerTextInput.maxHeight)
            if abs(parent.measuredHeight - desired) > 0.5 {
                DispatchQueue.main.async {
                    self.parent.measuredHeight = desired
                }
            }
        }
    }
}
