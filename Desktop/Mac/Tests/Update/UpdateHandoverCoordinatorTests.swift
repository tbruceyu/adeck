import Foundation
import Testing
@testable import Adeck

@Suite("UpdateHandoverCoordinator & CrashLoopGuard")
struct UpdateHandoverCoordinatorTests {
    @Test("Fresh relaunch-intent.json is accepted once and deleted; stale intents are ignored")
    @MainActor
    func consumesFreshAndRejectsStaleLocalReleaseIntent() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("update-handover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let coordinator = UpdateHandoverCoordinator(baseDirectoryURL: dir)
        let now = Date()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        // Fresh intent (5s old) -> accepted & deleted.
        let fresh = LocalReleaseRelaunchIntent(
            version: 1,
            reason: "local_release_relaunch",
            requestedAt: now.addingTimeInterval(-5),
            targetBundlePath: "/Applications/Adeck.app"
        )
        try encoder.encode(fresh).write(to: coordinator.relaunchIntentURL)
        #expect(coordinator.consumeLocalReleaseIntentIfFresh(maxAge: 30, now: now))
        #expect(coordinator.pendingRelaunchReason == .localReleaseRelaunch)
        #expect(!FileManager.default.fileExists(atPath: coordinator.relaunchIntentURL.path))
        // Second call sees nothing.
        #expect(!coordinator.consumeLocalReleaseIntentIfFresh(maxAge: 30, now: now))

        // Stale intent (120s old) -> rejected & deleted.
        coordinator.clearPendingRelaunch()
        let stale = LocalReleaseRelaunchIntent(
            version: 1,
            reason: "local_release_relaunch",
            requestedAt: now.addingTimeInterval(-120),
            targetBundlePath: "/Applications/Adeck.app"
        )
        try encoder.encode(stale).write(to: coordinator.relaunchIntentURL)
        #expect(!coordinator.consumeLocalReleaseIntentIfFresh(maxAge: 30, now: now))
        #expect(coordinator.pendingRelaunchReason == nil)
        #expect(!FileManager.default.fileExists(atPath: coordinator.relaunchIntentURL.path))
    }

    @Test("Relaunch handover metadata forces one-shot restore and expires after TTL")
    @MainActor
    func writesAndConsumesRelaunchMetadata() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("relaunch-meta-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let coordinator = UpdateHandoverCoordinator(baseDirectoryURL: dir)
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let meta = RelaunchHandoverMetadata(
            version: RelaunchHandoverMetadata.currentVersion,
            reason: .sparkleUpdate,
            forceRestoreOnNextLaunch: true,
            createdAt: now,
            sourceVersion: "0.2.6",
            targetVersion: "0.2.7",
            liveTerminalAgentCount: 2,
            activeAdeckDaemonItemCount: 3
        )
        coordinator.writeRelaunchMetadata(meta)
        let consumed = coordinator.consumeRelaunchMetadata(now: now.addingTimeInterval(10))
        #expect(consumed == meta)
        #expect(coordinator.shouldForceRestoreOnLaunch)
        #expect(coordinator.shouldAutoResumeAgentsOnLaunch)
        #expect(!FileManager.default.fileExists(atPath: coordinator.relaunchHandoverURL.path))

        // Expired metadata (> 15 min) is discarded.
        coordinator.writeRelaunchMetadata(meta)
        let expired = coordinator.consumeRelaunchMetadata(now: now.addingTimeInterval(20 * 60))
        #expect(expired == nil)
        #expect(!coordinator.shouldForceRestoreOnLaunch)
        #expect(!coordinator.shouldAutoResumeAgentsOnLaunch)
    }

    @Test("RecoveryCrashLoopGuard resets on clean shutdown and stability clear")
    @MainActor
    func tracksCleanShutdownAndCrashRecovery() throws {
        let suiteName = "RecoveryCrashLoopGuardTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let guardObj = RecoveryCrashLoopGuard(defaults: defaults)
        let first = guardObj.beginLaunch()
        #expect(first.allowAutoContinue)
        #expect(first.consecutiveCrashCount == 0)

        // Clean shutdown must NOT increment crash counter on next launch.
        guardObj.markCleanShutdown()
        let afterClean = guardObj.beginLaunch()
        #expect(afterClean.allowAutoContinue)
        #expect(afterClean.consecutiveCrashCount == 0)

        // Two unstabilized launches trip the guard on the third launch.
        let crash1 = guardObj.beginLaunch()
        #expect(crash1.consecutiveCrashCount == 1)
        #expect(crash1.allowAutoContinue)

        let crash2 = guardObj.beginLaunch()
        #expect(crash2.consecutiveCrashCount == 2)
        #expect(!crash2.allowAutoContinue)
        #expect(crash2.suppressedDueToCrashLoop)

        // Stabilizing resets the counter.
        guardObj.markLaunchStable()
        let recovered = guardObj.beginLaunch()
        #expect(recovered.consecutiveCrashCount == 0)
        #expect(recovered.allowAutoContinue)
    }

