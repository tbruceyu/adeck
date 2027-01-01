import Foundation
import OSLog

/// Otty-inspired automatic resume scheduler for a restored terminal surface.
///
/// After a surface is restored from a snapshot where a Coding Agent was live at
/// save time, this scheduler waits for startup services (`AppLaunchReadinessGate`)
/// and the shell's first empty prompt (`isAtEmptyPrompt`), with a safe fallback
/// timeout when shell integration is unavailable. Any user keystroke or paste
/// immediately cancels automatic injection so user input is never clobbered.
@MainActor
final class AgentAutoResumeScheduler {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "AgentAutoResumeScheduler"
    )

    static let autoResumeCommandEnvVar = "ADECK_AUTO_RESUME_CMD"

    static let knownShellNames: Set<String> = [
        "zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "nu", "elvish", "xonsh",
    ]

    /// Prefix with a single leading space so shells with `ignorespace` / fish /
    /// Atuin omit the automatically injected resume command from shell history.
    static func historyIgnoredCommand(_ command: String) -> String {
        command.hasPrefix(" ") ? command : " " + command
    }

    enum CancelReason: Equatable, Sendable {
        case userTypedAhead
        case surfaceClosed
        case processBusy
        case crashLoopSuppressed
        case settingDisabled
    }

    enum State: Equatable, Sendable {
        case idle
        case armed
        case waitingForPrompt
        case injected
        case cancelled(CancelReason)
    }

    struct Hooks {
        var isSurfaceAlive: @MainActor () -> Bool
        var isAtEmptyPrompt: @MainActor () -> Bool
        var isWaitingForInput: @MainActor () -> Bool
        var foregroundExecutableName: @MainActor () -> String?
        var suppressNextCommandHistory: @MainActor (String) -> Void = { _ in }
        var sendText: @MainActor (String) -> Void
        var sendEnter: @MainActor () -> Void
    }

    private(set) var state: State = .idle
    private var hasUserTyped = false
    private var watchTask: Task<Void, Never>?

    private let pollIntervalNanoseconds: UInt64
    private let promptFallbackTimeout: TimeInterval
    private let postTextEnterDelayNanoseconds: UInt64
    private let readinessGate: AppLaunchReadinessGate
    private let crashLoopGuard: RecoveryCrashLoopGuard

    init(
        pollInterval: TimeInterval = 0.15,
        promptFallbackTimeout: TimeInterval = 3.0,
        postTextEnterDelay: TimeInterval = 0.06,
        readinessGate: AppLaunchReadinessGate = .shared,
        crashLoopGuard: RecoveryCrashLoopGuard = .shared
    ) {
        self.pollIntervalNanoseconds = UInt64(max(0.01, pollInterval) * 1_000_000_000)
        self.promptFallbackTimeout = max(0.05, promptFallbackTimeout)
        self.postTextEnterDelayNanoseconds = UInt64(max(0.01, postTextEnterDelay) * 1_000_000_000)
        self.readinessGate = readinessGate
        self.crashLoopGuard = crashLoopGuard
    }

    deinit {
        watchTask?.cancel()
    }

    /// Arm automatic resume for a live `Ghostty.SurfaceView`.
    func start(surface: Ghostty.SurfaceView, session: TerminalRestoredAgentSession) {
        let hooks = Hooks(
            isSurfaceAlive: { [weak surface] in
                guard let surface else { return false }
                return surface.surface != nil && !surface.processExited
            },
            isAtEmptyPrompt: { [weak surface] in
                surface?.surfaceModel?.isAtEmptyPrompt == true
            },
            isWaitingForInput: { [weak surface] in
                surface?.surfaceModel?.isWaitingForInput == true
            },
            foregroundExecutableName: { [weak surface] in
                guard let path = surface?.surfaceModel?.foregroundExecutablePath else { return nil }
                return (path as NSString).lastPathComponent.lowercased()
            },
            suppressNextCommandHistory: { [weak surface] command in
                surface?.surfaceModel?.suppressNextCommandHistory(command)
            },
            sendText: { [weak surface] text in
                surface?.surfaceModel?.sendText(text)
            },
            sendEnter: { [weak surface] in
                surface?.surfaceModel?.sendKeyEvent(.init(key: .enter))
            }
        )
        start(command: session.command, hooks: hooks)
    }

    /// Arm automatic resume with injectable hooks (used by both production and unit tests).
    func start(command: String, hooks: Hooks) {
        guard !command.isEmpty, !Ghostty.Shell.containsControlCharacters(command) else {
            return
        }
        guard crashLoopGuard.isAutoResumeAgentsEnabled else {
            state = .cancelled(.settingDisabled)
            return
        }
        guard crashLoopGuard.allowAutoContinue else {
            state = .cancelled(.crashLoopSuppressed)
            return
        }
        guard !hasUserTyped else {
            state = .cancelled(.userTypedAhead)
            return
        }

        state = .armed
        readinessGate.whenReady { [weak self] in
            self?.beginPromptWait(command: command, hooks: hooks)
        }
    }

    /// Cancel pending automatic injection as soon as the user types or pastes.
    func cancelForUserInput() {
        hasUserTyped = true
        guard state == .armed || state == .waitingForPrompt else { return }
        watchTask?.cancel()
        watchTask = nil
        state = .cancelled(.userTypedAhead)
        Self.logger.info("Cancelled auto-resume because user typed ahead")
    }

    func cancelForClose() {
        watchTask?.cancel()
        watchTask = nil
        if state == .armed || state == .waitingForPrompt {
            state = .cancelled(.surfaceClosed)
        }
    }

    // MARK: - Private

    private func beginPromptWait(command: String, hooks: Hooks) {
        guard state == .armed else { return }
        guard !hasUserTyped else {
            state = .cancelled(.userTypedAhead)
            return
        }
        guard crashLoopGuard.allowAutoContinue else {
            state = .cancelled(.crashLoopSuppressed)
            return
        }

        state = .waitingForPrompt
        let deadline = Date().addingTimeInterval(promptFallbackTimeout)

        watchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                if self.hasUserTyped {
                    self.state = .cancelled(.userTypedAhead)
                    return
                }
                guard hooks.isSurfaceAlive() else {
                    self.state = .cancelled(.surfaceClosed)
                    return
                }

                if hooks.isAtEmptyPrompt() {
                    await self.inject(command: command, hooks: hooks)
                    return
                }

                if Date() >= deadline {
                    // Fallback when shell integration (OSC 133/633) is unavailable:
                    // only inject if the foreground process is still a plain interactive shell.
                    let fgName = hooks.foregroundExecutableName()
                    let isPlainShell = fgName.map { Self.knownShellNames.contains($0) } ?? false
                    if hooks.isWaitingForInput() || isPlainShell {
                        Self.logger.info("Prompt mark timed out; injecting resume command at idle shell (\(fgName ?? "unknown", privacy: .public))")
                        await self.inject(command: command, hooks: hooks)
                    } else {
                        Self.logger.info("Prompt mark timed out and foreground process is busy (\(fgName ?? "unknown", privacy: .public)); skipping auto-resume")
                        self.state = .cancelled(.processBusy)
                    }
                    return
                }

                try? await Task.sleep(nanoseconds: self.pollIntervalNanoseconds)
            }
        }
    }

    private func inject(command: String, hooks: Hooks) async {
        guard !hasUserTyped else {
            state = .cancelled(.userTypedAhead)
            return
        }
        guard hooks.isSurfaceAlive() else {
            state = .cancelled(.surfaceClosed)
            return
        }

        hooks.sendText(Self.historyIgnoredCommand(command))
        try? await Task.sleep(nanoseconds: postTextEnterDelayNanoseconds)

        guard !Task.isCancelled else { return }
        guard !hasUserTyped else {
            state = .cancelled(.userTypedAhead)
            return
        }
        guard hooks.isSurfaceAlive() else {
            state = .cancelled(.surfaceClosed)
            return
        }

        hooks.suppressNextCommandHistory(command)
        hooks.sendEnter()
        state = .injected
    }
}
