import Foundation
import Observation

/// Smooth progressive reveal controller ("mock streaming") for newly arrived
/// assistant and Bot replies on iOS, matching macOS's
/// `AgentResponseStreamRevealController`.
///
/// Uses `@Observable` with split `activeBlockID` (mutated only when a reply
/// starts or settles) and `activeRevealedChars` (mutated at ~30 Hz) so ONLY the
/// single streaming tail cell re-evaluates on each tick — zero parent
/// `CodexThreadDetailView` invalidation and zero `UICollectionView` snapshot diff.
@MainActor
@Observable
final class MobileResponseStreamRevealController {
    /// Tick cadence (~30 Hz) — smooth on 60/120 Hz displays while keeping cell
    /// reconfiguration light.
    static let tickInterval: Duration = .milliseconds(33)
    /// Minimum characters revealed per tick so short replies still glide smoothly.
    static let minStepChars: Int = 4
    /// Maximum characters revealed per tick so very long replies stay readable yet
    /// finish within ~2.2 s.
    static let maxStepChars: Int = 140
    /// Proportional ease-out catch-up factor per tick (`ceil(remaining * fraction)`).
    static let catchUpFraction: Double = 0.14
    /// Maximum extra lookahead characters to snap cleanly to a word/punctuation boundary.
    static let boundarySnapLookahead: Int = 12
    /// Upper bound on tracked block entries to guarantee bounded memory.
    private static let maxTrackedBlocks: Int = 512

    struct RevealBlock: Equatable, Sendable {
        let id: String
        let text: String

        var length: Int { text.count }
    }

    struct ActiveReveal: Equatable, Sendable {
        let blockID: String
        var revealedChars: Int
        var targetChars: Int
    }

    /// Monotonic revision bumped whenever an active reveal advances or snaps.
    private(set) var revealRevision: UInt64 = 0

    /// ID of the single block currently revealing (`nil` when idle). Assistant
    /// cells observe this property first so non-streaming historical cells only
    /// check once on reply start/end and NEVER re-evaluate during 30 Hz ticks.
    private(set) var activeBlockID: String? = nil

    /// Current revealed character budget for `activeBlockID`, observed ONLY by
    /// the single streaming tail cell.
    private(set) var activeRevealedChars: Int = 0

    @ObservationIgnored private(set) var knownBlockLengths: [String: Int] = [:]
    @ObservationIgnored private var knownBlockUTF8Counts: [String: Int] = [:]
    @ObservationIgnored private(set) var activeReveal: ActiveReveal? {
        didSet {
            let nextID = activeReveal?.blockID
            let nextChars = activeReveal?.revealedChars ?? 0
            if activeBlockID != nextID {
                activeBlockID = nextID
            }
            if activeRevealedChars != nextChars {
                activeRevealedChars = nextChars
            }
        }
    }
    @ObservationIgnored private var seededSessionIdentity: String?
    @ObservationIgnored private var hasSeededHistory = false
    @ObservationIgnored private var tickTask: Task<Void, Never>?

    deinit {
        tickTask?.cancel()
    }

    var isRevealing: Bool {
        guard let active = activeReveal else { return false }
        return active.revealedChars < active.targetChars
    }

    /// Seeds known block lengths from an initial or switched transcript so
    /// historical messages render immediately with zero reveal animation.
    func reset(
        seeding blocks: [RevealBlock],
        sessionIdentity: String? = nil
    ) {
        let hadActive = isRevealing
        stopTimer()
        activeReveal = nil
        seededSessionIdentity = sessionIdentity
        knownBlockLengths.removeAll(keepingCapacity: true)
        knownBlockUTF8Counts.removeAll(keepingCapacity: true)
        for block in blocks {
            knownBlockLengths[block.id] = block.length
            knownBlockUTF8Counts[block.id] = block.text.utf8.count
        }
        hasSeededHistory = !blocks.isEmpty
        trimKnownIfNeeded()
        if hadActive {
            revealRevision &+= 1
        }
    }

    /// Marks the active session as ready to stream an incoming live reply even
    /// when the thread started completely empty (e.g. first prompt in a brand-new
    /// Agent thread or Bot conversation).
    func markExpectingLiveReply(sessionIdentity: String? = nil) {
        if let sessionIdentity, seededSessionIdentity != sessionIdentity {
            reset(seeding: [], sessionIdentity: sessionIdentity)
        }
        hasSeededHistory = true
    }

