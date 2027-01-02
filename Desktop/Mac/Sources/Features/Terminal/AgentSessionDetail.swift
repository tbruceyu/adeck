import AppKit
import AdeckHUD
import AdeckCore
import Foundation
import SwiftUI

struct AgentSessionSearchOptions: Equatable, Sendable {
    var matchCase = false
    var matchWholeWord = false
    var useRegularExpression = false
}

struct AgentSessionSearchPattern {
    private let expression: NSRegularExpression

    init(query: String, options: AgentSessionSearchOptions) throws {
        var pattern = options.useRegularExpression
            ? query
            : NSRegularExpression.escapedPattern(for: query)
        if options.matchWholeWord {
            pattern = #"(?<![\p{L}\p{N}_])(?:\#(pattern))(?![\p{L}\p{N}_])"#
        }
        expression = try NSRegularExpression(
            pattern: pattern,
            options: options.matchCase ? [] : [.caseInsensitive]
        )
    }

    func matches(_ text: String) -> Bool {
        firstRange(in: text) != nil
    }

    func firstRange(in text: String) -> Range<String.Index>? {
        guard let result = expression.firstMatch(
            in: text,
            range: NSRange(text.startIndex..<text.endIndex, in: text)
        ) else { return nil }
        return Range(result.range, in: text)
    }

    func ranges(in text: String) -> [Range<String.Index>] {
        expression.matches(
            in: text,
            range: NSRange(text.startIndex..<text.endIndex, in: text)
        ).compactMap { result in
            guard result.range.length > 0 else { return nil }
            return Range(result.range, in: text)
        }
    }
}

struct AgentSearchOptionButton: View {
    let label: String
    let tooltip: LocalizedStringKey
    var showsWholeWordBracket = false
    @Binding var isEnabled: Bool

    var body: some View {
        Button {
            isEnabled.toggle()
        } label: {
            Text(label)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(isEnabled ? AdeckHighlight.foreground : Color.secondary)
                .frame(minWidth: 18, minHeight: 18)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isEnabled ? AdeckHighlight.accent.opacity(0.14) : Color.clear)
                )
                .overlay(alignment: .bottom) {
                    if showsWholeWordBracket {
                        WholeWordBracket()
                            .stroke(
                                isEnabled ? AdeckHighlight.foreground : Color.secondary,
                                style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round)
                            )
                            .frame(width: 15, height: 4)
                            .offset(y: -1)
                    }
                }
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .accessibilityLabel(tooltip)
        .accessibilityValue(isEnabled ? Text("Enabled") : Text("Disabled"))
    }
}

private struct WholeWordBracket: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        return path
    }
}

private extension String {
    /// Materializes bridged Objective-C strings (such as values produced by `JSONSerialization`)
    /// into contiguous native UTF-8 Swift storage so equality and hashing run via fast byte
    /// comparisons instead of `_stringCompareSlow` / Unicode NFC normalization.
    func materializedNativeUTF8() -> String {
        var copy = self
        copy.makeContiguousUTF8()
        return copy
    }
}

struct AgentToolUse: Identifiable, Equatable, Sendable {
    static let thinkingToolName = "__thinking__"

    enum Status: Equatable, Hashable, Sendable {
        case completed
        case failed
        case running
    }

    let id: String
    let name: String
    let input: String
    var output: String? {
        didSet {
            if let value = output, !value.isContiguousUTF8 {
                output = value.materializedNativeUTF8()
            }
        }
    }
    /// True when the tool has non-empty output available (either already loaded in `output`
    /// or lazily fetchable from AdeckDaemon when `include_tool_output=false` omitted it).
    let hasOutput: Bool
    var status: Status
    let turnID: String?
    let timestamp: Date?
    let checklistMeta: AgentChecklistToolMeta?

    var isThinking: Bool {
        name == Self.thinkingToolName
    }

    init(
        id: String,
        name: String,
        input: String,
        output: String?,
        hasOutput: Bool? = nil,
        status: Status,
        turnID: String?,
        timestamp: Date?,
        checklistMeta: AgentChecklistToolMeta? = nil
    ) {
        self.id = id.materializedNativeUTF8()
        self.name = name.materializedNativeUTF8()
        self.input = input.materializedNativeUTF8()
        let materializedOutput = output?.materializedNativeUTF8()
        self.output = materializedOutput
        self.hasOutput = hasOutput ?? !(materializedOutput?.isEmpty ?? true)
        self.status = status
        self.turnID = turnID?.materializedNativeUTF8()
        self.timestamp = timestamp
        self.checklistMeta = checklistMeta
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.status == rhs.status,
              lhs.hasOutput == rhs.hasOutput,
              lhs.timestamp == rhs.timestamp,
              lhs.id == rhs.id,
              lhs.name == rhs.name,
              lhs.turnID == rhs.turnID,
              lhs.checklistMeta == rhs.checklistMeta,
              lhs.input.utf8.count == rhs.input.utf8.count,
              lhs.output?.utf8.count == rhs.output?.utf8.count else {
            return false
        }
        return lhs.input == rhs.input && lhs.output == rhs.output
    }
}

struct AgentCodeDiff: Identifiable, Equatable, Sendable {
    let id: String
    let toolName: String
    let filePath: String
    let patch: String
    let additions: Int
    let deletions: Int
    let turnID: String?
    let timestamp: Date?

    init(
        id: String,
        toolName: String,
        filePath: String,
        patch: String,
        additions: Int,
        deletions: Int,
        turnID: String?,
        timestamp: Date?
    ) {
        self.id = id.materializedNativeUTF8()
        self.toolName = toolName.materializedNativeUTF8()
        self.filePath = filePath.materializedNativeUTF8()
        self.patch = patch.materializedNativeUTF8()
        self.additions = additions
        self.deletions = deletions
        self.turnID = turnID?.materializedNativeUTF8()
        self.timestamp = timestamp
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.additions == rhs.additions,
              lhs.deletions == rhs.deletions,
              lhs.timestamp == rhs.timestamp,
              lhs.id == rhs.id,
              lhs.toolName == rhs.toolName,
              lhs.filePath == rhs.filePath,
              lhs.turnID == rhs.turnID,
              lhs.patch.utf8.count == rhs.patch.utf8.count else {
            return false
        }
        return lhs.patch == rhs.patch
    }

    /// Merges multiple edits to the same file into a single `AgentCodeDiff` while
    /// preserving first-seen file order, summing additions/deletions, and combining
    /// unified-diff hunks under one clean file header.
    static func mergedByFile(_ diffs: [AgentCodeDiff]) -> [AgentCodeDiff] {
        guard diffs.count > 1 else { return diffs }

        var order: [String] = []
        var grouped: [String: [AgentCodeDiff]] = [:]
        order.reserveCapacity(diffs.count)

        for diff in diffs {
            let key = normalizedMergeKey(for: diff.filePath)
            if grouped[key] == nil {
                order.append(key)
            }
            grouped[key, default: []].append(diff)
        }

        return order.compactMap { key -> AgentCodeDiff? in
            guard let items = grouped[key], let first = items.first else { return nil }
            guard items.count > 1 else { return first }

            let totalAdditions = items.reduce(0) { $0 + $1.additions }
            let totalDeletions = items.reduce(0) { $0 + $1.deletions }
            let latestTimestamp = items.compactMap(\.timestamp).max() ?? first.timestamp
            let mergedPatch = combinePatches(items, filePath: first.filePath)

            return AgentCodeDiff(
                id: "merged::\(first.id)",
                toolName: first.toolName,
                filePath: first.filePath,
                patch: mergedPatch,
                additions: totalAdditions,
                deletions: totalDeletions,
                turnID: first.turnID,
                timestamp: latestTimestamp
            )
        }
    }

    static func normalizedMergeKey(for filePath: String) -> String {
        let trimmed = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return filePath }
        return (trimmed as NSString).standardizingPath
    }

    private static func combinePatches(_ items: [AgentCodeDiff], filePath: String) -> String {
        let firstLines = items.first?.patch.components(separatedBy: "\n") ?? []
        let lastLines = items.last?.patch.components(separatedBy: "\n") ?? []
        let createdInFirst = firstLines.contains("--- /dev/null")
        let deletedInLast = lastLines.contains("+++ /dev/null")

        var output: [String] = ["diff --git a/\(filePath) b/\(filePath)"]
        if deletedInLast {
            output.append("--- a/\(filePath)")
            output.append("+++ /dev/null")
        } else if createdInFirst {
            output.append("--- /dev/null")
            output.append("+++ b/\(filePath)")
        } else {
            output.append("--- a/\(filePath)")
            output.append("+++ b/\(filePath)")
        }

        for item in items {
            var lines = item.patch.components(separatedBy: "\n")
            if lines.last == "" {
                lines.removeLast()
            }
            if let hunkStart = lines.firstIndex(where: { $0.hasPrefix("@@") }) {
                output.append(contentsOf: lines[hunkStart...])
            } else {
                let body = lines.filter { line in
                    !line.hasPrefix("diff --git ")
                        && !line.hasPrefix("index ")
                        && !line.hasPrefix("new file mode ")
                        && !line.hasPrefix("deleted file mode ")
                        && !line.hasPrefix("old mode ")
                        && !line.hasPrefix("new mode ")
                        && !line.hasPrefix("--- ")
                        && !line.hasPrefix("+++ ")
                }
                if !body.isEmpty {
                    output.append(contentsOf: body)
                }
            }
        }

        return output.joined(separator: "\n")
    }
}

struct AgentSessionDetail: Equatable, Sendable {
    var messages: [ConversationMessage]
    var tools: [AgentToolUse]
    var diffs: [AgentCodeDiff]
    var tokenUsage: AgentTokenUsage?
    var turnTimings: [AgentTurnTiming] = []
    var checklist: AgentSessionChecklist? = nil
    var checklists: [AgentSessionChecklist] = []
    var pendingQuestions: [AgentParsedQuestionItem] = []
}

/// Cheap poll fingerprint so the session window does not `==` megabytes of
/// transcript text on the main thread every 1.5s. Hashes counts/ids/lengths
/// only; the full strings stay off the equality path.
enum AgentSessionContentSignature {
    static func value(for detail: AgentSessionDetail) -> Int {
        var hasher = Hasher()
        hasher.combine(detail.messages.count)
        hasher.combine(detail.tools.count)
        hasher.combine(detail.diffs.count)
        hasher.combine(detail.tokenUsage)
        hasher.combine(detail.turnTimings)
        hasher.combine(detail.checklist)
        hasher.combine(detail.checklists)
        hasher.combine(detail.pendingQuestions.count)
        for q in detail.pendingQuestions {
            hasher.combine(q.question)
            hasher.combine(q.options.count)
        }
        for message in detail.messages {
            hasher.combine(message.id)
            hasher.combine(message.characterCount)
            hasher.combine(message.imageAttachments.count)
        }
        for tool in detail.tools {
            hasher.combine(tool.id)
            hasher.combine(tool.status)
            hasher.combine(tool.output?.utf8.count ?? -1)
        }
        for diff in detail.diffs {
            hasher.combine(diff.id)
            hasher.combine(diff.patch.utf8.count)
            hasher.combine(diff.additions)
            hasher.combine(diff.deletions)
        }
        return hasher.finalize()
    }
}

enum AgentTimelineEvent: Identifiable, Equatable, Sendable {
    case message(ConversationMessage)
    case tool(AgentToolUse)
    case diff(AgentCodeDiff)

    var id: String {
        switch self {
        case .message(let message): "message:\(message.id.uuidString)"
        case .tool(let tool): "tool:\(tool.id)"
        case .diff(let diff): "diff:\(diff.id)"
        }
    }

    var timestamp: Date? {
        switch self {
        case .message(let message): message.timestamp
        case .tool(let tool): tool.timestamp
        case .diff(let diff): diff.timestamp
        }
    }
}

enum AgentTimelineBuilder {
    private struct PositionedEvent {
        let event: AgentTimelineEvent
        let effectiveTimestamp: Date?
        let fallbackOrder: Int
    }

    static func build(turn: AgentConversationTurn) -> [AgentTimelineEvent] {
        var positioned: [PositionedEvent] = []
        var fallbackOrder = 0

        if let prompt = turn.prompt {
            positioned.append(PositionedEvent(
                event: .message(prompt),
                effectiveTimestamp: prompt.timestamp ?? turn.startedAt,
                fallbackOrder: fallbackOrder
            ))
            fallbackOrder += 1
        }
        var lastToolTime = turn.startedAt ?? turn.prompt?.timestamp
        for tool in turn.tools {
            let ts = tool.timestamp ?? lastToolTime
            if let t = tool.timestamp { lastToolTime = t }
            positioned.append(PositionedEvent(
                event: .tool(tool),
                effectiveTimestamp: ts,
                fallbackOrder: fallbackOrder
            ))
            fallbackOrder += 1
        }
        var lastDiffTime = lastToolTime
        for diff in turn.diffs {
            let ts = diff.timestamp ?? lastDiffTime
            if let t = diff.timestamp { lastDiffTime = t }
            positioned.append(PositionedEvent(
                event: .diff(diff),
                effectiveTimestamp: ts,
                fallbackOrder: fallbackOrder
            ))
            fallbackOrder += 1
        }
        var lastResponseTime = turn.startedAt ?? turn.prompt?.timestamp
        for response in turn.responses {
            let ts = response.timestamp ?? lastResponseTime
            if let t = response.timestamp { lastResponseTime = t }
            positioned.append(PositionedEvent(
                event: .message(response),
                effectiveTimestamp: ts,
                fallbackOrder: fallbackOrder
            ))
            fallbackOrder += 1
        }

        let hasAnyTimestamp = positioned.contains { $0.effectiveTimestamp != nil }
        guard hasAnyTimestamp else {
            return positioned.map(\.event)
        }
        return positioned.sorted { lhs, rhs in
            // Always keep the user prompt anchored first in the turn.
            if case .message(let lm) = lhs.event, lm.isUser {
                if case .message(let rm) = rhs.event, rm.isUser {
                    return lhs.fallbackOrder < rhs.fallbackOrder
                }
                return true
            }
            if case .message(let rm) = rhs.event, rm.isUser {
                return false
            }
            switch (lhs.effectiveTimestamp, rhs.effectiveTimestamp) {
            case let (left?, right?) where left != right:
                return left < right
            default:
                return lhs.fallbackOrder < rhs.fallbackOrder
            }
        }.map(\.event)
    }
}

/// Chronological block within a single Codex-style turn timeline.
/// Interleaves assistant prose blocks and consecutive tool-call groups in real
/// execution order so earlier assistant messages are never hidden or replaced
/// when subsequent tool calls and follow-up replies arrive.
enum CodexTurnTimelineBlock: Identifiable, Equatable, Sendable {
    case assistantMessage(
        id: String,
        message: ConversationMessage,
        ordinal: Int,
        isLast: Bool
    )
    case toolGroup(
        id: String,
        groupIndex: Int,
        tools: [AgentToolUse],
        duration: TimeInterval?,
        isRunning: Bool
    )

    var id: String {
        switch self {
        case .assistantMessage(let id, _, _, _): id
        case .toolGroup(let id, _, _, _, _): id
        }
    }
}

enum CodexTurnTimelineBuilder {
    static func build(
        turn: AgentConversationTurn,
        isTurnRunning: Bool = false
    ) -> [CodexTurnTimelineBlock] {
        let events = AgentTimelineBuilder.build(turn: turn)
        var rawBlocks: [CodexTurnTimelineBlock] = []
        var pendingTools: [AgentToolUse] = []
        var messageOrdinal = 0
        var toolGroupIndex = 0

        func flushPendingTools() {
            guard !pendingTools.isEmpty else { return }
            let groupTools = pendingTools
            pendingTools = []
            let hasRunningTool = groupTools.contains { $0.status == .running }
            let timestamps = groupTools.compactMap(\.timestamp)
            let groupDuration: TimeInterval? = if let first = timestamps.min(),
                                                  let last = timestamps.max(),
                                                  last > first {
                last.timeIntervalSince(first)
            } else {
                nil
            }
            let groupID = "\(turn.id):tools:\(toolGroupIndex)"
            rawBlocks.append(.toolGroup(
                id: groupID,
                groupIndex: toolGroupIndex,
                tools: groupTools,
                duration: groupDuration,
                isRunning: hasRunningTool
            ))
            toolGroupIndex += 1
        }

        for event in events {
            switch event {
            case .message(let msg):
                guard !msg.isUser else { continue }
                let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                flushPendingTools()
                let blockID = "\(turn.id):msg:\(messageOrdinal)"
                rawBlocks.append(.assistantMessage(
                    id: blockID,
                    message: msg,
                    ordinal: messageOrdinal,
                    isLast: false
                ))
                messageOrdinal += 1
            case .tool(let tool):
                pendingTools.append(tool)
            case .diff:
                // File diffs are summarized in the merged changed-files card at turn end.
                break
            }
        }
        flushPendingTools()

        let lastMessageOrdinal = messageOrdinal - 1
        let lastToolGroupIndex = toolGroupIndex - 1
        let hasTrailingToolGroup: Bool = {
            guard let last = rawBlocks.last, case .toolGroup = last else { return false }
            return true
        }()
        let singleToolGroupDuration = (toolGroupIndex == 1) ? turn.duration : nil

        return rawBlocks.map { block in
            switch block {
            case .assistantMessage(let id, let message, let ordinal, _):
                return .assistantMessage(
                    id: id,
                    message: message,
                    ordinal: ordinal,
                    isLast: ordinal == lastMessageOrdinal
                )
            case .toolGroup(let id, let idx, let tools, let duration, let running):
                let effectiveDuration = duration ?? (idx == 0 ? singleToolGroupDuration : nil)
                let effectiveRunning = running || (isTurnRunning && hasTrailingToolGroup && idx == lastToolGroupIndex)
                return .toolGroup(
                    id: id,
                    groupIndex: idx,
                    tools: tools,
                    duration: effectiveDuration,
                    isRunning: effectiveRunning
                )
            }
        }
    }
}

/// Caps text fed to SwiftUI `Text` / `.textSelection`. Session cards and
/// timeline rows re-evaluate while scrolling; laying out a multi-megabyte
/// transcript (and hosting an AppKit text view for selection) freezes the
/// main thread. `utf8.count` is O(1); `prefix` only walks `limit` scalars.
enum AgentTranscriptDisplay {
    static let cardPreviewLimit = 480
    static let expandedLimit = 64_000
    static let codePreviewLimit = 4_000
    static let collapsedLineLimit = 10

    static func needsExpansion(
        _ text: String,
        characterCount: Int? = nil,
        previewLimit: Int = cardPreviewLimit,
        lineLimit: Int = collapsedLineLimit
    ) -> Bool {
        if let characterCount {
            if characterCount > previewLimit {
                return true
            }
        } else if exceedsCharacterLimit(text, limit: previewLimit) {
            return true
        }
        guard lineLimit > 0 else { return false }
        var newlines = 0
        for byte in text.utf8 where byte == 0x0A {
            newlines += 1
            if newlines >= lineLimit {
                return true
            }
        }
        return false
    }

    static func preview(
        _ text: String,
        limit: Int,
        lineLimit: Int? = nil
    ) -> String {
        var endIndex = text.endIndex
        var truncated = false

        if text.utf8.count > limit {
            var idx = text.startIndex
            var count = 0
            while idx < text.endIndex, count < limit {
                idx = text.index(after: idx)
                count += 1
            }
            if idx < endIndex {
                endIndex = idx
                truncated = true
            }
        }

        if let lineLimit, lineLimit > 0 {
            var newlines = 0
            var utf8Idx = text.utf8.startIndex
            while utf8Idx < endIndex {
                if text.utf8[utf8Idx] == 0x0A {
                    newlines += 1
                    if newlines >= lineLimit {
                        // Step back before a preceding CR so CRLF is not split.
                        if utf8Idx > text.utf8.startIndex {
                            let prev = text.utf8.index(before: utf8Idx)
                            endIndex = text.utf8[prev] == 0x0D ? prev : utf8Idx
                        } else {
                            endIndex = utf8Idx
                        }
                        truncated = true
                        break
                    }
                }
                utf8Idx = text.utf8.index(after: utf8Idx)
            }
        }

        guard truncated else { return text }
        var slice = String(text[..<endIndex])
        slice.append("…")
        return slice
    }

    static func preview(
        _ text: String,
        limit: Int,
        lineLimit: Int? = nil,
        focusing pattern: AgentSessionSearchPattern?
    ) -> String {
        guard needsExpansion(
            text,
            previewLimit: limit,
            lineLimit: lineLimit ?? 0
        ) else {
            return text
        }
        guard let range = pattern?.firstRange(in: text) else {
            return preview(text, limit: limit, lineLimit: lineLimit)
        }

        // Walk at most `limit` characters around the match. `text.count` would
        // scan every grapheme of a multi-megabyte transcript on each card.
        var start = range.lowerBound
        var leading = 0
        while start > text.startIndex, leading < limit / 2 {
            start = text.index(before: start)
            leading += 1
        }
        var end = start
        var taken = 0
        while end < text.endIndex, taken < limit {
            end = text.index(after: end)
            taken += 1
        }
        var snippet = String(text[start..<end])
        if start > text.startIndex {
            snippet.insert("…", at: snippet.startIndex)
        }
        if end < text.endIndex {
            snippet.append("…")
        }
        return snippet
    }

    private static func exceedsCharacterLimit(_ text: String, limit: Int) -> Bool {
        guard limit >= 0 else { return !text.isEmpty }
        guard text.utf8.count > limit else { return false }
        var index = text.startIndex
        var count = 0
        while index < text.endIndex {
            if count == limit { return true }
            index = text.index(after: index)
            count += 1
        }
        return false
    }
}

struct AgentSearchRequest: Equatable, Sendable {
    let query: String
    let options: AgentSessionSearchOptions
}

enum AgentSessionDetailSearchUpdate {
    static let notificationName = Notification.Name("dev.adeck.mac.sessionDetailSearchUpdate")
    static let sessionIDKey = "sessionID"
    static let queryKey = "query"
    static let optionsKey = "options"
    static let turnIDKey = "turnID"
}

enum AgentSearchHighlighter {
    static func highlightedText(
        _ text: String,
        pattern: AgentSessionSearchPattern?,
        activeMatchIndex: Int? = nil
    ) -> AttributedString {
        guard let pattern else { return AttributedString(text) }
        let ranges = pattern.ranges(in: text)
        guard !ranges.isEmpty else { return AttributedString(text) }

        var result = AttributedString()
        var cursor = text.startIndex
        for (index, range) in ranges.enumerated() {
            if cursor < range.lowerBound {
                result.append(AttributedString(String(text[cursor..<range.lowerBound])))
            }
            var highlighted = AttributedString(String(text[range]))
            if activeMatchIndex == index {
                highlighted.backgroundColor = Color.orange.opacity(0.78)
                highlighted.foregroundColor = Color.black
            } else {
                highlighted.backgroundColor = Color.yellow.opacity(0.36)
                highlighted.foregroundColor = .primary
            }
            result.append(highlighted)
            cursor = range.upperBound
        }
        if cursor < text.endIndex {
            result.append(AttributedString(String(text[cursor..<text.endIndex])))
        }
        return result
    }

    static func applyHighlight(
        to attributed: inout AttributedString,
        source: String,
        pattern: AgentSessionSearchPattern?
    ) {
        guard let pattern else { return }
        for range in pattern.ranges(in: source) {
            let lowerOffset = source.distance(from: source.startIndex, to: range.lowerBound)
            let upperOffset = source.distance(from: source.startIndex, to: range.upperBound)
            let start = attributed.index(
                attributed.startIndex,
                offsetByCharacters: lowerOffset
            )
            let end = attributed.index(
                attributed.startIndex,
                offsetByCharacters: upperOffset
            )
            attributed[start..<end].backgroundColor = Color.yellow.opacity(0.52)
        }
    }
}

struct AgentPreviewExpansionState: Equatable, Sendable {
    var expandedPromptTurnIDs: Set<String> = []
    var expandedWorkTurnIDs: Set<String> = []
    var expandedToolGroupIDs: Set<String> = []
    var expandedCommentaryIDs: Set<UUID> = []
    var expandedToolIDs: Set<String> = []
    var expandedResponseTurnIDs: Set<String> = []
    var expandedMessageBlockIDs: Set<String> = []
    var expandedDiffCardTurnIDs: Set<String> = []
    var expandedSubagentsCardTurnIDs: Set<String> = []
    var checklistExpandedOverrides: [String: Bool] = [:]

    func isChecklistExpanded(turnID: String, checklist: AgentSessionChecklist) -> Bool {
        if let override = checklistExpandedOverrides[turnID] {
            return override
        }
        return checklist.hasIncompleteSteps || checklist.hasFailedSteps || checklist.steps.count <= 6
    }

    mutating func toggleChecklistExpanded(turnID: String, checklist: AgentSessionChecklist) {
        checklistExpandedOverrides[turnID] = !isChecklistExpanded(turnID: turnID, checklist: checklist)
    }

    func isToolGroupExpanded(turnID: String, groupID: String) -> Bool {
        expandedWorkTurnIDs.contains(turnID) || expandedToolGroupIDs.contains(groupID)
    }

    func isMessageExpanded(turnID: String, blockID: String, isLast: Bool) -> Bool {
        expandedMessageBlockIDs.contains(blockID)
            || (isLast && expandedResponseTurnIDs.contains(turnID))
    }
}

private extension Binding where Value == AgentPreviewExpansionState {
    /// Creates a lightweight boolean binding that captures only the expansion-state
    /// binding, key path, and element identifier — never the enclosing turn view or
    /// its multi-megabyte `AgentConversationTurn` payload.
    func containsBinding<Element: Hashable & Sendable>(
        _ keyPath: WritableKeyPath<AgentPreviewExpansionState, Set<Element>>,
        id: Element
    ) -> Binding<Bool> {
        let stateBinding = self
        return Binding<Bool>(
            get: { stateBinding.wrappedValue[keyPath: keyPath].contains(id) },
            set: { expanded in
                if expanded {
                    stateBinding.wrappedValue[keyPath: keyPath].insert(id)
                } else {
                    stateBinding.wrappedValue[keyPath: keyPath].remove(id)
                }
            }
        )
    }
}

enum AgentPreviewSearchTarget {
    static func prompt(turnID: String) -> String { "\(turnID):prompt" }
    static func workHeader(turnID: String) -> String { "\(turnID):work-header" }
    static func toolGroupHeader(turnID: String, groupID: String) -> String { "\(groupID):header" }
    static func assistantMessage(turnID: String, ordinal: Int, isLast: Bool) -> String {
        isLast ? response(turnID: turnID) : "\(turnID):msg:\(ordinal)"
    }
    static func toolRow(turnID: String, toolID: String) -> String { "\(turnID):tool:\(toolID)" }
    static func toolTitle(turnID: String, toolID: String) -> String { "\(turnID):tool:\(toolID):title" }
    static func toolSubtitle(turnID: String, toolID: String) -> String { "\(turnID):tool:\(toolID):subtitle" }
    static func toolInput(turnID: String, toolID: String) -> String { "\(turnID):tool:\(toolID):input" }
    static func toolOutput(turnID: String, toolID: String) -> String { "\(turnID):tool:\(toolID):output" }
    static func response(turnID: String) -> String { "\(turnID):response" }
    static func diffRow(turnID: String, diffID: String) -> String { "\(turnID):diff:\(diffID)" }
    static func diffName(turnID: String, diffID: String) -> String { "\(turnID):diff:\(diffID):name" }
    static func diffDir(turnID: String, diffID: String) -> String { "\(turnID):diff:\(diffID):dir" }
}

struct AgentPreviewSearchMatch: Identifiable, Equatable, Sendable {
    enum Category: Equatable, Sendable {
        case prompt
        case workHeader
        case commentary
        case response
        case tool
        case diff
    }

    let id: String
    let turnID: String
    let targetID: String
    let scrollAnchorID: String
    let localIndex: Int
    let isMarkdownTarget: Bool
    let category: Category
}

struct AgentPreviewTurnSearchSummary: Equatable, Sendable {
    let turnID: String
    var promptMatches = 0
    var responseMatches = 0
    var toolMatches = 0
    var diffMatches = 0

    var totalMatches: Int {
        promptMatches + responseMatches + toolMatches + diffMatches
    }
}

struct AgentPreviewSearchResult: Equatable, Sendable {
    static let empty = AgentPreviewSearchResult(
        summaries: [:],
        matches: []
    )

    let summaries: [String: AgentPreviewTurnSearchSummary]
    let matches: [AgentPreviewSearchMatch]

    var totalMatches: Int { matches.count }
    var matchingTurnIDs: Set<String> { Set(matches.map(\.turnID)) }
}

enum AgentPreviewSearch {
    static func search(
        turns: [AgentConversationTurn],
        query: String,
        options: AgentSessionSearchOptions,
        expansionState: AgentPreviewExpansionState = AgentPreviewExpansionState(),
        runningTurnID: String? = nil,
        resolvedPromptImageOrdinals: [String: Set<Int>] = [:],
        markdownMatchCounts: [String: Int] = [:],
        imageLabel: (Int) -> String = { ordinal in
            String(format: String(localized: "Image %lld"), Int64(ordinal))
        }
    ) -> AgentPreviewSearchResult? {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let pattern = try? AgentSessionSearchPattern(
                query: query,
                options: options
              ) else {
            return nil
        }

        var summaries: [String: AgentPreviewTurnSearchSummary] = [:]
        var matches: [AgentPreviewSearchMatch] = []

        for turn in turns {
            guard !Task.isCancelled else { return nil }
            var summary = AgentPreviewTurnSearchSummary(turnID: turn.id)
            let isTurnRunning = runningTurnID == turn.id

            if let prompt = turn.prompt {
                let extractedFiles = AgentComposerPromptFileExtractor.extract(from: prompt.text)
                let presentationText = AgentPromptImagePresentation.displayText(
                    extractedFiles.cleanedText,
                    resolvedOrdinals: resolvedPromptImageOrdinals[turn.id] ?? [],
                    attachments: prompt.imageAttachments,
                    imageLabel: imageLabel
                )
                let isPromptExpanded = expansionState.expandedPromptTurnIDs.contains(turn.id)
                let displayText = AgentTranscriptDisplay.preview(
                    presentationText,
                    limit: isPromptExpanded
                        ? AgentTranscriptDisplay.expandedLimit
                        : CodexThreadTurnView.promptPreviewLimit,
                    lineLimit: isPromptExpanded ? nil : CodexThreadTurnView.promptLineLimit
                )
                let targetID = AgentPreviewSearchTarget.prompt(turnID: turn.id)
                appendMatches(
                    in: displayText,
                    turnID: turn.id,
                    targetID: targetID,
                    scrollAnchorID: targetID,
                    category: .prompt,
                    pattern: pattern,
                    summary: &summary,
                    matches: &matches
                )
            }

            let timelineBlocks = CodexTurnTimelineBuilder.build(
                turn: turn,
                isTurnRunning: isTurnRunning
            )

            for block in timelineBlocks {
                switch block {
                case .assistantMessage(let blockID, let message, let ordinal, let isLast):
                    let isLong = AgentTranscriptDisplay.needsExpansion(
                        message.text,
                        characterCount: message.characterCount,
                        previewLimit: CodexThreadTurnView.responsePreviewLimit,
                        lineLimit: CodexThreadTurnView.responseLineLimit
                    )
                    let isExpanded = expansionState.isMessageExpanded(
                        turnID: turn.id,
                        blockID: blockID,
                        isLast: isLast
                    )
                    let displayText = (!isLong || isExpanded)
                        ? message.text
                        : AgentTranscriptDisplay.preview(
                            message.text,
                            limit: CodexThreadTurnView.responsePreviewLimit,
                            lineLimit: CodexThreadTurnView.responseLineLimit
                        )
                    let targetID = AgentPreviewSearchTarget.assistantMessage(
                        turnID: turn.id,
                        ordinal: ordinal,
                        isLast: isLast
                    )
                    let count = markdownMatchCounts[targetID]
                        ?? pattern.ranges(in: displayText).count
                    appendMatchCount(
                        count,
                        turnID: turn.id,
                        targetID: targetID,
                        scrollAnchorID: targetID,
                        isMarkdownTarget: true,
                        category: .response,
                        summary: &summary,
                        matches: &matches
                    )

                case .toolGroup(let groupID, _, let tools, let duration, let groupRunning):
                    let summaryLine = CodexInlineToolGroupSection.summaryLine(
                        tools: tools,
                        duration: duration,
                        isRunning: groupRunning
                    )
                    let headerTargetID = AgentPreviewSearchTarget.toolGroupHeader(
                        turnID: turn.id,
                        groupID: groupID
                    )
                    appendMatches(
                        in: summaryLine,
                        turnID: turn.id,
                        targetID: headerTargetID,
                        scrollAnchorID: headerTargetID,
                        category: .workHeader,
                        pattern: pattern,
                        summary: &summary,
                        matches: &matches
                    )

                    if expansionState.isToolGroupExpanded(turnID: turn.id, groupID: groupID) {
                        for tool in tools {
                            let info = CodexToolSummaryExtractor.summary(for: tool)
                            let rowAnchor = AgentPreviewSearchTarget.toolRow(
                                turnID: turn.id,
                                toolID: tool.id
                            )
                            appendMatches(
                                in: info.title,
                                turnID: turn.id,
                                targetID: AgentPreviewSearchTarget.toolTitle(
                                    turnID: turn.id,
                                    toolID: tool.id
                                ),
                                scrollAnchorID: rowAnchor,
                                category: .tool,
                                pattern: pattern,
                                summary: &summary,
                                matches: &matches
                            )
                            if let subtitle = info.subtitle, !subtitle.isEmpty {
                                appendMatches(
                                    in: subtitle,
                                    turnID: turn.id,
                                    targetID: AgentPreviewSearchTarget.toolSubtitle(
                                        turnID: turn.id,
                                        toolID: tool.id
                                    ),
                                    scrollAnchorID: rowAnchor,
                                    category: .tool,
                                    pattern: pattern,
                                    summary: &summary,
                                    matches: &matches
                                )
                            }
                            if expansionState.expandedToolIDs.contains(tool.id) {
                                if !tool.input.isEmpty {
                                    let preview = AgentTranscriptDisplay.preview(
                                        tool.input,
                                        limit: AgentTranscriptDisplay.codePreviewLimit
                                    )
                                    let inputTarget = AgentPreviewSearchTarget.toolInput(
                                        turnID: turn.id,
                                        toolID: tool.id
                                    )
                                    appendMatches(
                                        in: preview,
                                        turnID: turn.id,
                                        targetID: inputTarget,
                                        scrollAnchorID: inputTarget,
                                        category: .tool,
                                        pattern: pattern,
                                        summary: &summary,
                                        matches: &matches
                                    )
                                }
                                if let output = tool.output, !output.isEmpty {
                                    let preview = AgentTranscriptDisplay.preview(
                                        output,
                                        limit: AgentTranscriptDisplay.codePreviewLimit
                                    )
                                    let outputTarget = AgentPreviewSearchTarget.toolOutput(
                                        turnID: turn.id,
                                        toolID: tool.id
                                    )
                                    appendMatches(
                                        in: preview,
                                        turnID: turn.id,
                                        targetID: outputTarget,
                                        scrollAnchorID: outputTarget,
                                        category: .tool,
                                        pattern: pattern,
                                        summary: &summary,
                                        matches: &matches
                                    )
                                }
                            }
                        }
                    }
                }
            }

            if !turn.diffs.isEmpty {
                let mergedDiffs = turn.mergedDiffs
                let showAllFiles = expansionState.expandedDiffCardTurnIDs.contains(turn.id)
                let visibleDiffs = (showAllFiles || mergedDiffs.count <= CodexChangedFilesCard.collapsedFileLimit)
                    ? mergedDiffs
                    : Array(mergedDiffs.prefix(CodexChangedFilesCard.collapsedFileLimit))
                for diff in visibleDiffs {
                    let rowAnchor = AgentPreviewSearchTarget.diffRow(
                        turnID: turn.id,
                        diffID: diff.id
                    )
                    let fileName = (diff.filePath as NSString).lastPathComponent
                    appendMatches(
                        in: fileName,
                        turnID: turn.id,
                        targetID: AgentPreviewSearchTarget.diffName(
                            turnID: turn.id,
                            diffID: diff.id
                        ),
                        scrollAnchorID: rowAnchor,
                        category: .diff,
                        pattern: pattern,
                        summary: &summary,
                        matches: &matches
                    )
                    let dir = (diff.filePath as NSString).deletingLastPathComponent
                    if !dir.isEmpty && dir != "." {
                        appendMatches(
                            in: dir,
                            turnID: turn.id,
                            targetID: AgentPreviewSearchTarget.diffDir(
                                turnID: turn.id,
                                diffID: diff.id
                            ),
                            scrollAnchorID: rowAnchor,
                            category: .diff,
                            pattern: pattern,
                            summary: &summary,
                            matches: &matches
                        )
                    }
                }
            }

            if summary.totalMatches > 0 {
                summaries[turn.id] = summary
            }
        }

        return AgentPreviewSearchResult(
            summaries: summaries,
            matches: matches
        )
    }

    private static func appendMatches(
        in text: String,
        turnID: String,
        targetID: String,
        scrollAnchorID: String,
        category: AgentPreviewSearchMatch.Category,
        pattern: AgentSessionSearchPattern,
        summary: inout AgentPreviewTurnSearchSummary,
        matches: inout [AgentPreviewSearchMatch]
    ) {
        guard !text.isEmpty else { return }
        let count = pattern.ranges(in: text).count
        appendMatchCount(
            count,
            turnID: turnID,
            targetID: targetID,
            scrollAnchorID: scrollAnchorID,
            isMarkdownTarget: false,
            category: category,
            summary: &summary,
            matches: &matches
        )
    }

    private static func appendMatchCount(
        _ count: Int,
        turnID: String,
        targetID: String,
        scrollAnchorID: String,
        isMarkdownTarget: Bool,
        category: AgentPreviewSearchMatch.Category,
        summary: inout AgentPreviewTurnSearchSummary,
        matches: inout [AgentPreviewSearchMatch]
    ) {
        guard count > 0 else { return }

        switch category {
        case .prompt:
            summary.promptMatches += count
        case .workHeader, .tool:
            summary.toolMatches += count
        case .commentary, .response:
            summary.responseMatches += count
        case .diff:
            summary.diffMatches += count
        }

        for ordinal in 0..<count {
            matches.append(AgentPreviewSearchMatch(
                id: "\(targetID):\(ordinal)",
                turnID: turnID,
                targetID: targetID,
                scrollAnchorID: scrollAnchorID,
                localIndex: ordinal,
                isMarkdownTarget: isMarkdownTarget,
                category: category
            ))
        }
    }
}

struct AgentConversationTurn: Identifiable, Equatable, Sendable {
    let id: String
    let turnID: String?
    let prompt: ConversationMessage?
    let responses: [ConversationMessage]
    let tools: [AgentToolUse]
    let diffs: [AgentCodeDiff]
    let mergedDiffs: [AgentCodeDiff]
    let contentFingerprint: Int
    let startedAt: Date?
    var endedAt: Date? = nil
    var duration: TimeInterval? = nil

