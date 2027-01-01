import Foundation

/// Smooth progressive reveal controller ("smooth streaming") for newly arrived
/// assistant replies in live terminal-backed visual sessions.
///
/// Interactive CLIs such as Antigravity (`agy`), Claude Code, and Codex write
/// transcript steps to disk only after each generation block completes. Rather
/// than popping a large finished reply onto screen in one abrupt frame, this
/// controller reveals *newly arrived* live replies smoothly at ~30 Hz using an
/// adaptive pace (finishing within ~0.35–2.2 s) while keeping:
/// - Initial history loads and session/subagent switches 100% instant;
/// - Active search 100% instant so highlights match full text immediately;
/// - Clipboard copy (`copyMarkdown`) always backed by the complete text;
/// - Code fences balanced during intermediate frames so Winc renders cleanly;
/// - Zero background CPU or retained timers once reveal settles or view hides.
@MainActor
final class AgentResponseStreamRevealController {
    /// Tick cadence (~30 Hz) — visually smooth while keeping Winc relayout light.
    static let tickInterval: Duration = .milliseconds(33)
    /// Minimum characters revealed per tick so short replies still glide smoothly.
    static let minStepChars: Int = 4
    /// Maximum characters revealed per tick so very long replies stay readable yet finish within ~2.2 s.
    static let maxStepChars: Int = 140
    /// Proportional ease-out catch-up factor per tick (`ceil(remaining * fraction)`).
    static let catchUpFraction: Double = 0.14
    /// Maximum extra lookahead characters to snap cleanly to a word/punctuation boundary.
    static let boundarySnapLookahead: Int = 12
    /// Upper bound on tracked known block entries to guarantee bounded memory.
    private static let maxTrackedBlocks: Int = 512

    struct ActiveReveal: Equatable {
        let blockID: String
        var revealedChars: Int
        var targetChars: Int
    }

    private(set) var knownBlockLengths: [String: Int] = [:]
    private(set) var activeReveal: ActiveReveal?
    private var seededSessionIdentity: String?
    private var tickTask: Task<Void, Never>?

    deinit {
        tickTask?.cancel()
    }

    var isRevealing: Bool {
        guard let active = activeReveal else { return false }
        return active.revealedChars < active.targetChars
    }

    /// Seeds known block lengths from an initial/switched transcript so historical
    /// messages render immediately with zero reveal animation.
    func reset(
        seeding turns: [AgentConversationTurn],
        sessionIdentity: String? = nil,
        expansionState: AgentPreviewExpansionState = AgentPreviewExpansionState()
    ) {
        stopTimer()
        activeReveal = nil
        seededSessionIdentity = sessionIdentity
        knownBlockLengths.removeAll(keepingCapacity: true)
        for (blockID, length) in Self.assistantBlockLengths(in: turns, expansionState: expansionState) {
            knownBlockLengths[blockID] = length
        }
        trimKnownIfNeeded()
    }

    /// Cancels the reveal timer and immediately snaps any in-flight reveal to 100%.
    func finishImmediately(onComplete: (@MainActor () -> Void)? = nil) {
        let hadActive = isRevealing
        stopTimer()
        if let active = activeReveal {
            knownBlockLengths[active.blockID] = max(knownBlockLengths[active.blockID] ?? 0, active.targetChars)
            activeReveal = nil
        }
        if hadActive {
            onComplete?()
        }
    }

