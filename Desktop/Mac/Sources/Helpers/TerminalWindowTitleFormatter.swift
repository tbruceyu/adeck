import AppKit
import AdeckCore
import Combine
import Foundation

/// Visual execution state rendered in terminal tabs and titlebars for agents
/// whose CLI does not emit native OSC title status glyphs (such as Antigravity `agy`).
enum AgentTabExecutionStatus: Equatable, Sendable {
    /// Agent is actively thinking or running tools (animated monochrome spinner).
    case working
    /// Agent is waiting for user approval or answering a question (steady dot).
    case waiting

    init?(agentStatus: AgentStatus?) {
        guard let agentStatus else { return nil }
        switch agentStatus {
        case .processing, .running:
            self = .working
        case .waitingApproval, .waitingQuestion:
            self = .waiting
        case .idle, .errored:
            return nil
        }
    }
}

/// Compact monochrome execution-status glyphs matching Codex and Cursor CLI
/// tab indicators (`◐ ◓ ◑ ◒` while working, `●` while waiting, none when idle).
enum AgentExecutionStatusGlyph {
    static let workingFrames = ["◐", "◓", "◑", "◒"]
    static let waitingGlyph = "●"

    static func glyph(for status: AgentTabExecutionStatus?, frameIndex: Int = 0) -> String? {
        guard let status else { return nil }
        switch status {
        case .working:
            let count = workingFrames.count
            let normalized = ((frameIndex % count) + count) % count
            return workingFrames[normalized]
        case .waiting:
            return waitingGlyph
        }
    }

    static func prefix(for status: AgentTabExecutionStatus?, frameIndex: Int = 0) -> String {
        guard let glyph = glyph(for: status, frameIndex: frameIndex) else { return "" }
        return "\(glyph) "
    }
}

/// Single shared demand-driven clock for synthesized tab/titlebar spinners.
/// Runs one timer only while at least one visible consumer needs animation,
/// and stops immediately with zero idle wakeups once all agents settle.
@MainActor
final class AgentStatusSpinnerClock: ObservableObject {
    static let shared = AgentStatusSpinnerClock()
    static let frameInterval: TimeInterval = 0.25

    @Published private(set) var frameIndex: Int = 0

    private var consumers: Set<UUID> = []
    private var timer: Timer?
    private let reduceMotionProvider: () -> Bool

    var activeConsumerCount: Int { consumers.count }
    var isRunning: Bool { timer != nil }

    init(
        reduceMotionProvider: @escaping () -> Bool = {
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
    ) {
        self.reduceMotionProvider = reduceMotionProvider
    }

    deinit {
        timer?.invalidate()
    }

    func addConsumer(_ id: UUID) {
        guard consumers.insert(id).inserted else { return }
        startTimerIfNeeded()
    }

    func removeConsumer(_ id: UUID) {
        guard consumers.remove(id) != nil else { return }
        if consumers.isEmpty {
            stopTimer()
        }
    }

    private func startTimerIfNeeded() {
        guard timer == nil, !consumers.isEmpty, !reduceMotionProvider() else { return }
        let newTimer = Timer.scheduledTimer(
            withTimeInterval: Self.frameInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.consumers.isEmpty || self.reduceMotionProvider() {
                    self.stopTimer()
                    return
                }
                self.frameIndex = (self.frameIndex + 1) % AgentExecutionStatusGlyph.workingFrames.count
            }
        }
        newTimer.tolerance = 0.06
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        if frameIndex != 0 {
            frameIndex = 0
        }
    }
}

/// Combines a compact directory with the rail's tab label or active agent prompt
/// without changing saved titles.
enum TerminalWindowTitleFormatter {
    static let maxPromptLength = 160