    init(
        id: String,
        turnID: String?,
        prompt: ConversationMessage?,
        responses: [ConversationMessage],
        tools: [AgentToolUse],
        diffs: [AgentCodeDiff],
        startedAt: Date?,
        endedAt: Date? = nil,
        duration: TimeInterval? = nil,
        precomputedMergedDiffs: [AgentCodeDiff]? = nil
    ) {
        self.id = id
        self.turnID = turnID
        self.prompt = prompt
        self.responses = responses
        self.tools = tools
        self.diffs = diffs
        self.mergedDiffs = precomputedMergedDiffs ?? AgentCodeDiff.mergedByFile(diffs)
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.duration = duration
        var hasher = Hasher()
        hasher.combine(id)
        hasher.combine(turnID)
        hasher.combine(startedAt)
        hasher.combine(endedAt)
        hasher.combine(duration)
        hasher.combine(prompt?.id)
        hasher.combine(prompt?.characterCount ?? -1)
        hasher.combine(prompt?.imageAttachments.count ?? 0)
        hasher.combine(responses.count)
        for response in responses {
            hasher.combine(response.id)
            hasher.combine(response.characterCount)
        }
        hasher.combine(tools.count)
        for tool in tools {
            hasher.combine(tool.id)
            hasher.combine(tool.status)
            hasher.combine(tool.input.utf8.count)
            hasher.combine(tool.output?.utf8.count ?? -1)
        }
        hasher.combine(diffs.count)
        for diff in diffs {
            hasher.combine(diff.id)
            hasher.combine(diff.additions)
            hasher.combine(diff.deletions)
            hasher.combine(diff.patch.utf8.count)
        }
        self.contentFingerprint = hasher.finalize()
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.contentFingerprint == rhs.contentFingerprint,
              lhs.id == rhs.id,
              lhs.turnID == rhs.turnID,
              lhs.startedAt == rhs.startedAt,
              lhs.endedAt == rhs.endedAt,
              lhs.duration == rhs.duration,
              lhs.responses.count == rhs.responses.count,
              lhs.tools.count == rhs.tools.count,
              lhs.diffs.count == rhs.diffs.count else {
            return false
        }
        return lhs.prompt == rhs.prompt
            && lhs.responses == rhs.responses
            && lhs.tools == rhs.tools
            && lhs.diffs == rhs.diffs
    }
}

struct SessionTurnSpan: Equatable, Hashable, Sendable, Codable {
    let startedAt: Date?
    let endedAt: Date?
}

/// Locally appended user prompt turn shown immediately on send before the CLI
/// flushes the new turn to its on-disk transcript. Automatically reconciled once
/// the matching real transcript turn arrives, or rolled back on send failure.
struct AgentOptimisticUserTurn: Identifiable, Equatable, Sendable {
    let id: String
    let rawPayload: String
    let comparableText: String
    let hasImageAttachments: Bool
    let baselineTurnCount: Int
    let baselineLastTurnID: String?
    let createdAt: Date
    let turn: AgentConversationTurn
    var isTerminalQueued: Bool = false
    var isSteered: Bool = false
}

enum AgentOptimisticTurnReconciler {
    /// Bare single-token CLI control commands that operate on the TUI without
    /// appending a user prompt turn to the conversation transcript.
    private static let nonConversationalBareCommands: Set<String> = [
        "/clear", "/new", "/reset", "/compact", "/model", "/effort", "/permissions",
        "/cost", "/status", "/help", "/exit", "/quit", "/resume",
        "/login", "/logout", "/mcp", "/doctor", "/init", "/config",
        "/settings", "/memory", "/vim", "/bug", "/fast",
        "/usage", "/context", "/diff", "/rewind", "/artifact",
        "/skills", "/agents", "/tasks", "/hooks", "/fork",
        "/copy", "/credits", "/plugin", "/plugins", "/theme",
        "/keybindings",
    ]

    static let staleIdleExpirySeconds: TimeInterval = 30
    static let initialPromptID = "optimistic::initial"

    static func shouldCreateOptimisticTurn(
        trimmedText: String,
        hasAttachments: Bool
    ) -> Bool {
        if hasAttachments { return true }
        let trimmed = trimmedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("/"), !trimmed.contains(where: \.isWhitespace) {
            return !nonConversationalBareCommands.contains(trimmed.lowercased())
        }
        return true
    }

    static func normalizeComparablePrompt(_ text: String) -> String {
        let stripped = AgentComposerPromptAttachmentExtractor.strippingAttachmentLines(from: text)
        return stripped
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func makeOptimisticTurn(
        id: String = "optimistic::\(UUID().uuidString)",
        payload: String,
        imageURLs: [URL] = [],
        baselineTurns: [AgentConversationTurn],
        now: Date = Date()
    ) -> AgentOptimisticUserTurn {
        let explicitImages = imageURLs.enumerated().map { idx, url in
            ConversationImageAttachment(ordinal: idx + 1, source: .file(url.standardizedFileURL))
        }
        let mergedImages = AgentComposerPromptAttachmentExtractor.mergingAttachments(
            in: payload,
            existing: explicitImages
        )
        let prompt = ConversationMessage(
            isUser: true,
            text: payload,
            turnID: id,
            timestamp: now,
            imageAttachments: mergedImages
        )
        let turn = AgentConversationTurn(
            id: id,
            turnID: id,
            prompt: prompt,
            responses: [],
            tools: [],
            diffs: [],
            startedAt: now
        )
        return AgentOptimisticUserTurn(
            id: id,
            rawPayload: payload,
            comparableText: normalizeComparablePrompt(payload),
            hasImageAttachments: !prompt.imageAttachments.isEmpty,
            baselineTurnCount: baselineTurns.count,
            baselineLastTurnID: baselineTurns.last?.id,
            createdAt: now,
            turn: turn
        )
    }

    static func reconcile(
        pending: [AgentOptimisticUserTurn],
        with loadedTurns: [AgentConversationTurn],
        isSessionBusy: Bool,
        now: Date = Date()
    ) -> [AgentOptimisticUserTurn] {
        guard !pending.isEmpty else { return [] }
        var claimedRealIndices = Set<Int>()
        var remaining: [AgentOptimisticUserTurn] = []
        remaining.reserveCapacity(pending.count)

        for item in pending {
            var candidateIndices: [Int] = []
            if loadedTurns.count > item.baselineTurnCount {
                for idx in item.baselineTurnCount..<loadedTurns.count where !claimedRealIndices.contains(idx) {
                    candidateIndices.append(idx)
                }
            } else if let baselineLastID = item.baselineLastTurnID,
                      let lastIdx = loadedTurns.indices.last,
                      loadedTurns[lastIdx].id != baselineLastID,
                      !claimedRealIndices.contains(lastIdx) {
                candidateIndices.append(lastIdx)
            }

            // Pass 1: match by normalized prompt text or image attachment presence.
            if let matchedIdx = candidateIndices.first(where: { idx in
                matches(optimistic: item, realTurn: loadedTurns[idx])
            }) {
                claimedRealIndices.insert(matchedIdx)
                continue
            }

            // Pass 2: if a brand-new real turn was appended beyond baseline (e.g. a
            // CLI-expanded slash command or reformatted prompt), absorb positionally.
            if let positionalIdx = candidateIndices.first(where: { $0 >= item.baselineTurnCount }) {
                claimedRealIndices.insert(positionalIdx)
                continue
            }

            // Pass 3: expire stale unrecorded entries once the session is idle.
            if !isSessionBusy, now.timeIntervalSince(item.createdAt) >= staleIdleExpirySeconds {
                continue
            }

            remaining.append(item)
        }

        return remaining
    }

    private static func matches(
        optimistic: AgentOptimisticUserTurn,
        realTurn: AgentConversationTurn
    ) -> Bool {
        guard let realPrompt = realTurn.prompt else { return false }
        if !optimistic.comparableText.isEmpty {
            let realComparable = normalizeComparablePrompt(realPrompt.text)
            guard !realComparable.isEmpty else { return false }
            return realComparable == optimistic.comparableText
                || realComparable.contains(optimistic.comparableText)
                || optimistic.comparableText.contains(realComparable)
        }
        if optimistic.hasImageAttachments {
            return !realPrompt.imageAttachments.isEmpty
        }
        return false
    }
}

struct AgentSessionTurnPreview: Identifiable, Equatable, Sendable {
    let id: String
    let ordinal: Int
    let prompt: String
    let fullPrompt: String?
    let timestamp: Date?
}

enum AgentConversationTurnBuilder {
    private struct Draft {
        let id: String
        let turnID: String?
        let prompt: ConversationMessage?
        let responses: [ConversationMessage]
        let startedAt: Date?
    }

    /// Canonical conversation turn count using the exact same `messageTurns`
    /// grouping shared by Session Detail, the review rail, and Token Usage.
    static func turnCount(messages: [ConversationMessage]) -> Int {
        messageTurns(messages: messages).count
    }

    /// Lightweight per-turn prompt summaries aligned with `AgentConversationTurn.id`
    /// so clicking a turn in the sidebar jumps directly to the matching turn in
    /// Session Detail.
    static func turnPreviews(messages: [ConversationMessage]) -> [AgentSessionTurnPreview] {
        let drafts = messageTurns(messages: messages)
        guard !drafts.isEmpty else { return [] }
        var out: [AgentSessionTurnPreview] = []
        out.reserveCapacity(drafts.count)
        for (idx, draft) in drafts.enumerated() {
            let rawPrompt = draft.prompt?.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt: String
            let fullPrompt: String?
            if let rawPrompt, !rawPrompt.isEmpty {
                prompt = compactPromptSummary(rawPrompt, maxLength: 120)
                fullPrompt = rawPrompt
            } else if let firstResp = draft.responses.first(where: {
                !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }) {
                prompt = compactPromptSummary(firstResp.text, maxLength: 120)
                fullPrompt = nil
            } else {
                prompt = String(localized: "Assistant response")
                fullPrompt = nil
            }
            out.append(AgentSessionTurnPreview(
                id: draft.id,
                ordinal: idx + 1,
                prompt: prompt,
                fullPrompt: fullPrompt,
                timestamp: draft.startedAt
            ))
        }
        return out
    }

    private static func compactPromptSummary(_ raw: String, maxLength: Int) -> String {
        var result = ""
        result.reserveCapacity(min(raw.count, maxLength + 1))
        var lastWasSpace = true
        for ch in raw {
            let isSpace = ch.isWhitespace || ch.isNewline
            if isSpace {
                if !lastWasSpace {
                    result.append(" ")
                    lastWasSpace = true
                }
            } else {
                result.append(ch)
                lastWasSpace = false
            }
            if result.count >= maxLength {
                return result.trimmingCharacters(in: .whitespaces) + "…"
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// Canonical conversation-turn spans derived from the exact same
    /// `messageTurns` grouping used by Session Detail, keeping turn counts
    /// consistent across Session Detail and the Token Usage dashboard.
    static func turnSpans(
        messages: [ConversationMessage],
        turnTimings: [AgentTurnTiming] = []
    ) -> [SessionTurnSpan] {
        let drafts = messageTurns(messages: messages)
        return drafts.map { draft in
            let timing = draft.turnID.flatMap { turnID in
                turnTimings.last { $0.turnID == turnID }
            }
            let startedAt = timing?.startedAt ?? draft.startedAt
            let endedAt = timing?.endedAt ?? fallbackEnd(
                responses: draft.responses,
                tools: [],
                diffs: []
            ) ?? startedAt
            return SessionTurnSpan(startedAt: startedAt, endedAt: endedAt)
        }
    }

    static func build(detail: AgentSessionDetail) -> [AgentConversationTurn] {
        let drafts = messageTurns(messages: detail.messages)
        if drafts.isEmpty, !detail.tools.isEmpty || !detail.diffs.isEmpty {
            let startedAt = (detail.tools.compactMap(\.timestamp) + detail.diffs.compactMap(\.timestamp)).min()
            let endedAt = fallbackEnd(responses: [], tools: detail.tools, diffs: detail.diffs)
            let duration = startedAt.flatMap { start in
                endedAt.map { max(0, $0.timeIntervalSince(start)) }
            }
            let turnID = detail.tools.compactMap(\.turnID).first ?? detail.diffs.compactMap(\.turnID).first
            return [AgentConversationTurn(
                id: "\(turnID ?? "activity"):0",
                turnID: turnID,
                prompt: nil,
                responses: [],
                tools: detail.tools,
                diffs: detail.diffs,
                startedAt: startedAt,
                endedAt: endedAt,
                duration: duration
            )]
        }
        return drafts.enumerated().map { index, draft in
            let nextStart = drafts.indices.contains(index + 1) ? drafts[index + 1].startedAt : nil
            let tools = detail.tools.filter {
                belongs(turnID: $0.turnID, timestamp: $0.timestamp, to: draft, nextStart: nextStart)
            }
            let diffs = detail.diffs.filter {
                belongs(turnID: $0.turnID, timestamp: $0.timestamp, to: draft, nextStart: nextStart)
            }
            let timing = draft.turnID.flatMap { turnID in
                detail.turnTimings.last { $0.turnID == turnID }
            }
            let startedAt = timing?.startedAt ?? draft.startedAt
            let endedAt = timing == nil ? fallbackEnd(
                responses: draft.responses,
                tools: tools,
                diffs: diffs
            ) : timing?.endedAt
            let duration = timing == nil ? startedAt.flatMap { start in
                endedAt.map { max(0, $0.timeIntervalSince(start)) }
            } : timing?.duration
            return AgentConversationTurn(
                id: draft.id,
                turnID: draft.turnID,
                prompt: draft.prompt,
                responses: draft.responses,
                tools: tools,
                diffs: diffs,
                startedAt: startedAt,
                endedAt: endedAt,
                duration: duration
            )
        }
    }

    private static func messageTurns(messages: [ConversationMessage]) -> [Draft] {
        var turns: [Draft] = []
        var seenBaseIDs: [String: Int] = [:]
        var prompt: ConversationMessage?
        var responses: [ConversationMessage] = []

        func appendCurrentTurn() {
            guard prompt != nil || !responses.isEmpty else { return }
            let first = prompt ?? responses.first
            let baseID: String
            if let explicitTurnID = first?.turnID, !explicitTurnID.isEmpty {
                baseID = explicitTurnID
            } else {
                let seedText = (prompt?.text ?? responses.first?.text ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let hash = stableFNV1a64(String(seedText.prefix(256)))
                baseID = "t-\(String(hash, radix: 16))"
            }
            let occurrence = seenBaseIDs[baseID, default: 0]
            seenBaseIDs[baseID] = occurrence + 1
            let stableID = occurrence == 0 ? baseID : "\(baseID)#\(occurrence)"
            turns.append(Draft(
                id: stableID,
                turnID: first?.turnID,
                prompt: prompt,
                responses: responses,
                startedAt: first?.timestamp
            ))
        }

        for message in messages {
            if message.isUser {
                appendCurrentTurn()
                prompt = message
                responses = []
            } else {
                responses.append(message)
            }
        }
        appendCurrentTurn()
        return turns
    }

    private static func stableFNV1a64(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return hash
    }

    private static func fallbackEnd(
        responses: [ConversationMessage],
        tools: [AgentToolUse],
        diffs: [AgentCodeDiff]
    ) -> Date? {
        let dates = responses.compactMap(\.timestamp)
            + tools.compactMap(\.timestamp)
            + diffs.compactMap(\.timestamp)
        return dates.max()
    }

    private static func belongs(
        turnID: String?,
        timestamp: Date?,
        to turn: Draft,
        nextStart: Date?
    ) -> Bool {
        if let turnID {
            return turnID == turn.turnID
        }
        guard let timestamp,
              let start = turn.startedAt,
              timestamp >= start else { return false }
        return nextStart.map { timestamp < $0 } ?? true
    }
}

enum AgentConversationTurnOrder {
    static func newestFirst(_ turns: [AgentConversationTurn]) -> [AgentConversationTurn] {
        Array(turns.reversed())
    }
}

enum AgentSessionDetailLoader {
    /// Incrementally maintained in-memory projection fed by AdeckDaemon's
    /// `GET /v1/agent-core/session/stream` SSE push stream.
    struct PreloadedStreamState: Sendable {
        let transcriptPath: String
        var revision: UInt64
        var tools: [AgentToolUse]
        var diffs: [AgentCodeDiff]
        var usage: AgentTokenUsage?
        var checklist: AgentSessionChecklist?
        var checklists: [AgentSessionChecklist] = []
        var pendingQuestions: [AgentParsedQuestionItem] = []

        mutating func apply(event: AdeckDaemonAgentClient.SessionStreamEvent) {
            revision = event.revision
            if let rawUsage = event.usage {
                let parsed = rawUsage.toAgentTokenUsage()
                usage = parsed.hasData ? parsed : nil
            }
            let mappedChecklists = event.checklists?.compactMap { $0.toChecklist() }
            let mappedSingle = event.checklist?.toChecklist()
            if let mappedChecklists, !mappedChecklists.isEmpty {
                checklists = mappedChecklists
                checklist = mappedSingle ?? mappedChecklists.last
            } else if let mappedSingle {
                checklists = [mappedSingle]
                checklist = mappedSingle
            } else if event.checklists != nil {
                checklists = []
                checklist = nil
            } else {
                checklist = nil
            }
            pendingQuestions = event.pendingQuestion?.items.map { $0.toParsedItem() } ?? []
            if !event.isDelta {
                tools = event.tools.map { $0.toAgentToolUse() }
                diffs = event.diffs.map { $0.toAgentCodeDiff() }
                return
            }
            if !event.tools.isEmpty {
                var indexByID: [String: Int] = Dictionary(
                    uniqueKeysWithValues: tools.enumerated().map { ($0.element.id, $0.offset) }
                )
                for raw in event.tools {
                    let mapped = raw.toAgentToolUse()
                    if let idx = indexByID[mapped.id] {
                        let existingOutput = tools[idx].output
                        tools[idx] = AgentToolUse(
                            id: mapped.id,
                            name: mapped.name,
                            input: mapped.input,
                            output: mapped.output ?? existingOutput,
                            hasOutput: mapped.hasOutput || !(existingOutput?.isEmpty ?? true),
                            status: mapped.status,
                            turnID: mapped.turnID,
                            timestamp: mapped.timestamp,
                            checklistMeta: mapped.checklistMeta ?? tools[idx].checklistMeta
                        )
                    } else {
                        indexByID[mapped.id] = tools.count
                        tools.append(mapped)
                    }
                }
            }
            if !event.diffs.isEmpty {
                var diffIndexByID: [String: Int] = Dictionary(
                    uniqueKeysWithValues: diffs.enumerated().map { ($0.element.id, $0.offset) }
                )
                for raw in event.diffs {
                    let mapped = raw.toAgentCodeDiff()
                    if let idx = diffIndexByID[mapped.id] {
                        diffs[idx] = mapped
                    } else {
                        diffIndexByID[mapped.id] = diffs.count
                        diffs.append(mapped)
                    }
                }
            }
        }
    }

    /// Async Swift Concurrency loader using `actor AdeckDaemonAgentClient.shared.querySession`
    /// with ETag caching, bounded concurrency, in-flight coalescing, Task cancellation,
    /// combined single-trip `tools + diffs + usage`, and optional SSE-pushed state reuse.
    static func loadAsync(
        record: AgentSessionRecord,
        liveSnapshot: SessionSnapshot? = nil,
        includeToolOutput: Bool = false,
        preloadedStream: PreloadedStreamState? = nil,
        lazyLoadedOutputs: [String: String] = [:]
    ) async -> AgentSessionDetail {
        if record.isRemote {
            if let endpoint = record.remoteEndpoint,
               !record.transcriptPath.isEmpty,
               let cachedPath = RemoteTranscriptCache.shared.materialize(
                   remotePath: record.transcriptPath,
                   endpoint: endpoint
               ) {
                let cachedRecord = AgentSessionRecord(
                    id: record.id,
                    source: record.source,
                    title: record.title,
                    transcriptPath: cachedPath,
                    lastModified: record.lastModified,
                    isRunning: record.isRunning,
                    titleIsSummary: record.titleIsSummary,
                    isRemote: false,
                    remoteEndpoint: nil
                )
                let loaded = await loadLocalAsync(
                    record: cachedRecord,
                    includeToolOutput: includeToolOutput,
                    preloadedStream: nil,
                    lazyLoadedOutputs: lazyLoadedOutputs
                )
                if !loaded.messages.isEmpty || !loaded.tools.isEmpty || !loaded.diffs.isEmpty {
                    return loaded
                }
            }
            return fallbackDetail(from: liveSnapshot)
        }
        return await loadLocalAsync(
            record: record,
            includeToolOutput: includeToolOutput,
            preloadedStream: preloadedStream,
            lazyLoadedOutputs: lazyLoadedOutputs
        )
    }

    /// Converts canonical `AdeckDaemon` transcript messages and optional Antigravity
    /// Maps AdeckDaemon's canonical `messages` (including structured `attachments`
    /// across all 7 primary CLIs, with fallback to legacy `mediaTurns` for older
    /// daemons) into stable-ID `ConversationMessage` values.
    static func conversationMessages(
        from rawMessages: [AdeckDaemonAgentClient.CanonicalTranscriptMessage],
        mediaTurns: [AdeckDaemonAgentClient.RawAgyTranscriptMediaTurn] = []
    ) -> [ConversationMessage] {
        var attachmentsByTurnID: [String: [ConversationImageAttachment]] = [:]
        var fallbackByText: [String: [[ConversationImageAttachment]]] = [:]

        for mediaTurn in mediaTurns {
            let attachments = agyImageAttachments(from: mediaTurn.media)
            guard !attachments.isEmpty else { continue }
            if let turnID = mediaTurn.turnId, !turnID.isEmpty {
                attachmentsByTurnID[turnID] = attachments
            } else {
                fallbackByText[mediaTurn.text, default: []].append(attachments)
            }
        }

        let mapped: [ConversationMessage] = rawMessages.map { raw in
            let isUser = raw.role == "user"
            let attachments: [ConversationImageAttachment]
            if isUser {
                let canonical = canonicalImageAttachments(from: raw.attachments)
                if !canonical.isEmpty {
                    attachments = canonical
                } else if let turnID = raw.turnId, let matched = attachmentsByTurnID[turnID] {
                    attachments = matched
                } else if var queue = fallbackByText[raw.text], !queue.isEmpty {
                    attachments = queue.removeFirst()
                    fallbackByText[raw.text] = queue
                } else {
                    attachments = []
                }
            } else {
                attachments = []
            }
            return ConversationMessage(
                isUser: isUser,
                text: raw.text,
                turnID: raw.turnId,
                timestamp: raw.timestampSecs.map { Date(timeIntervalSince1970: $0) },
                imageAttachments: attachments
            )
        }
        return ConversationMessage.withStableIDs(mapped)
    }

    private static func canonicalImageAttachments(
        from rawItems: [AdeckDaemonAgentClient.RawTranscriptAttachment]
    ) -> [ConversationImageAttachment] {
        guard !rawItems.isEmpty else { return [] }
        var attachments: [ConversationImageAttachment] = []
        var retainedBytes = 0
        for item in rawItems {
            guard attachments.count < CursorPromptAttachmentParser.maxAttachments else { break }
            let ordinal = max(1, item.ordinal)
            let mediaKind: ConversationAttachmentMediaKind =
                item.mediaKind.lowercased() == "video" ? .video : .image
            if item.kind == "embedded",
               let encoded = item.dataBase64,
               let mime = item.mimeType,
               let source = AgentPromptEmbeddedImageValidator.decodeSource(
                   encoded: encoded,
                   mediaType: mime
               ),
               case .embedded(let data, _, _) = source,
               retainedBytes + data.count <= AgentPromptEmbeddedImageValidator.maximumDecodedBytesPerMessage {
                retainedBytes += data.count
                attachments.append(ConversationImageAttachment(
                    ordinal: ordinal,
                    source: source,
                    mediaKind: mediaKind
                ))
            } else if item.kind == "file",
                      let rawPath = item.path?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawPath.isEmpty,
                      !rawPath.contains("\0") {
                let url = URL(fileURLWithPath: rawPath).standardizedFileURL
                attachments.append(ConversationImageAttachment(
                    ordinal: ordinal,
                    source: .file(url),
                    mediaKind: mediaKind
                ))
            }
        }
        return attachments
    }

    private static func agyImageAttachments(
        from items: [AdeckDaemonAgentClient.RawAgyTranscriptMediaItem]
    ) -> [ConversationImageAttachment] {
        var attachments: [ConversationImageAttachment] = []
        var seenPaths: Set<String> = []
        for item in items {
            guard attachments.count < CursorPromptAttachmentParser.maxAttachments else { break }
            let trimmed = item.path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains("\0") else { continue }
            let url: URL
            if trimmed.hasPrefix("file://") {
                guard let parsed = URL(string: trimmed), parsed.isFileURL else { continue }
                url = parsed.standardizedFileURL
            } else if trimmed.hasPrefix("/") {
                url = URL(fileURLWithPath: trimmed).standardizedFileURL
            } else {
                continue
            }
            let normalizedMime = item.mimeType?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let isVideo = (normalizedMime?.hasPrefix("video/") == true)
                || FilePreviewKind.isVideoURL(url)
            if let normalizedMime, !normalizedMime.isEmpty,
               !normalizedMime.hasPrefix("image/"),
               !normalizedMime.hasPrefix("video/") {
                continue
            }
            let key = url.path(percentEncoded: false)
            guard seenPaths.insert(key).inserted else { continue }
            attachments.append(ConversationImageAttachment(
                ordinal: attachments.count + 1,
                source: .file(url),
                mediaKind: isVideo ? .video : .image
            ))
        }
        return attachments
    }

    private static func loadLocalAsync(
        record: AgentSessionRecord,
        includeToolOutput: Bool,
        preloadedStream: PreloadedStreamState?,
        lazyLoadedOutputs: [String: String]
    ) async -> AgentSessionDetail {
        let hasPath = !record.transcriptPath.isEmpty
        let isAgy = record.source.id == "agy"
        var daemonConversation: AgentConversationData?
        var tools: [AgentToolUse]
        let transcriptDiffs: [AgentCodeDiff]
        let tokenUsage: AgentTokenUsage?
        let checklist: AgentSessionChecklist?
        let checklists: [AgentSessionChecklist]
        let pendingQuestions: [AgentParsedQuestionItem]

        if let stream = preloadedStream,
           hasPath,
           stream.transcriptPath == record.transcriptPath {
            tools = stream.tools
            transcriptDiffs = stream.diffs
            tokenUsage = stream.usage ?? AgentTokenUsageCache.shared.usage(for: record)
            checklist = stream.checklist
            checklists = !stream.checklists.isEmpty
                ? stream.checklists
                : (stream.checklist.map { [$0] } ?? [])
            pendingQuestions = stream.pendingQuestions
            var msgFields: [AdeckDaemonAgentClient.SessionField] = [.messages, .turnTimings]
            if isAgy { msgFields.append(.mediaTurns) }
            if let msgQuery = try? await AdeckDaemonAgentClient.shared.querySession(
                   agentID: record.source.id,
                   path: record.transcriptPath,
                   fields: msgFields
               ),
               let rawMessages = msgQuery.messages {
                daemonConversation = AgentConversationData(
                    messages: Self.conversationMessages(
                        from: rawMessages,
                        mediaTurns: msgQuery.mediaTurns ?? []
                    ),
                    turnTimings: msgQuery.turnTimings?.map { $0.toAgentTurnTiming() } ?? []
                )
            }
        } else if hasPath {
            var fields: [AdeckDaemonAgentClient.SessionField] = [
                .messages, .turnTimings, .tools, .diffs, .usage, .checklist, .pendingQuestion
            ]
            if isAgy {
                fields.append(.mediaTurns)
            }
            if let combined = try? await AdeckDaemonAgentClient.shared.querySession(
                agentID: record.source.id,
                path: record.transcriptPath,
                fields: fields,
                includeToolOutput: includeToolOutput
            ) {
                if let rawMessages = combined.messages {
                    daemonConversation = AgentConversationData(
                        messages: Self.conversationMessages(
                            from: rawMessages,
                            mediaTurns: combined.mediaTurns ?? []
                        ),
                        turnTimings: combined.turnTimings?.map { $0.toAgentTurnTiming() } ?? []
                    )
                }
                tools = combined.tools?.map { $0.toAgentToolUse() } ?? []
                transcriptDiffs = combined.diffs?.map { $0.toAgentCodeDiff() } ?? []
                if let rawUsage = combined.usage {
                    let parsed = rawUsage.toAgentTokenUsage()
                    tokenUsage = parsed.hasData ? parsed : nil
                } else {
                    tokenUsage = AgentTokenUsageCache.shared.usage(for: record)
                }
                let mappedAll = combined.checklists?.compactMap { $0.toChecklist() } ?? []
                let mappedSingle = combined.checklist?.toChecklist()
                checklists = !mappedAll.isEmpty ? mappedAll : (mappedSingle.map { [$0] } ?? [])
                checklist = mappedSingle ?? checklists.last
                pendingQuestions = combined.pendingQuestion?.items.map { $0.toParsedItem() } ?? []
            } else {
                tools = AgentToolUseParser.parse(record: record)
                transcriptDiffs = AgentTranscriptDiffParser.parse(record: record)
                tokenUsage = AgentTokenUsageCache.shared.usage(for: record)
                checklist = nil
                checklists = []
                pendingQuestions = []
            }
        } else {
            tools = AgentToolUseParser.parse(record: record)
            transcriptDiffs = AgentTranscriptDiffParser.parse(record: record)
            tokenUsage = AgentTokenUsageCache.shared.usage(for: record)
            checklist = nil
            checklists = []
            pendingQuestions = []
        }

        let conversation = daemonConversation ?? AgentSessionScanner.conversationData(for: record)
        hydrateIndexDatabase(for: record, messages: conversation.messages)
        let snapshotDiffs = AgentContributionDiffLoader.load(sessionId: record.id)

        if !lazyLoadedOutputs.isEmpty {
            for idx in tools.indices {
                if tools[idx].output == nil, let cachedOutput = lazyLoadedOutputs[tools[idx].id] {
                    tools[idx] = AgentToolUse(
                        id: tools[idx].id,
                        name: tools[idx].name,
                        input: tools[idx].input,
                        output: cachedOutput,
                        hasOutput: true,
                        status: tools[idx].status,
                        turnID: tools[idx].turnID,
                        timestamp: tools[idx].timestamp,
                        checklistMeta: tools[idx].checklistMeta
                    )
                }
            }
        }

        return AgentSessionDetail(
            messages: conversation.messages,
            tools: tools,
            diffs: mergeDiffs(snapshot: snapshotDiffs, transcript: transcriptDiffs),
            tokenUsage: tokenUsage,
            turnTimings: conversation.turnTimings,
            checklist: checklist,
            checklists: checklists,
            pendingQuestions: pendingQuestions
        )
    }

    static func load(
        record: AgentSessionRecord,
        liveSnapshot: SessionSnapshot? = nil
    ) -> AgentSessionDetail {
        if record.isRemote {
            if let endpoint = record.remoteEndpoint,
               !record.transcriptPath.isEmpty,
               let cachedPath = RemoteTranscriptCache.shared.materialize(
                   remotePath: record.transcriptPath,
                   endpoint: endpoint
               ) {
                let cachedRecord = AgentSessionRecord(
                    id: record.id,
                    source: record.source,
                    title: record.title,
                    transcriptPath: cachedPath,
                    lastModified: record.lastModified,
                    isRunning: record.isRunning,
                    titleIsSummary: record.titleIsSummary,
                    isRemote: false,
                    remoteEndpoint: nil
                )
                let loaded = loadLocal(record: cachedRecord)
                if !loaded.messages.isEmpty || !loaded.tools.isEmpty || !loaded.diffs.isEmpty {
                    return loaded
                }
            }
            return fallbackDetail(from: liveSnapshot)
        }
        return loadLocal(record: record)
    }

    private static func loadLocal(record: AgentSessionRecord) -> AgentSessionDetail {
        let isAgy = record.source.id == "agy"
        var daemonConversation: AgentConversationData?

        // Minimal-payload single round-trip: fetch canonical messages, turn timings,
        // tools, diffs, checklist, and pending question together from AdeckDaemon.
        let tools: [AgentToolUse]
        let transcriptDiffs: [AgentCodeDiff]
        let checklist: AgentSessionChecklist?
        let checklists: [AgentSessionChecklist]
        let pendingQuestions: [AgentParsedQuestionItem]
        var fields = ["messages", "turn_timings", "tools", "diffs", "checklist", "pending_question"]
        if isAgy {
            fields.append("media_turns")
        }
        if !record.transcriptPath.isEmpty,
           let combined = AdeckDaemonLoopbackTransport.decodeSync(
               AdeckDaemonAgentClient.SessionQueryResponse.self,
               path: "/v1/agent-core/session/query",
               bodyObject: [
                   "agent_id": record.source.id,
                   "path": record.transcriptPath,
                   "fields": fields,
               ]
           ) {
            if let rawMessages = combined.messages {
                daemonConversation = AgentConversationData(
                    messages: Self.conversationMessages(
                        from: rawMessages,
                        mediaTurns: combined.mediaTurns ?? []
                    ),
                    turnTimings: combined.turnTimings?.map { $0.toAgentTurnTiming() } ?? []
                )
            }
            tools = combined.tools?.map { $0.toAgentToolUse() } ?? []
            transcriptDiffs = combined.diffs?.map { $0.toAgentCodeDiff() } ?? []
            let mappedAll = combined.checklists?.compactMap { $0.toChecklist() } ?? []
            let mappedSingle = combined.checklist?.toChecklist()
            checklists = !mappedAll.isEmpty ? mappedAll : (mappedSingle.map { [$0] } ?? [])
            checklist = mappedSingle ?? checklists.last
            pendingQuestions = combined.pendingQuestion?.items.map { $0.toParsedItem() } ?? []
        } else {
            tools = AgentToolUseParser.parse(record: record)
            transcriptDiffs = AgentTranscriptDiffParser.parse(record: record)
            checklist = nil
            checklists = []
            pendingQuestions = []
        }

        let conversation = daemonConversation ?? AgentSessionScanner.conversationData(for: record)
        hydrateIndexDatabase(for: record, messages: conversation.messages)
        let snapshotDiffs = AgentContributionDiffLoader.load(sessionId: record.id)

        return AgentSessionDetail(
            messages: conversation.messages,
            tools: tools,
            diffs: mergeDiffs(snapshot: snapshotDiffs, transcript: transcriptDiffs),
            tokenUsage: AgentTokenUsageCache.shared.usage(for: record),
            turnTimings: conversation.turnTimings,
            checklist: checklist,
            checklists: checklists,
            pendingQuestions: pendingQuestions
        )
    }

    /// Opportunistically persists lightweight metadata and the full-text search
    /// document into Adeck's own `index.sqlite` after an on-demand detail load
    /// so subsequent sidebar renders and searches answer straight from DB.
    private static func hydrateIndexDatabase(
        for record: AgentSessionRecord,
        messages: [ConversationMessage]
    ) {
        guard !record.isRemote else { return }
        let hasConversation = AgentSessionContent.hasConversation(messages)
        AgentSessionContentCache.shared.record(hasConversation: hasConversation, for: record)

        let lastUser = messages.last(where: { $0.isUser && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.text
        let lastAssistant = messages.last(where: { !$0.isUser && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.text
        let preview = AgentSessionRowPreview(
            userPrompt: AgentSessionPreviewCache.normalizeSingleLine(lastUser),
            assistantPreview: AgentSessionPreviewCache.normalizeSingleLine(lastAssistant)
        )
        AgentSessionPreviewCache.shared.store(preview: preview, for: record)

        let turnCount = AgentConversationTurnBuilder.turnCount(messages: messages)
        if !record.transcriptPath.isEmpty {
            AdeckIndexDatabase.shared.setSessionTurnCount(
                turnCount,
                forPath: record.transcriptPath,
                modified: record.lastModified
            )
        }
        AdeckIndexDatabase.shared.updateCatalogMetadata(
            sourceID: record.source.id,
            sessionID: record.id,
            lastModified: record.lastModified.timeIntervalSince1970,
            turnCount: turnCount
        )

        let docKey = AgentHistorySearch.docKey(for: record)
        let mtime = record.lastModified.timeIntervalSince1970
        let body = AgentConversationSearch.document(for: messages)
        AdeckIndexDatabase.shared.upsertSearchDocs([
            AdeckIndexDatabase.SearchDocRow(
                docKey: docKey,
                mtime: mtime,
                bodyText: body
            )
        ])
    }

    /// Fallback conversation built from AdeckHUD's live hook snapshot when a
    /// remote transcript file cannot be fetched over SSH ControlMaster.
    static func fallbackDetail(from snapshot: SessionSnapshot?) -> AgentSessionDetail {
        guard let snapshot else {
            return AgentSessionDetail(messages: [], tools: [], diffs: [])
        }
        var messages: [ConversationMessage] = snapshot.recentMessages.compactMap { msg -> ConversationMessage? in
            let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return ConversationMessage(isUser: msg.isUser, text: trimmed)
        }
        if messages.isEmpty {
            if let prompt = snapshot.lastUserPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
               !prompt.isEmpty {
                messages.append(ConversationMessage(isUser: true, text: prompt, timestamp: snapshot.turnStartedAt))
            }
            if let reply = snapshot.lastAssistantMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
               !reply.isEmpty {
                messages.append(ConversationMessage(isUser: false, text: reply, timestamp: snapshot.turnEndedAt ?? snapshot.lastActivity))
            }
        }
        return AgentSessionDetail(messages: messages, tools: [], diffs: [])
    }

    static func mergeDiffs(
        snapshot: [AgentCodeDiff],
        transcript: [AgentCodeDiff]
    ) -> [AgentCodeDiff] {
        guard !snapshot.isEmpty else { return transcript }
        guard !transcript.isEmpty else { return snapshot }

        struct CoverageKey: Hashable {
            let turnID: String?
            let filePath: String
        }

        let covered = Set(snapshot.map {
            CoverageKey(turnID: $0.turnID, filePath: normalizedPath($0.filePath))
        })
        let unturnedCoveredPaths = Set(snapshot.compactMap {
            $0.turnID == nil ? normalizedPath($0.filePath) : nil
        })

        var merged = snapshot
        for diff in transcript {
            let normalized = normalizedPath(diff.filePath)
            if covered.contains(CoverageKey(turnID: diff.turnID, filePath: normalized)) {
                continue
            }
            if diff.turnID == nil, unturnedCoveredPaths.contains(normalized) {
                continue
            }
            merged.append(diff)
        }
        return merged.sorted {
            ($0.timestamp ?? .distantPast, $0.id) < ($1.timestamp ?? .distantPast, $1.id)
        }
    }

    private static func normalizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}

enum AgentToolUseParser {
    static func parse(record: AgentSessionRecord) -> [AgentToolUse] {
        guard !record.transcriptPath.isEmpty else { return [] }
        return AdeckDaemonAgentClient.parseToolUsesSync(
            agentID: record.source.id,
            path: record.transcriptPath
        )
    }

    static func parseCodex(path: String) -> [AgentToolUse] {
        AdeckDaemonAgentClient.parseToolUsesSync(agentID: "codex", path: path)
    }

    static func parseClaudeLike(path: String, isCursor: Bool = false) -> [AgentToolUse] {
        AdeckDaemonAgentClient.parseToolUsesSync(agentID: isCursor ? "cursor" : "claude", path: path)
    }

    static func parseCursor(path: String) -> [AgentToolUse] {
        AdeckDaemonAgentClient.parseToolUsesSync(agentID: "cursor", path: path)
    }

    static func parseGemini(path: String) -> [AgentToolUse] {
        AdeckDaemonAgentClient.parseToolUsesSync(agentID: "gemini", path: path)
    }

    static func parseAgy(path: String) -> [AgentToolUse] {
        AdeckDaemonAgentClient.parseToolUsesSync(agentID: "agy", path: path)
    }

    static func parseOpenCode(path: String) -> [AgentToolUse] {
        AdeckDaemonAgentClient.parseToolUsesSync(agentID: "opencode", path: path)
    }
}

enum AgentContributionDiffLoader {
    /// Delegates Trae AI contribution turn-snapshot diff loading and pure-Rust
    /// unified diff computation to `adeck-daemon` (`POST /v1/agent-core/diff/contribution`).
    static func load(sessionId: String, logDirectory: URL? = nil) -> [AgentCodeDiff] {
        AdeckDaemonAgentClient.loadContributionDiffsSync(
            sessionID: sessionId,
            logDirectory: logDirectory?.path
        )
    }
}

enum AgentTranscriptDiffParser {
    static func parse(record: AgentSessionRecord) -> [AgentCodeDiff] {
        guard !record.transcriptPath.isEmpty else { return [] }
        return AdeckDaemonAgentClient.parseCodeDiffsSync(
            agentID: record.source.id,
            path: record.transcriptPath
        )
    }

    static func parseCodex(path: String) -> [AgentCodeDiff] {
        AdeckDaemonAgentClient.parseCodeDiffsSync(agentID: "codex", path: path)
    }

    static func parseClaudeLike(path: String, isCursor: Bool = false) -> [AgentCodeDiff] {
        AdeckDaemonAgentClient.parseCodeDiffsSync(agentID: isCursor ? "cursor" : "claude", path: path)
    }

    static func parseCursor(path: String) -> [AgentCodeDiff] {
        AdeckDaemonAgentClient.parseCodeDiffsSync(agentID: "cursor", path: path)
    }

    static func parseGemini(path: String) -> [AgentCodeDiff] {
        AdeckDaemonAgentClient.parseCodeDiffsSync(agentID: "gemini", path: path)
    }

    static func parseAgy(path: String) -> [AgentCodeDiff] {
        AdeckDaemonAgentClient.parseCodeDiffsSync(agentID: "agy", path: path)
    }

    static func parseOpenCode(path: String) -> [AgentCodeDiff] {
        AdeckDaemonAgentClient.parseCodeDiffsSync(agentID: "opencode", path: path)
    }

    static func unifiedDiff(
        path: String,
        oldText: String,
        newText: String,
        contextLines: Int = 3
    ) -> String? {
        AdeckDaemonAgentClient.unifiedDiffSync(
            path: path,
            oldText: oldText,
            newText: newText,
            contextLines: contextLines
        )
    }
}

enum AgentSessionTurnCache {
    /// Lightweight DB-first lookup for a session's canonical conversation turn
    /// count so sidebar rows avoid reparsing transcripts on scroll.
    static func quickCount(
        for record: AgentSessionRecord,
        indexDatabase: AdeckIndexDatabase = .shared
    ) -> Int {
        guard !record.isRemote else { return 0 }
        if !record.transcriptPath.isEmpty,
           let cached = indexDatabase.sessionTurnCount(
               forPath: record.transcriptPath,
               modified: record.lastModified
           ) {
            return cached
        }
        if let catalog = indexDatabase.loadCatalogSession(
            sourceID: record.source.id,
            sessionID: record.id
        ),
           abs(catalog.lastModified - record.lastModified.timeIntervalSince1970) < 0.001,
           let cached = catalog.turnCount {
            return cached
        }
        if let cachedSpans = TokenUsageSessionTurnCache.shared.cachedSpans(for: record) {
            let count = cachedSpans.count
            persistTurnCount(count, for: record, indexDatabase: indexDatabase)
            return count
        }
        guard !record.transcriptPath.isEmpty else { return 0 }
        let messages = AgentSessionScanner.conversation(for: record)
        let count = AgentConversationTurnBuilder.turnCount(messages: messages)
        persistTurnCount(count, for: record, indexDatabase: indexDatabase)
        let preview = AgentSessionRowPreview(
            userPrompt: AgentSessionPreviewCache.normalizeSingleLine(
                messages.last(where: \.isUser)?.text
            ),
            assistantPreview: AgentSessionPreviewCache.normalizeSingleLine(
                messages.last(where: { !$0.isUser })?.text
            )
        )
        if !preview.isEmpty {
            let targetPath = AgentSessionPreviewCache.resolvedFilePath(for: record.transcriptPath)
            let size = ((try? FileManager.default.attributesOfItem(atPath: targetPath)[.size]) as? NSNumber)?.uint64Value ?? 0
            indexDatabase.setSessionPreview(
                preview,
                forPath: record.transcriptPath,
                mtime: record.lastModified.timeIntervalSince1970,
                size: size
            )
            indexDatabase.updateCatalogMetadata(
                sourceID: record.source.id,
                sessionID: record.id,
                lastModified: record.lastModified.timeIntervalSince1970,
                turnCount: count,
                previewUser: preview.userPrompt,
                previewAssistant: preview.assistantPreview
            )
        }
        return count
    }

    /// On-demand per-turn prompt list loaded only when the user expands a
    /// session row in the sidebar.
    static func turnPreviews(
        for record: AgentSessionRecord,
        indexDatabase: AdeckIndexDatabase = .shared
    ) -> [AgentSessionTurnPreview] {
        if record.isRemote {
            guard let endpoint = record.remoteEndpoint,
                  !record.transcriptPath.isEmpty,
                  let cachedPath = RemoteTranscriptCache.shared.materialize(
                      remotePath: record.transcriptPath,
                      endpoint: endpoint
                  ) else {
                return []
            }
            let localRecord = AgentSessionRecord(
                id: record.id,
                source: record.source,
                title: record.title,
                transcriptPath: cachedPath,
                lastModified: record.lastModified,
                isRunning: record.isRunning,
                titleIsSummary: record.titleIsSummary,
                isRemote: false,
                remoteEndpoint: nil
            )
            let messages = AgentSessionScanner.conversation(for: localRecord)
            return AgentConversationTurnBuilder.turnPreviews(messages: messages)
        }
        guard !record.transcriptPath.isEmpty else { return [] }
        let messages = AgentSessionScanner.conversation(for: record)
        let previews = AgentConversationTurnBuilder.turnPreviews(messages: messages)
        persistTurnCount(previews.count, for: record, indexDatabase: indexDatabase)
        return previews
    }

    private static func persistTurnCount(
        _ count: Int,
        for record: AgentSessionRecord,
        indexDatabase: AdeckIndexDatabase
    ) {
        if !record.transcriptPath.isEmpty {
            indexDatabase.setSessionTurnCount(
                count,
                forPath: record.transcriptPath,
                modified: record.lastModified
            )
        }
        indexDatabase.updateCatalogMetadata(
            sourceID: record.source.id,
            sessionID: record.id,
            lastModified: record.lastModified.timeIntervalSince1970,
            turnCount: count
        )
    }
}

struct AgentSessionDrawerPresentation: Equatable, Identifiable {
    var id: String { record.id }
    let record: AgentSessionRecord
    let workingDirectory: String?
    var initialSearchQuery: String
    var initialSearchOptions: AgentSessionSearchOptions
    var initialScrollToTurnID: String? = nil
    var initialScrollToTurnToken: Int = 0
}

@MainActor
final class AgentSessionDetailWindowController: NSWindowController, NSWindowDelegate {
    private static var activeWindows: [String: AgentSessionDetailWindowController] = [:]
    private let sessionID: String
    private let record: AgentSessionRecord
    private var customTitleObserver: NSObjectProtocol?

    static func present(
        record: AgentSessionRecord,
        workingDirectory: String? = nil,
        initialSearchQuery: String = "",
        initialSearchOptions: AgentSessionSearchOptions = AgentSessionSearchOptions(),
        initialScrollToTurnID: String? = nil,
        over anchor: NSWindow?
    ) {
        if EmbeddedToolTabManager.shared.openAgentSessionDetail(
            EmbeddedAgentSessionPayload(
                record: record,
                workingDirectory: workingDirectory,
                initialSearchQuery: initialSearchQuery,
                initialSearchOptions: initialSearchOptions,
                initialScrollToTurnID: initialScrollToTurnID
            ),
            over: anchor
        ) {
            return
        }
        presentInFloatingOrDrawer(
            record: record,
            workingDirectory: workingDirectory,
            initialSearchQuery: initialSearchQuery,
            initialSearchOptions: initialSearchOptions,
            initialScrollToTurnID: initialScrollToTurnID,
            over: anchor
        )
    }

    static func presentInFloatingOrDrawer(
        record: AgentSessionRecord,
        workingDirectory: String? = nil,
        initialSearchQuery: String = "",
        initialSearchOptions: AgentSessionSearchOptions = AgentSessionSearchOptions(),
        initialScrollToTurnID: String? = nil,
        over anchor: NSWindow?
    ) {
        // When triggered from a terminal window (e.g. the right sidebar), present as a
        // right-edge slide-in drawer inside that window instead of a zoomable standalone window.
        if !AgentSessionPreviewProcess.isPreviewInstance,
           !AgentSessionPreviewProcess.isIsolatedPreviewEnabled,
           let terminalController = (anchor?.windowController as? BaseTerminalController)
            ?? (anchor == nil ? (NSApp.keyWindow?.windowController as? BaseTerminalController) : nil) {
            terminalController.presentAgentSessionDrawer(
                AgentSessionDrawerPresentation(
                    record: record,
                    workingDirectory: workingDirectory,
                    initialSearchQuery: initialSearchQuery,
                    initialSearchOptions: initialSearchOptions,
                    initialScrollToTurnID: initialScrollToTurnID
                )
            )
            return
        }

        AgentSessionPreviewProcess.open(
            record: record,
            workingDirectory: workingDirectory,
            searchQuery: initialSearchQuery,
            searchOptions: initialSearchOptions,
            scrollToTurnID: initialScrollToTurnID
        )
    }

    @discardableResult
    static func activateIfPresented(
        sessionID: String,
        searchQuery: String,
        searchOptions: AgentSessionSearchOptions,
        scrollToTurnID: String? = nil
    ) -> Bool {
        if EmbeddedToolTabManager.shared.activateIfPresentedAgentSession(
            sessionID: sessionID,
            searchQuery: searchQuery,
            searchOptions: searchOptions,
            scrollToTurnID: scrollToTurnID
        ) {
            return true
        }
        guard let existing = activeWindows[sessionID], let window = existing.window else {
            return false
        }
        existing.updateSearch(query: searchQuery, options: searchOptions, scrollToTurnID: scrollToTurnID)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        return true
    }

    static func close(sessionID: String) {
        EmbeddedToolTabManager.shared.closeAgentSessionTab(sessionID: sessionID)
        activeWindows[sessionID]?.window?.close()
    }

    static func closeAll() {
        for (_, controller) in activeWindows {
            controller.window?.close()
        }
    }

    static func presentInProcess(
        record: AgentSessionRecord,
        workingDirectory: String? = nil,
        initialSearchQuery: String = "",
        initialSearchOptions: AgentSessionSearchOptions = AgentSessionSearchOptions(),
        initialScrollToTurnID: String? = nil,
        over anchor: NSWindow?
    ) {
        if activateIfPresented(
            sessionID: record.id,
            searchQuery: initialSearchQuery,
            searchOptions: initialSearchOptions,
            scrollToTurnID: initialScrollToTurnID
        ) {
            return
        }

        let controller = AgentSessionDetailWindowController(
            record: record,
            workingDirectory: workingDirectory,
            initialSearchQuery: initialSearchQuery,
            initialSearchOptions: initialSearchOptions,
            initialScrollToTurnID: initialScrollToTurnID
        )
        activeWindows[record.id] = controller
        controller.present(over: anchor)
    }

    private init(
        record: AgentSessionRecord,
        workingDirectory: String?,
        initialSearchQuery: String,
        initialSearchOptions: AgentSessionSearchOptions,
        initialScrollToTurnID: String? = nil
    ) {
        self.sessionID = record.id
        self.record = record
        let window = EscapeClosableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        updateWindowTitle()
        window.identifier = .init(rawValue: "dev.adeck.mac.session.\(record.id)")
        window.minSize = NSSize(width: 540, height: 480)
        window.maxSize = NSSize(width: 880, height: 1400)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace]
        if let zoomButton = window.standardWindowButton(.zoomButton) {
            zoomButton.isEnabled = false
            zoomButton.isHidden = true
        }
        IsolatedPreviewHost.applyChrome(to: window)
        window.contentView = NSHostingView(rootView: AgentSessionDetailView(
            record: record,
            workingDirectory: workingDirectory,
            initialSearchQuery: initialSearchQuery,
            initialSearchOptions: initialSearchOptions,
            initialScrollToTurnID: initialScrollToTurnID
        ))
        window.delegate = self
        customTitleObserver = NotificationCenter.default.addObserver(
            forName: AgentSessionCustomTitleStore.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateWindowTitle()
            }
        }
    }

    deinit {
        if let customTitleObserver {
            NotificationCenter.default.removeObserver(customTitleObserver)
        }
    }

    private func updateWindowTitle() {
        let resolved = AgentSessionCustomTitleStore.shared.applyingCustomTitle(to: record)
        window?.title = resolved.title.isEmpty ? resolved.shortID : resolved.title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func present(over anchor: NSWindow?) {
        guard let window else { return }
        IsolatedPreviewHost.applyChrome(to: window)
        if let zoomButton = window.standardWindowButton(.zoomButton) {
            zoomButton.isEnabled = false
            zoomButton.isHidden = true
        }
        let targetFrame = rightEdgeDrawerFrame(for: window, over: anchor)
        let startFrame = NSRect(
            x: targetFrame.origin.x + 80,
            y: targetFrame.origin.y,
            width: targetFrame.width,
            height: targetFrame.height
        )
        window.setFrame(startFrame, display: false)
        window.alphaValue = 0
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().setFrame(targetFrame, display: true)
            window.animator().alphaValue = 1
        }
    }

    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
        false
    }

    private func updateSearch(
        query: String,
        options: AgentSessionSearchOptions,
        scrollToTurnID: String? = nil
    ) {
        var userInfo: [AnyHashable: Any] = [
            AgentSessionDetailSearchUpdate.sessionIDKey: sessionID,
            AgentSessionDetailSearchUpdate.queryKey: query,
            AgentSessionDetailSearchUpdate.optionsKey: options,
        ]
        if let scrollToTurnID {
            userInfo[AgentSessionDetailSearchUpdate.turnIDKey] = scrollToTurnID
        }
        NotificationCenter.default.post(
            name: AgentSessionDetailSearchUpdate.notificationName,
            object: nil,
            userInfo: userInfo
        )
    }

    func windowWillClose(_ notification: Notification) {
        Self.activeWindows[sessionID] = nil
        AgentSessionPreviewProcess.quitIfPreviewWindowClosed(sessionID)
    }
}

@MainActor
private func rightEdgeDrawerFrame(for window: NSWindow, over anchor: NSWindow?) -> NSRect {
    let visibleFrame = (anchor?.screen ?? NSScreen.main)?.visibleFrame
        ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let reference = (anchor != nil && anchor !== window) ? anchor!.frame : visibleFrame
    let width = min(max(window.frame.width, 640), min(860, visibleFrame.width - 32))
    let height = min(max(reference.height, 560), visibleFrame.height - 24)
    let x = min(max(reference.maxX - width, visibleFrame.minX + 16), visibleFrame.maxX - width)
    let y = min(max(reference.minY, visibleFrame.minY + 12), visibleFrame.maxY - height)
    return NSRect(x: x, y: y, width: width, height: height)
}

@MainActor
final class AgentSessionTranscriptWatcher {
    private static let unconditionalReloadFlags = UInt32(
        kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagRootChanged
            | kFSEventStreamEventFlagEventIdsWrapped
    )

    private var stream: FSEventStreamRef?
    private let targetPath: String
    private let extraWatchedDirectories: [String]
    private let onChange: () -> Void

    init?(
        transcriptPath: String,
        extraWatchedDirectories: [String] = [],
        onChange: @escaping () -> Void
    ) {
        guard !transcriptPath.isEmpty else { return nil }
        let targetURL = URL(fileURLWithPath: transcriptPath).standardizedFileURL
        targetPath = targetURL.path
        let normalizedExtra = extraWatchedDirectories
            .filter { !$0.isEmpty }
            .map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        self.extraWatchedDirectories = normalizedExtra
        self.onChange = onChange

        var watchedRoots: [String] = [targetURL.deletingLastPathComponent().path]
        for dir in normalizedExtra where !watchedRoots.contains(dir) {
            watchedRoots.append(dir)
        }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let createFlags = kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagWatchRoot
            | kFSEventStreamCreateFlagNoDefer
        stream = FSEventStreamCreate(
            nil,
            { _, info, count, rawPaths, eventFlags, _ in
                guard let info,
                      let paths = unsafeBitCast(rawPaths, to: NSArray.self) as? [String] else { return }
                let watcher = Unmanaged<AgentSessionTranscriptWatcher>
                    .fromOpaque(info).takeUnretainedValue()
                for index in 0..<count where AgentSessionTranscriptWatcher.shouldReload(
                    targetPath: watcher.targetPath,
                    extraWatchedDirectories: watcher.extraWatchedDirectories,
                    eventPath: paths[index],
                    flags: eventFlags[index]
                ) {
                    MainActor.assumeIsolated { watcher.onChange() }
                    break
                }
            },
            &context,
            watchedRoots as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.05,
            FSEventStreamCreateFlags(createFlags)
        )
        guard let stream else { return nil }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            stop()
            return nil
        }
    }

    static func shouldReload(targetPath: String, eventPath: String, flags: UInt32) -> Bool {
        if flags & unconditionalReloadFlags != 0 { return true }
        return URL(fileURLWithPath: eventPath).standardizedFileURL.path
            == URL(fileURLWithPath: targetPath).standardizedFileURL.path
    }

    static func shouldReload(
        targetPath: String,
        extraWatchedDirectories: [String],
        eventPath: String,
        flags: UInt32
    ) -> Bool {
        if shouldReload(targetPath: targetPath, eventPath: eventPath, flags: flags) {
            return true
        }
        guard !extraWatchedDirectories.isEmpty else { return false }
        let standardized = URL(fileURLWithPath: eventPath).standardizedFileURL.path
        for dir in extraWatchedDirectories {
            if standardized == dir || standardized.hasPrefix(dir + "/") {
                return true
            }
        }
        return false
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}

private struct AgentSessionDetailSchemeModifier: ViewModifier {
    let useIsolatedScheme: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if useIsolatedScheme {
            content.preferredColorScheme(IsolatedPreviewHost.preferredColorScheme)
        } else {
            content
        }
    }
}

/// Scopes focus and keyboard shortcuts (`Esc`, `Cmd+F`, `Cmd+G`, `Shift+Cmd+G`)
/// strictly to the non-modal Agent session drawer so the terminal on the left
/// keeps its own `Esc` and `Cmd+F` whenever focus is outside the drawer.
private struct AgentSessionDrawerFocusBridge: NSViewRepresentable {
    let isActive: Bool
    let isFocusedContainer: Bool
    let isFullTabCanvas: Bool
    let shouldClaimInitialFocus: Bool
    let allowsEscapeToClose: Bool
    let isLightboxPresented: Bool
    let isSearchVisible: Bool
    let hasSearchMatches: Bool
    let hasComposerDraft: Bool
    let isSideChatEnabled: Bool
    let isSideChatOpen: Bool
    let composerEscapeCoordinator: AgentComposerEscapeCoordinator?
    let onOpenSearch: () -> Void
    let onDismissSearch: () -> Void
    let onNextMatch: () -> Void
    let onPreviousMatch: () -> Void
    let onToggleSideChat: () -> Void
    let onEscapeSideChat: () -> Bool
    let onCloseDrawer: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> DrawerFocusAnchorNSView {
        let view = DrawerFocusAnchorNSView()
        updateCoordinator(context.coordinator)
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: DrawerFocusAnchorNSView, context: Context) {
        updateCoordinator(context.coordinator)
    }

    static func dismantleNSView(_ nsView: DrawerFocusAnchorNSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    private func updateCoordinator(_ coordinator: Coordinator) {
        let wasActive = coordinator.isActive
        let wasFocused = coordinator.isFocusedContainer
        coordinator.isActive = isActive
        coordinator.isFocusedContainer = isFocusedContainer
        coordinator.isFullTabCanvas = isFullTabCanvas
        coordinator.shouldClaimInitialFocus = shouldClaimInitialFocus
        coordinator.allowsEscapeToClose = allowsEscapeToClose
        coordinator.isLightboxPresented = isLightboxPresented
        coordinator.isSearchVisible = isSearchVisible
        coordinator.hasSearchMatches = hasSearchMatches
        coordinator.hasComposerDraft = hasComposerDraft
        coordinator.isSideChatEnabled = isSideChatEnabled
        coordinator.isSideChatOpen = isSideChatOpen
        coordinator.composerEscapeCoordinator = composerEscapeCoordinator
        coordinator.onOpenSearch = onOpenSearch
        coordinator.onDismissSearch = onDismissSearch
        coordinator.onNextMatch = onNextMatch
        coordinator.onPreviousMatch = onPreviousMatch
        coordinator.onToggleSideChat = onToggleSideChat
        coordinator.onEscapeSideChat = onEscapeSideChat
        coordinator.onCloseDrawer = onCloseDrawer
        if wasActive != isActive || wasFocused != isFocusedContainer {
            coordinator.syncActivationState(
                becameActive: !wasActive && isActive,
                becameFocused: !wasFocused && isFocusedContainer
            )
        }
    }

    final class DrawerFocusAnchorNSView: NSView {
        var onWindowChanged: ((NSWindow?) -> Void)?

        override var acceptsFirstResponder: Bool { true }

        // Never block hit-testing of SwiftUI controls layered above this background anchor.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChanged?(window)
        }
    }

    @MainActor
    final class Coordinator {
        weak var anchorView: DrawerFocusAnchorNSView?
        private nonisolated(unsafe) var mouseMonitor: Any?
        private nonisolated(unsafe) var keyMonitor: Any?
        private var claimedInitialFocus = false

        var isActive = true
        var isFocusedContainer = true
        var isFullTabCanvas = false
        var shouldClaimInitialFocus = true
        var allowsEscapeToClose = true
        var isLightboxPresented = false
        var isSearchVisible = false
        var hasSearchMatches = false
        var hasComposerDraft = false
        var isSideChatEnabled = false
        var isSideChatOpen = false
        var composerEscapeCoordinator: AgentComposerEscapeCoordinator?
        var onOpenSearch: () -> Void = {}
        var onDismissSearch: () -> Void = {}
        var onNextMatch: () -> Void = {}
        var onPreviousMatch: () -> Void = {}
        var onToggleSideChat: () -> Void = {}
        var onEscapeSideChat: () -> Bool = { false }
        var onCloseDrawer: () -> Void = {}

        func attach(to view: DrawerFocusAnchorNSView) {
            anchorView = view
            view.onWindowChanged = { [weak self] window in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let window, self.isActive {
                        self.installMonitorsIfNeeded()
                        if self.isFocusedContainer {
                            self.claimInitialFocusIfNeeded(in: window)
                        }
                    } else {
                        self.removeMonitors()
                    }
                }
            }
            if let window = view.window, isActive {
                installMonitorsIfNeeded()
                if isFocusedContainer {
                    claimInitialFocusIfNeeded(in: window)
                }
            }
        }

        func syncActivationState(becameActive: Bool, becameFocused: Bool) {
            guard let anchor = anchorView, let window = anchor.window else {
                if !isActive {
                    removeMonitors()
                }
                return
            }
            if !isActive {
                removeMonitors()
                return
            }
            installMonitorsIfNeeded()
            guard isFocusedContainer else { return }
            if !claimedInitialFocus {
                claimInitialFocusIfNeeded(in: window)
            } else if (becameActive || becameFocused), shouldClaimInitialFocus {
                DispatchQueue.main.async { [weak self, weak window] in
                    guard let self, self.isActive, self.isFocusedContainer,
                          let window, let anchor = self.anchorView,
                          anchor.window === window,
                          !anchor.isHiddenOrHasHiddenAncestor,
                          !self.hasExplicitFocusInsideDrawer(in: window, anchorView: anchor) else { return }
                    if window.firstResponder == nil
                        || window.firstResponder === window
                        || window.firstResponder === window.contentView
                        || (window.firstResponder as? Ghostty.SurfaceView)?.isHiddenOrHasHiddenAncestor == true {
                        window.makeFirstResponder(anchor)
                    }
                }
            }
        }

        func detach() {
            anchorView?.onWindowChanged = nil
            removeMonitors()
            anchorView = nil
        }

        deinit {
            if let mouseMonitor {
                NSEvent.removeMonitor(mouseMonitor)
            }
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
            }
        }

        private func claimInitialFocusIfNeeded(in window: NSWindow) {
            guard !claimedInitialFocus else { return }
            claimedInitialFocus = true
            guard isActive, isFocusedContainer, shouldClaimInitialFocus else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, self.isActive, self.isFocusedContainer,
                      let window, let anchor = self.anchorView,
                      anchor.window === window,
                      !anchor.isHiddenOrHasHiddenAncestor,
                      !self.hasExplicitFocusInsideDrawer(in: window, anchorView: anchor) else { return }
                window.makeFirstResponder(anchor)
            }
        }

        private func installMonitorsIfNeeded() {
            if mouseMonitor == nil {
                mouseMonitor = NSEvent.addLocalMonitorForEvents(
                    matching: [.leftMouseDown, .rightMouseDown]
                ) { [weak self] event in
                    self?.handleMouseDown(event)
                    return event
                }
            }
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self else { return event }
                    return self.handleKeyDown(event)
                }
            }
        }

