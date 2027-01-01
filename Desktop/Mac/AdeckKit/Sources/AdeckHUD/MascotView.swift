import AdeckCore
import SwiftUI

// MARK: - Mascot Animation Speed Environment

private struct MascotSpeedKey: EnvironmentKey {
    static let defaultValue: Double = 1.0
}

extension EnvironmentValues {
    var mascotSpeed: Double {
        get { self[MascotSpeedKey.self] }
        set { self[MascotSpeedKey.self] = newValue }
    }
}

// MARK: - Breathing Metrics

/// Pure, testable parameters describing one frame of the calm breathing icon animation.
struct MascotBreathingFrame: Equatable {
    let iconOpacity: Double
    let iconScale: CGFloat
    let glowOpacity: Double
    let glowScale: CGFloat

    static let resting = MascotBreathingFrame(
        iconOpacity: 1.0,
        iconScale: 1.0,
        glowOpacity: 0.0,
        glowScale: 1.0
    )

    static func evaluate(status: AgentStatus, time: Double, speed: Double) -> MascotBreathingFrame {
        guard status.isActive, speed > 0 else { return .resting }
        let period: Double
        switch status {
        case .idle, .errored:
            return .resting
        case .running, .processing:
            period = 2.6
        case .waitingApproval, .waitingQuestion:
            period = 1.8
        }
        // Smooth 0...1 sinusoidal wave with zero vertical bounce or harsh flashing.
        let wave = 0.5 + 0.5 * sin((time * speed) * 2.0 * .pi / period)
        switch status {
        case .idle, .errored:
            return .resting
        case .running, .processing:
            return MascotBreathingFrame(
                iconOpacity: 0.58 + 0.42 * wave,
                iconScale: CGFloat(0.93 + 0.07 * wave),
                glowOpacity: 0.08 + 0.24 * wave,
                glowScale: CGFloat(0.90 + 0.16 * wave)
            )
        case .waitingApproval, .waitingQuestion:
            return MascotBreathingFrame(
                iconOpacity: 0.66 + 0.34 * wave,
                iconScale: CGFloat(0.94 + 0.06 * wave),
                glowOpacity: 0.16 + 0.30 * wave,
                glowScale: CGFloat(0.92 + 0.18 * wave)
            )
        }
    }
}

/// Renders the relevant supported Agent's brand icon with a calm breathing effect
/// when active (and static when idle so idle surfaces incur zero timer wakeups).
struct MascotView: View {
    let source: String
    let status: MascotAgentStatus
    var size: CGFloat = 27
    var animationsEnabled: Bool? = nil
    /// Optional explicit sample timestamp used by offscreen snapshots (e.g. menu-bar rendering).
    var fixedTime: Double? = nil

    @AppStorage(SettingsKey.mascotSpeed) private var speedPct = SettingsDefaults.mascotSpeed
    @ObservedObject private var animationGate = MascotAnimationGate.shared

    /// Canonical supported sources rendered by AdeckHUD.
    static let supportedBrandSources: [String] = [
        "claude",
        "codex",
        "cursor",
        "trae",
        "antigravity",
        "gemini",
        "opencode",
        "windsurf",
        "amp",
        "auggie",
        "goose",
        "crush",
        "aider",
        "copilot",
        "droid",
        "kiro",
        "qwen",
        "kimi",
        "pi",
        "hermes",
    ]

    /// Normalizes any supported source or alias to its canonical icon identifier.
    /// Unsupported sources fall back to `"claude"` so stale preferences never break rendering.
    static func canonicalSupportedSource(for rawSource: String) -> String {
        let normalized = rawSource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == AdeckHUDManager.agentTaskSource
            || normalized == AdeckHUDManager.botTaskSource {
            return AdeckHUDManager.agentTaskSource
        }
        switch normalized {
        case "claude", "claude-code":
            return "claude"
        case "codex", "openai":
            return "codex"
        case "cursor", "cursor-cli", "cursor-agent":
            return "cursor"
        case "trae", "traecn", "traecli", "trae-cli", "traex":
            return "trae"
        case "antigravity", "google-antigravity", "antigravity-cli", "agy":
            return "antigravity"
        case "gemini":
            return "gemini"
        case "opencode":
            return "opencode"
        case "windsurf", "windsurf-cascade", "cascade":
            return "windsurf"
        case "amp", "ampcode", "sourcegraph-amp":
            return "amp"
        case "auggie", "augment", "augment-cli", "augment-code":
            return "auggie"
        case "goose", "goose-cli", "block-goose":
            return "goose"
        case "crush", "charm-crush":
            return "crush"
        case "aider", "aider-chat":
            return "aider"
        case "copilot", "github-copilot", "github-copilot-cli":
            return "copilot"
        case "droid", "factory", "factory-droid":
            return "droid"
        case "kiro", "kiro-cli":
            return "kiro"
        case "qwen", "qwen-code", "qwencode":
            return "qwen"
        case "kimi", "kimi-cli", "kimicli":
            return "kimi"
        case "pi", "omp", "oh-my-pi", "oh my pi":
            return "pi"
        case "hermes", "hermes-agent", "hermes-agents":
            return "hermes"
        default:
            return "claude"
        }
    }

    private var canonicalSource: String {
        Self.canonicalSupportedSource(for: source)
    }

