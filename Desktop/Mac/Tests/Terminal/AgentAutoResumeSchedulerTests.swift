import Foundation
import Testing
@testable import Adeck

@Suite("AgentAutoResumeScheduler")
struct AgentAutoResumeSchedulerTests {
    @Test("Waits for readiness gate and empty prompt, then injects text and enter")
    @MainActor
    func injectsAfterReadinessAndPrompt() async throws {
        let suiteName = "AgentAutoResumeSchedulerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let gate = AppLaunchReadinessGate(initiallyReady: false)
        let guardObj = RecoveryCrashLoopGuard(defaults: defaults)
        _ = guardObj.beginLaunch()

        let scheduler = AgentAutoResumeScheduler(
            pollInterval: 0.01,
            promptFallbackTimeout: 0.5,
            postTextEnterDelay: 0.01,
            readinessGate: gate,
            crashLoopGuard: guardObj
        )

        var promptReady = false
        var suppressedCommands: [String] = []
        var sentText: [String] = []
        var enterCount = 0

        let hooks = AgentAutoResumeScheduler.Hooks(
            isSurfaceAlive: { true },
            isAtEmptyPrompt: { promptReady },
            isWaitingForInput: { false },
            foregroundExecutableName: { "zsh" },
            suppressNextCommandHistory: { suppressedCommands.append($0) },
            sendText: { sentText.append($0) },
            sendEnter: { enterCount += 1 }
        )

        scheduler.start(command: "claude --resume sid-1", hooks: hooks)
        #expect(scheduler.state == .armed)
        #expect(sentText.isEmpty)
        #expect(suppressedCommands.isEmpty)

        gate.markServicesReady()
        for _ in 0..<40 where scheduler.state == .armed {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(scheduler.state == .waitingForPrompt)
        #expect(sentText.isEmpty)
        #expect(suppressedCommands.isEmpty)

        promptReady = true
        for _ in 0..<100 where scheduler.state != .injected {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(scheduler.state == .injected)
        #expect(sentText == [" claude --resume sid-1"])
        #expect(suppressedCommands == ["claude --resume sid-1"])
        #expect(enterCount == 1)
    }

    @Test("Cancels injection immediately when user types ahead")
    @MainActor
    func cancelsOnUserTypeAhead() async throws {
        let suiteName = "AgentAutoResumeSchedulerTests.TypeAhead.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let gate = AppLaunchReadinessGate(initiallyReady: true)
        let guardObj = RecoveryCrashLoopGuard(defaults: defaults)
        _ = guardObj.beginLaunch()

        let scheduler = AgentAutoResumeScheduler(
            pollInterval: 0.02,
            promptFallbackTimeout: 0.5,
            postTextEnterDelay: 0.02,
            readinessGate: gate,
            crashLoopGuard: guardObj
        )

        var sentText: [String] = []
        var suppressedCommands: [String] = []
        let hooks = AgentAutoResumeScheduler.Hooks(
            isSurfaceAlive: { true },
            isAtEmptyPrompt: { false },
            isWaitingForInput: { true },
            foregroundExecutableName: { "zsh" },
            suppressNextCommandHistory: { suppressedCommands.append($0) },
            sendText: { sentText.append($0) },
            sendEnter: {}
        )

        scheduler.start(command: "codex resume sid-2", hooks: hooks)
        scheduler.cancelForUserInput()
        try await Task.sleep(nanoseconds: 60_000_000)
        #expect(scheduler.state == .cancelled(.userTypedAhead))
        #expect(sentText.isEmpty)
        #expect(suppressedCommands.isEmpty)
    }

    @Test("Suppresses auto-resume when crash-loop guard is tripped")
    @MainActor
    func suppressesWhenCrashLoopTripped() throws {
        let suiteName = "AgentAutoResumeSchedulerTests.CrashLoop.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let guardObj = RecoveryCrashLoopGuard(defaults: defaults)
        _ = guardObj.beginLaunch() // launch 1 (never stabilized)
        _ = guardObj.beginLaunch() // crash count = 1
        let decision = guardObj.beginLaunch() // crash count = 2 -> tripped
        #expect(decision.suppressedDueToCrashLoop)
        #expect(!decision.allowAutoContinue)

        let scheduler = AgentAutoResumeScheduler(
            readinessGate: AppLaunchReadinessGate(initiallyReady: true),
            crashLoopGuard: guardObj
        )
        let hooks = AgentAutoResumeScheduler.Hooks(
            isSurfaceAlive: { true },
            isAtEmptyPrompt: { true },
            isWaitingForInput: { true },
            foregroundExecutableName: { "zsh" },
            sendText: { _ in Issue.record("Should not inject during crash-loop suppression") },
            sendEnter: { Issue.record("Should not send enter during crash-loop suppression") }
        )

        scheduler.start(command: "claude --resume sid-3", hooks: hooks)
        #expect(scheduler.state == .cancelled(.crashLoopSuppressed))
    }
}