        private func removeMonitors() {
            if let mouseMonitor {
                NSEvent.removeMonitor(mouseMonitor)
                self.mouseMonitor = nil
            }
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
                self.keyMonitor = nil
            }
        }

        private func handleMouseDown(_ event: NSEvent) {
            guard isActive,
                  !isLightboxPresented,
                  let anchor = anchorView,
                  !anchor.isHiddenOrHasHiddenAncestor,
                  let window = anchor.window,
                  event.window === window else { return }

            let drawerRect = anchor.convert(anchor.bounds, to: nil)
            guard drawerRect.width > 0, drawerRect.height > 0,
                  drawerRect.contains(event.locationInWindow) else { return }

            if let hit = window.contentView?.hitTest(event.locationInWindow),
               Self.isSelfFocusingView(hit) {
                return
            }

            if window.firstResponder !== anchor {
                window.makeFirstResponder(anchor)
            }
        }

        private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
            guard isActive,
                  !isLightboxPresented,
                  let anchor = anchorView,
                  !anchor.isHiddenOrHasHiddenAncestor,
                  let window = anchor.window,
                  window.isKeyWindow,
                  event.window === window,
                  isFocusInsideDrawer(in: window, anchorView: anchor) else {
                return event
            }

            // Never interrupt active IME composition (e.g. Chinese pinyin Esc).
            if let textView = window.firstResponder as? NSTextView, textView.hasMarkedText() {
                return event
            }

            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

            // Esc clears an active markdown selection first, then dismisses active
            // interactive prompt layers (interrupt confirmation, inline Write-in,
            // Review view) before closing the search bar, blurring a non-empty
            // composer draft, or closing the drawer.
            if event.keyCode == 53, mods.isEmpty {
                if let markdownView = window.firstResponder as? WincInlineMarkdownNSView,
                   markdownView.hasActiveSelection {
                    markdownView.clearActiveSelection()
                    return nil
                }
                if composerEscapeCoordinator?.handleEscape?() == true {
                    return nil
                }
                if isSideChatEnabled, isSideChatOpen, onEscapeSideChat() {
                    return nil
                }
                if isSearchVisible {
                    onDismissSearch()
                    DispatchQueue.main.async { [weak window, weak anchor] in
                        guard let window, let anchor, anchor.window === window else { return }
                        window.makeFirstResponder(anchor)
                    }
                } else if hasComposerDraft, window.firstResponder is NSTextView {
                    window.makeFirstResponder(anchor)
                } else if allowsEscapeToClose {
                    onCloseDrawer()
                }
                return nil
            }

            // Cmd+Option+S toggles the experimental Side Chat companion panel.
            if isSideChatEnabled, mods == [.command, .option], key == "s" {
                onToggleSideChat()
                return nil
            }

            // Cmd+F opens and focuses the drawer's search bar.
            if mods == [.command], key == "f" {
                onOpenSearch()
                return nil
            }

            // Cmd+G / Shift+Cmd+G navigate search matches inside the drawer.
            if mods == [.command], key == "g", hasSearchMatches {
                onNextMatch()
                return nil
            }
            if mods == [.command, .shift], key == "g", hasSearchMatches {
                onPreviousMatch()
                return nil
            }

            return event
        }

        /// True only when an actual interactive view inside the drawer/canvas
        /// (such as the composer, search field, markdown view, or `anchorView`)
        /// currently owns first responder. Excludes fallback responders (`nil`,
        /// `window`, `window.contentView`, or a hidden backing `Ghostty.SurfaceView`)
        /// so initial focus claiming still moves focus onto `anchorView`.
        private func hasExplicitFocusInsideDrawer(in window: NSWindow, anchorView: NSView) -> Bool {
            guard let firstResponder = window.firstResponder else { return false }
            if firstResponder === anchorView { return true }
            if firstResponder === window || firstResponder === window.contentView { return false }
            guard let responderView = firstResponder as? NSView else { return false }
            if responderView is Ghostty.SurfaceView { return false }
            guard responderView.window === window,
                  !responderView.isHiddenOrHasHiddenAncestor else { return false }

            let drawerRect = anchorView.convert(anchorView.bounds, to: nil)
            let responderRect = responderView.convert(responderView.bounds, to: nil)
            guard drawerRect.width > 0, drawerRect.height > 0,
                  responderRect.width > 0, responderRect.height > 0 else {
                return false
            }
            return drawerRect.intersects(responderRect)
        }

        private func isFocusInsideDrawer(in window: NSWindow, anchorView: NSView) -> Bool {
            guard let firstResponder = window.firstResponder else { return isFullTabCanvas }
            if firstResponder === anchorView { return true }
            if firstResponder === window { return isFullTabCanvas }
            guard let responderView = firstResponder as? NSView else { return isFullTabCanvas }
            if responderView is Ghostty.SurfaceView {
                // In full-tab Visual Agent mode, the backing terminal surface is
                // hidden behind the visual canvas, so stray Esc presses must be
                // handled by the visual canvas rather than leaking to the hidden PTY.
                return isFullTabCanvas && responderView.isHiddenOrHasHiddenAncestor
            }
            guard responderView.window === window else { return false }

            let drawerRect = anchorView.convert(anchorView.bounds, to: nil)
            let responderRect = responderView.convert(responderView.bounds, to: nil)
            guard drawerRect.width > 0, drawerRect.height > 0,
                  responderRect.width > 0, responderRect.height > 0 else {
                return false
            }
            return drawerRect.intersects(responderRect)
        }

        private static func isSelfFocusingView(_ view: NSView) -> Bool {
            var cursor: NSView? = view
            while let current = cursor {
                if current is NSTextView
                    || current is NSTextField
                    || current is WincInlineMarkdownNSView {
                    return true
                }
                cursor = current.superview
            }
            return false
        }
    }
}

struct AgentTranscriptScrollMetrics: Equatable, Sendable {
    let contentHeight: CGFloat
    let visibleMaxY: CGFloat
    let visibleHeight: CGFloat
    let bottomInset: CGFloat

    var bottomEdge: CGFloat {
        contentHeight + bottomInset
    }

    var distanceFromBottom: CGFloat {
        max(0, bottomEdge - visibleMaxY)
    }
}

struct AgentTranscriptUpdateDelta: Equatable, Sendable {
    let newUserMessageCount: Int
    let newAssistantMessageCount: Int
    let hasLatestTurnActivity: Bool

    var newMessageCount: Int {
        newUserMessageCount + newAssistantMessageCount
    }

    var hasAnyUpdate: Bool {
        newMessageCount > 0 || hasLatestTurnActivity
    }

    static let none = Self(
        newUserMessageCount: 0,
        newAssistantMessageCount: 0,
        hasLatestTurnActivity: false
    )

    /// Computes newly arrived tail updates between two snapshots of a session.
    /// Counts distinct new user prompts and distinct new assistant replies per turn
    /// rather than every intermediate chunk, while still flagging streaming text,
    /// tool calls, and diffs on the latest turn.
    static func compute(
        previousTurns: [AgentConversationTurn],
        previousDetail: AgentSessionDetail,
        nextTurns: [AgentConversationTurn],
        nextDetail: AgentSessionDetail
    ) -> Self {
        guard !nextTurns.isEmpty else { return .none }

        let previousCount = previousTurns.count
        let nextCount = nextTurns.count

        var newUserMessages = 0
        var newAssistantMessages = 0
        var hasActivity = false

        if nextCount > previousCount {
            for turn in nextTurns[previousCount...] {
                if turn.prompt != nil {
                    newUserMessages += 1
                }
                if !turn.responses.isEmpty {
                    newAssistantMessages += 1
                }
                if !turn.tools.isEmpty || !turn.diffs.isEmpty {
                    hasActivity = true
                }
            }
        }

        if previousCount > 0, nextCount >= previousCount {
            let oldTail = previousTurns[previousCount - 1]
            let updatedTail = nextTurns[previousCount - 1]
            if oldTail.id == updatedTail.id {
                if oldTail.responses.isEmpty && !updatedTail.responses.isEmpty {
                    newAssistantMessages += 1
                } else if updatedTail.responses.count > oldTail.responses.count {
                    hasActivity = true
                } else if let oldLast = oldTail.responses.last,
                          let newLast = updatedTail.responses.last,
                          newLast.characterCount > oldLast.characterCount {
                    hasActivity = true
                }
                if updatedTail.tools.count > oldTail.tools.count
                    || updatedTail.diffs.count > oldTail.diffs.count {
                    hasActivity = true
                }
            } else if nextCount == previousCount {
                hasActivity = true
            }
        }

        if !hasActivity,
           nextDetail.messages.count > previousDetail.messages.count
            || nextDetail.tools.count > previousDetail.tools.count
            || nextDetail.diffs.count > previousDetail.diffs.count {
            hasActivity = true
        }

        return Self(
            newUserMessageCount: newUserMessages,
            newAssistantMessageCount: newAssistantMessages,
            hasLatestTurnActivity: hasActivity
        )
    }
}

enum AgentTranscriptFloatingIndicator: Equatable, Sendable {
    case hidden
    case jumpToBottom
    case working
    case newActivity
    case newMessages(Int)
}

struct AgentTranscriptFollowState: Equatable, Sendable {
    static let nearBottomThreshold: CGFloat = 72
    static let jumpToBottomThreshold: CGFloat = 180

    private(set) var isPinnedToBottom = true
    private(set) var distanceFromBottom: CGFloat = 0
    private(set) var unseenMessageCount = 0
    private(set) var hasUnseenActivity = false
    private(set) var isProgrammaticScrollInFlight = false
    private var lastMetrics: AgentTranscriptScrollMetrics?

    var lastContentHeight: CGFloat? {
        lastMetrics?.contentHeight
    }

    var hasUnseenUpdates: Bool {
        unseenMessageCount > 0 || hasUnseenActivity
    }

    mutating func resetForNewTranscript() {
        isPinnedToBottom = true
        distanceFromBottom = 0
        unseenMessageCount = 0
        hasUnseenActivity = false
        isProgrammaticScrollInFlight = false
        lastMetrics = nil
    }

    mutating func beginProgrammaticScrollToBottom() {
        isPinnedToBottom = true
        unseenMessageCount = 0
        hasUnseenActivity = false
        isProgrammaticScrollInFlight = true
    }

    mutating func finishProgrammaticScrollGrace() {
        isProgrammaticScrollInFlight = false
        if let lastMetrics, lastMetrics.distanceFromBottom > Self.nearBottomThreshold {
            isPinnedToBottom = false
        }
    }

    mutating func unpinForEarlierTurns() {
        isPinnedToBottom = false
        isProgrammaticScrollInFlight = false
    }

    @discardableResult
    mutating func updateScrollGeometry(
        _ metrics: AgentTranscriptScrollMetrics,
        hasCompletedInitialScroll: Bool
    ) -> Bool {
        let previous = lastMetrics
        lastMetrics = metrics
        distanceFromBottom = metrics.distanceFromBottom

        guard hasCompletedInitialScroll else {
            return false
        }

        if metrics.distanceFromBottom <= Self.nearBottomThreshold {
            let cleared = hasUnseenUpdates
            isPinnedToBottom = true
            unseenMessageCount = 0
            hasUnseenActivity = false
            return cleared
        }

        if isProgrammaticScrollInFlight {
            // Yield immediately if the user actively scrolls upward during a
            // programmatic follow animation.
            if let previous, metrics.visibleMaxY < previous.visibleMaxY - 4 {
                isProgrammaticScrollInFlight = false
                isPinnedToBottom = false
            }
            return false
        }

        isPinnedToBottom = false
        return false
    }

    /// Processes a new transcript delta after initial load.
    /// Returns `true` when the scroll view should smoothly follow the bottom.
    mutating func handleIncomingUpdate(
        _ delta: AgentTranscriptUpdateDelta,
        isSearchActive: Bool
    ) -> Bool {
        guard delta.hasAnyUpdate else { return false }

        if isPinnedToBottom && !isSearchActive {
            unseenMessageCount = 0
            hasUnseenActivity = false
            isProgrammaticScrollInFlight = true
            return true
        }

        unseenMessageCount += delta.newMessageCount
        if delta.hasLatestTurnActivity {
            hasUnseenActivity = true
        }
        return false
    }

    func floatingIndicator(
        isSessionRunning: Bool,
        isSearchActive: Bool
    ) -> AgentTranscriptFloatingIndicator {
        guard !isSearchActive, !isPinnedToBottom else { return .hidden }
        if unseenMessageCount > 0 {
            return .newMessages(unseenMessageCount)
        }
        if hasUnseenActivity {
            return .newActivity
        }
        if isSessionRunning {
            return .working
        }
        if distanceFromBottom > Self.jumpToBottomThreshold {
            return .jumpToBottom
        }
        return .hidden
    }
}

private struct AgentLiveActivityStamp: Equatable {
    let status: AgentStatus
    let lastActivity: Date
    let lastUserPrompt: String?
    let totalToolCallCount: Int
}

/// Non-Observable reference container so per-pixel scroll geometry updates never
/// invalidate `AgentSessionDetailView.body`. Only discrete changes to the derived
/// `AgentTranscriptFloatingIndicator` trigger a SwiftUI view update.
@MainActor
private final class AgentTranscriptFollowBox {
    var state = AgentTranscriptFollowState()
}

