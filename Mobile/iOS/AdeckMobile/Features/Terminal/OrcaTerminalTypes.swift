import Foundation
import UIKit

enum TerminalArrowKey: Equatable, Sendable {
    case up
    case down
    case left
    case right

    fileprivate var csiLetter: UInt8 {
        switch self {
        case .up: return 0x41    // A
        case .down: return 0x42  // B
        case .right: return 0x43 // C
        case .left: return 0x44  // D
        }
    }
}

/// Orca-style 3-state sticky modifier latch:
/// - `.off`: inactive
/// - `.once`: arms for the next single keystroke, then auto-releases
/// - `.locked`: stays active across multiple keystrokes until tapped again
enum TerminalStickyLatchState: String, Equatable, Sendable {
    case off
    case once
    case locked

    var isActive: Bool { self != .off }
}

struct TerminalModifierLatches: Equatable, Sendable {
    static let doubleTapInterval: TimeInterval = 0.35

    var controlState: TerminalStickyLatchState = .off
    var altState: TerminalStickyLatchState = .off
    var shiftState: TerminalStickyLatchState = .off

    var control: Bool {
        get { controlState.isActive }
        set { controlState = newValue ? .once : .off }
    }

    var alt: Bool {
        get { altState.isActive }
        set { altState = newValue ? .once : .off }
    }

    var shift: Bool {
        get { shiftState.isActive }
        set { shiftState = newValue ? .once : .off }
    }

    var isAnyActive: Bool {
        controlState.isActive || altState.isActive || shiftState.isActive
    }

    mutating func clear() {
        controlState = .off
        altState = .off
        shiftState = .off
    }

    /// Orca sticky tap logic: tap arms `.once`, quick double-tap promotes to `.locked`,
    /// any subsequent tap releases to `.off`.
    mutating func tapControl(doubleTap: Bool) {
        controlState = Self.nextState(from: controlState, doubleTap: doubleTap)
    }

    mutating func tapAlt(doubleTap: Bool) {
        altState = Self.nextState(from: altState, doubleTap: doubleTap)
    }

    mutating func tapShift(doubleTap: Bool) {
        shiftState = Self.nextState(from: shiftState, doubleTap: doubleTap)
    }

    private static func nextState(
        from current: TerminalStickyLatchState,
        doubleTap: Bool
    ) -> TerminalStickyLatchState {
        if doubleTap {
            return .locked
        }
        return current == .off ? .once : .off
    }

    /// Releases `.once` modifiers while preserving `.locked` modifiers.
    private mutating func releaseOneShot() {
        if controlState == .once { controlState = .off }
        if altState == .once { altState = .off }
        if shiftState == .once { shiftState = .off }
    }

    /// Encodes `text` with any active sticky modifiers and releases `.once` latches.
    /// Returns `nil` when no modifier latch is active so normal typing proceeds unchanged.
    mutating func consumeAndEncode(text: String) -> Data? {
        guard isAnyActive, !text.isEmpty else { return nil }
        let useCtrl = controlState.isActive
        let useAlt = altState.isActive
        let useShift = shiftState.isActive
        releaseOneShot()

        if text == "\t" && useShift && !useCtrl {
            return Data(useAlt ? [0x1B, 0x1B, 0x5B, 0x5A] : [0x1B, 0x5B, 0x5A])
        }

        var output = Data()
        if text.count == 1, let scalar = text.unicodeScalars.first, scalar.isASCII {
            var byte = UInt8(scalar.value)
            if useShift, byte >= 0x61 && byte <= 0x7A {
                byte -= 0x20
            }
            if useCtrl {
                if byte >= 0x41 && byte <= 0x5A {
                    byte -= 0x40
                } else if byte >= 0x61 && byte <= 0x7A {
                    byte -= 0x60
                } else {
                    switch byte {
                    case 0x20: byte = 0x00 // Ctrl+Space
                    case 0x5B: byte = 0x1B // Ctrl+[
                    case 0x5C: byte = 0x1C // Ctrl+\
                    case 0x5D: byte = 0x1D // Ctrl+]
                    case 0x5E: byte = 0x1E // Ctrl+^
                    case 0x5F: byte = 0x1F // Ctrl+_
                    default: break
                    }
                }
            }
            if useAlt { output.append(0x1B) }
            output.append(byte)
            return output
        }

        let transformed = useShift ? text.uppercased() : text
        if useAlt { output.append(0x1B) }
        output.append(Data(transformed.utf8))
        return output
    }

