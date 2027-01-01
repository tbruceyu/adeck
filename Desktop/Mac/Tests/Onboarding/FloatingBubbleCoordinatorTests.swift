import AdeckHUD
import AppKit
import Foundation
import Testing
@testable import Adeck

@MainActor
struct FloatingBubbleCoordinatorTests {
    private static let day0EpochMs: Int64 = 1_700_000_000_000
    private static let millisPerDay: Int64 = 86_400_000

    @Test
    func rustFFIBubbleEngineCatalogMatchesDeclaredPrioritiesAndScopes() {
        let handle = DeskBubbleEngineHandle(
            platform: "macos",
            stateJSON: nil,
            wallClockEpochMs: Self.day0EpochMs
        )
        #expect(handle.isValid)

        let catalog = handle.catalog()
        #expect(catalog.count == 10)

        let byID = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
        #expect(byID[FloatingBubbleID.botMention]?.priority == .p0)
        #expect(byID[FloatingBubbleID.botMention]?.surfaceScope == .terminalOnly)
        #expect(byID[FloatingBubbleID.resumeQuickRecall]?.priority == .p0)
        #expect(byID[FloatingBubbleID.resumeQuickRecall]?.surfaceScope == .terminalOnly)
        #expect(byID[FloatingBubbleID.agentHooks]?.priority == .p0)
        #expect(byID[FloatingBubbleID.remoteSSHInject]?.priority == .p0)
        #expect(byID[FloatingBubbleID.remoteSSHInject]?.surfaceScope == .terminalOnly)
        #expect(byID[FloatingBubbleID.inlineReviewAnnotation]?.priority == .p1)
        #expect(byID[FloatingBubbleID.inlineReviewAnnotation]?.surfaceScope == .codeOrDiffPreview)
        #expect(byID[FloatingBubbleID.quickPaletteSearch]?.schedule.minDaysSinceInstall == 1)
        #expect(byID[FloatingBubbleID.commandPaletteSearch]?.schedule.minDaysSinceInstall == 2)
        #expect(byID[FloatingBubbleID.accountSignIn]?.schedule.minDaysSinceInstall == 3)
    }