    /// Ingests a live transcript snapshot and starts/extends smooth reveal for the
    /// newest assistant reply when newly arrived on a live, non-searching session.
    func ingestLiveUpdate(
        turns: [AgentConversationTurn],
        sessionIdentity: String? = nil,
        expansionState: AgentPreviewExpansionState = AgentPreviewExpansionState(),
        isLiveSession: Bool,
        isSearchActive: Bool,
        onTick: @escaping @MainActor () -> Void
    ) {
        // Switching to a different historical/subagent session must render instantly.
        if let sessionIdentity,
           let previousIdentity = seededSessionIdentity,
           previousIdentity != sessionIdentity {
            reset(seeding: turns, sessionIdentity: sessionIdentity, expansionState: expansionState)
            return
        }
        if seededSessionIdentity == nil, let sessionIdentity {
            seededSessionIdentity = sessionIdentity
        }

        let currentBlocks = Self.assistantBlockLengths(in: turns, expansionState: expansionState)
        guard isLiveSession, !isSearchActive, !currentBlocks.isEmpty else {
            finishImmediately(onComplete: isSearchActive ? onTick : nil)
            for (blockID, length) in currentBlocks {
                knownBlockLengths[blockID] = length
            }
            trimKnownIfNeeded()
            return
        }

        // Only animate the newest assistant block in the conversation tail; any
        // earlier blocks that also arrived in the same batch snap to complete.
        let latest = currentBlocks[currentBlocks.count - 1]
        for entry in currentBlocks.dropLast() {
            knownBlockLengths[entry.blockID] = entry.length
        }

        let previousKnown = knownBlockLengths[latest.blockID] ?? 0
        knownBlockLengths[latest.blockID] = latest.length
        trimKnownIfNeeded()

        // Existing active reveal on an older block finishes immediately when a newer block arrives.
        if let existing = activeReveal, existing.blockID != latest.blockID {
            activeReveal = nil
            stopTimer()
        }

        guard latest.length > previousKnown, latest.length > 0 else {
            // If the same block is still actively revealing toward a previously larger target, keep going.
            if var existing = activeReveal, existing.blockID == latest.blockID {
                existing.targetChars = latest.length
                if existing.revealedChars >= existing.targetChars {
                    activeReveal = nil
                    stopTimer()
                } else {
                    activeReveal = existing
                }
            }
            return
        }

        if var existing = activeReveal, existing.blockID == latest.blockID {
            existing.targetChars = latest.length
            activeReveal = existing
        } else {
            // Seed with the first small burst immediately so frame 0 already shows text
            // instead of an empty flash before the first 33ms tick.
            let initialBudget = Self.nextStepSize(remaining: latest.length - previousKnown)
            let initialRevealed = min(latest.length, previousKnown + initialBudget)
            if initialRevealed >= latest.length {
                activeReveal = nil
                stopTimer()
                return
            }
            activeReveal = ActiveReveal(
                blockID: latest.blockID,
                revealedChars: initialRevealed,
                targetChars: latest.length
            )
        }

        ensureTimerRunning(onTick: onTick)
    }

    /// Returns the progressive display slice for `blockID`. Non-revealing blocks
    /// return `fullDisplayText` untouched with `isRevealing == false`.
    func displayMarkdown(
        for blockID: String,
        fullDisplayText: String
    ) -> (markdown: String, isRevealing: Bool) {
        guard let active = activeReveal,
              active.blockID == blockID else {
            return (fullDisplayText, false)
        }
        let total = fullDisplayText.count
        guard active.revealedChars < total else {
            return (fullDisplayText, false)
        }
        let prefix = Self.safeMarkdownPrefix(fullDisplayText, maxChars: active.revealedChars)
        return (prefix, true)
    }

    /// Advances the active reveal by one deterministic tick (exposed for unit tests).
    @discardableResult
    func advanceOneTick() -> Bool {
        guard var active = activeReveal else {
            stopTimer()
            return false
        }
        let remaining = active.targetChars - active.revealedChars
        if remaining <= 0 {
            activeReveal = nil
            stopTimer()
            return false
        }
        let step = Self.nextStepSize(remaining: remaining)
        active.revealedChars = min(active.targetChars, active.revealedChars + step)
        if active.revealedChars >= active.targetChars {
            activeReveal = nil
            stopTimer()
        } else {
            activeReveal = active
        }
        return true
    }

    // MARK: - Helpers

    static func nextStepSize(remaining: Int) -> Int {
        guard remaining > 0 else { return 0 }
        let proportional = Int(ceil(Double(remaining) * catchUpFraction))
        return min(maxStepChars, max(minStepChars, proportional))
    }