private struct AgentTranscriptScrollObserverModifier: ViewModifier {
    let onMetricsChange: (AgentTranscriptScrollMetrics) -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onScrollGeometryChange(for: AgentTranscriptScrollMetrics.self) { geometry in
                let maxY = geometry.visibleRect.maxY
                let contentH = geometry.contentSize.height
                let bottomInset = geometry.contentInsets.bottom
                let distFromBottom = max(0, (contentH + bottomInset) - maxY)
                // Preserve exact resolution near the bottom snap threshold while
                // coarsening mid-transcript scrolling to 12pt buckets so trackpad
                // momentum does not fire geometry actions on every pixel.
                let quantizedMaxY = distFromBottom <= AgentTranscriptFollowState.jumpToBottomThreshold + 24
                    ? maxY.rounded()
                    : (maxY / 12).rounded() * 12
                return AgentTranscriptScrollMetrics(
                    contentHeight: contentH.rounded(),
                    visibleMaxY: quantizedMaxY,
                    visibleHeight: geometry.visibleRect.height.rounded(),
                    bottomInset: bottomInset.rounded()
                )
            } action: { _, newMetrics in
                onMetricsChange(newMetrics)
            }
        } else {
            content
        }
    }
}

private struct LegacyTranscriptScrollObserver: NSViewRepresentable {
    let onMetricsChange: (AgentTranscriptScrollMetrics) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onMetricsChange: onMetricsChange)
    }

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onAttach = { [weak coordinator = context.coordinator] scrollView in
            coordinator?.attach(to: scrollView)
        }
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        context.coordinator.onMetricsChange = onMetricsChange
        if let scrollView = nsView.enclosingScrollView {
            context.coordinator.attach(to: scrollView)
        }
    }

    static func dismantleNSView(_ nsView: ObserverView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class ObserverView: NSView {
        var onAttach: ((NSScrollView?) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            onAttach?(enclosingScrollView)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onAttach?(enclosingScrollView)
        }
    }

    @MainActor
    final class Coordinator {
        var onMetricsChange: (AgentTranscriptScrollMetrics) -> Void
        private weak var scrollView: NSScrollView?
        private var observers: [NSObjectProtocol] = []
        private var lastEmitted: AgentTranscriptScrollMetrics?

        init(onMetricsChange: @escaping (AgentTranscriptScrollMetrics) -> Void) {
            self.onMetricsChange = onMetricsChange
        }

        func attach(to scrollView: NSScrollView?) {
            guard self.scrollView !== scrollView else { return }
            detach()
            self.scrollView = scrollView
            guard let scrollView else { return }

            let clipView = scrollView.contentView
            clipView.postsBoundsChangedNotifications = true
            let center = NotificationCenter.default
            observers.append(
                center.addObserver(
                    forName: NSView.boundsDidChangeNotification,
                    object: clipView,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.emitMetrics()
                    }
                }
            )
            if let documentView = scrollView.documentView {
                documentView.postsFrameChangedNotifications = true
                observers.append(
                    center.addObserver(
                        forName: NSView.frameDidChangeNotification,
                        object: documentView,
                        queue: .main
                    ) { [weak self] _ in
                        Task { @MainActor [weak self] in
                            self?.emitMetrics()
                        }
                    }
                )
            }
            emitMetrics()
        }

        func detach() {
            let center = NotificationCenter.default
            for observer in observers {
                center.removeObserver(observer)
            }
            observers.removeAll()
            scrollView = nil
            lastEmitted = nil
        }

        private func emitMetrics() {
            guard let scrollView, let documentView = scrollView.documentView else { return }
            let visibleRect = scrollView.contentView.documentVisibleRect
            let contentHeight = documentView.bounds.height
            let visibleMaxY: CGFloat
            if documentView.isFlipped {
                visibleMaxY = visibleRect.maxY
            } else {
                visibleMaxY = max(0, contentHeight - visibleRect.minY)
            }
            let metrics = AgentTranscriptScrollMetrics(
                contentHeight: contentHeight.rounded(),
                visibleMaxY: visibleMaxY.rounded(),
                visibleHeight: visibleRect.height.rounded(),
                bottomInset: scrollView.contentInsets.bottom.rounded()
            )
            guard metrics != lastEmitted else { return }
            lastEmitted = metrics
            onMetricsChange(metrics)
        }
    }
}

struct AgentTranscriptFloatingPill: View {
    let indicator: AgentTranscriptFloatingIndicator
    let isSessionRunning: Bool
    let palette: CodexThreadPalette
    let onTap: () -> Void

    @State private var isHovered = false
    @State private var pulseExpanded = false

    private var showsAccentPill: Bool {
        switch indicator {
        case .newMessages, .newActivity, .working:
            return true
        case .jumpToBottom, .hidden:
            return false
        }
    }

    private var labelText: String {
        switch indicator {
        case .newMessages(1):
            return String(localized: "1 new message")
        case .newMessages(let count):
            return String(format: String(localized: "%lld new messages"), Int64(count))
        case .newActivity:
            return String(localized: "New activity")
        case .working:
            return String(localized: "Agent is replying...")
        case .jumpToBottom:
            return String(localized: "Scroll to bottom")
        case .hidden:
            return ""
        }
    }

    var body: some View {
        Button(action: onTap) {
            if showsAccentPill {
                HStack(spacing: 7) {
                    ZStack {
                        if isSessionRunning {
                            Circle()
                                .fill(AdeckHighlight.accent.opacity(pulseExpanded ? 0 : 0.36))
                                .frame(
                                    width: pulseExpanded ? 15 : 7,
                                    height: pulseExpanded ? 15 : 7
                                )
                        }
                        Circle()
                            .fill(AdeckHighlight.accent)
                            .frame(width: 6.5, height: 6.5)
                    }
                    .frame(width: 12, height: 12)

                    Text(labelText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)

                    Image(systemName: "arrow.down")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(AdeckHighlight.foreground)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    Capsule(style: .continuous)
                        .fill(isHovered ? palette.cardHeaderBg : palette.cardBg)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(
                            AdeckHighlight.accent.opacity(isHovered ? 0.65 : 0.42),
                            lineWidth: 1
                        )
                )
                .shadow(
                    color: Color.black.opacity(palette.isDark ? 0.50 : 0.16),
                    radius: 12,
                    y: 4
                )
                .contentShape(Capsule())
            } else {
                Image(systemName: "arrow.down")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isHovered ? palette.textPrimary : palette.textSecondary)
                    .frame(width: 32, height: 32)
                    .background(
                        Circle()
                            .fill(isHovered ? palette.cardHeaderBg : palette.cardBg)
                    )
                    .overlay(
                        Circle()
                            .stroke(palette.border, lineWidth: 1)
                    )
                    .shadow(
                        color: Color.black.opacity(palette.isDark ? 0.42 : 0.12),
                        radius: 8,
                        y: 3
                    )
                    .contentShape(Circle())
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(
            showsAccentPill
                ? String(localized: "Jump to latest messages")
                : String(localized: "Scroll to bottom")
        )
        .accessibilityLabel(labelText)
        .onAppear {
            updatePulseAnimation()
        }
        .onChange(of: isSessionRunning) { _, _ in
            updatePulseAnimation()
        }
    }

    private func updatePulseAnimation() {
        if isSessionRunning && showsAccentPill {
            pulseExpanded = false
            withAnimation(.easeOut(duration: 1.35).repeatForever(autoreverses: false)) {
                pulseExpanded = true
            }
        } else {
            withAnimation(.linear(duration: 0.12)) {
                pulseExpanded = false
            }
        }
    }
}

struct AgentSessionDetailView: View {
    let record: AgentSessionRecord
    var workingDirectory: String? = nil
    var initialSearchQuery = ""
    var initialSearchOptions = AgentSessionSearchOptions()
    var initialScrollToTurnID: String? = nil
    var initialScrollToTurnToken: Int = 0
    var isFullTabCanvas: Bool = false
    var isEmbeddedSplitPane: Bool = false
    var allowsEscapeToClose: Bool = true
    var closeButtonTooltip: String? = nil
    var isBootstrapping: Bool = false
    var pendingInitialPrompt: String? = nil
    var initialPromptSkippedToken: Int = 0
    var isActive: Bool = true
    var isFocusedContainer: Bool = true
    var onOpenTerminal: (() -> Void)? = nil
    var onStartNewSession: (() -> Void)? = nil
    var onLiveSessionRebound: ((AgentSessionRecord) -> Void)? = nil
    var onClose: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared
    @ObservedObject private var customTitleStore = AgentSessionCustomTitleStore.shared
    @ObservedObject private var experimentalFeatures = ExperimentalFeaturesSettings.shared
    @ObservedObject private var sideChatStore = AgentSideChatStore.shared
    @State private var sideChatWidth: CGFloat = 360
    @State private var detail = AgentSessionDetail(messages: [], tools: [], diffs: [])
    @State private var conversationTurns: [AgentConversationTurn] = []
    @State private var optimisticTurns: [AgentOptimisticUserTurn] = []
    @State private var lastOptimisticInitialPrompt: String?
    @State private var errorToastMessage: String?
    @State private var errorToastTask: Task<Void, Never>?
    @State private var conversationTurnNumbers: [String: Int] = [:]
    @State private var precomputedSessionDiffStats: (files: Int, additions: Int, deletions: Int) = (0, 0, 0)
    @State private var contentSignature = 0
    @State private var searchQuery = ""
    @State private var searchOptions = AgentSessionSearchOptions()
    @State private var nativeSearchMatchCount = 0
    @State private var searchError: String?
    @State private var isSearchVisible = false
    @State private var activeSearchMatchIndex = 0
    @State private var searchScrollToken = 0
    @State private var lastAutoScrolledSearchRequest: AgentSearchRequest?
    @State private var expansionState = AgentPreviewExpansionState()
    @State private var copiedPromptTurnID: String?
    @State private var copiedPromptResetTask: Task<Void, Never>?
    @State private var copyToastMessage: String?
    @State private var copyToastResetTask: Task<Void, Never>?
    @State private var materializedImageURLs: [String: URL] = [:]
    @State private var imageMaterializeTask: Task<Void, Never>?
    @State private var linkPrewarmTask: Task<Void, Never>?
    @State private var linkifiedRevision = 0
    @State private var conversationDocRevision = 0
    @State private var preserveAnchorOnNextUpdate = false
    @State private var loading = true
    @State private var unsupportedFormat = false
    @State private var transcriptWatcher: AgentSessionTranscriptWatcher?
    @State private var reloadCoalescer: AdeckCore.BoundedEventCoalescer?
    @State private var loadTask: Task<Void, Never>?
    @State private var loadGeneration: UInt64 = 0
    @State private var loadPending = false
    @State private var isMounted = false
    private var isVisible: Bool { isMounted && isActive }
    private static let initialTurnBatch = 40
    private static let loadMoreTurnBatch = 40

    @State private var hasAutoScrolledToLatest = false
    @State private var hasCompletedInitialLoad = false
    @State private var followBox = AgentTranscriptFollowBox()
    @State private var responseRevealController = AgentResponseStreamRevealController()
    @State private var floatingIndicator: AgentTranscriptFloatingIndicator = .hidden
    @State private var programmaticScrollTask: Task<Void, Never>?
    @State private var visibleTurnLimit = AgentSessionDetailView.initialTurnBatch
    @State private var isLoadingEarlierTurns = false
    @State private var loadMoreTask: Task<Void, Never>?
    @State private var subagentNodes: [AgentSubagentNode] = []
    @State private var turnSubagentRuns: [String: [AgentTurnSubagentRun]] = [:]
    @State private var isSubagentsPanelExpanded = true
    @State private var selectedSubagentID: String?
    @State private var liveState: AgentDrawerLiveState?
    @State private var lastLiveActivityStamp: AgentLiveActivityStamp?
    @State private var composerDraft = ""
    @State private var composerEscapeCoordinator = AgentComposerEscapeCoordinator()
    @State private var postSendRefreshTask: Task<Void, Never>?
    @State private var drawerSettleTask: Task<Void, Never>?
    @State private var sessionStreamTask: Task<Void, Never>?
    @State private var latestStreamState: AgentSessionDetailLoader.PreloadedStreamState?
    @State private var lazyLoadedToolOutputs: [String: String] = [:]
    @State private var lazyToolFetchTasks: [String: Task<Void, Never>] = [:]
    @State private var isDrawerTransitionSettled: Bool
    @State private var rootRecord: AgentSessionRecord
    @State private var observedResetGeneration: UInt64
    @State private var isClosingDrawer = false
    @State private var scrollToBottomTrigger = 0
    @State private var scrollToTurnID: String?
    @State private var scrollToTurnToken = 0
    @State private var pendingInitialScrollTurnID: String?
    @State private var cachedReviewEntries: [ConversationTurnReviewEntry] = []
    @StateObject private var reviewBox = ConversationTurnReviewBox()
    @State private var imageLightbox: ConversationImageLightboxState?
    @State private var searchFocusTrigger = 0
    @FocusState private var isSearchFieldFocused: Bool

    static func makeInitialOptimisticTurn(
        from pendingInitialPrompt: String?,
        now: Date = Date()
    ) -> AgentOptimisticUserTurn? {
        guard let trimmed = pendingInitialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let extractedImages = AgentComposerPromptAttachmentExtractor.mergingAttachments(
            in: trimmed,
            existing: []
        )
        guard AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(
            trimmedText: trimmed,
            hasAttachments: !extractedImages.isEmpty
        ) else {
            return nil
        }
        return AgentOptimisticTurnReconciler.makeOptimisticTurn(
            id: AgentOptimisticTurnReconciler.initialPromptID,
            payload: trimmed,
            baselineTurns: [],
            now: now
        )
    }

    private static func materializedImageEntries(
        for turn: AgentOptimisticUserTurn
    ) -> [String: URL] {
        guard let prompt = turn.turn.prompt, !prompt.imageAttachments.isEmpty else {
            return [:]
        }
        var entries: [String: URL] = [:]
        for att in prompt.imageAttachments {
            if let url = att.fileURL,
               FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                entries[AgentSessionConversationBuilder.imageKey(
                    turnID: turn.turn.id,
                    attachmentID: att.id
                )] = url
            }
        }
        return entries
    }