    @Test("Pending Sparkle relaunch marker resolves before installing state and clears on cancel")
    @MainActor
    func sparklePendingRelaunchMarksAndClearsCleanly() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("UpdateHandoverPending-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let coordinator = UpdateHandoverCoordinator(baseDirectoryURL: dir)
        #expect(coordinator.pendingRelaunchReason == nil)
        #expect(coordinator.resolvedTerminationReason(updateController: nil) == .normalQuit)

        // Marked as soon as the user confirms or Sparkle signals ready-to-install
        // (while UpdateViewModel may still be in `.extracting`).
        coordinator.markPendingRelaunch(reason: .sparkleUpdate, targetVersion: "0.2.7")
        #expect(coordinator.pendingRelaunchReason == .sparkleUpdate)
        #expect(coordinator.pendingTargetVersion == "0.2.7")
        #expect(coordinator.resolvedTerminationReason(updateController: nil) == .sparkleUpdate)

        // Clearing on cancel/error restores normal quit confirmation behavior.
        coordinator.clearPendingRelaunch()
        #expect(coordinator.pendingRelaunchReason == nil)
        #expect(coordinator.pendingTargetVersion == nil)
        #expect(coordinator.resolvedTerminationReason(updateController: nil) == .normalQuit)
    }

    @Test("Language-change relaunch marks planned session handover and round-trips metadata")
    @MainActor
    func languageChangeRelaunchUsesPlannedHandover() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LanguageChangeRelaunch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let coordinator = UpdateHandoverCoordinator(baseDirectoryURL: dir)
        coordinator.markPendingRelaunch(reason: .languageChange)

        let resolved = coordinator.resolvedTerminationReason(updateController: nil)
        #expect(resolved == .languageChange)
        #expect(resolved.isPlannedUpdateRelaunch)
        #expect(!resolved.isUpgradeRelaunch)

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let meta = RelaunchHandoverMetadata(
            version: RelaunchHandoverMetadata.currentVersion,
            reason: .languageChange,
            forceRestoreOnNextLaunch: true,
            createdAt: now,
            sourceVersion: "0.2.8",
            targetVersion: nil,
            liveTerminalAgentCount: 1,
            activeAdeckDaemonItemCount: 0
        )
        coordinator.writeRelaunchMetadata(meta)

