#if os(macOS)
import Foundation

/// Supported live subscription quota providers.
enum QuotaProviderID: String, CaseIterable, Identifiable, Hashable, Sendable {
    case cursor
    case codex
    case claude
    case agy

    var id: String { rawValue }

    /// Canonical identifier accepted by `AgentBrandIcon`.
    var brandSource: String { rawValue }

    /// Product display name (brand names are intentionally not translated).
    var displayName: String {
        switch self {
        case .cursor: "Cursor"
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .agy: "Antigravity"
        }
    }

    /// Maps an Agent session or process source identifier (e.g. `"google-antigravity"`,
    /// `"claude-code"`, `"cursor-agent"`, `"codex"`) to its live quota provider, if any.
    static func from(agentSource: String?) -> QuotaProviderID? {
        guard let raw = agentSource?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let normalized = raw.lowercased()
        switch normalized {
        case "cursor", "cursor-agent", "cursor_agent", "cursor-cli", "cursor_cli":
            return .cursor
        case "codex", "openai-codex", "openai_codex", "codex-cli":
            return .codex
        case "claude", "claude-code", "claude_code", "claudecode":
            return .claude
        case "agy", "antigravity", "google-antigravity", "googleantigravity",
             "google-anti-gravity", "antigravity-cli", "antigravity-ide":
            return .agy
        default:
            if normalized.hasPrefix("google-antigravity") || normalized.hasPrefix("antigravity") {
                return .agy
            }
            if normalized.hasPrefix("cursor") {
                return .cursor
            }
            if normalized.hasPrefix("claude") {
                return .claude
            }
            if normalized.hasPrefix("codex") {
                return .codex
            }
            return nil
        }
    }
}

/// Toggle between compact single-line rows and detailed multi-window cards.
enum QuotaDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case detailed
    case compact

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .detailed: String(localized: "Detailed")
        case .compact: String(localized: "Compact")
        }
    }
}

/// Toggle between showing consumed percentage (`Used`) and remaining capacity (`Remaining`).
enum QuotaMetricMode: String, CaseIterable, Identifiable, Sendable {
    case used
    case remaining

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .used: String(localized: "Used")
        case .remaining: String(localized: "Remaining")
        }
    }

    func toggled() -> QuotaMetricMode {
        self == .used ? .remaining : .used
    }
}

/// A single rate-limit or billing-cycle usage window reported by a provider.
struct QuotaWindow: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let usedPercent: Double
    let resetsAt: Date?
    let detailText: String?
    let isPrimary: Bool

    init(
        id: String,
        label: String,
        usedPercent: Double,
        resetsAt: Date? = nil,
        detailText: String? = nil,
        isPrimary: Bool = false
    ) {
        self.id = id
        self.label = label
        self.usedPercent = min(100, max(0, usedPercent))
        self.resetsAt = resetsAt
        self.detailText = detailText
        self.isPrimary = isPrimary
    }

    var remainingPercent: Double {
        min(100, max(0, 100 - usedPercent))
    }

    func displayedPercent(for mode: QuotaMetricMode) -> Double {
        switch mode {
        case .used: usedPercent
        case .remaining: remainingPercent
        }
    }

    func formattedPercent(for mode: QuotaMetricMode) -> String {
        "\(Int(displayedPercent(for: mode).rounded()))%"
    }
}

/// Secondary overage, on-demand spend, or prepaid credit balance.
struct QuotaExtraUsage: Equatable, Sendable {
    let label: String
    let isEnabled: Bool
    let summaryText: String
    let usedPercent: Double?
}

/// Freshness indicator for a fetched provider quota snapshot.
enum QuotaFreshness: Equatable, Sendable {
    case live
    case cached(Date)
    case stale(Date)
}

/// Fetch outcome for a single live subscription quota provider.
enum QuotaProviderState: Equatable, Sendable {
    case available(windows: [QuotaWindow], extra: QuotaExtraUsage?, freshness: QuotaFreshness)
    case sessionExpired
    case unavailable
    case notConfigured
}

/// Local token & estimated API cost summary from `TokenUsageAggregator`.
struct QuotaLocalSummary: Identifiable, Equatable, Sendable {
    let sourceID: String
    let displayName: String
    let todayTokens: UInt64
    let todayCostUSD: Double?
    let sevenDayTokens: UInt64
    let sevenDayCostUSD: Double?

    var id: String { sourceID }

    var hasData: Bool {
        todayTokens > 0 || sevenDayTokens > 0
    }
}

/// Complete display snapshot for one live quota provider.
struct QuotaProviderSnapshot: Identifiable, Equatable, Sendable {
    let id: QuotaProviderID
    let planLabel: String?
    let state: QuotaProviderState
    let updatedAt: Date?
    let localFallback: QuotaLocalSummary?

    var primaryWindow: QuotaWindow? {
        guard case .available(let windows, _, _) = state else { return nil }
        return windows.first(where: \.isPrimary) ?? windows.first
    }

    var secondaryWindows: [QuotaWindow] {
        guard case .available(let windows, _, _) = state else { return [] }
        let primaryID = primaryWindow?.id
        return windows.filter { $0.id != primaryID }
    }

    var extraUsage: QuotaExtraUsage? {
        guard case .available(_, let extra, _) = state else { return nil }
        return extra
    }

    var freshness: QuotaFreshness? {
        guard case .available(_, _, let freshness) = state else { return nil }
        return freshness
    }

    var isAvailable: Bool {
        primaryWindow != nil
    }