    /// Cancels the reveal timer and immediately snaps any in-flight reveal to 100%.
    func finishImmediately() {
        let hadActive = isRevealing
        stopTimer()
        if let active = activeReveal {
            knownBlockLengths[active.blockID] = max(
                knownBlockLengths[active.blockID] ?? 0,
                active.targetChars
            )
            activeReveal = nil
        }
        if hadActive {
            revealRevision &+= 1
        }
    }

    /// Ingests the current list of assistant/Bot blocks and starts or extends
    /// smooth reveal for newly arrived text on the tail block.
    ///
    /// Pass `seedOnly: true` for disk-cache hydration, historical pagination
    /// prepends, or non-live loads so those blocks render immediately without
    /// animation.
    func ingest(
        blocks: [RevealBlock],
        sessionIdentity: String? = nil,
        isLiveSession: Bool,
        seedOnly: Bool = false
    ) {
        if let sessionIdentity,
           let previousIdentity = seededSessionIdentity,
           previousIdentity != sessionIdentity {
            reset(seeding: blocks, sessionIdentity: sessionIdentity)
            return
        }
        if seededSessionIdentity == nil, let sessionIdentity {
            seededSessionIdentity = sessionIdentity
        }

        // First non-empty historical load of an existing conversation seeds all
        // existing messages immediately without animating history.
        if seedOnly || (!hasSeededHistory && !blocks.isEmpty) {
            if seedOnly {
                for block in blocks {
                    // Never clobber an active tail reveal during an upward prepend.
                    if activeReveal?.blockID == block.id { continue }
                    knownBlockLengths[block.id] = max(knownBlockLengths[block.id] ?? 0, block.length)
                }
                if !blocks.isEmpty {
                    hasSeededHistory = true
                }
                trimKnownIfNeeded()
                return
            }
            reset(seeding: blocks, sessionIdentity: sessionIdentity)
            return
        }

        guard isLiveSession, !blocks.isEmpty else {
            finishImmediately()
            for block in blocks {
                knownBlockLengths[block.id] = block.length
            }
            if !blocks.isEmpty {
                hasSeededHistory = true
            }
            trimKnownIfNeeded()
            return
        }

        // Only animate the newest assistant block in the conversation tail; any
        // earlier blocks that arrived in the same batch snap to complete.
        // Skip O(L) grapheme `.count` walks on earlier blocks whose UTF-8 byte
        // count is already unchanged in `knownBlockUTF8Counts`.
        let latest = blocks[blocks.count - 1]
        for entry in blocks.dropLast() {
            let utf8Len = entry.text.utf8.count
            if knownBlockUTF8Counts[entry.id] != utf8Len {
                knownBlockUTF8Counts[entry.id] = utf8Len
                knownBlockLengths[entry.id] = entry.length
            }
        }

        let previousKnown = knownBlockLengths[latest.id] ?? 0
        let latestUTF8 = latest.text.utf8.count
        let latestLength: Int
        if knownBlockUTF8Counts[latest.id] == latestUTF8, let cached = knownBlockLengths[latest.id] {
            latestLength = cached
        } else {
            latestLength = latest.length
            knownBlockUTF8Counts[latest.id] = latestUTF8
            knownBlockLengths[latest.id] = latestLength
        }
        hasSeededHistory = true
        trimKnownIfNeeded()

        if let existing = activeReveal, existing.blockID != latest.id {
            activeReveal = nil
            stopTimer()
            revealRevision &+= 1
        }

        // Ignore whitespace-only assistant payloads so typing dots stay visible
        // until real visible text arrives.
        let hasVisibleContent = !latest.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasVisibleContent, latestLength > previousKnown, latestLength > 0 else {
            if var existing = activeReveal, existing.blockID == latest.id {
                existing.targetChars = latestLength
                if existing.revealedChars >= existing.targetChars {
                    activeReveal = nil
                    stopTimer()
                    revealRevision &+= 1
                } else {
                    activeReveal = existing
                }
            }
            return
        }

        if var existing = activeReveal, existing.blockID == latest.id {
            existing.targetChars = latestLength
            activeReveal = existing
        } else {
            // Seed with the first small burst immediately so frame 0 already shows
            // visible text instead of flashing empty when replacing `• • •`.
            let initialBudget = Self.nextStepSize(remaining: latestLength - previousKnown)
            let minimumVisible = Self.minimumCharsForFirstVisibleCharacter(in: latest.text)
            let initialRevealed = min(
                latestLength,
                max(previousKnown + initialBudget, minimumVisible)
            )
            if initialRevealed >= latestLength {
                activeReveal = nil
                stopTimer()
                return
            }
            activeReveal = ActiveReveal(
                blockID: latest.id,
                revealedChars: initialRevealed,
                targetChars: latestLength
            )
            revealRevision &+= 1
        }

        ensureTimerRunning()
    }