    /// Encodes a directional arrow key with any active sticky modifiers and mirrored
    /// terminal modes (DECCKM application cursor keys vs CSI), then releases `.once` latches.
    mutating func consumeAndEncodeArrow(
        _ key: TerminalArrowKey,
        modes: TerminalMirroredModes = TerminalMirroredModes()
    ) -> Data {
        let mod = 1
            + (shiftState.isActive ? 1 : 0)
            + (altState.isActive ? 2 : 0)
            + (controlState.isActive ? 4 : 0)
        releaseOneShot()
        if mod == 1 {
            let legacyAppCursor = modes.applicationCursorKeysMode && modes.kittyKeyboardFlags == 0
            return Data([0x1B, legacyAppCursor ? 0x4F : 0x5B, key.csiLetter])
        }
        return Data("\u{1b}[1;\(mod)".utf8) + Data([key.csiLetter])
    }
}

/// Live terminal mode flags mirrored from Orca's xterm document runtime.
struct TerminalMirroredModes: Equatable, Sendable {
    var bracketedPasteMode: Bool = false
    var altScreen: Bool = false
    var mouseTrackingMode: String = "none"
    var sgrMouseMode: Bool = false
    var sgrMousePixelsMode: Bool = false
    var applicationCursorKeysMode: Bool = false
    var kittyKeyboardFlags: Int = 0
    var modifyOtherKeys: Int = 0

    /// Encodes special cursor/navigation/modified-enter sequences according to active
    /// terminal modes, mirroring Orca's `encodeTerminalKeyForModes`.
    func encodeKey(_ raw: String) -> String {
        switch raw {
        case "\u{1b}[13;2u": // Shift+Enter
            if kittyKeyboardFlags > 0 { return "\u{1b}[13;2u" }
            if modifyOtherKeys >= 2 { return "\u{1b}[27;2;13~" }
            return "\n"
        case "\u{1b}[13;3u": // Alt+Enter
            if kittyKeyboardFlags > 0 { return "\u{1b}[13;3u" }
            if modifyOtherKeys >= 2 { return "\u{1b}[27;3;13~" }
            return "\u{1b}\r"
        case "\u{1b}[13;5u": // Ctrl+Enter
            return kittyKeyboardFlags > 0 ? "\u{1b}[13;5u" : "\r"
        default:
            break
        }

        // Legacy DECCKM sends unmodified arrows, Home, and End as SS3 (\x1bO...).
        if applicationCursorKeysMode && kittyKeyboardFlags == 0,
           raw.count == 3,
           raw.hasPrefix("\u{1b}["),
           let suffix = raw.last,
           "ABCDHF".contains(suffix) {
            return "\u{1b}O\(suffix)"
        }
        return raw
    }

    /// Wraps pasted text in DECSET 2004 bracketed paste markers when enabled by the remote TUI.
    func wrapPaste(_ text: String) -> Data {
        guard bracketedPasteMode else {
            return Data(text.utf8)
        }
        // Strip nested bracketed paste terminators so untrusted clipboard text cannot escape.
        let sanitized = text.replacingOccurrences(of: "\u{1b}[201~", with: "")
        return Data(("\u{1b}[200~" + sanitized + "\u{1b}[201~").utf8)
    }
}

struct TerminalCellBox: Equatable, Sendable {
    let cellWidth: Double
    let cellHeight: Double
    let fontScale: Double
}

