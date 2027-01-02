import AdeckHUD
import Foundation
import Testing
@testable import Adeck

@Suite("AgentSideChat")
struct AgentSideChatTests {
    @Test("Slash command parser recognizes /btw and /side variants strictly")
    func slashCommandParsing() {
        #expect(
            AgentSideChatSlashCommandParser.parse("/btw why this middleware?")
                == AgentSideChatSlashCommand(command: "/btw", question: "why this middleware?")
        )
        #expect(
            AgentSideChatSlashCommandParser.parse("  /SIDE\ncheck timeout config  ")
                == AgentSideChatSlashCommand(command: "/side", question: "check timeout config")
        )
        #expect(
            AgentSideChatSlashCommandParser.parse("/btw")
                == AgentSideChatSlashCommand(command: "/btw", question: "")
        )
        #expect(AgentSideChatSlashCommandParser.parse("/btwfoo bar") == nil)
        #expect(AgentSideChatSlashCommandParser.parse("hello /btw world") == nil)
        #expect(AgentSideChatSlashCommandParser.armedPrefix(for: "/btw ") == "/btw")
        #expect(AgentSideChatSlashCommandParser.armedPrefix(for: "/side test") == "/side")
        #expect(AgentSideChatSlashCommandParser.armedPrefix(for: "/model sonnet") == nil)
    }

    @Test("SideChatStore streams optimistic turns, tools, cache metrics, and drift sync")
    @MainActor
    func sideChatStoreOptimisticStreamAndDrift() async throws {
        let store = AgentSideChatStore(
            streamProvider: { req in
                AsyncThrowingStream { continuation in
                    continuation.yield(SideChatStreamEvent(
                        type: "started",
                        requestID: req.requestID,
                        effectiveAgentID: "claude",
                        route: "native_ephemeral_fork",
                        permissionMode: "read_only",
                        hardReadOnly: true,
                        cacheReuseExpected: true,
                        usedFallbackAgent: false,
                        commandPreview: "claude -p --fork-session --no-session-persistence <side-prompt>",
                        id: nil, name: nil, detail: nil, status: nil, text: nil, fullText: nil,
                        durationMs: nil, inputTokens: nil, cachedInputTokens: nil, outputTokens: nil,
                        message: nil, retryable: nil
                    ))
                    continuation.yield(SideChatStreamEvent(
                        type: "tool_activity",
                        requestID: req.requestID,
                        effectiveAgentID: nil, route: nil, permissionMode: nil, hardReadOnly: nil,
                        cacheReuseExpected: nil, usedFallbackAgent: nil, commandPreview: nil,
                        id: "t1", name: "read_file", detail: "auth.rs", status: "running",
                        text: nil, fullText: nil, durationMs: nil, inputTokens: nil,
                        cachedInputTokens: nil, outputTokens: nil, message: nil, retryable: nil
                    ))
                    continuation.yield(SideChatStreamEvent(
                        type: "text_delta",
                        requestID: req.requestID,
                        effectiveAgentID: nil, route: nil, permissionMode: nil, hardReadOnly: nil,
                        cacheReuseExpected: nil, usedFallbackAgent: nil, commandPreview: nil,
                        id: nil, name: nil, detail: nil, status: nil,
                        text: "Uses SO_PEERCRED.", fullText: "Uses SO_PEERCRED.",
                        durationMs: nil, inputTokens: nil, cachedInputTokens: nil, outputTokens: nil,
                        message: nil, retryable: nil
                    ))
                    continuation.yield(SideChatStreamEvent(
                        type: "completed",
                        requestID: req.requestID,
                        effectiveAgentID: "claude",
                        route: "native_ephemeral_fork",
                        permissionMode: nil, hardReadOnly: nil, cacheReuseExpected: nil,
                        usedFallbackAgent: nil, commandPreview: nil, id: nil, name: nil,
                        detail: nil, status: nil, text: nil, fullText: "Uses SO_PEERCRED.",
                        durationMs: 420, inputTokens: 100_000, cachedInputTokens: 91_000, outputTokens: 120,
                        message: nil, retryable: nil
                    ))
                    continuation.finish()
                }
            },
            cancelProvider: { _ in }
        )

        let key = AgentSideChatStore.sessionKey(agentID: "claude", sessionID: "sess-1")
        let ctx = AgentSideChatParentContext(
            sessionKey: key,
            agentID: "claude",
            parentSessionID: "sess-1",
            parentTranscriptPath: nil,
            workingDirectory: "/Users/dev/project",
            model: "claude-sonnet-4-6",
            reasoningEffort: nil,
            parentIsBusy: true,
            parentHasSettledTurn: true,
            parentLiveStatus: "cargo test",
            currentMainTurnCount: 4
        )

        store.setDraft("Why PeerCredentialAuth?", for: key, anchorTurnCount: 4)
        store.submitQuestion("Why PeerCredentialAuth?", explicitQuote: "PeerCredentialAuth", context: ctx)

        // Frame-0 optimistic state: draft cleared immediately and user + streaming placeholder added.
        let immediate = store.state(for: key)
        #expect(immediate.isOpen)
        #expect(immediate.draft.isEmpty)
        #expect(immediate.activeThread.messages.count == 2)
        #expect(immediate.activeThread.messages[0].role == .user)
        #expect(immediate.activeThread.messages[0].quotedSelection == "PeerCredentialAuth")
        #expect(immediate.activeThread.messages[1].isStreaming)

        try? await Task.sleep(for: .milliseconds(80))

        let settled = store.state(for: key)
        #expect(!settled.isStreaming)
        #expect(settled.activeThread.messages[1].text == "Uses SO_PEERCRED.")
        #expect(settled.activeThread.messages[1].tools.first?.status == "completed")
        #expect(settled.lastRouteMeta?.route == .nativeEphemeralFork)
        #expect(settled.lastRouteMeta?.cacheHitPercent == 91)
        #expect(settled.mainTurnDrift(currentMainTurnCount: 6) == 2)

        store.syncAnchorToMain(sessionKey: key, currentMainTurnCount: 6)
        #expect(store.state(for: key).mainTurnDrift(currentMainTurnCount: 6) == 0)

        let handoff = try #require(store.buildPromoteHandoffPrompt(sessionKey: key))
        #expect(handoff.contains("Why PeerCredentialAuth?"))
        #expect(handoff.contains("Uses SO_PEERCRED."))
    }

    @Test("SideChatStore preserves failed questions for in-place retry and scopes Escape")
    @MainActor
    func sideChatStoreRetryAndEscapeScoping() async {
        final class AttemptCounter: @unchecked Sendable {
            var count = 0
        }
        let counter = AttemptCounter()
        let store = AgentSideChatStore(
            streamProvider: { req in
                counter.count += 1
                let currentAttempt = counter.count
                return AsyncThrowingStream { continuation in
                    if currentAttempt == 1 {
                        continuation.yield(SideChatStreamEvent(
                            type: "error",
                            requestID: req.requestID,
                            effectiveAgentID: nil, route: nil, permissionMode: nil, hardReadOnly: nil,
                            cacheReuseExpected: nil, usedFallbackAgent: nil, commandPreview: nil,
                            id: nil, name: nil, detail: nil, status: nil, text: nil, fullText: nil,
                            durationMs: nil, inputTokens: nil, cachedInputTokens: nil, outputTokens: nil,
                            message: "Transient timeout", retryable: true
                        ))
                    } else {
                        continuation.yield(SideChatStreamEvent(
                            type: "completed",
                            requestID: req.requestID,
                            effectiveAgentID: "codex",
                            route: "native_ephemeral_fork",
                            permissionMode: nil, hardReadOnly: nil, cacheReuseExpected: nil,
                            usedFallbackAgent: nil, commandPreview: nil, id: nil, name: nil,
                            detail: nil, status: nil, text: nil, fullText: "Recovered answer",
                            durationMs: 200, inputTokens: 0, cachedInputTokens: 0, outputTokens: 20,
                            message: nil, retryable: nil
                        ))
                    }
                    continuation.finish()
                }
            },
            cancelProvider: { _ in }
        )

        let key = AgentSideChatStore.sessionKey(agentID: "codex", sessionID: "sess-2")
        let ctx = AgentSideChatParentContext(
            sessionKey: key,
            agentID: "codex",
            parentSessionID: "sess-2",
            parentTranscriptPath: nil,
            workingDirectory: "/Users/dev/project",
            model: nil,
            reasoningEffort: nil,
            parentIsBusy: false,
            parentHasSettledTurn: true,
            parentLiveStatus: nil,
            currentMainTurnCount: 2
        )

        store.submitQuestion("Check timeout file", context: ctx)
        try? await Task.sleep(for: .milliseconds(80))

        let failedState = store.state(for: key)
        #expect(failedState.activeThread.messages.count == 2)
        #expect(failedState.activeThread.messages[1].role == .error)
        let failedID = failedState.activeThread.messages[1].id

        store.retryFailedMessage(sessionKey: key, messageID: failedID, context: ctx)
        try? await Task.sleep(for: .milliseconds(80))

        let recovered = store.state(for: key)
        #expect(recovered.activeThread.messages.count == 2)
        #expect(recovered.activeThread.messages[1].role == .assistant)
        #expect(recovered.activeThread.messages[1].text == "Recovered answer")

        // Escape collapses idle Side Chat panel cleanly.
        #expect(store.handleEscape(sessionKey: key) == true)
        #expect(!store.isOpen(for: key))
        #expect(store.handleEscape(sessionKey: key) == false)
    }

    @Test("Experimental agentSideChat flag defaults to disabled")
    @MainActor
    func experimentalFlagDefaultsDisabled() {
        let suite = "AgentSideChatTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(!ExperimentalFeaturesSettings.isAgentSideChatEnabled(defaults: defaults))
        let settings = ExperimentalFeaturesSettings(defaults: defaults)
        #expect(!settings.agentSideChatEnabled)
        settings.agentSideChatEnabled = true
        #expect(ExperimentalFeaturesSettings.isAgentSideChatEnabled(defaults: defaults))
    }
}