    @Test
    func rustFFIEnforcesTerminalOnlyIsolationAndResumeQuickRecallRetirement() {
        let handle = DeskBubbleEngineHandle(
            platform: "macos",
            stateJSON: nil,
            wallClockEpochMs: Self.day0EpochMs
        )

        // `@` Bot mention & `^P` recall are strictly terminalOnly (never in Visual/Bots/Preview).
        #expect(handle.canShowImmediateP0(
            bubbleID: FloatingBubbleID.botMention,
            activeSurface: .rawTerminal,
            nowMs: 1_000
        ))
        #expect(!handle.canShowImmediateP0(
            bubbleID: FloatingBubbleID.botMention,
            activeSurface: .visualAgent,
            nowMs: 1_000
        ))
        #expect(!handle.canShowImmediateP0(
            bubbleID: FloatingBubbleID.botMention,
            activeSurface: .botsWorkspace,
            nowMs: 1_000
        ))

        // Once user presses Enter / ^P / ^N on staged resume command, bubble retires permanently.
        #expect(handle.canShowImmediateP0(
            bubbleID: FloatingBubbleID.resumeQuickRecall,
            activeSurface: .rawTerminal,
            nowMs: 1_000
        ))
        let graduated = handle.applyAction(
            .featureGraduated(bubbleID: FloatingBubbleID.resumeQuickRecall),
            nowMs: 2_000
        )
        #expect(graduated?.stateChanged == true)
        #expect(!handle.canShowImmediateP0(
            bubbleID: FloatingBubbleID.resumeQuickRecall,
            activeSurface: .rawTerminal,
            nowMs: 5_000
        ))

        // Reloading exported JSON state in a fresh session keeps retirement intact.
        let exported = handle.exportStateJSON()
        #expect(exported != nil)
        let reloaded = DeskBubbleEngineHandle(
            platform: "macos",
            stateJSON: exported,
            wallClockEpochMs: Self.day0EpochMs + 7 * Self.millisPerDay
        )
        #expect(!reloaded.canShowImmediateP0(
            bubbleID: FloatingBubbleID.resumeQuickRecall,
            activeSurface: .rawTerminal,
            nowMs: 1_000
        ))
    }

    @Test
    func rustFFIEnforcesSecondaryPageOnDemandAndP1OncePerSessionWithP0Preemption() {
        let handle = DeskBubbleEngineHandle(
            platform: "macos",
            stateJSON: nil,
            wallClockEpochMs: Self.day0EpochMs
        )

        // Inline review annotation does NOT trigger in raw terminal.
        var terminalCtx = FloatingBubbleContextPayload()
        terminalCtx.activeSurface = .rawTerminal
        terminalCtx.agentHooksEnabled = true
        terminalCtx.previewSupportsReviewAnnotations = true
        let termEval = handle.evaluate(
            context: terminalCtx,
            nowMs: 1_000,
            wallClockEpochMs: Self.day0EpochMs
        )
        #expect(termEval?.decision.kind == "none")

        // Triggers on-demand after entering code/diff preview secondary page.
        var previewCtx = terminalCtx
        previewCtx.activeSurface = .codeOrDiffPreview
        let previewEval = handle.evaluate(
            context: previewCtx,
            nowMs: 2_000,
            wallClockEpochMs: Self.day0EpochMs
        )
        #expect(previewEval?.decision.kind == "schedule")
        #expect(previewEval?.decision.bubbleID == FloatingBubbleID.inlineReviewAnnotation)

        // Once shown and temporarily dismissed, P1 quota for this app session is exhausted.
        _ = handle.applyAction(.shown(bubbleID: FloatingBubbleID.inlineReviewAnnotation), nowMs: 4_000)
        _ = handle.applyAction(.dismissed(bubbleID: FloatingBubbleID.inlineReviewAnnotation), nowMs: 5_000)

        var day4Ctx = FloatingBubbleContextPayload()
        day4Ctx.activeSurface = .rawTerminal
        day4Ctx.agentHooksEnabled = true
        day4Ctx.isCloudAvailable = true
        day4Ctx.isAccountSignedIn = false
        let blockedSecondP1 = handle.evaluate(
            context: day4Ctx,
            nowMs: 10_000,
            wallClockEpochMs: Self.day0EpochMs + 4 * Self.millisPerDay
        )
        #expect(blockedSecondP1?.decision.kind == "none")

        // P0 Remote SSH Inject MUST still fire immediately even after P1 quota is spent.
        day4Ctx.remoteSSHHostNeedingHooks = "staging-box"
        let p0Eval = handle.evaluate(
            context: day4Ctx,
            nowMs: 12_000,
            wallClockEpochMs: Self.day0EpochMs + 4 * Self.millisPerDay
        )
        #expect(p0Eval?.decision.kind == "schedule")
        #expect(p0Eval?.decision.bubbleID == FloatingBubbleID.remoteSSHInject)
        #expect(p0Eval?.decision.priority == .p0)
    }

    @Test
    func coordinatorResetClearsLegacyBotMentionDismissalAndPersistedGraduations() {
        let suiteName = "FloatingBubbleCoordinatorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        TerminalBotMentionHintPreferences.dismissPermanently(defaults: defaults)
        #expect(TerminalBotMentionHintPreferences.isPermanentlyDismissed(defaults: defaults))

        let coordinator = FloatingBubbleCoordinator(
            defaults: defaults,
            environment: ["ADECK_FORCE_ONBOARDING_BUBBLES": "1"]
        )
        #expect(!coordinator.canShowImmediateP0(FloatingBubbleID.botMention, activeSurface: .rawTerminal))

        coordinator.noteFeatureUsed(FloatingBubbleID.resumeQuickRecall)
        #expect(!coordinator.canShowImmediateP0(FloatingBubbleID.resumeQuickRecall, activeSurface: .rawTerminal))

        coordinator.resetAllBubbles(replayImmediately: false)
        #expect(!TerminalBotMentionHintPreferences.isPermanentlyDismissed(defaults: defaults))
        #expect(coordinator.canShowImmediateP0(FloatingBubbleID.botMention, activeSurface: .rawTerminal))
        #expect(coordinator.canShowImmediateP0(FloatingBubbleID.resumeQuickRecall, activeSurface: .rawTerminal))
    }

    @Test
    func coordinatorBuildsLocalizedPresentationsForAllScheduledBubbles() {
        let suiteName = "FloatingBubbleCoordinatorPresentationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let coordinator = FloatingBubbleCoordinator(
            defaults: defaults,
            environment: ["ADECK_FORCE_ONBOARDING_BUBBLES": "1"]
        )
        let dummyWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )

        let ids: [(String, FloatingBubblePriority, FloatingBubbleSurfaceScope)] = [
            (FloatingBubbleID.agentHooks, .p0, .workspace),
            (FloatingBubbleID.remoteSSHInject, .p0, .terminalOnly),
            (FloatingBubbleID.inlineReviewAnnotation, .p1, .codeOrDiffPreview),
            (FloatingBubbleID.visualAgent, .p1, .terminalOnly),
            (FloatingBubbleID.quickPaletteSearch, .p1, .workspace),
            (FloatingBubbleID.terminalTableCopy, .p1, .terminalOnly),
            (FloatingBubbleID.commandPaletteSearch, .p1, .workspace),
            (FloatingBubbleID.accountSignIn, .p1, .workspace),
        ]

        for (id, prio, scope) in ids {
            let presentation = coordinator.makePresentation(
                bubbleID: id,
                priority: prio,
                surfaceScope: scope,
                targetWindow: dummyWindow,
                autoDismissMs: 14_000,
                hoverResumeGraceMs: 5_000
            )
            #expect(presentation != nil, "Expected presentation for \(id)")
            #expect(presentation?.bodyText.isEmpty == false)
            #expect(presentation?.primaryHelp.isEmpty == false)
            #expect(presentation?.accessibilityLabel.isEmpty == false)
        }
    }
}