enum TerminalGridFit {
    static let minCols = 20
    static let minRows = 4
    private static let exactFitTolerance = 1e-6

    /// Exact port of Orca's `fitDimensionsFromCell` so native resize calculations
    /// match xterm's measured cell metrics down to sub-pixel tolerance.
    static func fitDimensions(
        cellWidth: Double,
        cellHeight: Double,
        viewportWidth: Double,
        viewportHeight: Double
    ) -> (cols: Int, rows: Int)? {
        guard cellWidth > 0, cellHeight > 0, viewportWidth > 0, viewportHeight > 0 else {
            return nil
        }
        let cols = Int(floor(viewportWidth / cellWidth + exactFitTolerance))
        guard cols >= minCols else { return nil }
        let rows = max(minRows, Int(floor(viewportHeight / cellHeight + exactFitTolerance)))
        return (min(cols, 400), min(rows, 200))
    }
}

enum TerminalFontChoice: String, CaseIterable, Identifiable, Sendable {
    case system
    case jetbrainsMono = "jetbrains-mono"
    case firaCode = "fira-code"
    case geistMono = "geist-mono"
    case menlo
    case courierNew = "courier-new"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return String(localized: "SF Mono (System)")
        case .jetbrainsMono: return "JetBrains Mono"
        case .firaCode: return "Fira Code"
        case .geistMono: return "Geist Mono"
        case .menlo: return "Menlo"
        case .courierNew: return "Courier New"
        }
    }

    var fontStylePayload: [String: Any] {
        [
            "font": rawValue,
            "lineHeight": 1.0,
            "weight": 400,
        ]
    }
}

enum TerminalThemePalette {
    static let backgroundHex = "#141A21"
    static let backgroundUIColor = UIColor(red: 0.08, green: 0.1, blue: 0.13, alpha: 1)

    static var xtermThemePayload: [String: Any] {
        [
            "theme": [
                "background": "#141A21",
                "foreground": "#E6EDF3",
                "cursor": "#E6EDF3",
                "cursorAccent": "#141A21",
                "selectionBackground": "#2C4B7C",
                "selectionForeground": "#F0F6FC",
                "black": "#151921",
                "red": "#F7768E",
                "green": "#7EE787",
                "yellow": "#E3B341",
                "blue": "#58A6FF",
                "magenta": "#BC8CFF",
                "cyan": "#76E3EA",
                "white": "#C9D1D9",
                "brightBlack": "#484F58",
                "brightRed": "#FF9492",
                "brightGreen": "#AFF5B4",
                "brightYellow": "#F2CC60",
                "brightBlue": "#79C0FF",
                "brightMagenta": "#D2A8FF",
                "brightCyan": "#A5F3FC",
                "brightWhite": "#F0F6FC",
            ],
            "minimumContrastRatio": 3,
        ]
    }

    static let selectionChromePayload: [String: String] = [
        "surface": "#232833",
        "text": "#F5F7FA",
        "line": "rgba(255, 255, 255, 0.14)",
        "pressed": "rgba(120, 120, 128, 0.36)",
        "accent": "#47B8DB",
    ]
}

enum RemoteTerminalFrame {
    private static let synchronizedOutputStart = Data("\u{1b}[?2026h".utf8)
    private static let synchronizedOutputEnd = Data("\u{1b}[?2026l".utf8)
    private static let rowHopMarker = Data(";1H".utf8)

    static func renderable(_ payload: Data, isFullSnapshot: Bool) -> Data {
        guard !isFullSnapshot else { return payload }
        var frame = synchronizedOutputStart
        frame.append(payload)
        frame.append(synchronizedOutputEnd)
        return frame
    }