    /// Returns the progressive display slice for `blockID`. Non-revealing blocks
    /// return `fullText` untouched with `isRevealing == false`.
    func displayMarkdown(
        for blockID: String,
        fullText: String
    ) -> (markdown: String, isRevealing: Bool) {
        guard let active = activeReveal,
              active.blockID == blockID else {
            return (fullText, false)
        }
        let total = fullText.count
        guard active.revealedChars < total else {
            return (fullText, false)
        }
        let prefix = Self.safeMarkdownPrefix(fullText, maxChars: active.revealedChars)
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
            revealRevision &+= 1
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
        revealRevision &+= 1
        return true
    }

    // MARK: - Helpers

    static func nextStepSize(remaining: Int) -> Int {
        guard remaining > 0 else { return 0 }
        let proportional = Int(ceil(Double(remaining) * catchUpFraction))
        return min(maxStepChars, max(minStepChars, proportional))
    }

    /// Returns the smallest character count that includes at least one
    /// non-whitespace character in `text`, preventing a blank frame when
    /// replies start with leading newlines/spaces.
    static func minimumCharsForFirstVisibleCharacter(in text: String) -> Int {
        var count = 0
        for ch in text {
            count += 1
            if !ch.isWhitespace && !ch.isNewline {
                return count
            }
        }
        return text.count
    }

    /// Slices `text` at a natural boundary near `maxChars` and closes any unclosed
    /// triple-backtick code fence so `RichMarkdownView` renders cleanly during
    /// progressive reveal instead of flashing raw backticks.
    static func safeMarkdownPrefix(_ text: String, maxChars: Int) -> String {
        guard maxChars > 0 else { return "" }
        let effectiveMax = max(maxChars, minimumCharsForFirstVisibleCharacter(in: text))
        guard let baseEnd = text.index(text.startIndex, offsetBy: effectiveMax, limitedBy: text.endIndex) else {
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

    /// Allocation-free UTF-8 scan checking whether `markdown` ends inside an
    /// unclosed triple-backtick code fence.
    private static func hasUnclosedCodeFence(_ markdown: String) -> Bool {
        var inFence = false
        var atLineStart = true
        var backtickRun = 0
        for byte in markdown.utf8 {
            if byte == 0x0A { // '\n'
                if atLineStart && backtickRun >= 3 {
                    inFence.toggle()
                }
                atLineStart = true
                backtickRun = 0
            } else if atLineStart {
                if byte == 0x20 || byte == 0x09 {
                    if backtickRun > 0 {
                        if backtickRun >= 3 {
                            inFence.toggle()
                        }
                        atLineStart = false
                        backtickRun = 0
                    }
                } else if byte == 0x60 { // '`'
                    backtickRun += 1
                } else {
                    if backtickRun >= 3 {
                        inFence.toggle()
                    }
                    atLineStart = false
                    backtickRun = 0
                }
            }
        }
        if atLineStart && backtickRun >= 3 {
            inFence.toggle()
        }
        return inFence
    }

    private func ensureTimerRunning() {
        guard tickTask == nil else { return }
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.tickInterval)
                guard !Task.isCancelled, let self else { break }
                if !self.advanceOneTick() {
                    break
                }
                if self.activeReveal == nil {
                    break
                }
            }
            if let self {
                self.tickTask = nil
            }
        }
    }

    private func stopTimer() {
        tickTask?.cancel()
        tickTask = nil
    }

    private func trimKnownIfNeeded() {
        guard knownBlockLengths.count > Self.maxTrackedBlocks else { return }
        let activeID = activeReveal?.blockID
        let excess = knownBlockLengths.count - Self.maxTrackedBlocks
        var removed = 0
        for key in knownBlockLengths.keys where key != activeID {
            knownBlockLengths.removeValue(forKey: key)
            knownBlockUTF8Counts.removeValue(forKey: key)
            removed += 1
            if removed >= excess { break }
        }
    }
}
