import SwiftUI
import AdeckCore

/// Lightweight, view-facing descriptor of a non-idle agent session. Built by
/// `AppState.runningAgents`, consumed by `RunningAgentBadge`.
struct RunningAgentInfo: Identifiable, Equatable {
    /// Backing session id — stable identity for the cross-fade transition.
    let id: String
    /// Agent source ("codex", "cursor", …) routed to the matching mascot.
    let source: String
    let status: AgentStatus
}

/// A compact badge that surfaces the currently-running agents.
///
/// When one or more agents are active it shows their pixel mascot, cross-fading
/// to the next agent every `interval` seconds. With no active agent it shows
/// the caller-provided `fallback` (e.g. the titlebar's default icon). Every
/// change — rotation, an agent appearing/finishing — animates as a fade.
///
/// Reads the shared `AdeckHUDManager` state, so it stays in sync with the
/// same session tracking that drives the dynamic island.
public struct RunningAgentBadge<Fallback: View>: View {
    private let size: CGFloat
    private let interval: TimeInterval
    private let animateMascot: Bool
    private let fallback: Fallback

    /// Index into the current `runningAgents` list; advanced on the timer.
    @State private var index = 0

    private var appState: AppState { AdeckHUDManager.shared.appState }

    /// - Parameters:
    ///   - size: Rendered mascot edge length in points.
    ///   - interval: Seconds between rotations when more than one agent runs.
    ///   - fallback: Shown when no agent is active.
    public init(
        size: CGFloat = 18,
        interval: TimeInterval = 10,
        animateMascot: Bool = true,
        @ViewBuilder fallback: () -> Fallback
    ) {
        self.size = size
        self.interval = interval
        self.animateMascot = animateMascot
        self.fallback = fallback()
    }

    public var body: some View {
        let agents = appState.runningAgents
        let current = agents.isEmpty ? nil : agents[min(index, agents.count - 1)]
        // Distinct key per displayed state so the opacity transition fires on
        // every change (agent → other agent, agent → none, none → agent).
        let transitionKey = current?.id ?? "__default__"

        ZStack {
            if let current {
                MascotView(
                    source: current.source,
                    status: current.status,
                    size: size,
                    animationsEnabled: animateMascot
                )
                    .id(current.id)
                    .transition(.opacity)
            } else {
                fallback
                    .transition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .animation(.easeInOut(duration: 0.4), value: transitionKey)
        .help(runningTooltip(for: agents))
        .accessibilityLabel(runningTooltip(for: agents))
        .task {
            // Fixed-cadence rotation. Reading `runningAgents` fresh each tick
            // keeps the cycle aligned with sessions that start/stop meanwhile.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                let count = appState.runningAgents.count
                index = count > 1 ? (index + 1) % count : 0
            }
        }
    }

    private func runningTooltip(for agents: [RunningAgentInfo]) -> String {
        guard !agents.isEmpty else { return L10n.shared["agent_status"] }
        let names = agents.map {
            var snap = SessionSnapshot()
            snap.source = $0.source
            return snap.sourceLabel
        }
        return String(
            format: L10n.shared["running_agents_tooltip"],
            agents.count,
            names.joined(separator: ", ")
        )
    }
}