    /// For incremental deltas, only wrap multi-row or large updates in DEC 2026
    /// synchronized output so tiny single-row ticks paint with minimal overhead.
    static func renderableOptimized(_ payload: Data, isFullSnapshot: Bool) -> Data {
        guard !isFullSnapshot else { return payload }
        if shouldUseSynchronizedOutput(forDelta: payload) {
            return renderable(payload, isFullSnapshot: false)
        }
        return payload
    }

    static func shouldUseSynchronizedOutput(forDelta payload: Data) -> Bool {
        if payload.count >= 512 { return true }
        guard let first = payload.range(of: rowHopMarker) else { return false }
        return payload.range(of: rowHopMarker, in: first.upperBound..<payload.endIndex) != nil
    }
}

/// Exact port of Orca's pre-`web-ready` pending message queue (`terminal-webview-pending-messages.ts`).
/// Ensures `init` and `clear` supersede stale queued `write` messages so pre-snapshot
/// chunks can never corrupt a newly initialized terminal buffer.
struct OrcaTerminalPendingMessageQueue {
    enum MessageKind {
        case `init`
        case write
        case clear
        case other
    }

    struct Entry {
        let kind: MessageKind
        let payload: [String: Any]
    }

    static let maxEntries = 256
    private(set) var entries: [Entry] = []
    private(set) var overflowedWrites = false

    var isEmpty: Bool { entries.isEmpty }
    var count: Int { entries.count }

    mutating func enqueue(_ payload: [String: Any], kind: MessageKind) {
        switch kind {
        case .`init`:
            // Supersede earlier init/write/clear messages while preserving settings.
            entries.removeAll { $0.kind == .`init` || $0.kind == .write || $0.kind == .clear }
            overflowedWrites = false
            entries.append(Entry(kind: kind, payload: payload))
        case .clear:
            entries.removeAll { $0.kind == .write || $0.kind == .clear }
            overflowedWrites = false
            entries.append(Entry(kind: kind, payload: payload))
        case .write:
            if entries.count >= Self.maxEntries {
                // Drop queued writes on overflow and request a fresh snapshot once ready.
                entries.removeAll { $0.kind == .write }
                overflowedWrites = true
                return
            }
            entries.append(Entry(kind: kind, payload: payload))
        case .other:
            if entries.count >= Self.maxEntries {
                if let firstWrite = entries.firstIndex(where: { $0.kind == .write }) {
                    entries.remove(at: firstWrite)
                    overflowedWrites = true
                } else {
                    entries.removeFirst()
                }
            }
            entries.append(Entry(kind: kind, payload: payload))
        }
    }

    mutating func drain() -> [[String: Any]] {
        let drained = entries.map(\.payload)
        entries.removeAll(keepingCapacity: true)
        overflowedWrites = false
        return drained
    }

    mutating func clear() {
        entries.removeAll(keepingCapacity: true)
        overflowedWrites = false
    }
}

/// Port of Orca's `createTerminalWriteCoalescer` + parse-ack backpressure
/// (`terminal-write-coalescer.ts` & `terminal-output-ack.ts`).
/// Batches burst PTY output over a 48ms window (shortened to 16ms for 180ms after user
/// interaction), caps pending size at 512 KiB, and holds the next batch until xterm
/// reports `write-parsed` (with a 500ms watchdog so a dropped ack never stalls rendering).
@MainActor
final class TerminalWriteCoalescer {
    static let flushWindowSeconds: TimeInterval = 0.048
    static let interactiveFlushWindowSeconds: TimeInterval = 0.016
    static let interactiveDurationSeconds: TimeInterval = 0.180
    static let maxPendingUTF16Units: Int = 512 * 1024
    static let ackHoldMaxSeconds: TimeInterval = 0.500

    private let deliver: (String, Int) -> Void
    private var pendingChunks: [String] = []
    private var pendingUnits = 0
    private var nextAckID = 0
    private var blockingAckSentAt: [Int: Date] = [:]
    private var flushTask: Task<Void, Never>?
    private var holdWatchdogTask: Task<Void, Never>?
    private var flushDeadline: Date = .distantFuture
    private var interactiveUntil: Date = .distantPast
    private var lastFlushAt: Date = .distantPast

