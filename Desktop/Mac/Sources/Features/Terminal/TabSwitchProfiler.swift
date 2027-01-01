#if os(macOS)
import Foundation
import os

/// Lightweight signpost + ring-buffer profiler tracking window tab-switch latency
/// and tab-model rebuild counts. Zero timers or background work when idle.
@MainActor
final class TabSwitchProfiler {
    static let shared = TabSwitchProfiler()

    enum Source: String, Sendable {
        case railClick = "rail_click"
        case keyboardShortcut = "keyboard_shortcut"
        case windowBecomeKey = "window_become_key"
        case newTab = "new_tab"
    }

    struct Sample: Equatable, Sendable {
        let source: Source
        let durationMs: Double
        let rebuildCount: Int
        let chromeReparentMs: Double
    }

    private struct ActiveSwitch {
        let source: Source
        let targetWindowID: ObjectIdentifier
        let startedAt: ContinuousClock.Instant
        let signpostState: OSSignpostIntervalState
        var rebuildCount: Int = 0
        var chromeReparentMs: Double = 0
    }

    private let signposter = OSSignposter(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "TabSwitch"
    )
    private let clock = ContinuousClock()
    private let maxSamples = 64

    private var active: ActiveSwitch?
    private(set) var samples: [Sample] = []
    private(set) var totalFullRebuilds: Int = 0
    private(set) var totalSelectionOnlyUpdates: Int = 0

    private init() {}

    func beginSwitch(source: Source, targetWindowID: ObjectIdentifier) {
        if let existing = active {
            signposter.endInterval("TabSwitch", existing.signpostState)
            active = nil
        }
        let id = signposter.makeSignpostID()
        let state = signposter.beginInterval(
            "TabSwitch",
            id: id,
            "\(source.rawValue, privacy: .public)"
        )
        active = ActiveSwitch(
            source: source,
            targetWindowID: targetWindowID,
            startedAt: clock.now,
            signpostState: state
        )
    }

    func recordFullRebuild() {
        totalFullRebuilds += 1
        active?.rebuildCount += 1
    }

    func recordSelectionOnlyUpdate() {
        totalSelectionOnlyUpdates += 1
    }

    func recordChromeReparent(durationMs: Double) {
        active?.chromeReparentMs += durationMs
    }

    func finishIfMatching(windowID: ObjectIdentifier) {
        guard let current = active, current.targetWindowID == windowID else { return }
        let elapsed = current.startedAt.duration(to: clock.now)
        let durationMs = Double(elapsed.components.seconds) * 1_000.0
            + Double(elapsed.components.attoseconds) / 1e15
        signposter.endInterval("TabSwitch", current.signpostState)
        active = nil

        samples.append(Sample(
            source: current.source,
            durationMs: durationMs,
            rebuildCount: current.rebuildCount,
            chromeReparentMs: current.chromeReparentMs
        ))
        if samples.count > maxSamples {
            samples.removeFirst(samples.count - maxSamples)
        }
    }

    var p50DurationMs: Double? {
        percentile(0.50)
    }

    var p95DurationMs: Double? {
        percentile(0.95)
    }

    private func percentile(_ q: Double) -> Double? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.map(\.durationMs).sorted()
        let index = min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * q)) - 1))
        return sorted[index]
    }

    func reset() {
        if let existing = active {
            signposter.endInterval("TabSwitch", existing.signpostState)
            active = nil
        }
        samples.removeAll()
        totalFullRebuilds = 0
        totalSelectionOnlyUpdates = 0
    }
}
#endif