    private var speed: Double {
        Double(speedPct) / 100.0
    }

    private var shouldAnimate: Bool {
        let gateActive = animationsEnabled ?? animationGate.animationsActive
        return status.isActive && gateActive && speed > 0
    }

    private var glowColor: Color {
        switch status {
        case .waitingApproval:
            return Color(red: 0.96, green: 0.64, blue: 0.22)
        case .waitingQuestion:
            return Color(red: 0.38, green: 0.72, blue: 1.0)
        case .errored:
            return Color(red: 0.95, green: 0.34, blue: 0.32)
        case .idle, .running, .processing:
            return Self.brandTint(for: canonicalSource)
        }
    }

    private var attentionDotColor: Color? {
        switch status {
        case .waitingApproval:
            return Color(red: 0.96, green: 0.64, blue: 0.22)
        case .waitingQuestion:
            return Color(red: 0.38, green: 0.72, blue: 1.0)
        case .errored:
            return Color(red: 0.95, green: 0.34, blue: 0.32)
        case .idle, .running, .processing:
            return nil
        }
    }

    private static func brandTint(for canonicalSource: String) -> Color {
        switch canonicalSource {
        case "claude":
            return Color(red: 0.85, green: 0.47, blue: 0.34)
        case "codex":
            return Color(red: 0.30, green: 0.80, blue: 0.60)
        case "cursor":
            return Color(red: 0.40, green: 0.60, blue: 1.0)
        case "trae":
            return Color(red: 0.20, green: 0.90, blue: 0.52)
        case "antigravity":
            return Color(red: 0.42, green: 0.56, blue: 0.96)
        case "gemini":
            return Color(red: 0.38, green: 0.54, blue: 0.94)
        case "opencode":
            return Color(red: 0.70, green: 0.52, blue: 1.0)
        case "windsurf":
            return Color(red: 0.04, green: 0.71, blue: 0.64)
        case "amp":
            return Color(red: 0.95, green: 0.31, blue: 0.25)
        case "auggie":
            return Color(red: 0.22, green: 0.74, blue: 0.97)
        case "goose":
            return Color(red: 0.18, green: 0.83, blue: 0.75)
        case "crush":
            return Color(red: 0.93, green: 0.28, blue: 0.60)
        case "aider":
            return Color(red: 0.13, green: 0.77, blue: 0.37)
        case "copilot":
            return Color(red: 0.49, green: 0.53, blue: 0.97)
        case "droid":
            return Color(red: 0.98, green: 0.45, blue: 0.09)
        case "kiro":
            return Color(red: 0.55, green: 0.43, blue: 0.94)
        case "qwen":
            return Color(red: 0.38, green: 0.36, blue: 0.93)
        case "kimi":
            return Color(red: 0.27, green: 0.72, blue: 0.90)
        case "pi":
            return Color(red: 0.90, green: 0.62, blue: 0.27)
        case "hermes":
            return Color(red: 0.75, green: 0.52, blue: 0.99)
        case AdeckHUDManager.agentTaskSource:
            return Color(red: 0.40, green: 0.76, blue: 1.0)
        default:
            return Color(red: 0.85, green: 0.47, blue: 0.34)
        }
    }

    var body: some View {
        Group {
            if let fixedTime {
                let frame = shouldAnimate
                    ? MascotBreathingFrame.evaluate(status: status, time: fixedTime, speed: speed)
                    : .resting
                breathingIcon(frame: frame)
            } else if shouldAnimate {
                // ~12.5fps is smooth for a slow 2.6s sinusoidal breath while keeping CPU overhead minimal.
                TimelineView(.periodic(from: .now, by: 0.08)) { context in
                    let frame = MascotBreathingFrame.evaluate(
                        status: status,
                        time: context.date.timeIntervalSinceReferenceDate,
                        speed: speed
                    )
                    breathingIcon(frame: frame)
                }
                .id(animationGate.epoch)
            } else {
                breathingIcon(frame: .resting)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func breathingIcon(frame: MascotBreathingFrame) -> some View {
        let iconSize = size * 0.78
        ZStack {
            if frame.glowOpacity > 0.005 {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                glowColor.opacity(frame.glowOpacity),
                                glowColor.opacity(frame.glowOpacity * 0.35),
                                .clear,
                            ],
                            center: .center,
                            startRadius: size * 0.06,
                            endRadius: size * 0.52
                        )
                    )
                    .frame(width: size, height: size)
                    .scaleEffect(frame.glowScale)
            }

            baseGlyph(iconSize: iconSize)
                .opacity(frame.iconOpacity)
                .scaleEffect(frame.iconScale)

            if let dotColor = attentionDotColor {
                let dotSize = max(4.5, min(6.5, size * 0.24))
                Circle()
                    .fill(dotColor)
                    .frame(width: dotSize, height: dotSize)
                    .overlay(
                        Circle()
                            .stroke(Color.black.opacity(0.65), lineWidth: 1)
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(max(0.5, size * 0.04))
            }
        }
        .frame(width: size, height: size)
    }

    @ViewBuilder
    private func baseGlyph(iconSize: CGFloat) -> some View {
        if canonicalSource == AdeckHUDManager.agentTaskSource {
            AdeckDaemonIcon(size: iconSize, style: .branded)
        } else {
            AgentBrandIcon(source: canonicalSource, size: iconSize)
        }
    }
}