    init(deliver: @escaping (String, Int) -> Void) {
        self.deliver = deliver
    }

    var hasPendingData: Bool { !pendingChunks.isEmpty }
    var inFlightAckCount: Int { blockingAckSentAt.count }

    func write(_ chunk: String) {
        guard !chunk.isEmpty else { return }
        let now = Date()
        pruneExpiredBlockingAcks(now: now)

        if pendingChunks.isEmpty && blockingAckSentAt.isEmpty
            && now.timeIntervalSince(lastFlushAt) >= currentFlushWindow(now: now) {
            deliverBatch(chunk, now: now)
            return
        }

        pendingChunks.append(chunk)
        pendingUnits += chunk.utf16.count

        if pendingUnits > Self.maxPendingUTF16Units && blockingAckSentAt.isEmpty {
            flushNow()
            return
        }
        if !blockingAckSentAt.isEmpty {
            if pendingUnits > Self.maxPendingUTF16Units * 2 {
                // Hard safety ceiling to avoid unbounded memory if xterm never acks.
                flushNow()
            } else {
                armHoldWatchdog()
            }
            return
        }
        if flushTask == nil {
            scheduleFlush(now: now)
        }
    }

    func markInteractive() {
        let now = Date()
        interactiveUntil = now.addingTimeInterval(Self.interactiveDurationSeconds)
        pruneExpiredBlockingAcks(now: now)
        if !pendingChunks.isEmpty && blockingAckSentAt.isEmpty {
            scheduleFlush(now: now)
        }
    }

    func ackParsed(_ ackID: Int) {
        blockingAckSentAt.removeValue(forKey: ackID)
        let now = Date()
        pruneExpiredBlockingAcks(now: now)
        guard !pendingChunks.isEmpty, blockingAckSentAt.isEmpty else { return }
        cancelHoldWatchdog()
        if now.timeIntervalSince(lastFlushAt) >= currentFlushWindow(now: now) {
            flushNow()
        } else {
            scheduleFlush(now: now)
        }
    }

    func flushNow() {
        cancelFlushTask()
        cancelHoldWatchdog()
        guard !pendingChunks.isEmpty else { return }
        let combined = pendingChunks.joined()
        pendingChunks.removeAll(keepingCapacity: true)
        pendingUnits = 0
        deliverBatch(combined, now: Date())
    }

    func clear() {
        cancelFlushTask()
        cancelHoldWatchdog()
        pendingChunks.removeAll(keepingCapacity: true)
        pendingUnits = 0
        blockingAckSentAt.removeAll(keepingCapacity: true)
        lastFlushAt = .distantPast
        interactiveUntil = .distantPast
    }

    private func deliverBatch(_ data: String, now: Date) {
        lastFlushAt = now
        nextAckID += 1
        let ackID = nextAckID
        blockingAckSentAt[ackID] = now
        deliver(data, ackID)
    }

    private func currentFlushWindow(now: Date) -> TimeInterval {
        now < interactiveUntil ? Self.interactiveFlushWindowSeconds : Self.flushWindowSeconds
    }

    private func pruneExpiredBlockingAcks(now: Date) {
        blockingAckSentAt = blockingAckSentAt.filter { _, sentAt in
            now.timeIntervalSince(sentAt) < Self.ackHoldMaxSeconds
        }
    }