    static func format(
        workingDirectory: String?,
        tabTitle: String,
        comparisonTitle: String? = nil,
        userPrompt: String? = nil,
        titleOverride: String? = nil,
        renamedTitle: String? = nil,
        renameSupersedesPrompt: Bool = false,
        agentExecutionStatus: AgentTabExecutionStatus? = nil,
        statusFrameIndex: Int = 0
    ) -> String {
        let effectiveExecutionStatus = tabTitle.strippingNotificationBellPrefix.hasTrailingNativeAgentStatus
            ? nil
            : agentExecutionStatus
        if let promptSegment = formatPromptSegment(
            tabTitle: tabTitle,
            userPrompt: userPrompt,
            titleOverride: titleOverride,
            renamedTitle: renamedTitle,
            renameSupersedesPrompt: renameSupersedesPrompt,
            agentExecutionStatus: effectiveExecutionStatus,
            statusFrameIndex: statusFrameIndex
        ) {
            guard let directory = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !directory.isEmpty else { return promptSegment }
            return "\(shortenedPath(directory)) -> \(promptSegment)"
        }

        let title = tabTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let synthesizedPrefix = title.leadingStatusGlyphPrefix.isEmpty
            ? AgentExecutionStatusGlyph.prefix(for: effectiveExecutionStatus, frameIndex: statusFrameIndex)
            : ""
        let decoratedTitle = title.isEmpty ? title : "\(synthesizedPrefix)\(title)"
        guard let directory = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
              !directory.isEmpty else { return decoratedTitle }
        let shortDirectory = shortenedPath(directory)
        let comparison = (comparisonTitle ?? title)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "…/", with: ".../")
        let directoryTitles = [directory, shortDirectory,
                               (directory as NSString).abbreviatingWithTildeInPath,
                               (directory as NSString).lastPathComponent]
        if title.isEmpty || directoryTitles.contains(comparison) {
            return synthesizedPrefix.isEmpty ? shortDirectory : "\(synthesizedPrefix)\(shortDirectory)"
        }
        return "\(shortDirectory) -> \(decoratedTitle)"
    }

    /// Formats the presentation-only title for native top tabs when an agent
    /// prompt, explicit session rename, trailing agent status suffix (such as
    /// Cursor CLI's `" - ⏳ Working ..."`), or live execution status is active.
    /// Returns `nil` when `window.title` should be used as-is.
    static func formatTopTabTitle(
        windowTitle: String,
        userPrompt: String?,
        titleOverride: String? = nil,
        renamedTitle: String? = nil,
        renameSupersedesPrompt: Bool = false,
        agentExecutionStatus: AgentTabExecutionStatus? = nil,
        statusFrameIndex: Int = 0
    ) -> String? {
        let bellPrefix = windowTitle.hasPrefix("🔔 ") ? "🔔 " : ""
        let strippedBell = windowTitle.strippingNotificationBellPrefix
        let effectiveExecutionStatus = strippedBell.hasTrailingNativeAgentStatus
            ? nil
            : agentExecutionStatus
        if let promptSegment = formatPromptSegment(
            tabTitle: windowTitle,
            userPrompt: userPrompt,
            titleOverride: titleOverride,
            renamedTitle: renamedTitle,
            renameSupersedesPrompt: renameSupersedesPrompt,
            agentExecutionStatus: effectiveExecutionStatus,
            statusFrameIndex: statusFrameIndex
        ) {
            return "\(bellPrefix)\(promptSegment)"
        }
        let hoisted = strippedBell.hoistingTrailingAgentStatusPrefix
        if hoisted != strippedBell {
            return "\(bellPrefix)\(hoisted)"
        }
        if hoisted.leadingStatusGlyphPrefix.isEmpty {
            let synthesizedPrefix = AgentExecutionStatusGlyph.prefix(
                for: effectiveExecutionStatus,
                frameIndex: statusFrameIndex
            )
            if !synthesizedPrefix.isEmpty {
                return "\(bellPrefix)\(synthesizedPrefix)\(hoisted)"
            }
        }
        return nil
    }

    static func formatPromptSegment(
        tabTitle: String,
        userPrompt: String?,
        titleOverride: String? = nil,
        renamedTitle: String? = nil,
        renameSupersedesPrompt: Bool = false,
        agentExecutionStatus: AgentTabExecutionStatus? = nil,
        statusFrameIndex: Int = 0
    ) -> String? {
        let effectiveExecutionStatus = tabTitle.strippingNotificationBellPrefix.hasTrailingNativeAgentStatus
            ? nil
            : agentExecutionStatus
        let nativePrefix = tabTitle.leadingStatusGlyphPrefix
        let statusPrefix = nativePrefix.isEmpty
            ? AgentExecutionStatusGlyph.prefix(for: effectiveExecutionStatus, frameIndex: statusFrameIndex)
            : nativePrefix
        let normalizedPrompt = normalizePrompt(userPrompt)

        if let override = titleOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            guard let prompt = normalizedPrompt else { return nil }
            let overrideStatusPrefix = override.leadingStatusGlyphPrefix.isEmpty
                ? AgentExecutionStatusGlyph.prefix(for: effectiveExecutionStatus, frameIndex: statusFrameIndex)
                : ""
            if override == prompt { return "\(overrideStatusPrefix)\(override)" }
            return "\(overrideStatusPrefix)\(override) · \(prompt)"
        }

        if let renamed = renamedTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !renamed.isEmpty {
            if renameSupersedesPrompt {
                return "\(statusPrefix)\(renamed)"
            }
            if let prompt = normalizedPrompt {
                if renamed == prompt { return "\(statusPrefix)\(renamed)" }
                return "\(statusPrefix)\(renamed) · \(prompt)"
            }
            return "\(statusPrefix)\(renamed)"
        }

        guard let prompt = normalizedPrompt else { return nil }
        return "\(statusPrefix)\(prompt)"
    }

    static func normalizePrompt(_ rawPrompt: String?) -> String? {
        guard let rawPrompt else { return nil }
        let collapsed = rawPrompt
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxPromptLength { return collapsed }
        return String(collapsed.prefix(maxPromptLength - 1)) + "…"
    }

    static func shortenedPath(_ path: String) -> String {
        let components = path.split(separator: "/")
        guard components.count > 3 else { return path }
        return ".../" + components.suffix(3).joined(separator: "/")
    }
}
