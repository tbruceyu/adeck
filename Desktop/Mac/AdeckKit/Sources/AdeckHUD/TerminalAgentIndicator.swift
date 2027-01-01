import SwiftUI
import AdeckCore

public struct TerminalAgentIndicator: View {
    private let surfaceId: String
    private let size: CGFloat
    private let style: Style
    private let appState = AdeckHUDManager.shared.appState
    @ObservedObject private var hooksSettings = AgentHooksSettings.shared

    public enum Style {
        case badge
        case inline
    }

    public init(surfaceId: String, size: CGFloat = 26, style: Style = .badge) {
        self.surfaceId = surfaceId
        self.size = size
        self.style = style
    }

    public var body: some View {
        if hooksSettings.isEnabled, let session = currentSession {
            content(for: session)
                .accessibilityLabel(accessibilityLabel(for: session))
                .transition(.move(edge: .leading).combined(with: .opacity))
                .animation(.spring(response: 0.24, dampingFraction: 0.82), value: session.status)
        }
    }

    @ViewBuilder
    private func content(for session: SessionSnapshot) -> some View {
        switch style {
        case .badge:
            MascotView(source: session.source, status: session.status, size: size)
                .environment(\.colorScheme, .dark)
                .frame(width: size + 8, height: size + 8)
                .padding(4)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.black.opacity(0.58))
                        .shadow(color: .black.opacity(0.24), radius: 8, y: 2)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color.white.opacity(borderOpacity(for: session.status)), lineWidth: 1)
                )

        case .inline:
            MascotView(source: session.source, status: session.status, size: size)
                .frame(width: size, height: size)
        }
    }

    /// Idle means the current turn finished, not that the interactive CLI
    /// exited. AppState removes the session when its process or terminal
    /// surface closes, so keep the mascot visible for idle sessions too.
    private var currentSession: SessionSnapshot? {
        TerminalAgentSessionResolver.currentSession(
            forSurfaceId: surfaceId,
            sessions: Array(appState.sessions.values)
        )
    }

    private func borderOpacity(for status: AgentStatus) -> Double {
        switch status {
        case .waitingApproval, .waitingQuestion: return 0.5
        case .errored: return 0.45
        case .running, .processing: return 0.28
        case .idle: return 0.16
        }
    }

    private func accessibilityLabel(for session: SessionSnapshot) -> String {
        "\(session.source) \(String(describing: session.status))"
    }
}

/// Supplies a terminal label with the in-memory title of the agent session
/// bound to that exact surface. The caller owns presentation so this can be
/// embedded in tab rows without duplicating their typography and layout.
public struct TerminalAgentTabLabel<Content: View>: View {
    private let surfaceId: String
    private let mascotSize: CGFloat
    private let showsMascot: Bool
    private let fallback: String
    private let foregroundProcess: () -> (pid: Int?, executablePath: String?)
    private let content: (String) -> Content
    private let appState = AdeckHUDManager.shared.appState
    @ObservedObject private var hooksSettings = AgentHooksSettings.shared

    public init(
        surfaceId: String,
        mascotSize: CGFloat,
        showsMascot: Bool = true,
        fallback: String,
        foregroundProcess: @escaping () -> (pid: Int?, executablePath: String?),
        @ViewBuilder content: @escaping (String) -> Content
    ) {
        self.surfaceId = surfaceId
        self.mascotSize = mascotSize
        self.showsMascot = showsMascot
        self.fallback = fallback
        self.foregroundProcess = foregroundProcess
        self.content = content
    }

    public var body: some View {
        let session: SessionSnapshot? = {
            guard hooksSettings.isEnabled else { return nil }
            let foreground = foregroundProcess()
            return TerminalAgentSessionResolver.currentSession(
                forSurfaceId: surfaceId,
                sessions: Array(appState.sessions.values),
                foregroundPID: foreground.pid,
                foregroundExecutablePath: foreground.executablePath,
                requireForegroundMatch: true,
                processGroupIDForPID: { pid in
                    guard pid > 0 else { return nil }
                    let pgid = getpgid(pid)
                    return pgid > 0 ? pgid : nil
                }
            )
        }()
        HStack(spacing: 3) {
            if showsMascot, let session {
                MascotView(source: session.source, status: session.status, size: mascotSize)
                    .frame(width: mascotSize, height: mascotSize)
            }
            content(TerminalAgentTitleResolver.displayTitle(
                for: session,
                fallback: fallback
            ))
        }
    }
}