    private func scheduleFlush(now: Date) {
        let window = currentFlushWindow(now: now)
        let elapsed = now.timeIntervalSince(lastFlushAt)
        let remainder = min(window, max(0, window - elapsed))
        let candidateDeadline = now.addingTimeInterval(remainder)
        if flushTask != nil && candidateDeadline >= flushDeadline {
            return
        }
        cancelFlushTask()
        flushDeadline = candidateDeadline
        let delayNanos = UInt64(max(1, remainder * 1_000_000_000))
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNanos)
            guard !Task.isCancelled, let self else { return }
            self.flushTask = nil
            self.flushDeadline = .distantFuture
            let fireNow = Date()
            self.pruneExpiredBlockingAcks(now: fireNow)
            guard !self.pendingChunks.isEmpty else { return }
            if !self.blockingAckSentAt.isEmpty {
                self.armHoldWatchdog()
                return
            }
            self.flushNow()
        }
    }

    private func armHoldWatchdog() {
        guard holdWatchdogTask == nil, !pendingChunks.isEmpty else { return }
        let nanos = UInt64(Self.ackHoldMaxSeconds * 1_000_000_000)
        holdWatchdogTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self else { return }
            self.holdWatchdogTask = nil
            self.blockingAckSentAt.removeAll(keepingCapacity: true)
            self.flushNow()
        }
    }

    private func cancelFlushTask() {
        flushTask?.cancel()
        flushTask = nil
        flushDeadline = .distantFuture
    }

    private func cancelHoldWatchdog() {
        holdWatchdogTask?.cancel()
        holdWatchdogTask = nil
    }
}

// MARK: - Persisted terminal UX models (History, Custom Keys, D-Pad placement)

struct TerminalCustomKey: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var label: String
    var sequence: String

    init(id: String = UUID().uuidString, label: String, sequence: String) {
        self.id = id
        self.label = label
        self.sequence = sequence
    }
}

struct TerminalDirectionPadPlacement: Codable, Equatable, Sendable {
    var left: Double?
    var bottom: Double
    var locked: Bool

    static let `default` = TerminalDirectionPadPlacement(left: nil, bottom: 10, locked: false)
}

@MainActor
final class TerminalCommandHistoryStore: ObservableObject {
    static let maxEntries = 40
    private let defaults: UserDefaults
    private let storageKey: String

    @Published private(set) var entries: [String] = []

    init(defaults: UserDefaults = .standard, storageKey: String = "terminal.commandHistory.v1") {
        self.defaults = defaults
        self.storageKey = storageKey
        self.entries = defaults.stringArray(forKey: storageKey) ?? []
    }

    func record(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        entries.removeAll { $0 == trimmed }
        entries.insert(trimmed, at: 0)
        if entries.count > Self.maxEntries {
            entries.removeLast(entries.count - Self.maxEntries)
        }
        defaults.set(entries, forKey: storageKey)
    }

    func remove(_ command: String) {
        entries.removeAll { $0 == command }
        defaults.set(entries, forKey: storageKey)
    }

    func clear() {
        entries.removeAll()
        defaults.removeObject(forKey: storageKey)
    }
}

@MainActor
final class TerminalCustomKeysStore: ObservableObject {
    private let defaults: UserDefaults
    private let storageKey: String

    @Published private(set) var keys: [TerminalCustomKey] = []

    init(defaults: UserDefaults = .standard, storageKey: String = "terminal.customKeys.v1") {
        self.defaults = defaults
        self.storageKey = storageKey
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([TerminalCustomKey].self, from: data) {
            keys = decoded
        }
    }

    func add(label: String, sequence: String) {
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLabel.isEmpty, !sequence.isEmpty else { return }
        keys.append(TerminalCustomKey(label: trimmedLabel, sequence: sequence))
        persist()
    }

    func delete(_ key: TerminalCustomKey) {
        keys.removeAll { $0.id == key.id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(keys) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

enum TerminalDirectionPadStore {
    private static let key = "terminal.dpadPlacement.v1"

    static func load(defaults: UserDefaults = .standard) -> TerminalDirectionPadPlacement {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(TerminalDirectionPadPlacement.self, from: data) else {
            return .default
        }
        return decoded
    }

    static func save(_ placement: TerminalDirectionPadPlacement, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(placement) {
            defaults.set(data, forKey: key)
        }
    }
}