    /// Slices `text` at a natural boundary near `maxChars` and closes any unclosed
    /// triple-backtick code fence so Winc renders syntax-highlighted code blocks
    /// cleanly during progressive reveal instead of flashing raw backticks.
    static func safeMarkdownPrefix(_ text: String, maxChars: Int) -> String {
        guard maxChars > 0 else { return "" }
        guard let baseEnd = text.index(text.startIndex, offsetBy: maxChars, limitedBy: text.endIndex) else {
            return text
        }
        guard baseEnd < text.endIndex else { return text }

        // If we landed mid-ASCII word, nudge slightly forward to a natural break.
        var cutIndex = baseEnd
        if Self.isASCIIWordCharacter(text[baseEnd]) {
            var steps = 0
            var probe = baseEnd
            while probe < text.endIndex && steps < boundarySnapLookahead {
                let ch = text[probe]
                if !Self.isASCIIWordCharacter(ch) {
                    cutIndex = probe
                    break
                }
                probe = text.index(after: probe)
                steps += 1
            }
        }

        var prefix = String(text[..<cutIndex])

        // Balance an open fenced code block (` ``` `) in the temporary streaming slice.
        if Self.hasUnclosedCodeFence(prefix) {
            if !prefix.hasSuffix("\n") {
                prefix.append("\n")
            }
            prefix.append("```")
        }

        return prefix
    }

    private static func isASCIIWordCharacter(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return false
        }
        return (scalar.value >= 48 && scalar.value <= 57)   // 0-9
            || (scalar.value >= 65 && scalar.value <= 90)   // A-Z
            || (scalar.value >= 97 && scalar.value <= 122)  // a-z
            || scalar.value == 95                           // _
    }

    private static func hasUnclosedCodeFence(_ markdown: String) -> Bool {
        var inFence = false
        for rawLine in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = rawLine.drop(while: { $0 == " " || $0 == "\t" })
            if trimmed.hasPrefix("```") {
                inFence.toggle()
            }
        }
        return inFence
    }

    private static func assistantBlockLengths(
        in turns: [AgentConversationTurn],
        expansionState: AgentPreviewExpansionState
    ) -> [(blockID: String, length: Int)] {
        var result: [(String, Int)] = []
        // Only the tail window can ever be rendered/animated, bounding work O(1).
        for turn in turns.suffix(8) {
            let blocks = CodexTurnTimelineBuilder.build(turn: turn, isTurnRunning: false)
            for block in blocks {
                if case .assistantMessage(let blockID, let message, _, let isLast) = block {
                    let isExpanded = expansionState.isMessageExpanded(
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
                    let visibleLength: Int = if !isLong || isExpanded {
                        message.characterCount
                    } else {
                        AgentTranscriptDisplay.preview(
                            message.text,
                            limit: CodexThreadTurnView.responsePreviewLimit,
                            lineLimit: CodexThreadTurnView.responseLineLimit
                        ).count
                    }
                    result.append((blockID, visibleLength))
                }
            }
        }
        return result
    }

    private func ensureTimerRunning(onTick: @escaping @MainActor () -> Void) {
        guard tickTask == nil else { return }
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.tickInterval)
                guard !Task.isCancelled, let self else { break }
                if self.advanceOneTick() {
                    onTick()
                }
                if !self.isRevealing {
                    break
                }
            }
            self?.tickTask = nil
        }
    }

    private func stopTimer() {
        tickTask?.cancel()
        tickTask = nil
    }

    private func trimKnownIfNeeded() {
        guard knownBlockLengths.count > Self.maxTrackedBlocks else { return }
        let keepID = activeReveal?.blockID
        let excess = knownBlockLengths.count - Self.maxTrackedBlocks / 2
        var removed = 0
        for key in Array(knownBlockLengths.keys) {
            if removed >= excess { break }
            if key == keepID { continue }
            knownBlockLengths.removeValue(forKey: key)
            removed += 1
        }
    }
}