        let consumed = coordinator.consumeRelaunchMetadata(now: now.addingTimeInterval(5))
        #expect(consumed == meta)
        #expect(coordinator.shouldForceRestoreOnLaunch)
        #expect(!coordinator.shouldAutoResumeAgentsOnLaunch)
    }

    @Test("Only upgrade relaunch reasons enable automatic agent resume")
    @MainActor
    func onlyUpgradeReasonsAutoResumeAgents() throws {
        #expect(RelaunchHandoverMetadata.Reason.sparkleUpdate.isUpgradeRelaunch)
        #expect(RelaunchHandoverMetadata.Reason.localReleaseRelaunch.isUpgradeRelaunch)
        #expect(!RelaunchHandoverMetadata.Reason.languageChange.isUpgradeRelaunch)
        #expect(!RelaunchHandoverMetadata.Reason.normalQuit.isUpgradeRelaunch)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("UpgradeOnlyAutoResume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let coordinator = UpdateHandoverCoordinator(baseDirectoryURL: dir)
        let now = Date(timeIntervalSince1970: 1_765_000_000)

        let normalQuitMeta = RelaunchHandoverMetadata(
            version: RelaunchHandoverMetadata.currentVersion,
            reason: .normalQuit,
            forceRestoreOnNextLaunch: false,
            createdAt: now,
            sourceVersion: "0.2.8",
            targetVersion: nil,
            liveTerminalAgentCount: 2,
            activeAdeckDaemonItemCount: 1
        )
        coordinator.writeRelaunchMetadata(normalQuitMeta)
        _ = coordinator.consumeRelaunchMetadata(now: now.addingTimeInterval(5))
        #expect(!coordinator.shouldForceRestoreOnLaunch)
        #expect(!coordinator.shouldAutoResumeAgentsOnLaunch)

        let localReleaseMeta = RelaunchHandoverMetadata(
            version: RelaunchHandoverMetadata.currentVersion,
            reason: .localReleaseRelaunch,
            forceRestoreOnNextLaunch: true,
            createdAt: now,
            sourceVersion: "0.2.8",
            targetVersion: "0.2.9",
            liveTerminalAgentCount: 1,
            activeAdeckDaemonItemCount: 0
        )
        coordinator.writeRelaunchMetadata(localReleaseMeta)
        _ = coordinator.consumeRelaunchMetadata(now: now.addingTimeInterval(5))
        #expect(coordinator.shouldForceRestoreOnLaunch)
        #expect(coordinator.shouldAutoResumeAgentsOnLaunch)

        // clearRelaunchMetadata removes any leftover handover file.
        coordinator.writeRelaunchMetadata(localReleaseMeta)
        #expect(FileManager.default.fileExists(atPath: coordinator.relaunchHandoverURL.path))
        coordinator.clearRelaunchMetadata()
        #expect(!FileManager.default.fileExists(atPath: coordinator.relaunchHandoverURL.path))
    }

    @Test("Handover notice accurately classifies idle, busy, manual-only agents and surviving Bot tasks")
    @MainActor
    func handoverNoticeClassifiesAgentCapabilitiesAndBotsHonestly() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HandoverNotice-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let coordinator = UpdateHandoverCoordinator(baseDirectoryURL: dir)

        // 1. No active work: calm info notice without promising running agent resume.
        let empty = UpdateHandoverCoordinator.ActiveWorkSummary()
        let emptyNotice = coordinator.activeWorkHandoverNotice(summary: empty)
        #expect(emptyNotice.tone == .info)
        #expect(coordinator.activeWorkHandoverMessage(summary: empty) == nil)
        #expect(emptyNotice.message.contains("Terminal windows"))

        // 2. Auto-resume disabled in Settings with live agent -> warning + explicit reason.
        let disabledSummary = UpdateHandoverCoordinator.ActiveWorkSummary(
            manualOnlyTerminalAgents: 2,
            isAutoResumeSettingEnabled: false
        )
        let disabledNotice = coordinator.activeWorkHandoverNotice(summary: disabledSummary)
        #expect(disabledNotice.tone == .warning)
        #expect(disabledNotice.message.contains("disabled in Settings"))

        // 3. Busy in-flight agent -> warning that active turn will be interrupted.
        let busySummary = UpdateHandoverCoordinator.ActiveWorkSummary(
            autoResumableBusyTerminalAgents: 1
        )
        let busyNotice = coordinator.activeWorkHandoverNotice(summary: busySummary)
        #expect(busyNotice.tone == .warning)
        #expect(busyNotice.message.contains("interrupted"))
        #expect(busyNotice.message.contains("not auto-continue"))

        // 4. Idle resumable terminal agent only -> calm info notice.
        let idleSummary = UpdateHandoverCoordinator.ActiveWorkSummary(
            autoResumableIdleTerminalAgents: 2
        )
        let idleNotice = coordinator.activeWorkHandoverNotice(summary: idleSummary)
        #expect(idleNotice.tone == .info)
        #expect(idleNotice.message.contains("reopen"))

        // 5. Missing session ID / unsupported CLI -> warning that manual recovery is needed.
        let noSessionIDSummary = UpdateHandoverCoordinator.ActiveWorkSummary(
            manualOnlyTerminalAgents: 1,
            isAutoResumeSettingEnabled: true,
            isCrashLoopSuppressed: false
        )
        let noSessionIDNotice = coordinator.activeWorkHandoverNotice(summary: noSessionIDSummary)
        #expect(noSessionIDNotice.tone == .warning)
        #expect(noSessionIDNotice.message.contains("manual recovery"))

        // 6. Background Bot tasks with live daemon -> info notice explaining daemon survival + drain.
        let botSurvivesSummary = UpdateHandoverCoordinator.ActiveWorkSummary(
            activeCoordinatorRuns: 2,
            activeDaemonDispatches: 1,
            daemonSurvivesAppRestart: true
        )
        let botSurvivesNotice = coordinator.activeWorkHandoverNotice(summary: botSurvivesSummary)
        #expect(botSurvivesNotice.tone == .info)
        #expect(botSurvivesSummary.activeBotTasks == 3)
        #expect(botSurvivesNotice.message.contains("3"))
        #expect(botSurvivesNotice.message.contains("keep running"))

        // 7. Background Bot tasks when daemon is not running independently -> warning + Continue option.
        let botRiskSummary = UpdateHandoverCoordinator.ActiveWorkSummary(
            activeCoordinatorRuns: 1,
            daemonSurvivesAppRestart: false
        )
        let botRiskNotice = coordinator.activeWorkHandoverNotice(summary: botRiskSummary)
        #expect(botRiskNotice.tone == .warning)
        #expect(botRiskNotice.message.contains("Continue"))
    }
}
