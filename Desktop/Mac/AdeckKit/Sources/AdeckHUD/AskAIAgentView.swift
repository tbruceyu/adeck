import AdeckCore
import SwiftUI

/// Renders the AdeckDaemon simplified app icon with a calm breathing glow while active.
///
/// Public so it can render both in the AdeckHUD status surfaces and inside
/// the AgenticLauncher panel (via `AdeckAgentIcon`).
public struct AskAIAgentView: View {
    let status: AgentStatus
    var size: CGFloat

    public init(status: AgentStatus, size: CGFloat = 27) {
        self.status = status
        self.size = size
    }

    public var body: some View {
        MascotView(
            source: AdeckHUDManager.agentTaskSource,
            status: status,
            size: size
        )
    }
}

/// App-facing wrapper for the AdeckDaemon / launcher icon with a simple phase, so callers
/// outside AdeckCore don't need to reference `AgentStatus`.
public struct AdeckAgentIcon: View {
    public enum Phase: Sendable { case thinking, done, failed }

    let phase: Phase
    var size: CGFloat

    public init(phase: Phase, size: CGFloat = 27) {
        self.phase = phase
        self.size = size
    }

    public var body: some View {
        ZStack(alignment: .bottomTrailing) {
            MascotView(
                source: AdeckHUDManager.agentTaskSource,
                status: phase == .thinking ? .running : .idle,
                size: size
            )
            if phase == .failed {
                let dotSize = max(5.0, min(7.0, size * 0.26))
                Circle()
                    .fill(Color.red)
                    .frame(width: dotSize, height: dotSize)
                    .overlay(
                        Circle()
                            .stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1)
                    )
            }
        }
        .frame(width: size, height: size)
    }
}