    init(
        record: AgentSessionRecord,
        workingDirectory: String? = nil,
        initialSearchQuery: String = "",
        initialSearchOptions: AgentSessionSearchOptions = AgentSessionSearchOptions(),
        initialScrollToTurnID: String? = nil,
        initialScrollToTurnToken: Int = 0,
        isFullTabCanvas: Bool = false,
        isEmbeddedSplitPane: Bool = false,
        allowsEscapeToClose: Bool = true,
        closeButtonTooltip: String? = nil,
        isBootstrapping: Bool = false,
        pendingInitialPrompt: String? = nil,
        initialPromptSkippedToken: Int = 0,
        isActive: Bool = true,
        isFocusedContainer: Bool = true,
        onOpenTerminal: (() -> Void)? = nil,
        onStartNewSession: (() -> Void)? = nil,
        onLiveSessionRebound: ((AgentSessionRecord) -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.record = record
        self.workingDirectory = workingDirectory
        self.initialSearchQuery = initialSearchQuery
        self.initialSearchOptions = initialSearchOptions
        self.initialScrollToTurnID = initialScrollToTurnID
        self.initialScrollToTurnToken = initialScrollToTurnToken
        self.isFullTabCanvas = isFullTabCanvas
        self.isEmbeddedSplitPane = isEmbeddedSplitPane
        self.allowsEscapeToClose = allowsEscapeToClose
        self.closeButtonTooltip = closeButtonTooltip
        self.isBootstrapping = isBootstrapping
        self.pendingInitialPrompt = pendingInitialPrompt
        self.initialPromptSkippedToken = initialPromptSkippedToken
        self.isActive = isActive
        self.isFocusedContainer = isFocusedContainer
        self.onOpenTerminal = onOpenTerminal
        self.onStartNewSession = onStartNewSession
        self.onLiveSessionRebound = onLiveSessionRebound
        self.onClose = onClose
        _rootRecord = State(initialValue: record)
        _observedResetGeneration = State(
            initialValue: record.boundLiveSurfaceID.map {
                AdeckHUDManager.shared.conversationResetGeneration(forSurfaceId: $0)
            } ?? 0
        )
        _pendingInitialScrollTurnID = State(initialValue: initialScrollToTurnID)
        let initialOptimistic = Self.makeInitialOptimisticTurn(from: pendingInitialPrompt)
        _optimisticTurns = State(initialValue: initialOptimistic.map { [$0] } ?? [])
        _lastOptimisticInitialPrompt = State(initialValue: initialOptimistic?.rawPayload)
        _materializedImageURLs = State(
            initialValue: initialOptimistic.map(Self.materializedImageEntries(for:)) ?? [:]
        )
        _cachedReviewEntries = State(
            initialValue: initialOptimistic.map { ConversationTurnReviewEntry.entries(from: [$0.turn]) } ?? []
        )
        let initialLive: AgentDrawerLiveState? = AgentSessionActions.liveSessionMatch(
            agentID: record.source.id,
            sessionID: record.id,
            liveSurfaceID: record.boundLiveSurfaceID
        ).map { match in
            let waitingDetail: String? = (match.snapshot.status == .waitingApproval || match.snapshot.status == .waitingQuestion)
                ? (match.snapshot.toolDescription ?? match.snapshot.currentTool)
                : nil
            return AgentDrawerLiveState(
                status: match.snapshot.status,
                liveModel: match.snapshot.model,
                permissionMode: match.snapshot.permissionMode,
                waitingDetail: waitingDetail
            )
        }
        _liveState = State(initialValue: initialLive)
        _isDrawerTransitionSettled = State(initialValue: onClose == nil || isFullTabCanvas || isEmbeddedSplitPane)
    }

    private func triggerCloseDrawer() {
        isClosingDrawer = true
        onClose?()
    }

    private var displayedRecordTitle: String {
        let resolved = customTitleStore.applyingCustomTitle(to: rootRecord)
        return resolved.title.isEmpty ? resolved.shortID : resolved.title
    }

    private var palette: CodexThreadPalette {
        CodexThreadPalette.forScheme(colorScheme)
    }

    private var activeSubagentNode: AgentSubagentNode? {
        guard let selectedSubagentID else { return nil }
        return Self.findSubagent(id: selectedSubagentID, in: subagentNodes)
    }

    private var activeRecord: AgentSessionRecord {
        activeSubagentNode?.makeSessionRecord(fallbackLastModified: rootRecord.lastModified) ?? rootRecord
    }

    private var isActiveSessionRunning: Bool {
        if activeSubagentNode != nil {
            return activeRecord.isRunning
        }
        if let liveState {
            return liveState.isBusy
        }
        return rootRecord.isRunning
    }

    private var effectiveConversationTurns: [AgentConversationTurn] {
        guard selectedSubagentID == nil, !optimisticTurns.isEmpty else {
            return conversationTurns
        }
        return conversationTurns + optimisticTurns.map(\.turn)
    }

    private var effectiveIsSessionRunning: Bool {
        isActiveSessionRunning || (selectedSubagentID == nil && !optimisticTurns.isEmpty)
    }

    private var isActiveSessionWaitingAttention: Bool {
        guard activeSubagentNode == nil else { return false }
        return liveState?.isWaitingAttention ?? false
    }

    private var latestPendingQuestions: [AgentParsedQuestionItem] {
        guard selectedSubagentID == nil else { return [] }
        if !detail.pendingQuestions.isEmpty {
            return detail.pendingQuestions
        }
        guard let lastTurn = effectiveConversationTurns.last else {
            return []
        }
        return AgentQuestionToolParser.pendingQuestions(
            in: lastTurn,
            isTurnWaitingAttention: isActiveSessionWaitingAttention
        )
    }

    private var workspaceDisplayName: String? {
        guard let workingDirectory, !workingDirectory.isEmpty else { return nil }
        let name = URL(fileURLWithPath: workingDirectory).lastPathComponent
        return name.isEmpty ? nil : name
    }

    private var sessionDiffStats: (files: Int, additions: Int, deletions: Int) {
        precomputedSessionDiffStats
    }

    private nonisolated static func computeSessionDiffStats(
        from diffs: [AgentCodeDiff]
    ) -> (files: Int, additions: Int, deletions: Int) {
        var uniqueFiles = Set<String>()
        var additions = 0
        var deletions = 0
        for diff in diffs {
            uniqueFiles.insert(diff.filePath)
            additions += diff.additions
            deletions += diff.deletions
        }
        return (uniqueFiles.count, additions, deletions)
    }

    var body: some View {
        applyVisualAgentObservers(
            applyRenderObservers(
                applySessionObservers(
                    applyNotifications(
                        applyLifecycle(mainLayout)
                    )
                )
            )
        )
    }

    private var sideChatSessionKey: String {
        AgentSideChatStore.sessionKey(agentID: rootRecord.source.id, sessionID: rootRecord.id)
    }

    private var isSideChatAvailable: Bool {
        experimentalFeatures.agentSideChatEnabled && selectedSubagentID == nil
    }

    private var isSideChatOpen: Bool {
        isSideChatAvailable && sideChatStore.isOpen(for: sideChatSessionKey)
    }

    private var sideChatParentContext: AgentSideChatParentContext {
        let settledCount = conversationTurns.filter { !$0.responses.isEmpty }.count
        let liveStatus: String? = liveState?.waitingDetail
            ?? (effectiveIsSessionRunning ? String(localized: "Running current turn") : nil)
        return AgentSideChatParentContext(
            sessionKey: sideChatSessionKey,
            agentID: rootRecord.source.id,
            parentSessionID: rootRecord.isSyntheticSessionID ? nil : rootRecord.id,
            parentTranscriptPath: rootRecord.isRemote ? nil : rootRecord.transcriptPath,
            workingDirectory: rootRecord.isRemote ? rootRecord.remoteEndpoint?.remotePath : workingDirectory,
            model: liveState?.liveModel ?? detail.tokenUsage?.model,
            reasoningEffort: nil,
            parentIsBusy: effectiveIsSessionRunning,
            parentHasSettledTurn: settledCount > 0,
            parentLiveStatus: liveStatus,
            currentMainTurnCount: effectiveConversationTurns.count
        )
    }

    private func insertSideChatTextIntoMainComposer(_ text: String) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        if composerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            composerDraft = cleaned
        } else {
            composerDraft += "\n\n" + cleaned
        }
        flashCopyToast(String(localized: "Inserted into main input"))
    }

    private var mainLayout: some View {
        let canForkRoot = !rootRecord.isSyntheticSessionID
            && AgentResumeCommand.forkCommand(agentID: rootRecord.source.id, sessionID: rootRecord.id) != nil
            && (!rootRecord.isRemote || rootRecord.remoteEndpoint != nil)

        return GeometryReader { geo in
            let showDockedSideBySide = isSideChatOpen && geo.size.width >= 660
            let showOverlaySidePanel = isSideChatOpen && geo.size.width < 660

            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    header
                    Rectangle().fill(palette.border).frame(height: 1)
                    if isSearchVisible || hasSearchQuery {
                        searchToolbar
                        Rectangle().fill(palette.border).frame(height: 1)
                    }
                    if !subagentNodes.isEmpty {
                        subagentsPanel
                        Rectangle().fill(palette.border).frame(height: 1)
                    }
                    content
                        .overlay(alignment: .top) {
                            if let errorToastMessage {
                                errorToastBanner(message: errorToastMessage)
                                    .padding(.top, 12)
                                    .padding(.horizontal, 16)
                                    .transition(.move(edge: .top).combined(with: .opacity))
                            }
                        }
                        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: errorToastMessage)
                    let hasLiveComposer = selectedSubagentID == nil && liveState != nil
                    let hasEndedBar = !hasLiveComposer && (isFullTabCanvas || isEmbeddedSplitPane) && selectedSubagentID == nil && !isBootstrapping
                    if selectedSubagentID == nil, let liveState {
                        AgentDrawerComposerView(
                            record: rootRecord,
                            workingDirectory: workingDirectory,
                            liveState: liveState,
                            detectedModel: detail.tokenUsage?.model,
                            tokenUsage: detail.tokenUsage,
                            pendingQuestionFallback: latestPendingQuestions,
                            escapeCoordinator: composerEscapeCoordinator,
                            isInteractiveInputMounted: isDrawerTransitionSettled && !isClosingDrawer,
                            palette: palette,
                            draftText: $composerDraft,
                            onOpenTerminal: onOpenTerminal,
                            onPreviewImages: { items, index in
                                presentImageLightbox(items: items, index: index)
                            },
                            hasTerminalQueuedPrompt: !steerableTerminalQueuedTurnIDs.isEmpty,
                            onOptimisticMessageSubmitted: { submission in
                                handleOptimisticSubmission(submission)
                            },
                            onOptimisticMessageTerminalQueued: { optimisticID in
                                handleOptimisticTerminalQueued(id: optimisticID)
                            },
                            onOptimisticMessageDismissed: { optimisticID in
                                handleOptimisticDismissal(id: optimisticID)
                            },
                            onOptimisticMessageFailed: { optimisticID, errorMessage in
                                handleOptimisticFailure(id: optimisticID, errorMessage: errorMessage)
                            },
                            onPromoteTerminalQueued: {
                                promoteTerminalQueuedPrompt(turnID: nil)
                            },
                            onConversationReset: {
                                handleLiveConversationReset()
                            },
                            isSideChatEnabled: isSideChatAvailable,
                            onSubmitSideChat: { command in
                                if command.hasQuestion {
                                    sideChatStore.submitQuestion(
                                        command.question,
                                        context: sideChatParentContext
                                    )
                                } else {
                                    sideChatStore.open(
                                        sessionKey: sideChatSessionKey,
                                        currentMainTurnCount: effectiveConversationTurns.count
                                    )
                                }
                            },
                            onMessageSent: {
                                followBox.state.beginProgrammaticScrollToBottom()
                                syncFloatingIndicator()
                                scrollToBottomTrigger &+= 1
                                schedulePostSendRefresh()
                            },
                            onSessionEnded: {
                                refreshLiveSessionState()
                            }
                        )
                        .transition(.identity)
                    } else if hasEndedBar {
                        fullTabSessionEndedBar
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if showDockedSideBySide {
                    Rectangle()
                        .fill(palette.border)
                        .frame(width: 1)
                        .overlay(
                            Color.clear
                                .frame(width: 7)
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: 2)
                                        .onChanged { value in
                                            let proposed = sideChatWidth - value.translation.width
                                            let maxW = max(300, min(520, geo.size.width * 0.48))
                                            sideChatWidth = max(290, min(maxW, proposed))
                                        }
                                )
                                .onHover { hovering in
                                    if hovering {
                                        NSCursor.resizeLeftRight.push()
                                    } else {
                                        NSCursor.pop()
                                    }
                                }
                        )

                    AgentSideChatPanelView(
                        parentContext: sideChatParentContext,
                        canForkParent: canForkRoot,
                        palette: palette,
                        store: sideChatStore,
                        onInsertIntoMainComposer: { text in
                            insertSideChatTextIntoMainComposer(text)
                        },
                        onPromoteFork: { target, handoff in
                            if let handoff, !handoff.isEmpty {
                                AgentSessionClipboard.copy(handoff)
                            }
                            AgentSessionPreviewProcess.requestFork(
                                agentID: rootRecord.source.id,
                                sessionID: rootRecord.id,
                                workingDirectory: rootRecord.isRemote ? rootRecord.remoteEndpoint?.remotePath : workingDirectory,
                                remoteEndpoint: rootRecord.remoteEndpoint,
                                record: rootRecord,
                                target: target
                            )
                            flashCopyToast(String(localized: "Forked session (summary copied)"))
                        },
                        onClose: {
                            sideChatStore.close(sessionKey: sideChatSessionKey)
                        }
                    )
                    .frame(width: min(sideChatWidth, max(290, geo.size.width * 0.48)))
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .overlay(alignment: .trailing) {
                if showOverlaySidePanel {
                    AgentSideChatPanelView(
                        parentContext: sideChatParentContext,
                        canForkParent: canForkRoot,
                        palette: palette,
                        store: sideChatStore,
                        onInsertIntoMainComposer: { text in
                            insertSideChatTextIntoMainComposer(text)
                        },
                        onPromoteFork: { target, handoff in
                            if let handoff, !handoff.isEmpty {
                                AgentSessionClipboard.copy(handoff)
                            }
                            AgentSessionPreviewProcess.requestFork(
                                agentID: rootRecord.source.id,
                                sessionID: rootRecord.id,
                                workingDirectory: rootRecord.isRemote ? rootRecord.remoteEndpoint?.remotePath : workingDirectory,
                                remoteEndpoint: rootRecord.remoteEndpoint,
                                record: rootRecord,
                                target: target
                            )
                            flashCopyToast(String(localized: "Forked session (summary copied)"))
                        },
                        onClose: {
                            sideChatStore.close(sessionKey: sideChatSessionKey)
                        }
                    )
                    .frame(width: max(280, min(380, geo.size.width - 24)))
                    .overlay(alignment: .leading) {
                        Rectangle().fill(palette.border).frame(width: 1)
                    }
                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.16), radius: 14, x: -4, y: 0)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.16), value: isSideChatOpen)
        }
        .frame(
            minWidth: isEmbeddedSplitPane ? 240 : ((onClose == nil && !isFullTabCanvas) ? 540 : 320),
            minHeight: isEmbeddedSplitPane ? 180 : ((onClose == nil && !isFullTabCanvas) ? 480 : 320)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(
            isEmbeddedSplitPane
                ? "visual-agent-split-pane-canvas"
                : (isFullTabCanvas ? "visual-agent-session-canvas" : "agent-detail-drawer")
        )
        .background(palette.canvasBg)
        .modifier(AgentSessionDetailSchemeModifier(useIsolatedScheme: onClose == nil && !isFullTabCanvas))
        .background {
            if onClose != nil || isFullTabCanvas {
                AgentSessionDrawerFocusBridge(
                    isActive: isActive,
                    isFocusedContainer: isFocusedContainer,
                    isFullTabCanvas: isFullTabCanvas,
                    shouldClaimInitialFocus: initialSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    allowsEscapeToClose: allowsEscapeToClose,
                    isLightboxPresented: imageLightbox != nil,
                    isSearchVisible: isSearchVisible || hasSearchQuery,
                    hasSearchMatches: nativeSearchMatchCount > 0,
                    hasComposerDraft: !composerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    isSideChatEnabled: isSideChatAvailable,
                    isSideChatOpen: isSideChatOpen,
                    composerEscapeCoordinator: composerEscapeCoordinator,
                    onOpenSearch: {
                        withAnimation(.easeOut(duration: 0.14)) {
                            isSearchVisible = true
                        }
                        searchFocusTrigger &+= 1
                    },
                    onDismissSearch: {
                        searchQuery = ""
                        clearSearchState()
                        withAnimation(.easeOut(duration: 0.14)) {
                            isSearchVisible = false
                        }
                        isSearchFieldFocused = false
                    },
                    onNextMatch: { selectNextSearchMatch() },
                    onPreviousMatch: { selectPreviousSearchMatch() },
                    onToggleSideChat: {
                        sideChatStore.toggleOpen(
                            sessionKey: sideChatSessionKey,
                            currentMainTurnCount: effectiveConversationTurns.count
                        )
                    },
                    onEscapeSideChat: {
                        sideChatStore.handleEscape(sessionKey: sideChatSessionKey)
                    },
                    onCloseDrawer: { triggerCloseDrawer() }
                )
            }
        }
        .overlay {
            // Only register window-wide keyboard shortcuts when presented in a
            // standalone window. When embedded as a non-modal drawer inside a
            // terminal window, `AgentSessionDrawerFocusBridge` scopes Esc, Cmd+F,
            // Cmd+G, and Shift+Cmd+G strictly to when focus is inside the drawer.
            if onClose == nil && !isFullTabCanvas {
                Button(action: {
                    withAnimation(.easeOut(duration: 0.14)) {
                        isSearchVisible = true
                    }
                    searchFocusTrigger &+= 1
                }) {
                    EmptyView()
                }
                .keyboardShortcut("f", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)

                Button(action: { selectNextSearchMatch() }) {
                    EmptyView()
                }
                .keyboardShortcut("g", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)

                Button(action: { selectPreviousSearchMatch() }) {
                    EmptyView()
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            }
        }
        .overlay {
            ConversationImageLightboxOverlay(
                state: $imageLightbox,
                isActive: isVisible,
                onOpenInTab: { item in
                    openLightboxItemInTab(item)
                },
                onAnnotate: { _, image in
                    presentImageAnnotationWindow(for: image)
                }
            )
        }
    }

    private func activateVisibleSession() {
        guard isVisible else { return }
        if searchQuery.isEmpty, !initialSearchQuery.isEmpty {
            searchQuery = initialSearchQuery
            searchOptions = initialSearchOptions
            isSearchVisible = true
            searchFocusTrigger &+= 1
        }
        requestLoad()
        startTranscriptUpdates()
        refreshLiveSessionState()
        if onClose != nil, !isDrawerTransitionSettled {
            drawerSettleTask?.cancel()
            drawerSettleTask = Task {
                try? await Task.sleep(for: .milliseconds(260))
                guard !Task.isCancelled, isVisible else { return }
                isDrawerTransitionSettled = true
            }
        }
    }

    private func pauseBackgroundActivity() {
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        loadMoreTask?.cancel()
        loadMoreTask = nil
        postSendRefreshTask?.cancel()
        postSendRefreshTask = nil
        drawerSettleTask?.cancel()
        drawerSettleTask = nil
        programmaticScrollTask?.cancel()
        programmaticScrollTask = nil
        isLoadingEarlierTurns = false
        loadPending = false
        reloadCoalescer?.cancel()
        reloadCoalescer = nil
        sessionStreamTask?.cancel()
        sessionStreamTask = nil
        for task in lazyToolFetchTasks.values {
            task.cancel()
        }
        lazyToolFetchTasks.removeAll()
        transcriptWatcher?.stop()
        transcriptWatcher = nil
        copiedPromptResetTask?.cancel()
        copiedPromptResetTask = nil
        responseRevealController.finishImmediately()
        copyToastResetTask?.cancel()
        copyToastResetTask = nil
        copyToastMessage = nil
        imageMaterializeTask?.cancel()
        imageMaterializeTask = nil
        linkPrewarmTask?.cancel()
        linkPrewarmTask = nil
    }

    private func applyLifecycle<Content: View>(_ view: Content) -> some View {
        view
            .onAppear {
                isMounted = true
                if isActive {
                    activateVisibleSession()
                }
            }
            .onChange(of: isActive) { _, nowActive in
                guard isMounted else { return }
                if nowActive {
                    activateVisibleSession()
                } else {
                    pauseBackgroundActivity()
                }
            }
            .onDisappear {
                isMounted = false
                errorToastTask?.cancel()
                errorToastTask = nil
                pauseBackgroundActivity()
            }
    }

    private func applyNotifications<Content: View>(_ view: Content) -> some View {
        view
            .onReceive(NotificationCenter.default.publisher(for: .agentSessionStateDidChange)) { _ in
                refreshLiveSessionState()
                if isVisible, activeRecord.isRemote {
                    reloadCoalescer?.request()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .ghosttyCommandDidFinish)) { _ in
                refreshLiveSessionState()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                refreshLiveSessionState()
            }
            .onReceive(NotificationCenter.default.publisher(
                for: AgentSessionDetailSearchUpdate.notificationName
            )) { notification in
                handleSearchUpdateNotification(notification)
            }
    }

    private func applySessionObservers<Content: View>(_ view: Content) -> some View {
        view
            .onChange(of: record) { _, updated in
                if updated != rootRecord {
                    let sameLiveSurface = updated.boundLiveSurfaceID != nil
                        && updated.boundLiveSurfaceID == rootRecord.boundLiveSurfaceID
                    let switchingToDifferentSession = updated.id != rootRecord.id
                        && !(sameLiveSurface && (rootRecord.isSyntheticSessionID || rootRecord.transcriptPath.isEmpty))
                    if switchingToDifferentSession {
                        resetLoadedTranscriptStateForSessionSwitch(
                            keepOptimistic: false,
                            markInitialLoadComplete: updated.transcriptPath.isEmpty
                        )
                    }
                    rootRecord = updated
                    if let sid = updated.boundLiveSurfaceID {
                        observedResetGeneration = AdeckHUDManager.shared.conversationResetGeneration(forSurfaceId: sid)
                    }
                    restartTranscriptUpdates()
                    requestLoad()
                    refreshLiveSessionState()
                }
            }
            .onChange(of: searchQuery) { _, _ in
                if hasSearchQuery {
                    responseRevealController.finishImmediately {
                        conversationDocRevision &+= 1
                    }
                }
                syncFloatingIndicator()
                handleSearchInputChanged()
            }
            .onChange(of: searchOptions) { _, _ in
                handleSearchInputChanged()
            }
            .onChange(of: initialScrollToTurnToken) { _, _ in
                applyExternalTurnJump(initialScrollToTurnID)
            }
            .onChange(of: selectedSubagentID) { _, _ in
                imageLightbox = nil
            }
    }

    private func applyVisualAgentObservers<Content: View>(_ view: Content) -> some View {
        view
            .onChange(of: isBootstrapping) { _, bootstrapping in
                conversationDocRevision &+= 1
                if !bootstrapping {
                    refreshLiveSessionState()
                    requestLoad()
                }
            }
            .onChange(of: pendingInitialPrompt) { _, nextPrompt in
                if let nextPrompt {
                    seedInitialOptimisticTurnIfNeeded(nextPrompt)
                } else {
                    schedulePostSendRefresh()
                }
            }
            .onChange(of: initialPromptSkippedToken) { _, _ in
                handleInitialPromptSkipped()
            }
    }

    private func applyRenderObservers<Content: View>(_ view: Content) -> some View {
        applySecondaryRenderObservers(
            view
                .onChange(of: isActiveSessionRunning) { _, _ in
                    syncFloatingIndicator()
                    conversationDocRevision &+= 1
                }
                .onChange(of: liveState?.isBusy) { _, _ in
                    conversationDocRevision &+= 1
                }
                .onChange(of: detail.checklist) { _, _ in
                    conversationDocRevision &+= 1
                }
                .onChange(of: detail.checklists) { _, _ in
                    conversationDocRevision &+= 1
                }
                .onChange(of: isActiveSessionWaitingAttention) { _, _ in
                    conversationDocRevision &+= 1
                }
                .onChange(of: liveState?.waitingDetail) { _, _ in
                    conversationDocRevision &+= 1
                }
                .onChange(of: conversationTurns) {
                    conversationDocRevision &+= 1
                    scheduleVisibleAssetsWarmup()
                }
        )
    }

    private func applySecondaryRenderObservers<Content: View>(_ view: Content) -> some View {
        view
            .onChange(of: optimisticTurns) { _, _ in
                syncFloatingIndicator()
                conversationDocRevision &+= 1
                scheduleVisibleAssetsWarmup()
            }
            .onChange(of: turnSubagentRuns) {
                conversationDocRevision &+= 1
            }
            .onChange(of: visibleTurnLimit) { _, _ in
                conversationDocRevision &+= 1
                scheduleVisibleAssetsWarmup()
            }
            .onChange(of: expansionState) { _, _ in
                conversationDocRevision &+= 1
                scheduleVisibleAssetsWarmup()
            }
            .onChange(of: colorScheme) { _, _ in
                conversationDocRevision &+= 1
            }
            .onChange(of: copiedPromptTurnID) { _, _ in
                conversationDocRevision &+= 1
            }
            .onChange(of: isLoadingEarlierTurns) { _, _ in
                conversationDocRevision &+= 1
            }
            .onChange(of: linkifiedRevision) { _, _ in
                conversationDocRevision &+= 1
            }
    }

    private func applyExternalTurnJump(_ targetTurnID: String?) {
        guard let targetTurnID, !targetTurnID.isEmpty else { return }
        if selectedSubagentID != nil {
            pendingInitialScrollTurnID = targetTurnID
            selectSubagent(nil)
        } else if hasCompletedInitialLoad {
            if conversationTurns.contains(where: { $0.id == targetTurnID }) {
                jumpToReviewTurn(targetTurnID)
            } else {
                // Live transcript may have gained newer turns since this detail view
                // last loaded; queue the anchor and refresh before jumping.
                pendingInitialScrollTurnID = targetTurnID
                requestLoad()
            }
        } else {
            pendingInitialScrollTurnID = targetTurnID
        }
    }

    private func handleSearchUpdateNotification(_ notification: Notification) {
        guard notification.userInfo?[AgentSessionDetailSearchUpdate.sessionIDKey] as? String == record.id else {
            return
        }
        let targetTurnID = notification.userInfo?[AgentSessionDetailSearchUpdate.turnIDKey] as? String
        if let query = notification.userInfo?[AgentSessionDetailSearchUpdate.queryKey] as? String,
           let options = notification.userInfo?[AgentSessionDetailSearchUpdate.optionsKey]
            as? AgentSessionSearchOptions {
            if !query.isEmpty || targetTurnID == nil {
                searchQuery = query
                searchOptions = options
                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    isSearchVisible = true
                    searchFocusTrigger &+= 1
                }
            }
        }
        applyExternalTurnJump(targetTurnID)
    }

    private var header: some View {
        let diffStats = sessionDiffStats
        return HStack(spacing: 10) {
            AgentBrandIcon(
                source: rootRecord.source.id,
                size: 18,
                fallbackColor: rootRecord.source.color
            )

            VStack(alignment: .leading, spacing: 2) {
                if let sub = activeSubagentNode {
                    HStack(spacing: 5) {
                        Button {
                            selectSubagent(nil)
                        } label: {
                            Text(verbatim: "main")
                                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(palette.textSecondary)
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Back to main session"))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                        Text(sub.displayName)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                    }
                } else {
                    Text(displayedRecordTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .help(displayedRecordTitle)
                }

                AgentSessionHeaderSubtitleView(
                    sourceLabel: activeRecord.source.displayName,
                    workspaceName: workspaceDisplayName,
                    workspaceTooltip: workingDirectory,
                    shortSessionID: activeRecord.isSyntheticSessionID ? nil : activeRecord.shortID,
                    lastUpdatedDate: activeRecord.lastModified,
                    tokenUsage: detail.tokenUsage,
                    palette: palette
                )
            }

            Spacer(minLength: 8)

            if diffStats.files > 0 {
                Button {
                    let mergedDiffs = AgentCodeDiff.mergedByFile(detail.diffs)
                    guard let firstDiff = mergedDiffs.first else { return }
                    let diffWorkingDirectory = effectiveDiffWorkingDirectory
                    let diffRemoteEndpoint = rootRecord.remoteEndpoint
                    DiffReviewWindowController.shared.present(
                        sourceTitle: displayedRecordTitle.isEmpty
                            ? String(localized: "Agent code changes")
                            : displayedRecordTitle,
                        entries: mergedDiffs.map {
                            $0.diffReviewEntry(
                                workingDirectory: diffWorkingDirectory,
                                remoteEndpoint: diffRemoteEndpoint
                            )
                        },
                        selectedID: firstDiff.id,
                        initialSearchQuery: currentSearchRequest?.query ?? "",
                        initialSearchOptions: currentSearchRequest?.options ?? AgentSessionSearchOptions(),
                        over: NSApp.currentEvent?.window ?? NSApp.keyWindow
                    )
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                        Text("+\(diffStats.additions)")
                            .foregroundStyle(palette.diffAdded)
                        Text("−\(diffStats.deletions)")
                            .foregroundStyle(palette.diffDeleted)
                    }
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(palette.cardBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(palette.border, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "View diff"))
            }

            if isSideChatAvailable {
                Button {
                    sideChatStore.toggleOpen(
                        sessionKey: sideChatSessionKey,
                        currentMainTurnCount: effectiveConversationTurns.count
                    )
                } label: {
                    Image(systemName: isSideChatOpen
                          ? "bubble.left.and.text.bubble.right.fill"
                          : "bubble.left.and.text.bubble.right")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isSideChatOpen
                                         ? AdeckHighlight.foreground(for: colorScheme)
                                         : palette.textSecondary)
                        .frame(width: 26, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSideChatOpen
                                      ? AdeckHighlight.softFill(for: colorScheme)
                                      : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(isSideChatOpen
                                        ? AdeckHighlight.softBorder(for: colorScheme)
                                        : Color.clear,
                                        lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(ShortcutTooltipFormatter.tooltip(String(localized: "Side Chat"), shortcut: "⌘⌥S"))
                .accessibilityIdentifier("agent-detail-side-chat-button")
            }

            Button {
                withAnimation(.easeOut(duration: 0.14)) {
                    if isSearchVisible && !hasSearchQuery {
                        isSearchVisible = false
                    } else {
                        isSearchVisible = true
                        searchFocusTrigger &+= 1
                    }
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle((isSearchVisible || hasSearchQuery) ? palette.textPrimary : palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill((isSearchVisible || hasSearchQuery) ? palette.hoverBg : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(ShortcutTooltipFormatter.tooltip(String(localized: "Toggle Search"), shortcut: "⌘F"))
            .commandShortcutOverlayBadge(
                "⌘F",
                style: .overlay,
                alignment: .bottom,
                compact: true,
                offset: CGSize(width: 0, height: 7)
            )
            .accessibilityIdentifier("agent-detail-search-button")

            let isSessionActive = (liveState != nil) || AgentSessionActions.isActiveSession(rootRecord)
            let supportsRemoteOrLocal = !rootRecord.isRemote || rootRecord.remoteEndpoint != nil
            let canResumeRoot = !rootRecord.isSyntheticSessionID
                && AgentResumeCommand.command(agentID: rootRecord.source.id, sessionID: rootRecord.id) != nil
                && supportsRemoteOrLocal
            let canForkRoot = !rootRecord.isSyntheticSessionID
                && AgentResumeCommand.forkCommand(agentID: rootRecord.source.id, sessionID: rootRecord.id) != nil
                && supportsRemoteOrLocal

            if !isSessionActive && canResumeRoot {
                Menu {
                    Button {
                        AgentSessionPreviewProcess.requestResume(
                            agentID: rootRecord.source.id,
                            sessionID: rootRecord.id,
                            workingDirectory: rootRecord.isRemote ? rootRecord.remoteEndpoint?.remotePath : workingDirectory,
                            remoteEndpoint: rootRecord.remoteEndpoint,
                            record: rootRecord,
                            target: .newTerminal
                        )
                        triggerCloseDrawer()
                    } label: {
                        Label(String(localized: "Resume in New Terminal"), systemImage: "plus.square.on.square")
                    }
                    Button {
                        AgentSessionPreviewProcess.requestResume(
                            agentID: rootRecord.source.id,
                            sessionID: rootRecord.id,
                            workingDirectory: rootRecord.isRemote ? rootRecord.remoteEndpoint?.remotePath : workingDirectory,
                            remoteEndpoint: rootRecord.remoteEndpoint,
                            record: rootRecord,
                            target: .visual
                        )
                        triggerCloseDrawer()
                    } label: {
                        Label(String(localized: "Visual Resume"), systemImage: "sparkles")
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 10.5, weight: .medium))
                        Text("Resume")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(palette.textPrimary)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(palette.cardBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(palette.border, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(String(localized: "Resume"))
                .accessibilityIdentifier("agent-detail-resume-button")
            }

            if canForkRoot {
                Menu {
                    Button {
                        AgentSessionPreviewProcess.requestFork(
                            agentID: rootRecord.source.id,
                            sessionID: rootRecord.id,
                            workingDirectory: rootRecord.isRemote ? rootRecord.remoteEndpoint?.remotePath : workingDirectory,
                            remoteEndpoint: rootRecord.remoteEndpoint,
                            record: rootRecord,
                            target: .newTerminal
                        )
                    } label: {
                        Label(String(localized: "Fork in New Terminal"), systemImage: "plus.square.on.square")
                    }
                    Button {
                        AgentSessionPreviewProcess.requestFork(
                            agentID: rootRecord.source.id,
                            sessionID: rootRecord.id,
                            workingDirectory: rootRecord.isRemote ? rootRecord.remoteEndpoint?.remotePath : workingDirectory,
                            remoteEndpoint: rootRecord.remoteEndpoint,
                            record: rootRecord,
                            target: .visual
                        )
                    } label: {
                        Label(String(localized: "Visual Fork"), systemImage: "sparkles")
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 10.5, weight: .medium))
                        Text("Fork")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(palette.textPrimary)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(palette.cardBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(palette.border, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(String(localized: "Fork Session"))
                .accessibilityIdentifier("agent-detail-fork-button")
            }

            let canCopyActiveResume = !activeRecord.isSyntheticSessionID
                && AgentResumeCommand.command(agentID: activeRecord.source.id, sessionID: activeRecord.id) != nil
            AgentSessionCopyMenuButton(
                latestResponseText: latestAssistantText,
                fullConversationText: detail.messages.isEmpty ? nil : {
                    AgentSessionClipboard.fullText(detail.messages)
                },
                sessionID: activeRecord.isSyntheticSessionID ? "" : activeRecord.id,
                resumeCommand: nil,
                onCopyResumeCommand: canCopyActiveResume ? {
                    AgentSessionActions.copyResumeCommand(for: activeRecord)
                } : nil,
                onExportMarkdown: !activeRecord.isSyntheticSessionID ? {
                    AgentHistoryBatchOperations.exportMarkdown(for: [activeRecord]) { _ in }
                } : nil,
                workingDirectory: workingDirectory,
                isRemote: activeRecord.isRemote,
                transcriptFileURL: activeRecord.isRemote
                    ? nil
                    : AgentHistoryBatchOperations.resolvedFileURL(for: activeRecord.transcriptPath),
                palette: palette
            )

            if isActiveSessionRunning {
                ProgressView().controlSize(.small).scaleEffect(0.7)
            }

            openTerminalHeaderButton
            closeHeaderButton
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(palette.headerBg)
    }

    @ViewBuilder
    private var openTerminalHeaderButton: some View {
        if let onOpenTerminal {
            Button(action: onOpenTerminal) {
                HStack(spacing: 5) {
                    Image(systemName: "terminal")
                        .font(.system(size: 10.5, weight: .medium))
                    Text(String(localized: "Terminal"))
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(palette.textPrimary)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(palette.cardBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(palette.border, lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(ShortcutTooltipFormatter.tooltip(String(localized: "View in Terminal"), shortcut: "⇧⌘E"))
            .commandShortcutOverlayBadge(
                "⇧⌘E",
                style: .accent,
                alignment: .bottomTrailing,
                compact: true,
                offset: CGSize(width: 0, height: 7)
            )
            .accessibilityIdentifier("agent-detail-open-terminal-button")
        }
    }

    @ViewBuilder
    private var closeHeaderButton: some View {
        if onClose != nil {
            Button(action: { triggerCloseDrawer() }) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(palette.hoverBg.opacity(0.6))
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(
                closeButtonTooltip
                    ?? (allowsEscapeToClose
                        ? ShortcutTooltipFormatter.tooltip(String(localized: "Close"), shortcut: "Esc")
                        : String(localized: "Close"))
            )
            .commandShortcutOverlayBadge(
                !allowsEscapeToClose
                    ? ShortcutTooltipFormatter.shortcutDisplay(
                        forGhosttyAction: "close_surface",
                        fallback: "⌘W"
                    )
                    : nil,
                style: .overlay,
                alignment: .bottom,
                compact: true,
                offset: CGSize(width: 0, height: 7)
            )
            .accessibilityIdentifier("agent-detail-close-button")
        }
    }

    private var searchToolbar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textSecondary)

                TextField("Search preview", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textPrimary)
                    .focused($isSearchFieldFocused)
                    .autoFocusOnAppear($isSearchFieldFocused, trigger: searchFocusTrigger)
                    .onSubmit { selectNextSearchMatch() }
                    .layoutPriority(1)

                AgentSearchOptionButton(
                    label: "Aa",
                    tooltip: "Match Case",
                    isEnabled: $searchOptions.matchCase
                )
                AgentSearchOptionButton(
                    label: "ab",
                    tooltip: "Match Whole Word",
                    showsWholeWordBracket: true,
                    isEnabled: $searchOptions.matchWholeWord
                )
                AgentSearchOptionButton(
                    label: ".*",
                    tooltip: "Use Regular Expression",
                    isEnabled: $searchOptions.useRegularExpression
                )

                if hasSearchQuery, searchError == nil {
                    if nativeSearchMatchCount > 0 {
                        Text(verbatim: "\(activeSearchPosition) / \(nativeSearchMatchCount)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                            .frame(minWidth: 52, alignment: .trailing)
                    } else {
                        Text("No results")
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.textSecondary)
                    }
                }

                Button(action: selectPreviousSearchMatch) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .disabled(nativeSearchMatchCount == 0)
                .help(ShortcutTooltipFormatter.tooltip(String(localized: "Previous Match"), shortcut: "⇧⌘G"))
                .commandShortcutOverlayBadge(
                    "⇧⌘G",
                    style: .overlay,
                    alignment: .top,
                    compact: true,
                    offset: CGSize(width: 0, height: -14),
                    isEnabled: nativeSearchMatchCount > 0
                )

                Button(action: selectNextSearchMatch) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .disabled(nativeSearchMatchCount == 0)
                .help(ShortcutTooltipFormatter.tooltip(String(localized: "Next Match"), shortcut: "⌘G"))
                .commandShortcutOverlayBadge(
                    "⌘G",
                    style: .overlay,
                    alignment: .top,
                    compact: true,
                    offset: CGSize(width: 0, height: -14),
                    isEnabled: nativeSearchMatchCount > 0
                )

                Button {
                    if hasSearchQuery {
                        searchQuery = ""
                    } else {
                        withAnimation(.easeOut(duration: 0.14)) {
                            isSearchVisible = false
                        }
                    }
                } label: {
                    Image(systemName: hasSearchQuery ? "xmark.circle.fill" : "xmark")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textDim)
                }
                .buttonStyle(.plain)
                .help(
                    hasSearchQuery
                        ? String(localized: "Clear Search")
                        : ((onClose != nil || isFullTabCanvas)
                            ? ShortcutTooltipFormatter.tooltip(String(localized: "Close Search"), shortcut: "Esc")
                            : String(localized: "Close Search"))
                )
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(palette.cardBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        searchError == nil
                            ? palette.border
                            : Color.red.opacity(0.8),
                        lineWidth: 1
                    )
            )

            if let searchError {
                Text(searchError)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 4)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(palette.headerBg)
    }

    @ViewBuilder
    private var content: some View {
        if unsupportedFormat {
            emptyState(
                icon: "lock.doc",
                title: "This session format cannot be previewed",
                detail: "The transcript store is not supported yet."
            )
        } else if loading && effectiveConversationTurns.isEmpty {
            VStack {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if effectiveConversationTurns.isEmpty {
            if isBootstrapping {
                VStack(spacing: 12) {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Text(
                        String(
                            format: String(localized: "Starting %@…"),
                            activeRecord.source.displayName
                        )
                    )
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    if let prompt = pendingInitialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !prompt.isEmpty {
                        Text(prompt)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(3)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(palette.cardBg)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(palette.border, lineWidth: 1)
                            )
                            .frame(maxWidth: 460)
                    } else {
                        Text(String(localized: "Launching in the background terminal…"))
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textSecondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if liveState != nil {
                emptyState(
                    icon: "sparkles",
                    title: LocalizedStringKey(
                        String(format: String(localized: "Ready in %@"), activeRecord.source.displayName)
                    ),
                    detail: "Send a message below to start this visual Agent session."
                )
            } else {
                emptyState(
                    icon: "bubble.left.and.bubble.right",
                    title: "No conversation content",
                    detail: "No user or agent messages were found in this transcript."
                )
            }
        } else {
            let allTurns = effectiveConversationTurns
            let hiddenCount = max(0, allTurns.count - visibleTurnLimit)
            let turns = displayedTurns
            let resolvedTurnChecklists = AgentSessionConversationBuilder.resolveTurnChecklists(
                turns: allTurns,
                checklists: detail.checklists,
                fallbackChecklist: detail.checklist
            )
            let steerableIDs = steerableTerminalQueuedTurnIDs
            let convDoc = AgentSessionConversationBuilder.buildDocument(
                turns: turns,
                hiddenTurnCount: hiddenCount,
                isLoadingEarlierTurns: isLoadingEarlierTurns,
                isSessionRunning: effectiveIsSessionRunning,
                isSessionWaitingAttention: isActiveSessionWaitingAttention,
                workingDirectory: workingDirectory,
                palette: palette,
                expansionState: expansionState,
                copiedPromptTurnID: copiedPromptTurnID,
                materializedImageURLs: materializedImageURLs,
                runningStatusText: (isBootstrapping && !optimisticTurns.isEmpty)
                    ? String(
                        format: String(localized: "Starting %@…"),
                        activeRecord.source.displayName
                    )
                    : nil,
                waitingAttentionDetail: liveState?.waitingDetail,
                hasLiveComposer: selectedSubagentID == nil && liveState != nil,
                turnSubagentRuns: turnSubagentRuns,
                turnChecklists: resolvedTurnChecklists,
                steerableTurnIDs: steerableIDs,
                steerButtonLabel: String(localized: "Steer now"),
                streamReveal: responseRevealController
            )
            let activeMatchIdx: Int? = (hasSearchQuery && searchError == nil && nativeSearchMatchCount > 0)
                ? min(activeSearchMatchIndex, max(0, nativeSearchMatchCount - 1))
                : nil
            WincConversationView(
                document: convDoc,
                documentRevision: conversationDocRevision,
                isDark: palette.isDark,
                fontSize: 13.5,
                searchQuery: trimmedSearchQuery,
                searchOptions: searchOptions,
                activeSearchMatchIndex: activeMatchIdx,
                searchScrollToken: searchScrollToken,
                scrollToBottomToken: scrollToBottomTrigger,
                scrollToTurnID: scrollToTurnID,
                scrollToTurnToken: scrollToTurnToken,
                initialScrollToBottom: !hasSearchQuery && scrollToTurnID == nil && pendingInitialScrollTurnID == nil,
                isPinnedToBottom: followBox.state.isPinnedToBottom || followBox.state.isProgrammaticScrollInFlight,
                preserveAnchorOnPrepend: preserveAnchorOnNextUpdate,
                inlineChecklist: nil,
                onScrollMetricsChange: { metrics in
                    handleConversationScrollMetrics(metrics)
                },
                onActiveTurnIndexChange: { idx in
                    reviewBox.setActiveRenderedIndex(idx)
                },
                onSearchStateChange: { count, hasError in
                    handleNativeSearchState(count: count, hasError: hasError)
                },
                onAction: { action in
                    handleConversationAction(
                        action,
                        turns: turns,
                        turnChecklists: resolvedTurnChecklists
                    )
                },
                contextMenuBuilder: { target, selectedText, selectAll in
                    AgentSessionConversationBuilder.buildContextMenu(
                        target: target,
                        selectedText: selectedText,
                        turns: turns,
                        expansionState: expansionState,
                        workingDirectory: workingDirectory,
                        turnSubagentRuns: turnSubagentRuns,
                        turnChecklists: resolvedTurnChecklists,
                        steerableTurnIDs: steerableIDs,
                        onSelectAll: selectAll,
                        onAction: { action in
                            handleConversationAction(
                                action,
                                turns: turns,
                                turnChecklists: resolvedTurnChecklists
                            )
                        },
                        onCopyLazyToolOutput: { toolID in
                            copyLazyToolOutput(toolID: toolID)
                        },
                        onAskInSideChat: isSideChatAvailable ? { excerpt in
                            sideChatStore.open(
                                sessionKey: sideChatSessionKey,
                                currentMainTurnCount: effectiveConversationTurns.count,
                                quote: excerpt
                            )
                        } : nil
                    )
                }
            )
            .id(selectedSubagentID ?? "__main__")
            .overlay(alignment: .leading) {
                ConversationTurnReviewRailOverlay(
                    box: reviewBox,
                    entries: cachedReviewEntries,
                    renderedCount: turns.count,
                    palette: palette,
                    onSelectTurn: { turnID in
                        jumpToReviewTurn(turnID)
                    },
                    onJumpToTop: {
                        if let firstID = effectiveConversationTurns.first?.id {
                            jumpToReviewTurn(firstID)
                        }
                    },
                    onJumpToBottom: {
                        triggerAnimatedScrollToBottom()
                    },
                    onToggleSearch: {
                        withAnimation(.easeOut(duration: 0.14)) {
                            if isSearchVisible && !hasSearchQuery {
                                isSearchVisible = false
                            } else {
                                isSearchVisible = true
                                searchFocusTrigger &+= 1
                            }
                        }
                    }
                )
            }
            .overlay(alignment: .top) {
                if let copyToastMessage {
                    ConversationCopyToastPill(message: copyToastMessage, palette: palette)
                        .padding(.top, 12)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeOut(duration: 0.16), value: copyToastMessage)
            .overlay(alignment: .bottom) {
                if floatingIndicator != .hidden {
                    AgentTranscriptFloatingPill(
                        indicator: floatingIndicator,
                        isSessionRunning: effectiveIsSessionRunning,
                        palette: palette,
                        onTap: {
                            triggerAnimatedScrollToBottom()
                        }
                    )
                    .padding(.bottom, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(
                .spring(response: 0.26, dampingFraction: 0.84),
                value: floatingIndicator
            )
            .onAppear {
                if !hasAutoScrolledToLatest {
                    hasAutoScrolledToLatest = true
                    if hasSearchQuery || pendingInitialScrollTurnID != nil {
                        followBox.state.unpinForEarlierTurns()
                        syncFloatingIndicator()
                    }
                }
                scheduleVisibleAssetsWarmup()
            }
        }
    }

    private var fullTabSessionEndedBar: some View {
        ConversationColumnAlignedLayout {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                Text(String(localized: "Agent session ended"))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.textSecondary)

                Spacer(minLength: 8)

                if let onOpenTerminal {
                    Button(action: onOpenTerminal) {
                        HStack(spacing: 5) {
                            Image(systemName: "terminal")
                                .font(.system(size: 11, weight: .medium))
                            Text(String(localized: "Open in Terminal"))
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(palette.textPrimary)
                        .padding(.horizontal, 11)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(palette.hoverBg)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(palette.border, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                if let onStartNewSession {
                    Button(action: onStartNewSession) {
                        HStack(spacing: 5) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11, weight: .medium))
                            Text(String(localized: "New Agent Session"))
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(AdeckHighlight.solidFill)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.cardBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(palette.border, lineWidth: 1)
            )
        }
        .padding(.top, 8)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity)
        .background(palette.canvasBg)
    }

    private func errorToastBanner(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.red)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(2)
            Button {
                errorToastTask?.cancel()
                errorToastTask = nil
                withAnimation(.easeOut(duration: 0.16)) {
                    errorToastMessage = nil
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(palette.textDim)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Dismiss"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.red.opacity(palette.isDark ? 0.55 : 0.40), lineWidth: 1)
        )
        .shadow(
            color: Color.black.opacity(palette.isDark ? 0.42 : 0.14),
            radius: 12,
            y: 4
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("agent-session-error-toast")
    }

    private func showErrorToast(_ message: String) {
        errorToastTask?.cancel()
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            errorToastMessage = message
        }
        errorToastTask = Task {
            try? await Task.sleep(for: .seconds(4.0))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                errorToastMessage = nil
            }
        }
    }

    private func handleOptimisticSubmission(_ submission: AgentOptimisticSubmission) -> String? {
        guard selectedSubagentID == nil else { return nil }
        guard AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(
            trimmedText: submission.trimmedText,
            hasAttachments: !submission.attachments.isEmpty
        ) else {
            return nil
        }
        let imageURLs = submission.attachments.compactMap { $0.isImage ? $0.fileURL : nil }
        let pending = AgentOptimisticTurnReconciler.makeOptimisticTurn(
            payload: submission.payload,
            imageURLs: imageURLs,
            baselineTurns: conversationTurns
        )
        for (key, url) in Self.materializedImageEntries(for: pending) {
            materializedImageURLs[key] = url
        }
        optimisticTurns.append(pending)
        cachedReviewEntries = ConversationTurnReviewEntry.entries(from: effectiveConversationTurns)
        followBox.state.beginProgrammaticScrollToBottom()
        syncFloatingIndicator()
        conversationDocRevision &+= 1
        scrollToBottomTrigger &+= 1
        return pending.id
    }

    private func seedInitialOptimisticTurnIfNeeded(_ rawPrompt: String) {
        guard selectedSubagentID == nil,
              conversationTurns.isEmpty,
              !optimisticTurns.contains(where: { $0.id == AgentOptimisticTurnReconciler.initialPromptID }),
              lastOptimisticInitialPrompt != rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
              let initial = Self.makeInitialOptimisticTurn(from: rawPrompt) else {
            return
        }
        lastOptimisticInitialPrompt = initial.rawPayload
        for (key, url) in Self.materializedImageEntries(for: initial) {
            materializedImageURLs[key] = url
        }
        optimisticTurns.insert(initial, at: 0)
        cachedReviewEntries = ConversationTurnReviewEntry.entries(from: effectiveConversationTurns)
        syncFloatingIndicator()
        conversationDocRevision &+= 1
        scrollToBottomTrigger &+= 1
    }

    private func handleInitialPromptSkipped() {
        let unsent = lastOptimisticInitialPrompt
        lastOptimisticInitialPrompt = nil
        if let removed = optimisticTurns.first(where: { $0.id == AgentOptimisticTurnReconciler.initialPromptID }),
           let prompt = removed.turn.prompt {
            for att in prompt.imageAttachments {
                materializedImageURLs.removeValue(
                    forKey: AgentSessionConversationBuilder.imageKey(
                        turnID: removed.turn.id,
                        attachmentID: att.id
                    )
                )
            }
        }
        let beforeCount = optimisticTurns.count
        optimisticTurns.removeAll { $0.id == AgentOptimisticTurnReconciler.initialPromptID }
        if optimisticTurns.count != beforeCount {
            cachedReviewEntries = ConversationTurnReviewEntry.entries(from: effectiveConversationTurns)
            syncFloatingIndicator()
            conversationDocRevision &+= 1
        }
        if let unsent, !unsent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let restored = AgentComposerDraftRestoration.restore(
                originalDraft: unsent,
                originalAttachments: [],
                currentDraft: composerDraft,
                currentAttachments: []
            )
            composerDraft = restored.draftText
            showErrorToast(
                String(localized: "Initial message was not sent — resolve the prompt below, then press Send.")
            )
        }
    }

    private var steerableTerminalQueuedTurnIDs: Set<String> {
        guard selectedSubagentID == nil,
              let liveState,
              liveState.isBusy,
              AgentInteractiveInputPolicyRegistry.policy(for: rootRecord.source.id).supportsTerminalQueuePromote else {
            return []
        }
        return Set(optimisticTurns.compactMap { item in
            (item.isTerminalQueued && !item.isSteered) ? item.id : nil
        })
    }

    private func handleOptimisticTerminalQueued(id: String?) {
        guard let id,
              let idx = optimisticTurns.firstIndex(where: { $0.id == id }) else {
            return
        }
        guard !optimisticTurns[idx].isTerminalQueued else { return }
        optimisticTurns[idx].isTerminalQueued = true
        conversationDocRevision &+= 1
    }

    private func promoteTerminalQueuedPrompt(turnID: String?) {
        guard selectedSubagentID == nil else { return }
        let policy = AgentInteractiveInputPolicyRegistry.policy(for: rootRecord.source.id)
        guard policy.supportsTerminalQueuePromote else { return }

        var succeeded = false
        if let boundSurfaceID = rootRecord.boundLiveSurfaceID {
            let outcome = AdeckHUDManager.shared.promoteTerminalQueue(surfaceID: boundSurfaceID)
            switch outcome {
            case .accepted:
                succeeded = true
            case .rejected(let code) where code == "agent_not_found":
                succeeded = AgentSessionActions.promoteTerminalQueue(
                    agentID: rootRecord.source.id,
                    sessionID: rootRecord.id,
                    liveSurfaceID: boundSurfaceID
                )
            case .rejected(let code):
                if code.hasPrefix("terminal_input_blocked:user_draft_present") {
                    showErrorToast(String(localized: "Unsent draft in terminal — clear it before steering"))
                } else if code.hasPrefix("terminal_input_blocked:") {
                    showErrorToast(String(localized: "Terminal panel is open — close it before steering"))
                }
                return
            }
        } else {
            succeeded = AgentSessionActions.promoteTerminalQueue(
                agentID: rootRecord.source.id,
                sessionID: rootRecord.id,
                liveSurfaceID: nil
            )
        }

        guard succeeded else {
            showErrorToast(String(localized: "Failed to steer queued message"))
            return
        }

        var changed = false
        for idx in optimisticTurns.indices {
            if optimisticTurns[idx].isTerminalQueued && !optimisticTurns[idx].isSteered {
                if turnID == nil || optimisticTurns[idx].id == turnID || policy.busySteer == .altM {
                    optimisticTurns[idx].isTerminalQueued = false
                    optimisticTurns[idx].isSteered = true
                    changed = true
                }
            }
        }
        if changed {
            conversationDocRevision &+= 1
        }
        flashCopyToast(String(localized: "Steered live session"))
        schedulePostSendRefresh()
    }

    private func handleOptimisticDismissal(id: String?) {
        guard let id else { return }
        let beforeCount = optimisticTurns.count
        optimisticTurns.removeAll { $0.id == id }
        if optimisticTurns.count != beforeCount {
            cachedReviewEntries = ConversationTurnReviewEntry.entries(from: effectiveConversationTurns)
            syncFloatingIndicator()
            conversationDocRevision &+= 1
        }
    }

    private func handleOptimisticFailure(id: String?, errorMessage: String) {
        if let id {
            let beforeCount = optimisticTurns.count
            optimisticTurns.removeAll { $0.id == id }
            if optimisticTurns.count != beforeCount {
                cachedReviewEntries = ConversationTurnReviewEntry.entries(from: effectiveConversationTurns)
                syncFloatingIndicator()
                conversationDocRevision &+= 1
            }
        }
        showErrorToast(errorMessage)
    }

    private func jumpToReviewTurn(_ turnID: String) {
        let allTurns = effectiveConversationTurns
        guard let globalIndex = allTurns.firstIndex(where: { $0.id == turnID }) else {
            return
        }
        followBox.state.unpinForEarlierTurns()
        syncFloatingIndicator()

        let hiddenCount = max(0, allTurns.count - visibleTurnLimit)
        if globalIndex < hiddenCount {
            preserveAnchorOnNextUpdate = false
            visibleTurnLimit = max(visibleTurnLimit, allTurns.count - globalIndex + 2)
            conversationDocRevision &+= 1
        }
        scrollToTurnID = turnID
        scrollToTurnToken &+= 1
    }

    private func syncFloatingIndicator() {
        let next = followBox.state.floatingIndicator(
            isSessionRunning: effectiveIsSessionRunning,
            isSearchActive: hasSearchQuery
        )
        if floatingIndicator != next {
            floatingIndicator = next
        }
    }

    private func handleConversationScrollMetrics(_ raw: WincConversationScrollMetrics) {
        if preserveAnchorOnNextUpdate {
            preserveAnchorOnNextUpdate = false
        }
        let metrics = AgentTranscriptScrollMetrics(
            contentHeight: raw.contentHeight,
            visibleMaxY: raw.contentOffsetY + raw.viewportHeight,
            visibleHeight: raw.viewportHeight,
            bottomInset: 0
        )
        followBox.state.updateScrollGeometry(
            metrics,
            hasCompletedInitialScroll: hasAutoScrolledToLatest
        )
        syncFloatingIndicator()
    }

    private func triggerAnimatedScrollToBottom() {
        followBox.state.beginProgrammaticScrollToBottom()
        syncFloatingIndicator()
        programmaticScrollTask?.cancel()
        programmaticScrollTask = Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, isVisible else { return }
            followBox.state.finishProgrammaticScrollGrace()
            syncFloatingIndicator()
            programmaticScrollTask = nil
        }
        scrollToBottomTrigger &+= 1
    }

    private func handleConversationAction(
        _ action: WincConversationAction,
        turns: [AgentConversationTurn],
        turnChecklists: [String: AgentSessionChecklist] = [:]
    ) {
        let turnByID: [String: AgentConversationTurn] = Dictionary(
            uniqueKeysWithValues: turns.map { ($0.id, $0) }
        )

        switch action {
        case .loadEarlier:
            loadMoreEarlierTurns()

        case .togglePromptExpand(let turnID):
            if expansionState.expandedPromptTurnIDs.contains(turnID) {
                expansionState.expandedPromptTurnIDs.remove(turnID)
            } else {
                expansionState.expandedPromptTurnIDs.insert(turnID)
            }

        case .steerPrompt(let turnID):
            promoteTerminalQueuedPrompt(turnID: turnID)

        case .copyPrompt(let turnID):
            guard let prompt = turnByID[turnID]?.prompt else { return }
            let hasImages = prompt.imageAttachments.contains { !$0.isVideo }
            if hasImages {
                markPromptCopied(turnID: turnID)
                Task {
                    let outcome = await AdeckImageClipboard.copyPromptMessage(
                        text: prompt.text,
                        attachments: prompt.imageAttachments
                    )
                    switch outcome {
                    case .promptAndImages:
                        flashCopyToast(String(localized: "Copied prompt & images"))
                    case .singleImage:
                        flashCopyToast(String(localized: "Copied image"))
                    case .imagesOnly:
                        flashCopyToast(String(localized: "Copied images"))
                    case .plainText:
                        flashCopyToast(String(localized: "Copied"))
                    case .nothing:
                        break
                    }
                }
            } else if !prompt.text.isEmpty {
                AgentSessionClipboard.copy(prompt.text)
                markPromptCopied(turnID: turnID)
            }

        case .copyPromptTextOnly(let turnID):
            guard let prompt = turnByID[turnID]?.prompt else { return }
            let clean = AdeckImageClipboard.cleanedPromptText(prompt.text)
            let targetText = clean.isEmpty ? prompt.text : clean
            guard !targetText.isEmpty else { return }
            AgentSessionClipboard.copy(targetText)
            markPromptCopied(turnID: turnID)

        case .copyImage(let turnID, let attachmentID):
            guard let attachment = turnByID[turnID]?.prompt?.imageAttachments.first(where: { $0.id == attachmentID }),
                  !attachment.isVideo else { return }
            Task {
                if await AdeckImageClipboard.copyAttachment(attachment) {
                    flashCopyToast(String(localized: "Copied image"))
                }
            }

        case .openImage(let turnID, let attachmentID):
            guard let promptAttachments = turnByID[turnID]?.prompt?.imageAttachments,
                  let attachment = promptAttachments.first(where: { $0.id == attachmentID }) else { return }
            // Keep videos on the dedicated media opener; preview raster images
            // in-place inside the frosted-glass lightbox without jumping tabs.
            if attachment.isVideo {
                if let fileURL = attachment.fileURL {
                    AgentMarkdownHostActions.presentFilePreview(fileURL)
                } else {
                    openAttachmentInTab(attachment, turnID: turnID)
                }
                return
            }
            let imageAttachments = promptAttachments.filter { !$0.isVideo }
            let lightboxItems = imageAttachments.map { item in
                let key = AgentSessionConversationBuilder.imageKey(turnID: turnID, attachmentID: item.id)
                return ConversationImageLightboxItem(
                    id: "\(turnID):\(item.id)",
                    title: Self.promptImageDisplayName(item),
                    ordinal: item.ordinal,
                    attachment: item,
                    fileURL: item.fileURL,
                    fallbackThumbnailURL: materializedImageURLs[key],
                    supportsAnnotate: true
                )
            }
            let selectedIndex = imageAttachments.firstIndex(where: { $0.id == attachmentID }) ?? 0
            presentImageLightbox(items: lightboxItems, index: selectedIndex)

        case .annotateImage(let turnID, let attachmentID):
            guard let attachment = turnByID[turnID]?.prompt?.imageAttachments.first(where: { $0.id == attachmentID }),
                  !attachment.isVideo else { return }
            Task {
                guard let loaded = await AgentPromptImageThumbnailLoader.thumbnail(
                    for: attachment,
                    maxPixelSize: 2_048
                ) else { return }
                await MainActor.run {
                    presentImageAnnotationWindow(for: loaded.image)
                }
            }

        case .toggleMessageExpand(let turnID, let blockID):
            let isLast = turnByID[turnID].map { turn in
                CodexTurnTimelineBuilder.build(turn: turn).contains { block in
                    if case .assistantMessage(let id, _, _, let last) = block {
                        return id == blockID && last
                    }
                    return false
                }
            } ?? false
            if expansionState.isMessageExpanded(turnID: turnID, blockID: blockID, isLast: isLast) {
                expansionState.expandedMessageBlockIDs.remove(blockID)
                if isLast {
                    expansionState.expandedResponseTurnIDs.remove(turnID)
                }
            } else {
                expansionState.expandedMessageBlockIDs.insert(blockID)
                if isLast {
                    expansionState.expandedResponseTurnIDs.insert(turnID)
                }
            }

        case .toggleToolGroup(let turnID, let groupID):
            if expansionState.isToolGroupExpanded(turnID: turnID, groupID: groupID) {
                expansionState.expandedToolGroupIDs.remove(groupID)
                expansionState.expandedWorkTurnIDs.remove(turnID)
            } else {
                expansionState.expandedToolGroupIDs.insert(groupID)
            }

        case .toggleToolStep(_, let toolID):
            if expansionState.expandedToolIDs.contains(toolID) {
                expansionState.expandedToolIDs.remove(toolID)
            } else {
                expansionState.expandedToolIDs.insert(toolID)
                hydrateToolOutputIfNeeded(toolID: toolID)
            }

        case .openDiff(let turnID, let diffID):
            guard let turn = turnByID[turnID], !turn.mergedDiffs.isEmpty else { return }
            let items = turn.mergedDiffs
            let selected = items.first(where: { $0.id == diffID })?.id ?? items[0].id
            let subsequentByFile = subsequentPatchesByFile(afterTurnID: turnID, in: turns)
            let diffWorkingDirectory = effectiveDiffWorkingDirectory
            let diffRemoteEndpoint = rootRecord.remoteEndpoint
            DiffReviewWindowController.shared.present(
                sourceTitle: String(localized: "Agent code changes"),
                entries: items.map { diff in
                    let key = AgentCodeDiff.normalizedMergeKey(for: diff.filePath)
                    return diff.diffReviewEntry(
                        workingDirectory: diffWorkingDirectory,
                        remoteEndpoint: diffRemoteEndpoint,
                        subsequentPatches: subsequentByFile[key] ?? []
                    )
                },
                selectedID: selected,
                initialSearchQuery: currentSearchRequest?.query ?? "",
                initialSearchOptions: currentSearchRequest?.options ?? AgentSessionSearchOptions(),
                over: NSApp.currentEvent?.window ?? NSApp.keyWindow
            )

        case .toggleDiffCard(let turnID):
            if expansionState.expandedDiffCardTurnIDs.contains(turnID) {
                expansionState.expandedDiffCardTurnIDs.remove(turnID)
            } else {
                expansionState.expandedDiffCardTurnIDs.insert(turnID)
            }

        case .openSubagent(_, let subagentID):
            selectSubagent(subagentID)

        case .openSubagentDiff(_, let subagentID):
            openSubagentDiff(subagentID: subagentID)

        case .openTurnSubagentsDiff(let turnID):
            openTurnSubagentsDiff(turnID: turnID)

        case .toggleSubagentsCard(let turnID):
            if expansionState.expandedSubagentsCardTurnIDs.contains(turnID) {
                expansionState.expandedSubagentsCardTurnIDs.remove(turnID)
            } else {
                expansionState.expandedSubagentsCardTurnIDs.insert(turnID)
            }

        case .toggleChecklistCard(let turnID):
            if let checklist = turnChecklists[turnID] {
                expansionState.toggleChecklistExpanded(turnID: turnID, checklist: checklist)
            }

        case .copyChecklistMarkdown(let turnID):
            if let checklist = turnChecklists[turnID] {
                AgentSessionClipboard.copy(checklist.markdownExport())
                flashCopyToast(String(localized: "Copied"))
            }

        case .copyChecklistStep(let turnID, let stepIndex):
            if let checklist = turnChecklists[turnID],
               checklist.steps.indices.contains(stepIndex) {
                AgentSessionClipboard.copy(checklist.steps[stepIndex].title)
                flashCopyToast(String(localized: "Copied"))
            }

        case .openFile(let path):
            if let resolved = AgentMarkdownFileLinker.resolveExistingFileURL(path, workingDirectory: workingDirectory),
               ConversationImageLightboxItem.isSupportedRasterImageURL(resolved) {
                presentImageLightbox(items: [.fromFileURL(resolved)], index: 0)
            } else {
                AgentMarkdownHostActions.handle(.openFile(path), workingDirectory: workingDirectory)
            }

        case .openURL(let url):
            AgentMarkdownHostActions.handle(.openURL(url), workingDirectory: workingDirectory)

        case .copiedText(let text):
            AgentMarkdownHostActions.handle(.copiedText(text), workingDirectory: workingDirectory)
        }
    }

    private func markPromptCopied(turnID: String) {
        copiedPromptTurnID = turnID
        copiedPromptResetTask?.cancel()
        copiedPromptResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            if copiedPromptTurnID == turnID {
                copiedPromptTurnID = nil
            }
        }
    }

    private func flashCopyToast(_ message: String) {
        copyToastMessage = message
        copyToastResetTask?.cancel()
        copyToastResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1400))
            guard !Task.isCancelled else { return }
            copyToastMessage = nil
        }
    }

    private func presentImageLightbox(
        items: [ConversationImageLightboxItem],
        index: Int
    ) {
        guard let next = ConversationImageLightboxState(items: items, currentIndex: index) else {
            return
        }
        withAnimation(.easeOut(duration: 0.16)) {
            imageLightbox = next
        }
    }

    private func openLightboxItemInTab(_ item: ConversationImageLightboxItem) {
        if let fileURL = item.fileURL {
            AgentMarkdownHostActions.presentFilePreview(fileURL)
            return
        }
        if let attachment = item.attachment {
            openAttachmentInTab(attachment, turnID: nil)
        } else if let fallback = item.fallbackThumbnailURL {
            AgentMarkdownHostActions.presentFilePreview(fallback)
        }
    }

    private func openAttachmentInTab(_ attachment: ConversationImageAttachment, turnID: String?) {
        if let fileURL = attachment.fileURL {
            AgentMarkdownHostActions.presentFilePreview(fileURL)
            return
        }
        if let turnID {
            let key = AgentSessionConversationBuilder.imageKey(turnID: turnID, attachmentID: attachment.id)
            if let url = materializedImageURLs[key] {
                AgentMarkdownHostActions.presentFilePreview(url)
                return
            }
            Task {
                if let url = await AgentPromptImageMaterializer.shared.previewURL(
                    for: attachment,
                    displayName: Self.promptImageDisplayName(attachment)
                ) {
                    materializedImageURLs[key] = url
                    conversationDocRevision &+= 1
                    AgentMarkdownHostActions.presentFilePreview(url)
                }
            }
            return
        }
        Task {
            if let url = await AgentPromptImageMaterializer.shared.previewURL(
                for: attachment,
                displayName: Self.promptImageDisplayName(attachment)
            ) {
                AgentMarkdownHostActions.presentFilePreview(url)
            }
        }
    }

    private func presentImageAnnotationWindow(for image: NSImage) {
        let sheet = ImagePinAnnotationSheet(initialImage: image) { savedURL, annotations in
            let formatted = ImagePinAnnotationPromptFormatter.format(
                imagePath: savedURL.path,
                annotations: annotations
            )
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(formatted, forType: .string)
        }
        let hosting = NSHostingController(rootView: sheet)
        let window = NSWindow(contentViewController: hosting)
        window.title = String(localized: "Annotate Image")
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: 860, height: 560))
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private nonisolated static func promptImageDisplayName(_ attachment: ConversationImageAttachment) -> String {
        switch attachment.source {
        case .file(let url):
            return url.lastPathComponent
        case .embedded:
            let base = String(
                format: String(localized: "Pasted image %lld"),
                Int64(attachment.ordinal)
            )
            guard let ext = attachment.embeddedFileExtension else { return base }
            return "\(base).\(ext)"
        }
    }

    private func scheduleVisibleAssetsWarmup() {
        let turns = displayedTurns
        let baseWorkingDirectory = workingDirectory
        let currentExpansion = expansionState

        // 1. Prewarm Markdown file links off-main-thread for any uncached visible assistant blocks.
        var uncachedMarkdowns: [String] = []
        for turn in turns {
            for block in CodexTurnTimelineBuilder.build(turn: turn) {
                if case .assistantMessage(let blockID, let message, _, let isLast) = block {
                    let isExpanded = currentExpansion.isMessageExpanded(
                        turnID: turn.id,
                        blockID: blockID,
                        isLast: isLast
                    )
                    let isLong = AgentTranscriptDisplay.needsExpansion(
                        message.text,
                        characterCount: message.characterCount,
                        previewLimit: CodexThreadTurnView.responsePreviewLimit,
                        lineLimit: CodexThreadTurnView.responseLineLimit
                    )
                    let text = (!isLong || isExpanded)
                        ? message.text
                        : AgentTranscriptDisplay.preview(
                            message.text,
                            limit: CodexThreadTurnView.responsePreviewLimit,
                            lineLimit: CodexThreadTurnView.responseLineLimit
                        )
                    if !text.isEmpty && AgentMarkdownFileLinker.cachedLinkify(
                        text,
                        workingDirectory: baseWorkingDirectory
                    ) == nil {
                        uncachedMarkdowns.append(text)
                    }
                }
            }
        }
        if !uncachedMarkdowns.isEmpty {
            linkPrewarmTask?.cancel()
            linkPrewarmTask = Task {
                let changed = await Task.detached(priority: .utility) {
                    var anyChanged = false
                    for text in uncachedMarkdowns {
                        if Task.isCancelled { return false }
                        let linked = AgentMarkdownFileLinker.linkify(
                            text,
                            workingDirectory: baseWorkingDirectory
                        )
                        if linked != text {
                            anyChanged = true
                        }
                    }
                    return anyChanged
                }.value
                guard !Task.isCancelled, isVisible else { return }
                if changed {
                    linkifiedRevision &+= 1
                }
            }
        }

        // 2. Materialize any uncached prompt media attachments for thumbnail rendering.
        var missingImages: [(key: String, attachment: ConversationImageAttachment)] = []
        for turn in turns {
            guard let attachments = turn.prompt?.imageAttachments, !attachments.isEmpty else { continue }
            for att in attachments {
                let key = AgentSessionConversationBuilder.imageKey(turnID: turn.id, attachmentID: att.id)
                if materializedImageURLs[key] == nil {
                    missingImages.append((key, att))
                }
            }
        }
        if !missingImages.isEmpty {
            imageMaterializeTask?.cancel()
            imageMaterializeTask = Task {
                var resolved: [String: URL] = [:]
                for item in missingImages {
                    guard !Task.isCancelled else { return }
                    if let url = await AgentPromptImageMaterializer.shared.thumbnailFileURL(
                        for: item.attachment,
                        displayName: Self.promptImageDisplayName(item.attachment)
                    ) {
                        resolved[item.key] = url
                    }
                }
                guard !Task.isCancelled, isVisible, !resolved.isEmpty else { return }
                for (k, v) in resolved {
                    materializedImageURLs[k] = v
                }
                conversationDocRevision &+= 1
            }
        }
    }

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasSearchQuery: Bool {
        !trimmedSearchQuery.isEmpty
    }

    private var currentSearchRequest: AgentSearchRequest? {
        guard hasSearchQuery, searchError == nil else { return nil }
        return AgentSearchRequest(query: trimmedSearchQuery, options: searchOptions)
    }

    private var displayedTurns: [AgentConversationTurn] {
        let allTurns = effectiveConversationTurns
        let hiddenCount = max(0, allTurns.count - visibleTurnLimit)
        return hiddenCount > 0
            ? Array(allTurns.suffix(visibleTurnLimit))
            : allTurns
    }

    private var activeSearchPosition: Int {
        min(activeSearchMatchIndex + 1, nativeSearchMatchCount)
    }

    private var latestAssistantText: String? {
        detail.messages.last(where: { !$0.isUser })?.text
    }

    private var subagentsPanel: some View {
        let totalCount = subagentNodes.reduce(0) { $0 + $1.totalNodeCount }
        let runningCount = subagentNodes.reduce(0) { $0 + $1.runningNodeCount }
        let allSubagentNodes = AgentTurnSubagentCorrelator.flatten(subagentNodes)
        let subagentDiffTotals = allSubagentNodes.reduce((files: 0, additions: 0, deletions: 0)) { acc, node in
            (
                acc.files + node.diffSummary.fileCount,
                acc.additions + node.diffSummary.additions,
                acc.deletions + node.diffSummary.deletions
            )
        }
        let isMainSelected = selectedSubagentID == nil

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isSubagentsPanelExpanded.toggle()
                    }
                } label: {
                    Image(systemName: isSubagentsPanelExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(
                    isSubagentsPanelExpanded
                        ? String(localized: "Hide subagents")
                        : String(localized: "Show subagents")
                )

                Button {
                    selectSubagent(nil)
                } label: {
                    HStack(spacing: 6) {
                        if record.isRunning {
                            Circle()
                                .fill(AdeckHighlight.accent)
                                .frame(width: 6.5, height: 6.5)
                        } else {
                            Circle()
                                .strokeBorder(Color.secondary.opacity(0.75), lineWidth: 1.35)
                                .frame(width: 6.5, height: 6.5)
                        }

                        Text(verbatim: "main")
                            .font(.system(size: 11.5, weight: isMainSelected ? .semibold : .medium, design: .monospaced))
                            .foregroundStyle(isMainSelected ? .primary : .secondary)

                        Spacer(minLength: 4)

                        if runningCount > 0 {
                            Text(String(format: String(localized: "%lld running"), Int64(runningCount)))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(AdeckHighlight.foreground)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(
                                    Capsule().fill(AdeckHighlight.accent.opacity(0.14))
                                )
                        }

                        Text(String(format: String(localized: "%lld subagents"), Int64(totalCount)))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(isMainSelected ? AdeckHighlight.accent.opacity(0.10) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if subagentDiffTotals.files > 0 || subagentDiffTotals.additions > 0 || subagentDiffTotals.deletions > 0 {
                    Button {
                        openSubagentsDiff(
                            nodes: allSubagentNodes.filter(\.diffSummary.hasChanges),
                            title: "\(displayedRecordTitle) · \(String(format: String(localized: "%lld subagents"), Int64(totalCount)))"
                        )
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text("+\(subagentDiffTotals.additions)")
                                .foregroundStyle(palette.diffAdded)
                            Text("−\(subagentDiffTotals.deletions)")
                                .foregroundStyle(palette.diffDeleted)
                        }
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color.secondary.opacity(0.10))
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "View all subagent diffs"))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)

            if isSubagentsPanelExpanded {
                let tree = AgentSubagentTreeView(
                    nodes: subagentNodes,
                    style: .expanded,
                    selectedNodeID: selectedSubagentID,
                    onSelect: { node in
                        guard node.transcriptPath != nil else { return }
                        if selectedSubagentID == node.id {
                            selectSubagent(nil)
                        } else {
                            selectSubagent(node.id)
                        }
                    },
                    onViewDiff: { node in
                        openSubagentDiff(subagentID: node.id)
                    }
                )
                .padding(.leading, 22)
                .padding(.trailing, 12)
                .padding(.bottom, 6)

                if totalCount > 6 {
                    ScrollView {
                        tree
                    }
                    .frame(height: 220)
                } else {
                    tree
                }
            }
        }
        .background(Color.secondary.opacity(0.035))
    }

    private func openSubagentDiff(subagentID: String) {
        guard let node = Self.findSubagent(id: subagentID, in: subagentNodes) else { return }
        let titleParts = [node.displayName, node.displaySummary].filter { !$0.isEmpty }
        let title = titleParts.isEmpty ? node.id : titleParts.joined(separator: " — ")
        openSubagentsDiff(nodes: [node], title: title)
    }

    private func openTurnSubagentsDiff(turnID: String) {
        guard let runs = turnSubagentRuns[turnID], !runs.isEmpty else { return }
        let nodes = runs.compactMap { Self.findSubagent(id: $0.subagentID, in: subagentNodes) }
        guard !nodes.isEmpty else { return }
        let countLabel = nodes.count == 1
            ? String(localized: "1 subagent")
            : String(format: String(localized: "%lld subagents"), Int64(nodes.count))
        let title = displayedRecordTitle.isEmpty
            ? countLabel
            : "\(displayedRecordTitle) · \(countLabel)"
        openSubagentsDiff(nodes: nodes, title: title)
    }

    private var effectiveDiffWorkingDirectory: String? {
        rootRecord.isRemote
            ? (rootRecord.remoteEndpoint?.remotePath ?? workingDirectory)
            : workingDirectory
    }

    private func subsequentPatchesByFile(
        afterTurnID turnID: String,
        in turns: [AgentConversationTurn]
    ) -> [String: [String]] {
        guard let turnIndex = turns.firstIndex(where: { $0.id == turnID }),
              turnIndex + 1 < turns.count else {
            return [:]
        }
        var result: [String: [String]] = [:]
        for laterTurn in turns[(turnIndex + 1)...] {
            for diff in laterTurn.diffs where !diff.patch.isEmpty {
                let key = AgentCodeDiff.normalizedMergeKey(for: diff.filePath)
                result[key, default: []].append(diff.patch)
            }
        }
        return result
    }

    private func openSubagentsDiff(nodes: [AgentSubagentNode], title: String) {
        let fallbackDate = record.lastModified
        let searchQuery = currentSearchRequest?.query ?? ""
        let searchOptions = currentSearchRequest?.options ?? AgentSessionSearchOptions()
        let anchorWindow = NSApp.currentEvent?.window ?? NSApp.keyWindow
        let diffWorkingDirectory = effectiveDiffWorkingDirectory
        let diffRemoteEndpoint = rootRecord.remoteEndpoint
        Task {
            let mergedDiffs = await Task.detached(priority: .userInitiated) {
                AgentSubagentDiffSummaryCache.mergedDiffs(
                    for: nodes,
                    fallbackLastModified: fallbackDate
                )
            }.value
            guard !mergedDiffs.isEmpty, let first = mergedDiffs.first else { return }
            await MainActor.run {
                DiffReviewWindowController.shared.present(
                    sourceTitle: title,
                    entries: mergedDiffs.map {
                        $0.diffReviewEntry(
                            workingDirectory: diffWorkingDirectory,
                            remoteEndpoint: diffRemoteEndpoint
                        )
                    },
                    selectedID: first.id,
                    initialSearchQuery: searchQuery,
                    initialSearchOptions: searchOptions,
                    over: anchorWindow
                )
            }
        }
    }

    private func selectSubagent(_ id: String?) {
        guard selectedSubagentID != id else { return }
        selectedSubagentID = id
        turnSubagentRuns = [:]
        contentSignature = 0
        hasAutoScrolledToLatest = false
        hasCompletedInitialLoad = false
        responseRevealController.finishImmediately()
        followBox.state.resetForNewTranscript()
        syncFloatingIndicator()
        programmaticScrollTask?.cancel()
        programmaticScrollTask = nil
        loadMoreTask?.cancel()
        loadMoreTask = nil
        isLoadingEarlierTurns = false
        visibleTurnLimit = Self.initialTurnBatch
        expansionState = AgentPreviewExpansionState()
        materializedImageURLs = [:]
        copiedPromptTurnID = nil
        copiedPromptResetTask?.cancel()
        copiedPromptResetTask = nil
        copyToastResetTask?.cancel()
        copyToastResetTask = nil
        copyToastMessage = nil
        imageMaterializeTask?.cancel()
        imageMaterializeTask = nil
        linkPrewarmTask?.cancel()
        linkPrewarmTask = nil
        conversationDocRevision &+= 1
        loading = true
        clearSearchState()
        restartTranscriptUpdates()
        requestLoad()
    }

    private static func findSubagent(
        id: String,
        in nodes: [AgentSubagentNode]
    ) -> AgentSubagentNode? {
        for node in nodes {
            if node.id == id { return node }
            if let found = findSubagent(id: id, in: node.children) {
                return found
            }
        }
        return nil
    }

    private func requestLoad() {
        guard isVisible else { return }
        let targetRecord = activeRecord
        if Self.isUnsupportedFormat(targetRecord.transcriptPath) {
            unsupportedFormat = true
            loading = false
            detail = AgentSessionDetail(messages: [], tools: [], diffs: [])
            conversationTurns = []
            cachedReviewEntries = []
            reviewBox.setActiveRenderedIndex(nil)
            conversationTurnNumbers = [:]
            precomputedSessionDiffStats = (0, 0, 0)
            contentSignature = 0
            clearSearchState()
            return
        }
        unsupportedFormat = false

        loadGeneration &+= 1
        guard loadTask == nil else {
            loadPending = true
            return
        }
        startLoad(generation: loadGeneration)
    }

    private func startLoad(generation: UInt64) {
        let rootRecord = self.rootRecord
        let targetRecord = activeRecord
        let currentSelectedSubagentID = selectedSubagentID
        let liveSubagents = AdeckHUDManager.shared.subagents(forSessionId: rootRecord.id)
        let liveSnapshot = targetRecord.isRemote
            ? AdeckHUDManager.shared.session(forSessionId: targetRecord.id)
            : nil
        let previousSignature = contentSignature
        let existingTurns = conversationTurns
        let previousTurnsByID = Dictionary(
            existingTurns.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let initialVisibleLimit = visibleTurnLimit
        let baseWorkingDirectory = targetRecord.isRemote ? nil : workingDirectory
        let preloadedStream = latestStreamState
        let cachedToolOutputs = lazyLoadedToolOutputs
        struct LoadedTranscript: Sendable {
            let detail: AgentSessionDetail
            let turns: [AgentConversationTurn]
            let turnNumbers: [String: Int]
            let diffStats: (files: Int, additions: Int, deletions: Int)
            let signature: Int
        }
        loadTask = Task {
            let worker = Task.detached(priority: .userInitiated) {
                () async -> (LoadedTranscript?, [AgentSubagentNode], [String: [AgentTurnSubagentRun]])? in
                let nodes = AgentSubagentScanner.subagentTree(
                    for: rootRecord,
                    liveSubagents: liveSubagents
                )
                guard !Task.isCancelled else { return nil }
                let scopedSubagents: [AgentSubagentNode] = if let subID = currentSelectedSubagentID {
                    Self.findSubagent(id: subID, in: nodes)?.children ?? []
                } else {
                    nodes
                }
                let detail = await AgentSessionDetailLoader.loadAsync(
                    record: targetRecord,
                    liveSnapshot: liveSnapshot,
                    includeToolOutput: false,
                    preloadedStream: preloadedStream,
                    lazyLoadedOutputs: cachedToolOutputs
                )
                guard !Task.isCancelled else { return nil }
                let signature = AgentSessionContentSignature.value(for: detail)
                if previousSignature != 0, signature == previousSignature {
                    let runs = AgentTurnSubagentCorrelator.correlate(
                        turns: existingTurns,
                        subagentNodes: scopedSubagents
                    )
                    return (nil, nodes, runs)
                }
                let builtTurns = AgentConversationTurnBuilder.build(detail: detail)
                guard !Task.isCancelled else { return nil }
                // Reuse unchanged turn instances so SwiftUI's AttributeGraph compares
                // identical COW backing pointers in O(1) instead of rescanning megabytes
                // of unchanged tool inputs/outputs on the main thread.
                let turns = builtTurns.map { candidate -> AgentConversationTurn in
                    if let existing = previousTurnsByID[candidate.id],
                       existing.contentFingerprint == candidate.contentFingerprint,
                       existing == candidate {
                        return existing
                    }
                    return candidate
                }
                let runs = AgentTurnSubagentCorrelator.correlate(
                    turns: turns,
                    subagentNodes: scopedSubagents
                )
                let diffStats = Self.computeSessionDiffStats(from: detail.diffs)
                // Pre-warm Markdown file linkification off the main thread for only
                // the visible tail batch so initial rendering hits the O(1) cache.
                Self.prewarmMarkdownLinks(
                    for: Array(turns.suffix(initialVisibleLimit)),
                    workingDirectory: baseWorkingDirectory
                )
                return (
                    LoadedTranscript(
                        detail: detail,
                        turns: turns,
                        turnNumbers: Dictionary(uniqueKeysWithValues: turns.enumerated().map {
                            ($0.element.id, $0.offset + 1)
                        }),
                        diffStats: diffStats,
                        signature: signature
                    ),
                    nodes,
                    runs
                )
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, isVisible else { return }
            loadTask = nil

            // Only publish a generation that has not been superseded. A pending
            // event starts exactly one follow-up read after this one completes.
            if generation == loadGeneration {
                if let result {
                    if result.1 != subagentNodes {
                        subagentNodes = result.1
                    }
                    if result.2 != turnSubagentRuns {
                        turnSubagentRuns = result.2
                    }
                    if let loaded = result.0, loaded.signature != contentSignature {
                        let wasInitialized = hasCompletedInitialLoad
                        let previousEffectiveTurns = effectiveConversationTurns
                        if selectedSubagentID == nil, !optimisticTurns.isEmpty {
                            optimisticTurns = AgentOptimisticTurnReconciler.reconcile(
                                pending: optimisticTurns,
                                with: loaded.turns,
                                isSessionBusy: isActiveSessionRunning || isBootstrapping || pendingInitialPrompt != nil
                            )
                        }
                        let nextEffectiveTurns = (selectedSubagentID == nil && !optimisticTurns.isEmpty)
                            ? loaded.turns + optimisticTurns.map(\.turn)
                            : loaded.turns
                        let delta = wasInitialized
                            ? AgentTranscriptUpdateDelta.compute(
                                previousTurns: previousEffectiveTurns,
                                previousDetail: detail,
                                nextTurns: nextEffectiveTurns,
                                nextDetail: loaded.detail
                            )
                            : .none
                        detail = loaded.detail
                        conversationTurns = loaded.turns
                        cachedReviewEntries = ConversationTurnReviewEntry.entries(from: nextEffectiveTurns)
                        conversationTurnNumbers = loaded.turnNumbers
                        precomputedSessionDiffStats = loaded.diffStats
                        contentSignature = loaded.signature
                        let revealSessionKey: String = {
                            if let surfaceID = activeRecord.boundLiveSurfaceID, selectedSubagentID == nil {
                                return "live:\(surfaceID)"
                            }
                            return "\(activeRecord.id)|\(selectedSubagentID ?? "main")"
                        }()
                        if wasInitialized {
                            responseRevealController.ingestLiveUpdate(
                                turns: nextEffectiveTurns,
                                sessionIdentity: revealSessionKey,
                                expansionState: expansionState,
                                isLiveSession: liveState != nil && selectedSubagentID == nil,
                                isSearchActive: hasSearchQuery
                            ) {
                                conversationDocRevision &+= 1
                            }
                            if let targetTurnID = pendingInitialScrollTurnID {
                                pendingInitialScrollTurnID = nil
                                jumpToReviewTurn(targetTurnID)
                            } else if followBox.state.handleIncomingUpdate(
                                delta,
                                isSearchActive: hasSearchQuery
                            ) {
                                scrollToBottomTrigger &+= 1
                            }
                            syncFloatingIndicator()
                        } else {
                            responseRevealController.reset(
                                seeding: nextEffectiveTurns,
                                sessionIdentity: revealSessionKey,
                                expansionState: expansionState
                            )
                            hasCompletedInitialLoad = true
                            if let targetTurnID = pendingInitialScrollTurnID {
                                pendingInitialScrollTurnID = nil
                                jumpToReviewTurn(targetTurnID)
                            }
                        }
                    } else {
                        if selectedSubagentID == nil, !optimisticTurns.isEmpty {
                            let reconciled = AgentOptimisticTurnReconciler.reconcile(
                                pending: optimisticTurns,
                                with: conversationTurns,
                                isSessionBusy: isActiveSessionRunning || isBootstrapping || pendingInitialPrompt != nil
                            )
                            if reconciled != optimisticTurns {
                                optimisticTurns = reconciled
                                cachedReviewEntries = ConversationTurnReviewEntry.entries(from: effectiveConversationTurns)
                            }
                        }
                        if !hasCompletedInitialLoad {
                            let revealSessionKey: String = {
                                if let surfaceID = activeRecord.boundLiveSurfaceID, selectedSubagentID == nil {
                                    return "live:\(surfaceID)"
                                }
                                return "\(activeRecord.id)|\(selectedSubagentID ?? "main")"
                            }()
                            responseRevealController.reset(
                                seeding: effectiveConversationTurns,
                                sessionIdentity: revealSessionKey,
                                expansionState: expansionState
                            )
                            hasCompletedInitialLoad = true
                            if let targetTurnID = pendingInitialScrollTurnID {
                                pendingInitialScrollTurnID = nil
                                jumpToReviewTurn(targetTurnID)
                            }
                        }
                    }
                }
                if loading { loading = false }
            }
            if loadPending {
                loadPending = false
                startLoad(generation: loadGeneration)
            }
        }
    }

    /// Asynchronously pre-warms file links for the next batch of earlier turns
    /// off the main thread before revealing them in the scroll view.
    private func loadMoreEarlierTurns() {
        guard !isLoadingEarlierTurns else { return }
        let allTurns = conversationTurns
        let currentVisible = visibleTurnLimit
        guard allTurns.count > currentVisible else { return }

        let nextVisible = currentVisible + Self.loadMoreTurnBatch
        let startIndex = max(0, allTurns.count - nextVisible)
        let endIndex = max(0, allTurns.count - currentVisible)
        let newlyRevealed = Array(allTurns[startIndex..<endIndex])
        let baseWorkingDirectory = workingDirectory

        isLoadingEarlierTurns = true
        followBox.state.unpinForEarlierTurns()
        syncFloatingIndicator()
        loadMoreTask?.cancel()
        loadMoreTask = Task {
            let worker = Task.detached(priority: .userInitiated) {
                Self.prewarmMarkdownLinks(
                    for: newlyRevealed,
                    workingDirectory: baseWorkingDirectory
                )
            }
            await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, isVisible else { return }
            preserveAnchorOnNextUpdate = true
            visibleTurnLimit = nextVisible
            isLoadingEarlierTurns = false
            loadMoreTask = nil
        }
    }

    private func resetLoadedTranscriptStateForSessionSwitch(
        keepOptimistic: Bool,
        markInitialLoadComplete: Bool
    ) {
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        loadPending = false
        loadMoreTask?.cancel()
        loadMoreTask = nil
        isLoadingEarlierTurns = false
        loading = !markInitialLoadComplete
        unsupportedFormat = false
        detail = AgentSessionDetail(messages: [], tools: [], diffs: [])
        conversationTurns = []
        if !keepOptimistic {
            optimisticTurns = []
            lastOptimisticInitialPrompt = nil
        }
        subagentNodes = []
        turnSubagentRuns = [:]
        selectedSubagentID = nil
        cachedReviewEntries = ConversationTurnReviewEntry.entries(from: effectiveConversationTurns)
        reviewBox.setActiveRenderedIndex(nil)
        conversationTurnNumbers = [:]
        precomputedSessionDiffStats = (0, 0, 0)
        contentSignature = 0
        hasAutoScrolledToLatest = false
        hasCompletedInitialLoad = markInitialLoadComplete
        followBox.state.resetForNewTranscript()
        syncFloatingIndicator()
        programmaticScrollTask?.cancel()
        programmaticScrollTask = nil
        responseRevealController.finishImmediately()
        visibleTurnLimit = Self.initialTurnBatch
        expansionState = AgentPreviewExpansionState()
        materializedImageURLs = [:]
        imageLightbox = nil
        copiedPromptTurnID = nil
        copiedPromptResetTask?.cancel()
        copiedPromptResetTask = nil
        imageMaterializeTask?.cancel()
        imageMaterializeTask = nil
        linkPrewarmTask?.cancel()
        linkPrewarmTask = nil
        clearSearchState()
        lastLiveActivityStamp = nil
        conversationDocRevision &+= 1
    }

    private func handleLiveConversationReset() {
        let resolvedSurfaceID: String? = {
            if let existing = rootRecord.boundLiveSurfaceID, !existing.isEmpty {
                return existing
            }
            if let liveSurface = AgentSessionActions.liveSurface(
                agentID: rootRecord.source.id,
                sessionID: rootRecord.id,
                liveSurfaceID: nil
            ) {
                return liveSurface.id.uuidString
            }
            return nil
        }()

        if let surfaceID = resolvedSurfaceID {
            if !AdeckHUDManager.shared.isSurfaceConversationCleared(surfaceID) {
                AdeckHUDManager.shared.resetConversationOnSurface(surfaceID)
            }
            observedResetGeneration = AdeckHUDManager.shared.conversationResetGeneration(forSurfaceId: surfaceID)
            let pending = AgentSessionRecord.pendingLiveSurface(
                source: rootRecord.source,
                surfaceID: surfaceID,
                isRemote: rootRecord.isRemote,
                remoteEndpoint: rootRecord.remoteEndpoint
            )
            rootRecord = pending
            resetLoadedTranscriptStateForSessionSwitch(
                keepOptimistic: false,
                markInitialLoadComplete: true
            )
            onLiveSessionRebound?(pending)
            restartTranscriptUpdates()
            refreshLiveSessionState()
            schedulePostSendRefresh()
        } else {
            resetLoadedTranscriptStateForSessionSwitch(
                keepOptimistic: false,
                markInitialLoadComplete: true
            )
            restartTranscriptUpdates()
            refreshLiveSessionState()
            schedulePostSendRefresh()
        }
    }

    private func refreshLiveSessionState() {
        guard isVisible else { return }

        // Synchronize live-surface bindings across initial pending upgrades AND
        // in-place conversation resets/switches (`/clear`, `/new`, `/resume`).
        if let surfaceID = rootRecord.boundLiveSurfaceID, !surfaceID.isEmpty {
            let currentResetGen = AdeckHUDManager.shared.conversationResetGeneration(forSurfaceId: surfaceID)
            let didObserveReset = currentResetGen != observedResetGeneration
            if didObserveReset {
                observedResetGeneration = currentResetGen
            }

            if let hookRecord = AgentSessionActions.liveHookRecord(
                forSurfaceID: surfaceID,
                expectedSource: rootRecord.source
            ) {
                let isSyntheticDowngrade = hookRecord.isSyntheticOSC7501 && !rootRecord.isSyntheticSessionID
                if !isSyntheticDowngrade {
                    let cached = AgentSessionScanner.cachedSession(
                        source: hookRecord.source,
                        sessionID: hookRecord.id
                    )
                    let upgraded = CurrentAgentResolver.displayRecord(
                        live: hookRecord,
                        recorded: cached
                    ) ?? hookRecord
                    if upgraded.id != rootRecord.id
                        || (!upgraded.transcriptPath.isEmpty && upgraded.transcriptPath != rootRecord.transcriptPath) {
                        if !upgraded.isSyntheticSessionID,
                           let liveSurface = AgentSessionActions.liveSurface(
                               agentID: upgraded.source.id,
                               sessionID: upgraded.id,
                               liveSurfaceID: surfaceID
                           ),
                           let controller = liveSurface.window?.windowController as? BaseTerminalController,
                           let pending = controller.pendingVisualAgentLaunch,
                           pending.surfaceID == surfaceID {
                            let remoteHostKey: String? = upgraded.isRemote
                                ? (upgraded.remoteEndpoint?.hostKey ?? upgraded.remoteEndpoint?.displayHost ?? "remote")
                                : nil
                            AgentSessionLaunchProfileStore.shared.save(
                                agentID: upgraded.source.id,
                                sessionID: upgraded.id,
                                permissionMode: pending.initialPermissionMode,
                                launchArguments: pending.initialLaunchArguments,
                                executableOverride: pending.initialExecutableOverride,
                                remoteHostKey: remoteHostKey,
                                mergeWithExisting: true
                            )
                        }
                        let switchedFromRealSession = upgraded.id != rootRecord.id
                            && (!rootRecord.isSyntheticSessionID || didObserveReset)
                        if switchedFromRealSession {
                            resetLoadedTranscriptStateForSessionSwitch(
                                keepOptimistic: false,
                                markInitialLoadComplete: upgraded.transcriptPath.isEmpty
                            )
                        }
                        let rebound = upgraded.withLiveSurfaceID(surfaceID)
                        rootRecord = rebound
                        onLiveSessionRebound?(rebound)
                        restartTranscriptUpdates()
                        requestLoad()
                    } else if didObserveReset {
                        // In-place reset on a remote SSH session keeping the same hook key.
                        resetLoadedTranscriptStateForSessionSwitch(
                            keepOptimistic: false,
                            markInitialLoadComplete: upgraded.transcriptPath.isEmpty
                        )
                        restartTranscriptUpdates()
                        requestLoad()
                    }
                }
            } else if (didObserveReset || AdeckHUDManager.shared.isSurfaceConversationCleared(surfaceID)),
                      !rootRecord.isSyntheticSessionID {
                let pending = AgentSessionRecord.pendingLiveSurface(
                    source: rootRecord.source,
                    surfaceID: surfaceID,
                    isRemote: rootRecord.isRemote,
                    remoteEndpoint: rootRecord.remoteEndpoint
                )
                rootRecord = pending
                resetLoadedTranscriptStateForSessionSwitch(
                    keepOptimistic: false,
                    markInitialLoadComplete: true
                )
                onLiveSessionRebound?(pending)
                restartTranscriptUpdates()
            } else if !rootRecord.isSyntheticSessionID,
                      rootRecord.transcriptPath.isEmpty,
                      let cached = AgentSessionScanner.cachedSession(
                          source: rootRecord.source,
                          sessionID: rootRecord.id
                      ),
                      !cached.transcriptPath.isEmpty {
                let rebound = cached.withLiveSurfaceID(rootRecord.boundLiveSurfaceID, isRunning: rootRecord.isRunning)
                rootRecord = rebound
                onLiveSessionRebound?(rebound)
                restartTranscriptUpdates()
                requestLoad()
            }
        } else if rootRecord.transcriptPath.isEmpty,
                  !rootRecord.isSyntheticSessionID,
                  let cached = AgentSessionScanner.cachedSession(
                      source: rootRecord.source,
                      sessionID: rootRecord.id
                  ),
                  !cached.transcriptPath.isEmpty {
            rootRecord = cached.withLiveSurfaceID(rootRecord.boundLiveSurfaceID, isRunning: rootRecord.isRunning)
            restartTranscriptUpdates()
            requestLoad()
        }

        if let match = AgentSessionActions.liveSessionMatch(
            agentID: rootRecord.source.id,
            sessionID: rootRecord.id,
            liveSurfaceID: rootRecord.boundLiveSurfaceID
        ) {
            let waitingDetail: String? = (match.snapshot.status == .waitingApproval || match.snapshot.status == .waitingQuestion)
                ? (match.snapshot.toolDescription ?? match.snapshot.currentTool)
                : nil
            let next = AgentDrawerLiveState(
                status: match.snapshot.status,
                liveModel: match.snapshot.model,
                permissionMode: match.snapshot.permissionMode,
                waitingDetail: waitingDetail
            )
            if liveState != next {
                liveState = next
            }
            let stamp = AgentLiveActivityStamp(
                status: match.snapshot.status,
                lastActivity: match.snapshot.lastActivity,
                lastUserPrompt: match.snapshot.lastUserPrompt,
                totalToolCallCount: match.snapshot.totalToolCallCount
            )
            if let previousStamp = lastLiveActivityStamp, previousStamp != stamp {
                lastLiveActivityStamp = stamp
                if selectedSubagentID == nil {
                    reloadCoalescer?.request()
                }
            } else if lastLiveActivityStamp == nil {
                lastLiveActivityStamp = stamp
            }
        } else if liveState != nil {
            liveState = nil
            lastLiveActivityStamp = nil
        }
    }

    private func schedulePostSendRefresh() {
        postSendRefreshTask?.cancel()
        postSendRefreshTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, isVisible else { return }
            refreshLiveSessionState()
            requestLoad()
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, isVisible else { return }
            refreshLiveSessionState()
            requestLoad()
        }
    }

    private nonisolated static func prewarmMarkdownLinks(
        for turns: [AgentConversationTurn],
        workingDirectory: String?
    ) {
        for turn in turns {
            guard !Task.isCancelled else { return }
            if let finalResponse = turn.responses.last {
                let preview = AgentTranscriptDisplay.preview(
                    finalResponse.text,
                    limit: CodexThreadTurnView.responsePreviewLimit,
                    lineLimit: CodexThreadTurnView.responseLineLimit,
                    focusing: nil
                )
                _ = AgentMarkdownFileLinker.linkify(
                    preview,
                    workingDirectory: workingDirectory
                )
            }
        }
    }

    private func handleSearchInputChanged() {
        let query = trimmedSearchQuery
        guard !query.isEmpty else {
            clearSearchState()
            return
        }
        do {
            _ = try AgentSessionSearchPattern(query: query, options: searchOptions)
            searchError = nil
        } catch {
            nativeSearchMatchCount = 0
            activeSearchMatchIndex = 0
            lastAutoScrolledSearchRequest = nil
            searchError = String(localized: "Invalid regular expression")
        }
    }

    private func handleNativeSearchState(count: Int, hasError: Bool) {
        let query = trimmedSearchQuery
        guard !query.isEmpty else {
            clearSearchState()
            return
        }
        if hasError {
            nativeSearchMatchCount = 0
            activeSearchMatchIndex = 0
            lastAutoScrolledSearchRequest = nil
            searchError = String(localized: "Invalid regular expression")
            return
        }
        searchError = nil
        nativeSearchMatchCount = count
        let request = AgentSearchRequest(query: query, options: searchOptions)
        if count > 0 {
            if lastAutoScrolledSearchRequest != request {
                lastAutoScrolledSearchRequest = request
                activeSearchMatchIndex = 0
                followBox.state.unpinForEarlierTurns()
                syncFloatingIndicator()
                searchScrollToken &+= 1
            } else {
                activeSearchMatchIndex = min(activeSearchMatchIndex, count - 1)
            }
        } else {
            activeSearchMatchIndex = 0
        }
    }

    private func clearSearchState() {
        nativeSearchMatchCount = 0
        activeSearchMatchIndex = 0
        lastAutoScrolledSearchRequest = nil
        searchError = nil
    }

    private func selectPreviousSearchMatch() {
        guard nativeSearchMatchCount > 0 else { return }
        followBox.state.unpinForEarlierTurns()
        syncFloatingIndicator()
        activeSearchMatchIndex = (activeSearchMatchIndex + nativeSearchMatchCount - 1)
            % nativeSearchMatchCount
        searchScrollToken &+= 1
    }

    private func selectNextSearchMatch() {
        guard nativeSearchMatchCount > 0 else { return }
        followBox.state.unpinForEarlierTurns()
        syncFloatingIndicator()
        activeSearchMatchIndex = (activeSearchMatchIndex + 1) % nativeSearchMatchCount
        searchScrollToken &+= 1
    }

    /// Lazily fetches a single tool's full output from AdeckDaemon when an
    /// initially collapsed tool step (`include_tool_output=false`) is expanded.
    private func hydrateToolOutputIfNeeded(toolID: String) {
        guard !activeRecord.isRemote,
              !activeRecord.transcriptPath.isEmpty,
              lazyLoadedToolOutputs[toolID] == nil,
              lazyToolFetchTasks[toolID] == nil else { return }
        guard let existing = detail.tools.first(where: { $0.id == toolID }),
              existing.output == nil,
              existing.hasOutput else { return }

        let agentID = activeRecord.source.id
        let path = activeRecord.transcriptPath
        lazyToolFetchTasks[toolID] = Task {
            defer { lazyToolFetchTasks.removeValue(forKey: toolID) }
            guard let fetched = try? await AdeckDaemonAgentClient.shared.fetchToolOutput(
                agentID: agentID,
                path: path,
                toolID: toolID
            ),
            !Task.isCancelled,
            isVisible,
            activeRecord.transcriptPath == path,
            let output = fetched.output else { return }

            lazyLoadedToolOutputs[toolID] = output
            applyLazyToolOutput(toolID: toolID, output: output)
        }
    }

    private func copyLazyToolOutput(toolID: String) {
        if let existing = detail.tools.first(where: { $0.id == toolID })?.output,
           !existing.isEmpty {
            AgentSessionClipboard.copy(existing)
            return
        }
        if let cached = lazyLoadedToolOutputs[toolID], !cached.isEmpty {
            AgentSessionClipboard.copy(cached)
            return
        }
        guard !activeRecord.isRemote, !activeRecord.transcriptPath.isEmpty else { return }
        let agentID = activeRecord.source.id
        let path = activeRecord.transcriptPath
        Task {
            guard let fetched = try? await AdeckDaemonAgentClient.shared.fetchToolOutput(
                agentID: agentID,
                path: path,
                toolID: toolID
            ),
            let output = fetched.output,
            !output.isEmpty else { return }
            AgentSessionClipboard.copy(output)
            if activeRecord.transcriptPath == path {
                lazyLoadedToolOutputs[toolID] = output
                applyLazyToolOutput(toolID: toolID, output: output)
            }
        }
    }

    private func applyLazyToolOutput(toolID: String, output: String) {
        var updatedTools = detail.tools
        guard let idx = updatedTools.firstIndex(where: { $0.id == toolID }) else { return }
        let current = updatedTools[idx]
        updatedTools[idx] = AgentToolUse(
            id: current.id,
            name: current.name,
            input: current.input,
            output: output,
            hasOutput: true,
            status: current.status,
            turnID: current.turnID,
            timestamp: current.timestamp
        )
        let updatedDetail = AgentSessionDetail(
            messages: detail.messages,
            tools: updatedTools,
            diffs: detail.diffs,
            tokenUsage: detail.tokenUsage,
            turnTimings: detail.turnTimings
        )
        detail = updatedDetail
        conversationTurns = AgentConversationTurnBuilder.build(detail: updatedDetail)
        conversationDocRevision &+= 1
    }

    private func startFallbackTranscriptWatcher(targetPath: String) {
        guard transcriptWatcher == nil, !Self.isUnsupportedFormat(targetPath) else { return }
        let coalescer = AdeckCore.BoundedEventCoalescer(
            throttle: .milliseconds(400),
            maximumLatency: .milliseconds(1200)
        ) { requestLoad() }
        reloadCoalescer = coalescer
        var extraDirs: [String] = []
        if let subDir = AgentSubagentScanner.watchedSubagentDirectory(for: rootRecord) {
            extraDirs.append(subDir)
        }
        transcriptWatcher = AgentSessionTranscriptWatcher(
            transcriptPath: targetPath,
            extraWatchedDirectories: extraDirs
        ) { coalescer.request() }
    }

    private func stopFallbackTranscriptWatcher() {
        reloadCoalescer?.cancel()
        reloadCoalescer = nil
        transcriptWatcher?.stop()
        transcriptWatcher = nil
    }

    private func startTranscriptUpdates() {
        let targetPath = activeRecord.transcriptPath
        guard !targetPath.isEmpty else { return }
        if activeRecord.isRemote {
            guard !Self.isUnsupportedFormat(targetPath),
                  reloadCoalescer == nil else { return }
            // Never register FSEvents on a remote Linux path (which triggers
            // macOS TCC network-volume prompts); instead coalesce reloads from
            // incoming AdeckHUD remote hook notifications.
            reloadCoalescer = AdeckCore.BoundedEventCoalescer(
                throttle: .milliseconds(1000),
                maximumLatency: .milliseconds(2500)
            ) { requestLoad() }
            return
        }

        // Primary local push path: subscribe to AdeckDaemon's deduplicated
        // server-side watcher SSE stream (`GET /v1/agent-core/session/stream`),
        // merging incremental deltas in memory and falling back to FSEvents
        // only when the daemon stream is temporarily unavailable.
        guard sessionStreamTask == nil else { return }
        let agentID = activeRecord.source.id
        let subagentDir = AgentSubagentScanner.watchedSubagentDirectory(for: rootRecord)
        sessionStreamTask = Task {
            var retryDelayMs = 1_000
            while !Task.isCancelled && isVisible {
                var receivedAny = false
                do {
                    let stream = AdeckDaemonAgentClient.shared.streamSessionUpdates(
                        agentID: agentID,
                        path: targetPath,
                        subagentDirectory: subagentDir,
                        includeToolOutput: false
                    )
                    for try await event in stream {
                        if Task.isCancelled || !isVisible { break }
                        if !receivedAny {
                            receivedAny = true
                            retryDelayMs = 1_000
                            stopFallbackTranscriptWatcher()
                        }
                        var nextState = latestStreamState?.transcriptPath == targetPath
                            ? latestStreamState!
                            : AgentSessionDetailLoader.PreloadedStreamState(
                                transcriptPath: targetPath,
                                revision: 0,
                                tools: [],
                                diffs: [],
                                usage: nil,
                                checklist: nil
                            )
                        let previousRevision = nextState.revision
                        nextState.apply(event: event)
                        latestStreamState = nextState
                        if event.isDelta || event.subagentsChanged || previousRevision != nextState.revision {
                            requestLoad()
                        }
                    }
                } catch is CancellationError {
                    break
                } catch {
                    // Daemon temporarily unavailable: activate FSEvents fallback until reconnect.
                    startFallbackTranscriptWatcher(targetPath: targetPath)
                }
                guard !Task.isCancelled && isVisible else { break }
                if !receivedAny {
                    startFallbackTranscriptWatcher(targetPath: targetPath)
                }
                try? await Task.sleep(for: .milliseconds(retryDelayMs))
                retryDelayMs = min(5_000, retryDelayMs * 2)
            }
        }
    }

    private func restartTranscriptUpdates() {
        sessionStreamTask?.cancel()
        sessionStreamTask = nil
        latestStreamState = nil
        for task in lazyToolFetchTasks.values {
            task.cancel()
        }
        lazyToolFetchTasks.removeAll()
        lazyLoadedToolOutputs.removeAll()
        stopFallbackTranscriptWatcher()
        startTranscriptUpdates()
    }

    private static func isUnsupportedFormat(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.hasSuffix(".db")
            || lower.hasSuffix(".db-wal")
            || lower.hasSuffix(".db-shm")
    }

    private func emptyState(icon: String, title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        VStack(spacing: 9) {
            Spacer()
            Image(systemName: icon)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

enum AgentConversationSearch {
    static func document(for messages: [ConversationMessage]) -> String {
        let turns = AgentConversationTurnBuilder.build(detail: AgentSessionDetail(
            messages: messages,
            tools: [],
            diffs: []
        ))
        return turns.map(searchableText(for:)).joined(separator: "\n")
    }

    static func document(for detail: AgentSessionDetail) -> String {
        AgentConversationTurnBuilder.build(detail: detail)
            .map(searchableText(for:))
            .joined(separator: "\n")
    }

    private static func searchableText(for turn: AgentConversationTurn) -> String {
        var parts: [String] = []
        if let prompt = turn.prompt {
            parts.append(prompt.text)
        }
        parts.append(contentsOf: turn.responses.map(\.text))
        for tool in turn.tools {
            parts.append(tool.name)
            parts.append(tool.input)
            if let output = tool.output {
                parts.append(output)
            }
        }
        for diff in turn.diffs {
            parts.append(diff.filePath)
            parts.append(diff.patch)
        }
        return parts.joined(separator: "\n")
    }
}

enum AgentSessionClipboard {
    static func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    static func fullText(_ messages: [ConversationMessage]) -> String {
        messages.map { message in
            let role = message.isUser
                ? String(localized: "User")
                : String(localized: "Agent")
            return "\(role):\n\(message.text)"
        }
        .joined(separator: "\n\n")
    }
}

/// Non-intrusive top-center confirmation pill shown briefly when copying an image
/// or whole prompt+images bundle from a conversation surface.
struct ConversationCopyToastPill: View {
    let message: String
    let palette: CodexThreadPalette

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.green)
            Text(message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.textPrimary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            Capsule()
                .fill(palette.cardBg.opacity(0.96))
        )
        .overlay(
            Capsule()
                .stroke(palette.border, lineWidth: 1)
        )
        .shadow(
            color: Color.black.opacity(palette.isDark ? 0.34 : 0.14),
            radius: 10,
            y: 4
        )
    }
}

// MARK: - Codex Desktop Thread Presentation

struct CodexThreadPalette {
    let isDark: Bool
    let canvasBgRGB: UInt32
    let canvasBg: Color
    let headerBg: Color
    let userBubbleBg: Color
    let cardBg: Color
    let cardHeaderBg: Color
    let codeBg: Color
    let hoverBg: Color
    let border: Color
    let rail: Color
    let textPrimary: Color
    let textSecondary: Color
    let textDim: Color
    let diffAdded: Color
    let diffDeleted: Color

    static func forScheme(
        _ scheme: ColorScheme,
        themeBgRGB: UInt32? = nil,
        themeFgRGB: UInt32? = nil
    ) -> Self {
        let isDark = (scheme == .dark)
        let baseRGB = AdeckTerminalTheme.resolvedBackgroundRGB(
            isDark: isDark,
            overrideRGB: themeBgRGB
        )
        let fgRGB = AdeckTerminalTheme.resolvedForegroundRGB(
            isDark: isDark,
            overrideRGB: themeFgRGB
        )
        let luma = AdeckThemeColorMath.luma(baseRGB)

        if isDark {
            let codeRGB = luma < 0.04
                ? AdeckThemeColorMath.mixRGB(baseRGB, 0xFFFFFF, t: 0.03)
                : AdeckThemeColorMath.mixRGB(baseRGB, 0x000000, t: 0.16)
            let cardRGB = AdeckThemeColorMath.mixRGB(baseRGB, 0xFFFFFF, t: 0.042)
            let cardHeaderRGB = AdeckThemeColorMath.mixRGB(baseRGB, 0xFFFFFF, t: 0.068)
            let userBubbleRGB = AdeckThemeColorMath.mixRGB(baseRGB, 0xFFFFFF, t: 0.085)
            let textPrimaryRGB = AdeckThemeColorMath.mixRGB(fgRGB, 0xF2F5FA, t: 0.45)
            let textSecondaryRGB = AdeckThemeColorMath.mixRGB(textPrimaryRGB, baseRGB, t: 0.36)
            let textDimRGB = AdeckThemeColorMath.mixRGB(textPrimaryRGB, baseRGB, t: 0.56)
            let baseColor = AdeckThemeColorMath.color(rgb: baseRGB)
            return Self(
                isDark: true,
                canvasBgRGB: baseRGB,
                canvasBg: baseColor,
                headerBg: baseColor,
                userBubbleBg: AdeckThemeColorMath.color(rgb: userBubbleRGB),
                cardBg: AdeckThemeColorMath.color(rgb: cardRGB),
                cardHeaderBg: AdeckThemeColorMath.color(rgb: cardHeaderRGB),
                codeBg: AdeckThemeColorMath.color(rgb: codeRGB),
                hoverBg: Color.white.opacity(0.06),
                border: Color.white.opacity(0.09),
                rail: Color.white.opacity(0.12),
                textPrimary: AdeckThemeColorMath.color(rgb: textPrimaryRGB),
                textSecondary: AdeckThemeColorMath.color(rgb: textSecondaryRGB),
                textDim: AdeckThemeColorMath.color(rgb: textDimRGB),
                diffAdded: Color(red: 0x4A / 255.0, green: 0xDE / 255.0, blue: 0x80 / 255.0),
                diffDeleted: Color(red: 0xF8 / 255.0, green: 0x71 / 255.0, blue: 0x71 / 255.0)
            )
        } else {
            let isNearWhite = luma > 0.96
            let cardRGB = isNearWhite
                ? AdeckThemeColorMath.mixRGB(baseRGB, 0x000000, t: 0.025)
                : AdeckThemeColorMath.mixRGB(baseRGB, 0xFFFFFF, t: 0.55)
            let cardHeaderRGB = isNearWhite
                ? AdeckThemeColorMath.mixRGB(baseRGB, 0x000000, t: 0.045)
                : AdeckThemeColorMath.mixRGB(baseRGB, 0x000000, t: 0.03)
            let userBubbleRGB = AdeckThemeColorMath.mixRGB(baseRGB, 0x000000, t: 0.055)
            let codeRGB = AdeckThemeColorMath.mixRGB(baseRGB, 0x000000, t: 0.042)
            let textPrimaryRGB = AdeckThemeColorMath.mixRGB(fgRGB, 0x161B22, t: 0.45)
            let textSecondaryRGB = AdeckThemeColorMath.mixRGB(textPrimaryRGB, baseRGB, t: 0.36)
            let textDimRGB = AdeckThemeColorMath.mixRGB(textPrimaryRGB, baseRGB, t: 0.54)
            let baseColor = AdeckThemeColorMath.color(rgb: baseRGB)
            return Self(
                isDark: false,
                canvasBgRGB: baseRGB,
                canvasBg: baseColor,
                headerBg: baseColor,
                userBubbleBg: AdeckThemeColorMath.color(rgb: userBubbleRGB),
                cardBg: AdeckThemeColorMath.color(rgb: cardRGB),
                cardHeaderBg: AdeckThemeColorMath.color(rgb: cardHeaderRGB),
                codeBg: AdeckThemeColorMath.color(rgb: codeRGB),
                hoverBg: Color.black.opacity(0.045),
                border: Color.black.opacity(0.09),
                rail: Color.black.opacity(0.11),
                textPrimary: AdeckThemeColorMath.color(rgb: textPrimaryRGB),
                textSecondary: AdeckThemeColorMath.color(rgb: textSecondaryRGB),
                textDim: AdeckThemeColorMath.color(rgb: textDimRGB),
                diffAdded: Color(red: 0x15 / 255.0, green: 0x80 / 255.0, blue: 0x3D / 255.0),
                diffDeleted: Color(red: 0xDC / 255.0, green: 0x26 / 255.0, blue: 0x26 / 255.0)
            )
        }
    }
}

/// Renders inline Markdown via `WincInlineMarkdownView` while resolving clickable
/// file links asynchronously off the main thread when not already cached.
struct AsyncLinkedWincMarkdownView: View {
    let rawMarkdown: String
    let copyableMarkdown: String
    let baseDirectory: String?
    let isDark: Bool
    let backgroundRGB: UInt32
    let fontSize: Float
    let searchQuery: String
    let searchOptions: AgentSessionSearchOptions
    var activeSearchMatchIndex: Int? = nil
    var searchScrollToken: Int = 0
    var onSearchMatchCountChange: ((Int) -> Void)? = nil
    let onHostAction: (WincEditorHostAction) -> Void

    @State private var asyncLinkedMarkdown: String?
    @State private var asyncLinkedKey: String?

    private var taskKey: String {
        "\(baseDirectory ?? "")\u{0}\(rawMarkdown.count)\u{0}\(rawMarkdown.hashValue)"
    }

    var body: some View {
        let key = taskKey
        let cached = AgentMarkdownFileLinker.cachedLinkify(
            rawMarkdown,
            workingDirectory: baseDirectory
        )
        WincInlineMarkdownView(
            markdown: cached ?? (asyncLinkedKey == key ? (asyncLinkedMarkdown ?? rawMarkdown) : rawMarkdown),
            copyableMarkdown: copyableMarkdown,
            baseDirectory: baseDirectory,
            isDark: isDark,
            backgroundRGB: backgroundRGB,
            fontSize: fontSize,
            searchQuery: searchQuery,
            searchOptions: searchOptions,
            activeSearchMatchIndex: activeSearchMatchIndex,
            searchScrollToken: searchScrollToken,
            onSearchMatchCountChange: onSearchMatchCountChange,
            onHostAction: onHostAction
        )
        .task(id: key) {
            guard cached == nil, !rawMarkdown.isEmpty else { return }
            let text = rawMarkdown
            let dir = baseDirectory
            let linked = await Task.detached(priority: .utility) {
                AgentMarkdownFileLinker.linkify(text, workingDirectory: dir)
            }.value
            guard !Task.isCancelled else { return }
            if linked != text {
                asyncLinkedKey = key
                asyncLinkedMarkdown = linked
            }
        }
    }
}

@MainActor
enum AgentMarkdownHostActions {
    static func handle(_ action: WincEditorHostAction, workingDirectory: String?) {
        switch action {
        case .openFile(let rawPath):
            let extracted = FileLineRange.extractFromPath(rawPath)
            let candidatePath = extracted?.path ?? rawPath
            let lineRange = extracted?.lineRange
            if let url = AgentMarkdownFileLinker.resolveExistingFileURL(
                rawPath,
                workingDirectory: workingDirectory
            ) {
                presentFilePreview(url, lineRange: lineRange)
            } else if let extracted,
                      let url = AgentMarkdownFileLinker.resolveExistingFileURL(
                        extracted.path,
                        workingDirectory: workingDirectory
                      ) {
                presentFilePreview(url, lineRange: extracted.lineRange)
            } else {
                let fallback = URL(fileURLWithPath: candidatePath)
                if FileManager.default.fileExists(atPath: fallback.path(percentEncoded: false)) {
                    presentFilePreview(fallback, lineRange: lineRange)
                }
            }
        case .openURL(let urlString):
            if let url = URL(string: urlString), url.isFileURL {
                let target = UntrustedURL(urlString)
                if case .allow(let resolved) = target.decision {
                    presentFilePreview(resolved, lineRange: target.lineRange)
                }
            } else if let url = URL(string: urlString) {
                NSWorkspace.shared.open(url)
            }
        case .copiedText(let text):
            AgentSessionClipboard.copy(text)
        }
    }

    static func presentFilePreview(_ url: URL, lineRange: FileLineRange? = nil) {
        FilePreviewController.shared.present(
            url: url,
            over: NSApp.currentEvent?.window ?? NSApp.keyWindow,
            fallbackToSystemOpen: true,
            lineRange: lineRange
        )
    }
}

struct CodexThreadTurnView: View {
    let index: Int
    let turn: AgentConversationTurn
    let isLatestTurn: Bool
    let isSessionRunning: Bool
    let isSessionWaitingAttention: Bool
    let workingDirectory: String?
    let palette: CodexThreadPalette
    @Binding var expansionState: AgentPreviewExpansionState
    let searchPattern: AgentSessionSearchPattern?
    let searchRequest: AgentSearchRequest?
    let activeSearchMatch: AgentPreviewSearchMatch?
    let searchScrollToken: Int
    let onResolvedPromptImageOrdinals: (Set<Int>) -> Void
    let onMarkdownMatchCountChange: (String, Int) -> Void

    @State private var isPromptHovered = false
    @State private var copiedPrompt = false
    @State private var promptImageThumbnails: [String: AgentPromptImageThumbnail] = [:]

    nonisolated static let promptPreviewLimit = 900
    nonisolated static let promptLineLimit = 10
    nonisolated static let responsePreviewLimit = 12_000
    nonisolated static let responseLineLimit = 180

    private var isPromptExpanded: Bool {
        expansionState.expandedPromptTurnIDs.contains(turn.id)
    }

    private func togglePromptExpanded() {
        if expansionState.expandedPromptTurnIDs.contains(turn.id) {
            expansionState.expandedPromptTurnIDs.remove(turn.id)
        } else {
            expansionState.expandedPromptTurnIDs.insert(turn.id)
        }
    }

    private func toggleMessageExpanded(blockID: String, isLast: Bool) {
        if expansionState.isMessageExpanded(turnID: turn.id, blockID: blockID, isLast: isLast) {
            expansionState.expandedMessageBlockIDs.remove(blockID)
            if isLast {
                expansionState.expandedResponseTurnIDs.remove(turn.id)
            }
        } else {
            expansionState.expandedMessageBlockIDs.insert(blockID)
            if isLast {
                expansionState.expandedResponseTurnIDs.insert(turn.id)
            }
        }
    }

    private func activeLocalMatchIndex(for targetID: String) -> Int? {
        guard activeSearchMatch?.targetID == targetID else { return nil }
        return activeSearchMatch?.localIndex
    }

    private var isTurnRunning: Bool {
        isLatestTurn && isSessionRunning
    }

    private var isTurnWaitingAttention: Bool {
        isLatestTurn && isSessionWaitingAttention
    }

    var body: some View {
        let timelineBlocks = CodexTurnTimelineBuilder.build(
            turn: turn,
            isTurnRunning: isTurnRunning
        )
        let hasRunningToolGroup = timelineBlocks.contains { block in
            if case .toolGroup(_, _, _, _, let running) = block { return running }
            return false
        }

        VStack(alignment: .leading, spacing: 14) {
            if let prompt = turn.prompt {
                userPromptBubble(prompt)
            }

            ForEach(timelineBlocks) { block in
                switch block {
                case .assistantMessage(let blockID, let message, let ordinal, let isLast):
                    assistantMessageBlockView(
                        blockID: blockID,
                        message: message,
                        ordinal: ordinal,
                        isLast: isLast
                    )

                case .toolGroup(let groupID, _, let tools, let duration, let groupRunning):
                    CodexInlineToolGroupSection(
                        turnID: turn.id,
                        groupID: groupID,
                        tools: tools,
                        duration: duration,
                        isRunning: groupRunning,
                        workingDirectory: workingDirectory,
                        palette: palette,
                        expansionState: $expansionState,
                        searchPattern: searchPattern,
                        activeSearchMatch: activeSearchMatch
                    )
                }
            }

            if isTurnRunning && !hasRunningToolGroup {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                        .frame(width: 12, height: 12)
                    Text("Working...")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                }
                .padding(.vertical, 2)
            } else if isTurnWaitingAttention {
                let pendingQuestions = AgentQuestionToolParser.pendingQuestions(
                    in: turn,
                    isTurnWaitingAttention: true
                )
                if turn.responses.isEmpty || !pendingQuestions.isEmpty {
                    let detail = AgentQuestionToolParser.inlineSummary(for: pendingQuestions)
                    let label = detail.map {
                        String(format: String(localized: "Waiting for input · %@"), $0)
                    } ?? String(localized: "Waiting for input")
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 6.5, height: 6.5)
                        Text(label)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(2)
                    }
                    .padding(.vertical, 2)
                }
            } else if !isTurnRunning && timelineBlocks.isEmpty && turn.diffs.isEmpty {
                Text("No final response recorded")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textDim)
                    .padding(.vertical, 2)
            }

            if !turn.mergedDiffs.isEmpty {
                CodexChangedFilesCard(
                    turnID: turn.id,
                    mergedDiffs: turn.mergedDiffs,
                    workingDirectory: workingDirectory,
                    palette: palette,
                    showAllFiles: $expansionState.containsBinding(
                        \.expandedDiffCardTurnIDs,
                        id: turn.id
                    ),
                    searchPattern: searchPattern,
                    searchRequest: searchRequest,
                    activeSearchMatch: activeSearchMatch
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: promptImageTaskID) {
            await loadPromptImageThumbnails()
        }
    }

    private var promptImageTaskID: String {
        guard let prompt = turn.prompt else { return "none" }
        return ([prompt.id.uuidString] + prompt.imageAttachments.map(\.id)).joined(separator: "|")
    }

    private func loadPromptImageThumbnails() async {
        let taskID = promptImageTaskID
        promptImageThumbnails = [:]
        onResolvedPromptImageOrdinals([])
        guard let attachments = turn.prompt?.imageAttachments, !attachments.isEmpty else { return }

        let loaded = await withTaskGroup(
            of: (String, AgentPromptImageThumbnail)?.self,
            returning: [String: AgentPromptImageThumbnail].self
        ) { group in
            for attachment in attachments {
                group.addTask {
                    guard let thumbnail = await AgentPromptImageThumbnailLoader.thumbnail(
                        for: attachment
                    ) else { return nil }
                    return (attachment.id, thumbnail)
                }
            }

            var result: [String: AgentPromptImageThumbnail] = [:]
            for await item in group {
                guard !Task.isCancelled, let (id, thumbnail) = item else { continue }
                result[id] = thumbnail
            }
            return result
        }

        guard !Task.isCancelled, taskID == promptImageTaskID else { return }
        promptImageThumbnails = loaded
        let resolvedOrdinals = Set(attachments.compactMap { attachment in
            loaded[attachment.id] == nil ? nil : attachment.ordinal
        })
        onResolvedPromptImageOrdinals(resolvedOrdinals)
    }

    private func userPromptBubble(_ prompt: ConversationMessage) -> some View {
        let extractedFiles = AgentComposerPromptFileExtractor.extract(from: prompt.text)
        let resolvedOrdinals = Set(prompt.imageAttachments.compactMap { attachment in
            promptImageThumbnails[attachment.id] == nil ? nil : attachment.ordinal
        })
        let presentationText = AgentPromptImagePresentation.displayText(
            extractedFiles.cleanedText,
            resolvedOrdinals: resolvedOrdinals,
            attachments: prompt.imageAttachments,
            imageLabel: localizedImageLabel
        )
        let isLong = AgentTranscriptDisplay.needsExpansion(
            presentationText,
            characterCount: presentationText.count,
            previewLimit: Self.promptPreviewLimit,
            lineLimit: Self.promptLineLimit
        )
        let displayText = AgentTranscriptDisplay.preview(
            presentationText,
            limit: isPromptExpanded ? AgentTranscriptDisplay.expandedLimit : Self.promptPreviewLimit,
            lineLimit: isPromptExpanded ? nil : Self.promptLineLimit
        )
        let promptTargetID = AgentPreviewSearchTarget.prompt(turnID: turn.id)
        let availableAttachments = prompt.imageAttachments.filter {
            promptImageThumbnails[$0.id] != nil
        }

        return HStack(spacing: 0) {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 5) {
                VStack(alignment: .leading, spacing: 8) {
                    if !extractedFiles.files.isEmpty {
                        ScrollView(.horizontal) {
                            HStack(spacing: 6) {
                                ForEach(extractedFiles.files) { file in
                                    promptFileChip(file)
                                }
                            }
                        }
                        .scrollIndicators(.hidden)
                    }

                    if !displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(AgentSearchHighlighter.highlightedText(
                            displayText,
                            pattern: searchPattern,
                            activeMatchIndex: activeLocalMatchIndex(for: promptTargetID)
                        ))
                        .font(.system(size: 13))
                        .foregroundStyle(palette.textPrimary)
                        .lineSpacing(3.5)
                        .lineLimit(isPromptExpanded ? nil : Self.promptLineLimit)
                        .textSelection(.enabled)
                    }

                    if !availableAttachments.isEmpty {
                        ScrollView(.horizontal) {
                            HStack(spacing: 8) {
                                ForEach(availableAttachments) { attachment in
                                    if let thumbnail = promptImageThumbnails[attachment.id] {
                                        promptImageButton(attachment, thumbnail: thumbnail)
                                    }
                                }
                            }
                        }
                        .scrollIndicators(.hidden)
                    }

                    if isLong {
                        Button(isPromptExpanded ? LocalizedStringKey("Show Less") : LocalizedStringKey("Show More")) {
                            togglePromptExpanded()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(palette.userBubbleBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(palette.border, lineWidth: 1)
                )
                .frame(maxWidth: 620, alignment: .trailing)
                .id(promptTargetID)
                .contextMenu {
                    let imageCount = prompt.imageAttachments.count { !$0.isVideo }
                    let cleanText = AdeckImageClipboard.cleanedPromptText(prompt.text)
                    if imageCount > 0 {
                        if !cleanText.isEmpty {
                            Button {
                                copyWholePrompt(prompt)
                            } label: {
                                Label(String(localized: "Copy Prompt & Images"), systemImage: "doc.on.doc")
                            }
                            Button {
                                AgentSessionClipboard.copy(cleanText)
                                flashPromptCopied()
                            } label: {
                                Label(String(localized: "Copy Prompt Text Only"), systemImage: "doc.plaintext")
                            }
                        } else {
                            Button {
                                copyWholePrompt(prompt)
                            } label: {
                                Label(
                                    imageCount > 1
                                        ? String(localized: "Copy Images")
                                        : String(localized: "Copy Image"),
                                    systemImage: "doc.on.doc"
                                )
                            }
                        }
                    } else {
                        Button {
                            AgentSessionClipboard.copy(prompt.text)
                            flashPromptCopied()
                        } label: {
                            Label(String(localized: "Copy Prompt"), systemImage: "doc.on.doc")
                        }
                    }
                }

                HStack(spacing: 8) {
                    if let startedAt = turn.startedAt {
                        Text(AgentRelativeTime.string(from: startedAt))
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.textDim)
                    }
                    Button {
                        copyWholePrompt(prompt)
                    } label: {
                        Image(systemName: copiedPrompt ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(copiedPrompt ? palette.diffAdded : palette.textDim)
                    }
                    .buttonStyle(.plain)
                    .help(
                        copiedPrompt
                            ? String(localized: "Copied")
                            : (prompt.imageAttachments.contains(where: { !$0.isVideo })
                                ? String(localized: "Copy Prompt & Images")
                                : String(localized: "Copy"))
                    )
                }
                .padding(.horizontal, 4)
                .opacity((isPromptHovered || copiedPrompt) ? 1 : 0.001)
                .animation(.easeOut(duration: 0.12), value: isPromptHovered)
            }
            .onHover { isPromptHovered = $0 }
        }
    }

    private func localizedImageLabel(_ ordinal: Int) -> String {
        String(
            format: String(localized: "Image %lld"),
            Int64(ordinal)
        )
    }

    private func promptFileChip(_ file: PromptFileAttachment) -> some View {
        let resolvedURL = file.resolvedURL(workingDirectory: workingDirectory)
        let targetPath = resolvedURL?.path(percentEncoded: false) ?? file.rawPath
        return Button {
            if let resolvedURL {
                AgentMarkdownHostActions.presentFilePreview(resolvedURL)
            } else {
                AgentMarkdownHostActions.handle(.openFile(targetPath), workingDirectory: workingDirectory)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: file.isDirectory ? "folder.fill" : "doc.text.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(AdeckHighlight.foreground)
                    .frame(width: 20, height: 20)

                VStack(alignment: .leading, spacing: 1) {
                    Text(file.displayName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if !file.subtitle.isEmpty {
                        Text(file.subtitle)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(palette.textDim)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: 148, alignment: .leading)
            }
            .padding(.leading, 7)
            .padding(.trailing, 9)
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
        .buttonStyle(.plain)
        .help(targetPath)
        .contextMenu {
            Button {
                if let resolvedURL {
                    AgentMarkdownHostActions.presentFilePreview(resolvedURL)
                } else {
                    AgentMarkdownHostActions.handle(.openFile(targetPath), workingDirectory: workingDirectory)
                }
            } label: {
                Label(String(localized: "Preview File"), systemImage: "doc.text.magnifyingglass")
            }
            if let resolvedURL,
               FileManager.default.fileExists(atPath: resolvedURL.path(percentEncoded: false)) {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([resolvedURL])
                } label: {
                    Label(String(localized: "Reveal in Finder"), systemImage: "folder")
                }
            }
            Divider()
            Button {
                AgentSessionClipboard.copy(targetPath)
            } label: {
                Label(String(localized: "Copy Path"), systemImage: "link")
            }
            Button {
                AgentSessionClipboard.copy(file.displayName)
            } label: {
                Label(String(localized: "Copy File Name"), systemImage: "doc.on.doc")
            }
        }
    }

    private func promptImageButton(
        _ attachment: ConversationImageAttachment,
        thumbnail: AgentPromptImageThumbnail
    ) -> some View {
        let shortLabel = attachment.isVideo
            ? String(
                format: String(localized: "Open video %lld"),
                Int64(attachment.ordinal)
            )
            : String(
                format: String(localized: "Open image %lld"),
                Int64(attachment.ordinal)
            )
        let accessibilityLabel = attachment.isVideo
            ? String(
                format: String(localized: "Open video %lld: %@"),
                Int64(attachment.ordinal),
                promptImageDisplayName(attachment)
            )
            : String(
                format: String(localized: "Open image %lld: %@"),
                Int64(attachment.ordinal),
                promptImageDisplayName(attachment)
            )

        return Button {
            openPromptImage(attachment)
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Image(nsImage: thumbnail.image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: 84, height: 64)
                    .clipped()
                    .accessibilityHidden(true)

                Text("#\(attachment.ordinal)")
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.66), in: Capsule())
                    .padding(5)
                    .accessibilityHidden(true)
            }
            .frame(width: 84, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(palette.border, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(shortLabel)
        .accessibilityLabel(accessibilityLabel)
        .contextMenu {
            if attachment.isVideo {
                Button {
                    openPromptImage(attachment)
                } label: {
                    Label(String(localized: "Play Video"), systemImage: "play.circle")
                }
            } else {
                Button {
                    openPromptImage(attachment)
                } label: {
                    Label(String(localized: "Open Image"), systemImage: "eye")
                }
                Button {
                    Task {
                        _ = await AdeckImageClipboard.copyAttachment(attachment)
                    }
                } label: {
                    Label(String(localized: "Copy Image"), systemImage: "doc.on.doc")
                }
                Button {
                    annotatePromptImage(attachment, fallbackImage: thumbnail.image)
                } label: {
                    Label(String(localized: "Annotate Image…"), systemImage: "mappin.and.ellipse")
                }
            }
            if let prompt = turn.prompt,
               prompt.imageAttachments.contains(where: { !$0.isVideo }),
               !AdeckImageClipboard.cleanedPromptText(prompt.text).isEmpty {
                Button {
                    copyWholePrompt(prompt)
                } label: {
                    Label(String(localized: "Copy Prompt & Images"), systemImage: "square.on.square")
                }
            }
            if let fileURL = attachment.fileURL {
                Divider()
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                } label: {
                    Label(String(localized: "Reveal in Finder"), systemImage: "folder")
                }
                Button {
                    AgentSessionClipboard.copy(fileURL.path(percentEncoded: false))
                } label: {
                    Label(String(localized: "Copy Path"), systemImage: "link")
                }
            }
        }
    }

    private func copyWholePrompt(_ prompt: ConversationMessage) {
        flashPromptCopied()
        if prompt.imageAttachments.contains(where: { !$0.isVideo }) {
            Task {
                _ = await AdeckImageClipboard.copyPromptMessage(
                    text: prompt.text,
                    attachments: prompt.imageAttachments
                )
            }
        } else if !prompt.text.isEmpty {
            AgentSessionClipboard.copy(prompt.text)
        }
    }

    private func flashPromptCopied() {
        copiedPrompt = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            copiedPrompt = false
        }
    }

    private func annotatePromptImage(
        _ attachment: ConversationImageAttachment,
        fallbackImage: NSImage
    ) {
        Task {
            let fullImage: NSImage
            if let loaded = await AgentPromptImageThumbnailLoader.thumbnail(
                for: attachment,
                maxPixelSize: 2_048
            ) {
                fullImage = loaded.image
            } else {
                fullImage = fallbackImage
            }
            await MainActor.run {
                let sheet = ImagePinAnnotationSheet(initialImage: fullImage) { savedURL, annotations in
                    let formatted = ImagePinAnnotationPromptFormatter.format(
                        imagePath: savedURL.path,
                        annotations: annotations
                    )
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(formatted, forType: .string)
                }
                let hosting = NSHostingController(rootView: sheet)
                let window = NSWindow(contentViewController: hosting)
                window.title = String(localized: "Annotate Image")
                window.styleMask = [.titled, .closable, .resizable]
                window.setContentSize(NSSize(width: 860, height: 560))
                window.center()
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    private func promptImageDisplayName(_ attachment: ConversationImageAttachment) -> String {
        switch attachment.source {
        case .file(let url):
            return url.lastPathComponent
        case .embedded:
            let base = String(
                format: String(localized: "Pasted image %lld"),
                Int64(attachment.ordinal)
            )
            guard let ext = attachment.embeddedFileExtension else { return base }
            return "\(base).\(ext)"
        }
    }

    private func openPromptImage(_ attachment: ConversationImageAttachment) {
        Task {
            guard await AgentPromptImageThumbnailLoader.thumbnail(for: attachment) != nil,
                  let previewURL = await AgentPromptImageMaterializer.shared.previewURL(
                      for: attachment,
                      displayName: promptImageDisplayName(attachment)
                  ) else {
                promptImageThumbnails.removeValue(forKey: attachment.id)
                let resolvedOrdinals = Set((turn.prompt?.imageAttachments ?? []).compactMap { item in
                    promptImageThumbnails[item.id] == nil ? nil : item.ordinal
                })
                onResolvedPromptImageOrdinals(resolvedOrdinals)
                return
            }
            AgentMarkdownHostActions.presentFilePreview(previewURL)
        }
    }

    private func assistantMessageBlockView(
        blockID: String,
        message: ConversationMessage,
        ordinal: Int,
        isLast: Bool
    ) -> some View {
        let isExpanded = expansionState.isMessageExpanded(
            turnID: turn.id,
            blockID: blockID,
            isLast: isLast
        )
        let isLong = AgentTranscriptDisplay.needsExpansion(
            message.text,
            characterCount: message.characterCount,
            previewLimit: Self.responsePreviewLimit,
            lineLimit: Self.responseLineLimit
        )
        let displayText: String = if !isLong || isExpanded {
            message.text
        } else {
            AgentTranscriptDisplay.preview(
                message.text,
                limit: Self.responsePreviewLimit,
                lineLimit: Self.responseLineLimit
            )
        }
        let targetID = AgentPreviewSearchTarget.assistantMessage(
            turnID: turn.id,
            ordinal: ordinal,
            isLast: isLast
        )

        return VStack(alignment: .leading, spacing: 8) {
            AsyncLinkedWincMarkdownView(
                rawMarkdown: displayText,
                copyableMarkdown: message.text,
                baseDirectory: workingDirectory,
                isDark: palette.isDark,
                backgroundRGB: palette.canvasBgRGB,
                fontSize: 13.5,
                searchQuery: searchRequest?.query ?? "",
                searchOptions: searchRequest?.options ?? AgentSessionSearchOptions(),
                activeSearchMatchIndex: activeLocalMatchIndex(for: targetID),
                searchScrollToken: searchScrollToken,
                onSearchMatchCountChange: { count in
                    onMarkdownMatchCountChange(targetID, count)
                },
                onHostAction: { action in
                    AgentMarkdownHostActions.handle(action, workingDirectory: workingDirectory)
                }
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .id(targetID)

            if isLong {
                Button(isExpanded ? LocalizedStringKey("Show Less") : LocalizedStringKey("Show More")) {
                    toggleMessageExpanded(blockID: blockID, isLast: isLast)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.textSecondary)
            }

            if isLast, let duration = turn.duration, duration >= 0.1 {
                Text(CodexDurationFormatter.format(duration))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(palette.textDim)
                    .opacity(0.65)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

enum CodexDurationFormatter {
    static func format(_ interval: TimeInterval) -> String {
        guard interval.isFinite,
              interval >= 0,
              interval <= 365 * 24 * 60 * 60 else { return "—" }
        let totalTenths = Int((interval * 10).rounded())
        if totalTenths < 600 {
            return String(format: "%.1fs", Double(totalTenths) / 10)
        }
        let totalSeconds = Int(interval.rounded())
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let remainder = totalSeconds % 60
        if hours > 0 {
            return String(format: "%dh %dm", hours, minutes)
        }
        return String(format: "%dm %ds", minutes, remainder)
    }
}

// MARK: - Codex Desktop Collapsible Work / Activity Block

enum CodexToolCategory {
    case thinking
    case command
    case read
    case search
    case edit
    case subagent
    case plan
    case other

    static func classify(_ toolName: String) -> Self {
        if toolName == AgentToolUse.thinkingToolName {
            return .thinking
        }
        let lower = toolName.lowercased()
        if lower == "task" || lower == "agent" || lower == "invoke_subagent" || lower == "spawn_agent" {
            return .subagent
        }
        if lower == "update_steps" || lower.hasSuffix(":update_steps")
            || lower == "update_plan" || lower == "todowrite"
            || lower == "todo_write" || lower == "write_todos"
            || lower == "updatetodostoolcall"
            || lower == "taskcreate" || lower == "taskupdate" {
            return .plan
        }
        if lower == "shell" || lower == "bash" || lower.contains("exec")
            || lower.contains("terminal") || lower.contains("command") || lower == "run" {
            return .command
        }
        if lower == "read" || lower.contains("read_file") || lower.contains("view_file")
            || lower == "cat" || lower == "open_file" {
            return .read
        }
        if lower == "grep" || lower == "glob" || lower.contains("search")
            || lower.contains("find") || lower == "ripgrep" || lower == "rg"
            || lower.contains("list_dir") || lower == "ls" {
            return .search
        }
        if lower == "strreplace" || lower == "write" || lower == "edit"
            || lower == "delete" || lower == "delete_file" || lower == "remove_file"
            || lower.contains("patch") || lower.contains("write_file")
            || lower.contains("write_to_file")
            || lower.contains("edit_file") || lower.contains("replace")
            || lower.contains("notebook") {
            return .edit
        }
        return .other
    }

    var systemImage: String {
        switch self {
        case .thinking: "brain"
        case .command: "terminal"
        case .read: "doc.text"
        case .search: "magnifyingglass"
        case .edit: "pencil"
        case .subagent: "arrow.triangle.branch"
        case .plan: "checklist"
        case .other: "wrench"
        }
    }
}

/// Structured user question parsed from an interactive question tool call
/// (such as Antigravity `ask_question`, Claude Code `AskUserQuestion`, or
/// Codex `request_user_input`).
struct AgentParsedQuestionItem: Equatable, Sendable {
    struct Option: Equatable, Sendable {
        let label: String
        let description: String?
    }

    let header: String?
    let question: String
    let options: [Option]
    let isMultiSelect: Bool
}

enum AgentQuestionToolParser {
    static func isQuestionToolName(_ name: String) -> Bool {
        HookEvent.isQuestionToolName(name)
    }

    static func parse(tool: AgentToolUse) -> [AgentParsedQuestionItem] {
        guard !tool.isThinking else { return [] }
        let unwrapped = CodexToolSummaryExtractor.unwrappedToolForParsers(tool)
        guard isQuestionToolName(unwrapped.name),
              let args = unwrapped.args else {
            return []
        }
        return parse(arguments: args)
    }

    static func parse(arguments: [String: Any]) -> [AgentParsedQuestionItem] {
        if let rawQuestions = arguments["questions"] as? [[String: Any]] {
            let parsed = rawQuestions.compactMap(parseSingleQuestion(_:))
            if !parsed.isEmpty { return parsed }
        } else if let rawString = arguments["questions"] as? String,
                  let data = rawString.data(using: .utf8),
                  let decoded = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            let parsed = decoded.compactMap(parseSingleQuestion(_:))
            if !parsed.isEmpty { return parsed }
        }
        if let single = parseSingleQuestion(arguments) {
            return [single]
        }
        return []
    }

    /// Returns the pending unanswered question items in `turn` (if any).
    /// Prefers an in-flight/unanswered question tool call, falling back to the
    /// latest question tool in the turn while the turn is actively waiting.
    static func pendingQuestions(
        in turn: AgentConversationTurn,
        isTurnWaitingAttention: Bool
    ) -> [AgentParsedQuestionItem] {
        if let activeQuestionTool = turn.tools.last(where: { tool in
            guard !tool.isThinking else { return false }
            let unwrapped = CodexToolSummaryExtractor.unwrappedToolForParsers(tool)
            guard isQuestionToolName(unwrapped.name) else { return false }
            let unanswered = tool.status == .running
                || (!tool.hasOutput && (tool.output?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
            return unanswered
        }) {
            return parse(tool: activeQuestionTool)
        }
        if isTurnWaitingAttention,
           let lastQuestionTool = turn.tools.last(where: { tool in
               guard !tool.isThinking else { return false }
               let unwrapped = CodexToolSummaryExtractor.unwrappedToolForParsers(tool)
               return isQuestionToolName(unwrapped.name)
           }) {
            return parse(tool: lastQuestionTool)
        }
        return []
    }

    static func inlineSummary(for questions: [AgentParsedQuestionItem]) -> String? {
        guard let first = questions.first else { return nil }
        let clean = first.question
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return questions.count > 1 ? "\(clean) (+\(questions.count - 1))" : clean
    }

    static func plainTextSummary(for questions: [AgentParsedQuestionItem]) -> String {
        questions.enumerated().map { idx, item in
            var lines: [String] = []
            let prefix = questions.count > 1 ? "\(idx + 1)/\(questions.count) " : ""
            lines.append("\(prefix)\(item.question)")
            for (optIdx, opt) in item.options.enumerated() {
                if let desc = opt.description, !desc.isEmpty {
                    lines.append("\(optIdx + 1). \(opt.label) — \(desc)")
                } else {
                    lines.append("\(optIdx + 1). \(opt.label)")
                }
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    static func markdownSummary(for questions: [AgentParsedQuestionItem]) -> String {
        questions.enumerated().map { idx, item in
            var lines: [String] = []
            if questions.count > 1 {
                lines.append("**\(idx + 1)/\(questions.count). \(item.question)**")
            } else {
                lines.append("**\(item.question)**")
            }
            for (optIdx, opt) in item.options.enumerated() {
                if let desc = opt.description, !desc.isEmpty {
                    lines.append("\(optIdx + 1). \(opt.label) — \(desc)")
                } else {
                    lines.append("\(optIdx + 1). \(opt.label)")
                }
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    private static func parseSingleQuestion(_ dict: [String: Any]) -> AgentParsedQuestionItem? {
        let rawQuestion = (dict["question"] as? String)
            ?? (dict["prompt"] as? String)
            ?? (dict["title"] as? String)
        guard let question = rawQuestion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !question.isEmpty else {
            return nil
        }
        let header = ((dict["header"] as? String)
            ?? (dict["topic"] as? String)
            ?? (dict["section"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isMultiSelect = (dict["is_multi_select"] as? Bool)
            ?? (dict["multiSelect"] as? Bool)
            ?? (dict["multi_select"] as? Bool)
            ?? (dict["allow_multiple"] as? Bool)
            ?? (dict["allowMultiple"] as? Bool)
            ?? (dict["multiple"] as? Bool)
            ?? false

        var options: [AgentParsedQuestionItem.Option] = []
        let rawOptionsValue: Any? = {
            let candidate = dict["options"] ?? dict["choices"]
            if let str = candidate as? String,
               let data = str.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) {
                return parsed
            }
            return candidate
        }()
        if let stringOptions = rawOptionsValue as? [String] {
            options = stringOptions.compactMap { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : .init(label: trimmed, description: nil)
            }
        } else if let objectOptions = rawOptionsValue as? [[String: Any]] {
            options = objectOptions.compactMap { entry in
                let rawLabel = (entry["label"] as? String)
                    ?? (entry["title"] as? String)
                    ?? (entry["value"] as? String)
                    ?? (entry["text"] as? String)
                    ?? (entry["name"] as? String)
                guard let label = rawLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !label.isEmpty else {
                    return nil
                }
                let desc = ((entry["description"] as? String)
                    ?? (entry["detail"] as? String)
                    ?? (entry["subtitle"] as? String))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return .init(label: label, description: (desc?.isEmpty == false) ? desc : nil)
            }
        }

        // Mirror AdeckDaemon's `question.rs` synthesis for Gemini CLI `ask_user`
        // `type: "yesno"` questions that omit an explicit `options` array.
        if options.isEmpty,
           let rawType = ((dict["type"] as? String)
               ?? (dict["kind"] as? String)
               ?? (dict["input_type"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["yesno", "yes_no", "yes-no", "boolean", "confirm"].contains(rawType) {
            options = [
                .init(label: "Yes", description: nil),
                .init(label: "No", description: nil),
            ]
        }

        return AgentParsedQuestionItem(
            header: (header?.isEmpty == false) ? header : nil,
            question: question,
            options: options,
            isMultiSelect: isMultiSelect
        )
    }
}

enum CodexToolSummaryExtractor {
    static func unwrappedToolForParsers(_ tool: AgentToolUse) -> (name: String, args: [String: Any]?) {
        unwrappedTool(tool)
    }

    private static func unwrappedTool(_ tool: AgentToolUse) -> (name: String, args: [String: Any]?) {
        let rawArgs = parseJSONObject(tool.input)
        if tool.name.lowercased() == "calldynamictool",
           let rawArgs,
           let dynamicName = stringValue(rawArgs, keys: ["toolName", "tool_name", "name"]) {
            let nestedArgs = (rawArgs["arguments"] as? [String: Any])
                ?? (rawArgs["input"] as? [String: Any])
                ?? (rawArgs["arguments"] as? String).flatMap(parseJSONObject)
                ?? (rawArgs["input"] as? String).flatMap(parseJSONObject)
            return (dynamicName, nestedArgs ?? rawArgs)
        }
        return (tool.name, rawArgs)
    }

    static func summary(for tool: AgentToolUse) -> (category: CodexToolCategory, title: String, subtitle: String?) {
        if tool.isThinking {
            return (.thinking, String(localized: "Thought"), thinkingPreviewLine(tool.input))
        }
        if let checklistMeta = tool.checklistMeta {
            let formatted = checklistMeta.localizedSummary()
            return (.plan, formatted.title, formatted.subtitle)
        }
        let unwrapped = unwrappedTool(tool)
        let name = unwrapped.name
        let args = unwrapped.args
        let category = CodexToolCategory.classify(name)

        switch category {
        case .thinking:
            return (.thinking, String(localized: "Thought"), thinkingPreviewLine(tool.input))

        case .command:
            let cmd = stringValue(args, keys: ["command", "cmd", "commandLine", "command_line", "script", "input"])
                ?? firstMeaningfulLine(tool.input)
            if let cmd, !cmd.isEmpty {
                let singleLine = cmd.replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return (.command, "$ \(singleLine)", nil)
            }
            return (.command, name, nil)

        case .read:
            if let path = stringValue(args, keys: [
                "path", "file_path", "filePath", "target_file", "targetFile",
                "absolutePath", "absolute_path", "filename", "file",
                "directoryPath", "directory_path",
            ]) {
                let fileName = (path as NSString).lastPathComponent
                let parent = compactParent(of: path)
                return (.read, "\(String(localized: "Read")) \(fileName)", parent)
            }
            return (.read, name, firstMeaningfulLine(tool.input))

        case .search:
            if let pattern = stringValue(args, keys: [
                "pattern", "glob_pattern", "globPattern", "query", "q", "search_term", "searchTerm",
            ]) {
                let scope = stringValue(args, keys: [
                    "path", "searchPath", "search_path", "searchDirectory", "search_directory",
                    "target_directory", "directoryPath", "directory_path", "dir",
                ])
                    .map { ($0 as NSString).lastPathComponent }
                return (.search, "\(String(localized: "Search")) \(pattern)", scope)
            }
            if let dirPath = stringValue(args, keys: ["directoryPath", "directory_path", "path", "dir"]) {
                let leaf = (dirPath as NSString).lastPathComponent
                let parent = compactParent(of: dirPath)
                return (.search, "\(String(localized: "Search")) \(leaf.isEmpty ? dirPath : leaf)", parent)
            }
            return (.search, name, firstMeaningfulLine(tool.input))

        case .edit:
            if let path = stringValue(args, keys: [
                "path", "file_path", "filePath", "target_file", "targetFile",
                "absolutePath", "absolute_path", "filename", "file",
            ]) {
                let fileName = (path as NSString).lastPathComponent
                let parent = compactParent(of: path)
                let lower = name.lowercased()
                let action = (lower == "delete" || lower == "delete_file" || lower == "remove_file")
                    ? String(localized: "Delete")
                    : String(localized: "Edit")
                return (.edit, "\(action) \(fileName)", parent)
            }
            return (.edit, name, firstMeaningfulLine(tool.input))

        case .subagent:
            let role = stringValue(args, keys: ["subagent_type", "subagentType", "Role", "TypeName", "agent_type", "role"])
            let desc = stringValue(args, keys: ["description", "Prompt", "prompt", "message"])
                ?? firstMeaningfulLine(tool.input)
            return (.subagent, role ?? name, desc)

        case .plan:
            return (.plan, String(localized: "Steps"), firstMeaningfulLine(tool.input))

        case .other:
            if AgentQuestionToolParser.isQuestionToolName(name) {
                let parsedQuestions = args.map(AgentQuestionToolParser.parse(arguments:)) ?? []
                let summaryText = AgentQuestionToolParser.inlineSummary(for: parsedQuestions)
                    ?? stringValue(args, keys: ["question", "prompt", "description"])
                return (.other, String(localized: "Ask question"), summaryText)
            }
            let detail = stringValue(args, keys: ["description", "path", "url", "query", "pattern", "prompt", "name"])
                ?? firstMeaningfulLine(tool.input)
            return (.other, name, detail)
        }
    }

    static func fileURL(for tool: AgentToolUse, workingDirectory: String?) -> URL? {
        guard !tool.isThinking else { return nil }
        let args = unwrappedTool(tool).args
        let candidate = stringValue(args, keys: [
            "path", "file_path", "filePath", "target_file", "targetFile",
            "absolutePath", "absolute_path", "filename", "file",
        ])
        guard let candidate else { return nil }
        return AgentMarkdownFileLinker.resolveExistingFileURL(
            candidate,
            workingDirectory: workingDirectory
        )
    }

    private static func parseJSONObject(_ raw: String) -> [String: Any]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func stringValue(_ dict: [String: Any]?, keys: [String]) -> String? {
        guard let dict else { return nil }
        for key in keys {
            if let val = dict[key] as? String {
                let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        // Case-insensitive fallback for PascalCase / camelCase tool schemas
        // (such as Antigravity's `CommandLine`, `Path`, `TargetFile`, `Query`).
        var lowered: [String: String] = [:]
        lowered.reserveCapacity(dict.count)
        for (rawKey, rawVal) in dict {
            guard let str = rawVal as? String else { continue }
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lowerKey = rawKey.lowercased()
            if lowered[lowerKey] == nil {
                lowered[lowerKey] = trimmed
            }
        }
        for key in keys {
            if let val = lowered[key.lowercased()] {
                return val
            }
        }
        return nil
    }

    private static func firstMeaningfulLine(_ raw: String) -> String? {
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == "{" || trimmed == "}" { continue }
            return String(trimmed.prefix(100))
        }
        return nil
    }

    private static func thinkingPreviewLine(_ raw: String) -> String? {
        guard let first = firstMeaningfulLine(raw) else { return nil }
        let cleaned = first
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func compactParent(of path: String) -> String? {
        let dir = (path as NSString).deletingLastPathComponent
        guard !dir.isEmpty && dir != "." && dir != "/" else { return nil }
        let comps = dir.split(separator: "/")
        if comps.count <= 2 { return dir }
        return comps.suffix(2).joined(separator: "/")
    }
}

struct CodexInlineToolGroupSection: View {
    let turnID: String
    let groupID: String
    let tools: [AgentToolUse]
    let duration: TimeInterval?
    let isRunning: Bool
    let workingDirectory: String?
    let palette: CodexThreadPalette
    @Binding var expansionState: AgentPreviewExpansionState
    let searchPattern: AgentSessionSearchPattern?
    let activeSearchMatch: AgentPreviewSearchMatch?

    @State private var isHeaderHovered = false

    private var isExpanded: Bool {
        expansionState.isToolGroupExpanded(turnID: turnID, groupID: groupID)
    }

    private func toggleExpanded() {
        if isExpanded {
            expansionState.expandedToolGroupIDs.remove(groupID)
            expansionState.expandedWorkTurnIDs.remove(turnID)
        } else {
            expansionState.expandedToolGroupIDs.insert(groupID)
        }
    }

    private func activeLocalMatchIndex(for targetID: String) -> Int? {
        guard activeSearchMatch?.targetID == targetID else { return nil }
        return activeSearchMatch?.localIndex
    }

    nonisolated static func summaryLine(
        tools: [AgentToolUse],
        duration: TimeInterval?,
        isRunning: Bool
    ) -> String {
        var counts = (thinking: 0, commands: 0, reads: 0, searches: 0, edits: 0, subagents: 0, plans: 0, other: 0)
        for tool in tools {
            let category: CodexToolCategory
            if tool.checklistMeta != nil {
                category = .plan
            } else if AgentTurnSubagentCorrelator.isSubagentTool(tool) {
                category = .subagent
            } else {
                category = CodexToolCategory.classify(tool.name)
            }
            switch category {
            case .thinking: counts.thinking += 1
            case .command: counts.commands += 1
            case .read: counts.reads += 1
            case .search: counts.searches += 1
            case .edit: counts.edits += 1
            case .subagent: counts.subagents += 1
            case .plan: counts.plans += 1
            case .other: counts.other += 1
            }
        }

        var parts: [String] = []
        if counts.subagents > 0 {
            parts.append(counts.subagents == 1
                ? String(localized: "1 subagent")
                : String(format: String(localized: "%lld subagents"), Int64(counts.subagents)))
        }
        if counts.commands > 0 {
            parts.append(counts.commands == 1
                ? String(localized: "1 command")
                : String(format: String(localized: "%lld commands"), Int64(counts.commands)))
        }
        if counts.reads > 0 {
            parts.append(counts.reads == 1
                ? String(localized: "1 read")
                : String(format: String(localized: "%lld reads"), Int64(counts.reads)))
        }
        if counts.searches > 0 {
            parts.append(counts.searches == 1
                ? String(localized: "1 search")
                : String(format: String(localized: "%lld searches"), Int64(counts.searches)))
        }
        if counts.edits > 0 {
            parts.append(counts.edits == 1
                ? String(localized: "1 edit")
                : String(format: String(localized: "%lld edits"), Int64(counts.edits)))
        }
        if counts.plans > 0 && parts.isEmpty {
            parts.append(counts.plans == 1
                ? String(localized: "1 checklist update")
                : String(format: String(localized: "%lld checklist updates"), Int64(counts.plans)))
        }
        if parts.isEmpty {
            let nonThinkingCount = tools.count - counts.thinking
            if nonThinkingCount > 0 {
                parts.append(nonThinkingCount == 1
                    ? String(localized: "1 step")
                    : String(format: String(localized: "%lld steps"), Int64(nonThinkingCount)))
            } else if counts.thinking > 0 {
                parts.append(String(localized: "Thought"))
            }
        }

        let activitySummary = parts.joined(separator: ", ")

        if isRunning {
            if let activeTool = tools.last(where: { !$0.isThinking && $0.status == .running })
                ?? tools.last(where: { !$0.isThinking }) {
                let info = CodexToolSummaryExtractor.summary(for: activeTool)
                let label = info.subtitle.flatMap { $0.isEmpty ? nil : "\(info.title) · \($0)" } ?? info.title
                return activitySummary.isEmpty ? label : "\(label) · \(activitySummary)"
            }
            let working = counts.thinking > 0
                ? String(localized: "Thinking…")
                : String(localized: "Working...")
            return activitySummary.isEmpty || counts.thinking > 0 ? working : "\(working) · \(activitySummary)"
        }

        if let duration, duration >= 0.1 {
            let worked = String(format: String(localized: "Worked for %@"), CodexDurationFormatter.format(duration))
            return activitySummary.isEmpty ? worked : "\(worked) · \(activitySummary)"
        }

        if !activitySummary.isEmpty {
            return activitySummary
        }

        return tools.count == 1
            ? String(localized: "1 step")
            : String(format: String(localized: "%lld steps"), Int64(tools.count))
    }

    private var summaryLine: String {
        Self.summaryLine(tools: tools, duration: duration, isRunning: isRunning)
    }

    var body: some View {
        let headerTargetID = AgentPreviewSearchTarget.toolGroupHeader(
            turnID: turnID,
            groupID: groupID
        )
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeOut(duration: 0.14)) {
                    toggleExpanded()
                }
            } label: {
                HStack(spacing: 6) {
                    if isRunning {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.7)
                            .frame(width: 12, height: 12)
                    }
                    Text(AgentSearchHighlighter.highlightedText(
                        summaryLine,
                        pattern: searchPattern,
                        activeMatchIndex: activeLocalMatchIndex(for: headerTargetID)
                    ))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isHeaderHovered ? palette.textPrimary : palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(palette.textDim)
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHeaderHovered = $0 }
            .id(headerTargetID)

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(tools) { tool in
                        CodexToolStepRow(
                            turnID: turnID,
                            tool: tool,
                            workingDirectory: workingDirectory,
                            palette: palette,
                            isExpanded: $expansionState.containsBinding(
                                \.expandedToolIDs,
                                id: tool.id
                            ),
                            searchPattern: searchPattern,
                            activeSearchMatch: activeSearchMatch
                        )
                    }
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(palette.rail)
                        .frame(width: 1.5)
                        .padding(.leading, 2)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct CodexToolStepRow: View {
    let turnID: String
    let tool: AgentToolUse
    let workingDirectory: String?
    let palette: CodexThreadPalette
    @Binding var isExpanded: Bool
    let searchPattern: AgentSessionSearchPattern?
    let activeSearchMatch: AgentPreviewSearchMatch?

    @State private var isHovered = false

    private func activeLocalMatchIndex(for targetID: String) -> Int? {
        guard activeSearchMatch?.targetID == targetID else { return nil }
        return activeSearchMatch?.localIndex
    }

    var body: some View {
        let info = CodexToolSummaryExtractor.summary(for: tool)
        let previewURL = CodexToolSummaryExtractor.fileURL(
            for: tool,
            workingDirectory: workingDirectory
        )
        let rowAnchor = AgentPreviewSearchTarget.toolRow(turnID: turnID, toolID: tool.id)
        let titleTarget = AgentPreviewSearchTarget.toolTitle(turnID: turnID, toolID: tool.id)
        let subtitleTarget = AgentPreviewSearchTarget.toolSubtitle(turnID: turnID, toolID: tool.id)
        let inputTarget = AgentPreviewSearchTarget.toolInput(turnID: turnID, toolID: tool.id)
        let outputTarget = AgentPreviewSearchTarget.toolOutput(turnID: turnID, toolID: tool.id)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Button {
                    withAnimation(.easeOut(duration: 0.12)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: info.category.systemImage)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(statusIconColor)
                            .frame(width: 14)

                        Text(AgentSearchHighlighter.highlightedText(
                            info.title,
                            pattern: searchPattern,
                            activeMatchIndex: activeLocalMatchIndex(for: titleTarget)
                        ))
                        .font(.system(
                            size: 12,
                            weight: .regular,
                            design: info.category == .command ? .monospaced : .default
                        ))
                        .foregroundStyle(isHovered ? palette.textPrimary : palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                        if let subtitle = info.subtitle, !subtitle.isEmpty {
                            Text(AgentSearchHighlighter.highlightedText(
                                subtitle,
                                pattern: searchPattern,
                                activeMatchIndex: activeLocalMatchIndex(for: subtitleTarget)
                            ))
                                .font(.system(
                                    size: 11,
                                    design: info.category == .thinking ? .default : .monospaced
                                ))
                                .foregroundStyle(palette.textDim)
                                .lineLimit(1)
                                .truncationMode(info.category == .thinking ? .tail : .middle)
                        }

                        Spacer(minLength: 6)

                        if tool.status == .failed {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(palette.diffDeleted)
                        } else if tool.status == .running {
                            ProgressView().controlSize(.mini).scaleEffect(0.6)
                        }

                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                            .opacity(isHovered || isExpanded ? 1 : 0.001)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3.5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let previewURL {
                    Button {
                        AgentMarkdownHostActions.presentFilePreview(previewURL)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isHovered ? palette.textPrimary : palette.textDim)
                            .padding(4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .opacity(isHovered ? 1 : 0.5)
                    .help(String(localized: "Preview File"))
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered ? palette.hoverBg : Color.clear)
            )
            .onHover { isHovered = $0 }
            .id(rowAnchor)
            .contextMenu {
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        isExpanded.toggle()
                    }
                } label: {
                    Label(
                        isExpanded ? String(localized: "Collapse") : String(localized: "Expand"),
                        systemImage: isExpanded ? "chevron.up" : "chevron.down"
                    )
                }
                if let previewURL {
                    Divider()
                    Button {
                        AgentMarkdownHostActions.presentFilePreview(previewURL)
                    } label: {
                        Label("Preview File", systemImage: "doc.text.magnifyingglass")
                    }
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([previewURL])
                    } label: {
                        Label("Reveal in Finder", systemImage: "folder")
                    }
                    Button {
                        AgentSessionClipboard.copy(previewURL.path(percentEncoded: false))
                    } label: {
                        Label(String(localized: "Copy Path"), systemImage: "doc.on.doc")
                    }
                }
                if !tool.input.isEmpty || !(tool.output?.isEmpty ?? true) {
                    Divider()
                }
                if !tool.input.isEmpty {
                    Button {
                        AgentSessionClipboard.copy(tool.input)
                    } label: {
                        Label(
                            tool.isThinking
                                ? String(localized: "Copy Thought")
                                : String(localized: "Copy Input"),
                            systemImage: "doc.on.doc"
                        )
                    }
                }
                if let output = tool.output, !output.isEmpty {
                    Button {
                        AgentSessionClipboard.copy(output)
                    } label: {
                        Label(String(localized: "Copy Output"), systemImage: "doc.plaintext")
                    }
                }
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    if tool.isThinking {
                        Text(AgentSearchHighlighter.highlightedText(
                            tool.input,
                            pattern: searchPattern,
                            activeMatchIndex: activeLocalMatchIndex(for: inputTarget)
                        ))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.textSecondary)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(palette.cardBg)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(palette.border, lineWidth: 0.75)
                        )
                        .id(inputTarget)
                    } else {
                        if !tool.input.isEmpty {
                            CodeSection(
                                title: "Input",
                                text: tool.input,
                                searchPattern: searchPattern,
                                activeMatchIndex: activeLocalMatchIndex(for: inputTarget),
                                focusSearchMatch: false
                            )
                            .id(inputTarget)
                        }
                        if let output = tool.output, !output.isEmpty {
                            CodeSection(
                                title: "Output",
                                text: output,
                                searchPattern: searchPattern,
                                activeMatchIndex: activeLocalMatchIndex(for: outputTarget),
                                focusSearchMatch: false
                            )
                            .id(outputTarget)
                        } else {
                            Text("Tool output unavailable")
                                .font(.system(size: 10.5))
                                .foregroundStyle(palette.textDim)
                        }
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(palette.cardBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(palette.border, lineWidth: 1)
                )
                .padding(.leading, 18)
            }
        }
    }

    private var statusIconColor: Color {
        switch tool.status {
        case .completed: palette.textDim
        case .failed: palette.diffDeleted
        case .running: .orange
        }
    }
}

// MARK: - Codex Desktop Changed Files Card

struct CodexChangedFilesCard: View {
    let turnID: String
    let mergedDiffs: [AgentCodeDiff]
    let workingDirectory: String?
    let palette: CodexThreadPalette
    @Binding var showAllFiles: Bool
    let searchPattern: AgentSessionSearchPattern?
    let searchRequest: AgentSearchRequest?
    let activeSearchMatch: AgentPreviewSearchMatch?

    nonisolated static let collapsedFileLimit = 6

    private func visibleDiffs(from items: [AgentCodeDiff]) -> [AgentCodeDiff] {
        if showAllFiles || items.count <= Self.collapsedFileLimit {
            return items
        }
        return Array(items.prefix(Self.collapsedFileLimit))
    }

    var body: some View {
        let items = mergedDiffs
        let visible = visibleDiffs(from: items)
        let stats = items.reduce((additions: 0, deletions: 0)) {
            ($0.additions + $1.additions, $0.deletions + $1.deletions)
        }
        let fileCountTitle = items.count == 1
            ? String(localized: "1 file changed")
            : String(format: String(localized: "%lld files changed"), Int64(items.count))

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(fileCountTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)

                HStack(spacing: 4) {
                    Text("+\(stats.additions)")
                        .foregroundStyle(palette.diffAdded)
                    Text("−\(stats.deletions)")
                        .foregroundStyle(palette.diffDeleted)
                }
                .font(.system(size: 11, weight: .medium, design: .monospaced))

                Spacer(minLength: 6)

                Button {
                    guard let first = items.first else { return }
                    openDiff(selecting: first, in: items)
                } label: {
                    HStack(spacing: 4) {
                        Text("View diff")
                            .font(.system(size: 11.5, weight: .medium))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(palette.hoverBg)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(palette.cardHeaderBg)

            Rectangle().fill(palette.border).frame(height: 1)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(visible.enumerated()), id: \.element.id) { idx, diff in
                    CodexChangedFileRow(
                        turnID: turnID,
                        diff: diff,
                        workingDirectory: workingDirectory,
                        palette: palette,
                        searchPattern: searchPattern,
                        activeSearchMatch: activeSearchMatch,
                        onOpenDiff: { openDiff(selecting: diff, in: items) }
                    )
                    if idx < visible.count - 1 {
                        Rectangle()
                            .fill(palette.border.opacity(0.6))
                            .frame(height: 1)
                            .padding(.leading, 34)
                    }
                }

                if items.count > Self.collapsedFileLimit {
                    Rectangle().fill(palette.border.opacity(0.6)).frame(height: 1)
                    Button {
                        withAnimation(.easeOut(duration: 0.14)) {
                            showAllFiles.toggle()
                        }
                    } label: {
                        HStack {
                            Text(showAllFiles
                                ? String(localized: "Show Less")
                                : String(format: String(localized: "Show %lld more files"), Int64(items.count - Self.collapsedFileLimit)))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(palette.textSecondary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.cardBg)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private func openDiff(selecting diff: AgentCodeDiff, in items: [AgentCodeDiff]) {
        DiffReviewWindowController.shared.present(
            sourceTitle: String(localized: "Agent code changes"),
            entries: items.map { $0.diffReviewEntry(workingDirectory: workingDirectory) },
            selectedID: diff.id,
            initialSearchQuery: searchRequest?.query ?? "",
            initialSearchOptions: searchRequest?.options ?? AgentSessionSearchOptions(),
            over: NSApp.currentEvent?.window ?? NSApp.keyWindow
        )
    }
}

private struct CodexChangedFileRow: View {
    let turnID: String
    let diff: AgentCodeDiff
    let workingDirectory: String?
    let palette: CodexThreadPalette
    let searchPattern: AgentSessionSearchPattern?
    let activeSearchMatch: AgentPreviewSearchMatch?
    let onOpenDiff: () -> Void

    @State private var isHovered = false

    private func activeLocalMatchIndex(for targetID: String) -> Int? {
        guard activeSearchMatch?.targetID == targetID else { return nil }
        return activeSearchMatch?.localIndex
    }

    private var fileName: String {
        (diff.filePath as NSString).lastPathComponent
    }

    private var parentDir: String? {
        let dir = (diff.filePath as NSString).deletingLastPathComponent
        return (dir.isEmpty || dir == ".") ? nil : dir
    }

    private var previewURL: URL? {
        AgentMarkdownFileLinker.resolveExistingFileURL(
            diff.filePath,
            workingDirectory: workingDirectory
        )
    }

    var body: some View {
        let resolvedURL = previewURL
        let rowAnchor = AgentPreviewSearchTarget.diffRow(turnID: turnID, diffID: diff.id)
        let nameTarget = AgentPreviewSearchTarget.diffName(turnID: turnID, diffID: diff.id)
        let dirTarget = AgentPreviewSearchTarget.diffDir(turnID: turnID, diffID: diff.id)
        HStack(spacing: 6) {
            Button(action: onOpenDiff) {
                HStack(spacing: 8) {
                    WincFileTypeIcon(fileName: fileName, isDark: palette.isDark)

                    Text(AgentSearchHighlighter.highlightedText(
                        fileName,
                        pattern: searchPattern,
                        activeMatchIndex: activeLocalMatchIndex(for: nameTarget)
                    ))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(diff.isDeleted ? palette.textSecondary : palette.textPrimary)
                        .strikethrough(diff.isDeleted, color: palette.textDim)
                        .lineLimit(1)
                        .layoutPriority(2)

                    if let parentDir {
                        Text(AgentSearchHighlighter.highlightedText(
                            parentDir,
                            pattern: searchPattern,
                            activeMatchIndex: activeLocalMatchIndex(for: dirTarget)
                        ))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textDim)
                            .lineLimit(1)
                            .truncationMode(.head)
                            .layoutPriority(1)
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 5) {
                        if diff.isDeleted {
                            Text("Deleted")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.diffDeleted)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(
                                    Capsule()
                                        .fill(palette.diffDeleted.opacity(0.14))
                                )
                        }
                        if diff.additions > 0 {
                            Text("+\(diff.additions)")
                                .foregroundStyle(palette.diffAdded)
                        }
                        if diff.deletions > 0 {
                            Text("−\(diff.deletions)")
                                .foregroundStyle(palette.diffDeleted)
                        }
                    }
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .fixedSize()
                }
                .padding(.leading, 12)
                .padding(.trailing, resolvedURL == nil ? 12 : 4)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let resolvedURL {
                Button {
                    AgentMarkdownHostActions.presentFilePreview(resolvedURL)
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isHovered ? palette.textPrimary : palette.textDim)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(isHovered ? 1 : 0.5)
                .padding(.trailing, 6)
                .help(String(localized: "Preview File"))
            }
        }
        .background(isHovered ? palette.hoverBg : Color.clear)
        .onHover { isHovered = $0 }
        .id(rowAnchor)
        .help(diff.filePath)
        .contextMenu {
            Button(action: onOpenDiff) {
                Label("View Diff", systemImage: "arrow.left.arrow.right")
            }
            if let resolvedURL {
                Button {
                    AgentMarkdownHostActions.presentFilePreview(resolvedURL)
                } label: {
                    Label("Preview File", systemImage: "doc.text.magnifyingglass")
                }
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([resolvedURL])
                } label: {
                    Label("Reveal in Finder", systemImage: "folder")
                }
            }
            Divider()
            if let resolvedURL {
                Button {
                    AgentSessionClipboard.copy(resolvedURL.path(percentEncoded: false))
                } label: {
                    Label(String(localized: "Copy Path"), systemImage: "doc.on.doc")
                }
            }
            Button {
                AgentSessionClipboard.copy(diff.filePath)
            } label: {
                Label(
                    resolvedURL != nil
                        ? String(localized: "Copy Relative Path")
                        : String(localized: "Copy Path"),
                    systemImage: "doc.on.doc"
                )
            }
            if !diff.patch.isEmpty {
                Button {
                    AgentSessionClipboard.copy(diff.patch)
                } label: {
                    Label(String(localized: "Copy Diff Patch"), systemImage: "doc.plaintext")
                }
            }
        }
    }
}

private struct CodeSection: View {
    let title: LocalizedStringKey
    let text: String
    var searchPattern: AgentSessionSearchPattern?
    var activeMatchIndex: Int? = nil
    var focusSearchMatch: Bool = true

    @State private var copied = false

    var body: some View {
        let previewText = AgentTranscriptDisplay.preview(
            text,
            limit: AgentTranscriptDisplay.codePreviewLimit,
            focusing: focusSearchMatch ? searchPattern : nil
        )
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button {
                    AgentSessionClipboard.copy(text)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        copied = false
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 9, weight: .medium))
                        Text(copied ? String(localized: "Copied") : String(localized: "Copy"))
                            .font(.system(size: 9.5, weight: .medium))
                    }
                    .foregroundStyle(copied ? .green : .secondary)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Copy full text"))
            }
            Text(AgentSearchHighlighter.highlightedText(
                previewText,
                pattern: searchPattern,
                activeMatchIndex: activeMatchIndex
            ))
            .font(.system(size: 10.5, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.black.opacity(0.08))
            )
            .contextMenu {
                Button {
                    AgentSessionClipboard.copy(text)
                } label: {
                    Label(String(localized: "Copy Full Text"), systemImage: "doc.on.doc")
                }
            }
        }
    }
}

extension AgentCodeDiff {
    var isDeleted: Bool {
        diffReviewStatus == .deleted
    }

    var diffReviewEntry: DiffReviewEntry {
        diffReviewEntry(workingDirectory: nil)
    }

    func diffReviewEntry(
        workingDirectory: String?,
        remoteEndpoint: RemoteWorkspaceEndpoint? = nil,
        subsequentPatches: [String] = []
    ) -> DiffReviewEntry {
        let hasContext = (workingDirectory != nil && !(workingDirectory?.isEmpty ?? true))
            || remoteEndpoint != nil
            || !subsequentPatches.isEmpty
        return DiffReviewEntry(
            id: id,
            path: filePath,
            status: diffReviewStatus,
            initialContent: DiffReviewContent(
                patch: patch,
                additions: additions,
                deletions: deletions
            ),
            patchContext: hasContext
                ? DiffReviewPatchContext(
                    workingDirectory: workingDirectory,
                    remoteEndpoint: remoteEndpoint,
                    subsequentPatches: subsequentPatches
                )
                : nil
        )
    }

    var diffReviewStatus: DiffReviewFileStatus {
        if patch.components(separatedBy: "\n").contains("--- /dev/null") {
            return .added
        }
        if patch.components(separatedBy: "\n").contains("+++ /dev/null") {
            return .deleted
        }
        return .modified
    }
}