    func withLocalFallback(_ fallback: QuotaLocalSummary?) -> QuotaProviderSnapshot {
        QuotaProviderSnapshot(
            id: id,
            planLabel: planLabel,
            state: state,
            updatedAt: updatedAt,
            localFallback: fallback
        )
    }

    func markedStale(at date: Date) -> QuotaProviderSnapshot {
        guard case .available(let windows, let extra, _) = state else { return self }
        return QuotaProviderSnapshot(
            id: id,
            planLabel: planLabel,
            state: .available(windows: windows, extra: extra, freshness: .stale(updatedAt ?? date)),
            updatedAt: updatedAt,
            localFallback: localFallback
        )
    }
}

/// Compact summary selected for the top-right titlebar capsule.
struct QuotaTitlebarSummary: Equatable, Sendable {
    let provider: QuotaProviderID
    let window: QuotaWindow
    let planLabel: String?
}

/// Pure formatting and selection helpers for quota displays.
enum QuotaFormatting {
    /// Formats remaining time until a quota window resets (e.g. `21d 17h`, `4h 12m`).
    static func formatCountdown(until resetsAt: Date?, now: Date = Date()) -> String? {
        guard let resetsAt else { return nil }
        let totalSeconds = Int(resetsAt.timeIntervalSince(now))
        if totalSeconds <= 0 {
            return String(localized: "Resetting")
        }

        let days = totalSeconds / 86_400
        let hours = (totalSeconds % 86_400) / 3_600
        let minutes = (totalSeconds % 3_600) / 60

        if days > 0 && hours > 0 {
            return String(
                format: String(localized: "%lldd %lldh"),
                Int64(days),
                Int64(hours)
            )
        }
        if days > 0 {
            return String(format: String(localized: "%lldd"), Int64(days))
        }
        if hours > 0 && minutes > 0 {
            return String(
                format: String(localized: "%lldh %lldm"),
                Int64(hours),
                Int64(minutes)
            )
        }
        if hours > 0 {
            return String(format: String(localized: "%lldh"), Int64(hours))
        }
        if minutes > 0 {
            return String(format: String(localized: "%lldm"), Int64(minutes))
        }
        return String(localized: "< 1m")
    }

    /// Formats cent-denominated USD spend (e.g. `55965` -> `$559.65`).
    static func formatCentsUSD(_ cents: Double) -> String {
        AgentModelPricing.formatUSD(max(0, cents) / 100.0)
    }

    /// Selects the quota summary for the compact titlebar capsule.
    /// When `preferredProvider` (the Agent running in the currently focused terminal)
    /// has an available live quota snapshot, it takes precedence; otherwise falls back
    /// to the highest-utilization live provider.
    static func selectTitlebarSummary(
        from snapshots: [QuotaProviderSnapshot],
        preferredProvider: QuotaProviderID? = nil
    ) -> QuotaTitlebarSummary? {
        let candidates: [QuotaTitlebarSummary] = snapshots.compactMap { snapshot in
            guard let window = snapshot.primaryWindow else { return nil }
            return QuotaTitlebarSummary(
                provider: snapshot.id,
                window: window,
                planLabel: snapshot.planLabel
            )
        }
        guard !candidates.isEmpty else { return nil }

        if let preferredProvider,
           let focused = candidates.first(where: { $0.provider == preferredProvider }) {
            return focused
        }

        return candidates.max { lhs, rhs in
            if abs(lhs.window.usedPercent - rhs.window.usedPercent) > 0.05 {
                return lhs.window.usedPercent < rhs.window.usedPercent
            }
            let lhsOrder = QuotaProviderID.allCases.firstIndex(of: lhs.provider) ?? 0
            let rhsOrder = QuotaProviderID.allCases.firstIndex(of: rhs.provider) ?? 0
            return lhsOrder > rhsOrder
        }
    }

    /// Sorts provider snapshots so active providers appear first, placing any
    /// `preferredProvider` (focused terminal Agent) at the top of its state group,
    /// then ordering by displayed percentage descending in the active metric mode.
    static func sortSnapshots(
        _ snapshots: [QuotaProviderSnapshot],
        metricMode: QuotaMetricMode,
        preferredProvider: QuotaProviderID? = nil
    ) -> [QuotaProviderSnapshot] {
        snapshots.sorted { lhs, rhs in
            let lhsRank = stateSortRank(lhs.state)
            let rhsRank = stateSortRank(rhs.state)
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }
            if let preferredProvider {
                let lhsPreferred = lhs.id == preferredProvider
                let rhsPreferred = rhs.id == preferredProvider
                if lhsPreferred != rhsPreferred {
                    return lhsPreferred
                }
            }
            if let lhsWindow = lhs.primaryWindow, let rhsWindow = rhs.primaryWindow {
                let lhsValue = lhsWindow.displayedPercent(for: metricMode)
                let rhsValue = rhsWindow.displayedPercent(for: metricMode)
                if abs(lhsValue - rhsValue) > 0.05 {
                    return lhsValue > rhsValue
                }
            }
            let lhsOrder = QuotaProviderID.allCases.firstIndex(of: lhs.id) ?? 0
            let rhsOrder = QuotaProviderID.allCases.firstIndex(of: rhs.id) ?? 0
            return lhsOrder < rhsOrder
        }
    }

    private static func stateSortRank(_ state: QuotaProviderState) -> Int {
        switch state {
        case .available: 0
        case .sessionExpired: 1
        case .unavailable: 2
        case .notConfigured: 3
        }
    }
}
#endif
