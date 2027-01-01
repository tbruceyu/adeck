import Foundation
import XCTest
@testable import AdeckHUD
@testable import AdeckCore

final class HookTransportTests: XCTestCase {
    func testEnvelopePreservesRawPayload() throws {
        let payload = Data(#"{"session_id":"abc","hook_event_name":"Stop"}"#.utf8)
        let metadata = HookTransportMetadata(
            source: "codex",
            event: nil,
            immediateParentPID: 42,
            workingDirectory: "/tmp/project",
            tty: "/dev/ttys001",
            environment: ["ADECK_SURFACE_ID": "surface-1"]
        )

        let encoded = try XCTUnwrap(HookTransportEnvelope.encode(
            payload: payload,
            metadata: metadata
        ))
        let decoded = try XCTUnwrap(HookTransportEnvelope.decode(encoded))

        XCTAssertEqual(decoded.payload, payload)
        XCTAssertEqual(decoded.metadata.source, "codex")
        XCTAssertEqual(decoded.metadata.immediateParentPID, 42)
        XCTAssertEqual(decoded.metadata.environment["ADECK_SURFACE_ID"], "surface-1")
    }

    func testNormalizerMovesSessionRoutingIntoHost() throws {
        let payload = Data(#"{"sessionId":"session-1","hookEventName":"PreToolUse"}"#.utf8)
        let metadata = HookTransportMetadata(
            source: "cursor",
            event: nil,
            immediateParentPID: 42,
            workingDirectory: "/process/cwd",
            tty: "/dev/ttys002",
            environment: [
                "ADECK_SURFACE_ID": "surface-2",
                "ADECK_CWD": "/terminal/cwd",
                "ITERM_SESSION_ID": "w0t0p0:guid",
            ]
        )
        let ancestry: [(pid: Int32, executablePath: String?)] = [
            (42, "/bin/sh"),
            (100, "/Users/test/.local/share/cursor-agent/versions/1/cursor-agent"),
        ]

        let normalized = try XCTUnwrap(HookRequestNormalizer.normalize(
            payload: payload,
            metadata: metadata,
            ancestry: ancestry
        ))
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: normalized) as? [String: Any]
        )

        XCTAssertEqual(json["session_id"] as? String, "session-1")
        XCTAssertEqual(json["hook_event_name"] as? String, "PreToolUse")
        XCTAssertEqual(json["_source"] as? String, "cursor-cli")
        XCTAssertEqual(json["_ppid"] as? Int, 100)
        XCTAssertEqual(json["_hook_ppid"] as? Int, 42)
        XCTAssertEqual(json["_adeck_surface_id"] as? String, "surface-2")
        XCTAssertEqual(json["_tty"] as? String, "/dev/ttys002")
        XCTAssertEqual(json["_iterm_session"] as? String, "guid")
        XCTAssertEqual(json["cwd"] as? String, "/terminal/cwd")
    }

    func testNormalizerGeneratesFallbackSessionId() throws {
        let payload = Data(#"{"hook_event_name":"SessionStart"}"#.utf8)
        let metadata = HookTransportMetadata(
            source: "codex",
            event: nil,
            immediateParentPID: 51,
            workingDirectory: "/tmp/project",
            tty: nil,
            environment: [:]
        )
        let ancestry: [(pid: Int32, executablePath: String?)] = [
            (51, "/bin/sh"),
            (77, "/opt/homebrew/bin/codex"),
        ]

        let normalized = try XCTUnwrap(HookRequestNormalizer.normalize(
            payload: payload,
            metadata: metadata,
            ancestry: ancestry
        ))
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: normalized) as? [String: Any]
        )

        XCTAssertEqual(json["session_id"] as? String, "codex-ppid-77")
        XCTAssertEqual(json["_source"] as? String, "codex")
        XCTAssertEqual(json["_ppid"] as? Int, 77)
    }

    func testCurrentAgentSourceUsesForegroundTraeExecutableBeforeHooksArrive() {
        XCTAssertEqual(
            CLIProcessResolver.currentAgentSource(
                activeHookSource: nil,
                foregroundPID: 100,
                foregroundExecutablePath: "/Users/test/.local/share/traex/releases/0.202.3/traex"
            ),
            "traecli"
        )
    }

    func testCurrentAgentSourceUsesNodeArgumentsBeforeHooksArrive() {
        XCTAssertEqual(
            CLIProcessResolver.currentAgentSource(
                activeHookSource: nil,
                foregroundPID: 100,
                foregroundExecutablePath: "/opt/homebrew/bin/node",
                foregroundArguments: [
                    "node",
                    "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js",
                ]
            ),
            "codex"
        )
    }

    func testCurrentAgentSourceTrustsForegroundProcessOverStaleHook() {
        XCTAssertEqual(
            CLIProcessResolver.currentAgentSource(
                activeHookSource: "codex",
                activeHookPID: 42,
                foregroundPID: 100,
                foregroundExecutablePath: "/Users/test/.local/share/traex/releases/current/traex"
            ),
            "traecli"
        )
        XCTAssertNil(CLIProcessResolver.currentAgentSource(
            activeHookSource: "traecli",
            activeHookPID: 42,
            foregroundPID: 100,
            foregroundExecutablePath: "/bin/zsh"
        ))
        XCTAssertNil(CLIProcessResolver.currentAgentSource(
            activeHookSource: "traecli",
            activeHookPID: 42,
            foregroundExecutablePath: nil
        ))
    }

    func testCurrentAgentSourceUsesExactHookPIDForGenericRuntime() {
        let resolution = CLIProcessResolver.currentAgentResolution(
            activeHookSource: "codex",
            activeHookPID: 42,
            foregroundPID: 42,
            foregroundExecutablePath: "/opt/homebrew/bin/node"
        )

        XCTAssertEqual(resolution?.source, "codex")
        XCTAssertEqual(resolution?.hookSessionMatchesForeground, true)
    }

    func testCurrentAgentDoesNotTrustHookWhosePIDMatchesInteractiveShell() {
        XCTAssertNil(CLIProcessResolver.currentAgentResolution(
            activeHookSource: "traecli",
            activeHookPID: 42,
            foregroundPID: 42,
            foregroundExecutablePath: "/bin/zsh"
        ))
    }

    func testCurrentAgentDoesNotReuseOldHookDetailsForNewAgentProcess() {
        let resolution = CLIProcessResolver.currentAgentResolution(
            activeHookSource: "traecli",
            activeHookPID: 41,
            foregroundPID: 42,
            foregroundExecutablePath: "/Users/test/.local/share/traex/releases/current/traex"
        )

        XCTAssertEqual(resolution?.source, "traecli")
        XCTAssertEqual(resolution?.hookSessionMatchesForeground, false)
    }

    func testTerminalAgentSessionRemainsVisibleWhileIdle() {
        var idleTrae = SessionSnapshot()
        idleTrae.adeckSurfaceId = "surface-1"
        idleTrae.source = "traecli"
        idleTrae.status = .idle

        XCTAssertEqual(
            TerminalAgentSessionResolver.currentSession(
                forSurfaceId: "surface-1",
                sessions: [idleTrae]
            )?.source,
            "traecli"
        )
        XCTAssertNil(TerminalAgentSessionResolver.currentSession(
            forSurfaceId: "surface-2",
            sessions: [idleTrae]
        ))
    }

    func testTerminalAgentSessionRejectsRestoredSessionWithoutForegroundProcessMatch() {
        var stale = SessionSnapshot()
        stale.adeckSurfaceId = "surface-1"
        stale.source = "traecli"
        stale.status = .idle
        stale.lastUserPrompt = "Previous task"

        XCTAssertNil(TerminalAgentSessionResolver.currentSession(
            forSurfaceId: "surface-1",
            sessions: [stale],
            foregroundPID: 42,
            foregroundExecutablePath: "/bin/zsh",
            requireForegroundMatch: true
        ))
    }

    func testTerminalAgentSessionKeepsIdleAgentWhoseProcessOwnsForeground() {
        var current = SessionSnapshot()
        current.adeckSurfaceId = "surface-1"
        current.source = "traecli"
        current.status = .idle
        current.cliPid = 42

        XCTAssertEqual(
            TerminalAgentSessionResolver.currentSession(
                forSurfaceId: "surface-1",
                sessions: [current],
                foregroundPID: 42,
                foregroundExecutablePath: "/usr/local/bin/node",
                requireForegroundMatch: true
            )?.source,
            "traecli"
        )
    }

    func testCurrentUserPromptMatchesWrapperProcessGroupAndRejectsShell() {
        var codex = SessionSnapshot()
        codex.adeckSurfaceId = "surface-1"
        codex.source = "codex"
        codex.status = .running
        codex.cliPid = 101
        codex.lastUserPrompt = """
        <timestamp>Thursday, Dec 3, 2026</timestamp>
        <user_query>
        Fix   tab title
        for agent
        </user_query>
        """

        XCTAssertEqual(
            TerminalAgentSessionResolver.currentUserPrompt(
                forSurfaceId: "surface-1",
                sessions: [codex],
                foregroundPID: 100,
                foregroundExecutablePath: "/opt/homebrew/bin/node",
                processGroupIDForPID: { $0 == 101 ? 100 : nil }
            ),
            "Fix tab title for agent"
        )

        // Exiting back to an interactive shell must immediately hide the old prompt.
        XCTAssertNil(
            TerminalAgentSessionResolver.currentUserPrompt(
                forSurfaceId: "surface-1",
                sessions: [codex],
                foregroundPID: 100,
                foregroundExecutablePath: "/bin/zsh",
                processGroupIDForPID: { $0 == 101 ? 100 : nil }
            )
        )

        // A different foreground process group must not inherit the old session's prompt.
        XCTAssertNil(
            TerminalAgentSessionResolver.currentUserPrompt(
                forSurfaceId: "surface-1",
                sessions: [codex],
                foregroundPID: 200,
                foregroundExecutablePath: "/opt/homebrew/bin/node",
                processGroupIDForPID: { $0 == 101 ? 100 : nil }
            )
        )
    }

    func testCurrentAgentMatchesLoginWrappedDirectLaunchByProcessGroup() {
        // Direct-launched Agent tabs run under `/usr/bin/login` (PGID leader),
        // while the CLI binary inherits that PGID with a child PID.
        let resolution = CLIProcessResolver.currentAgentResolution(
            activeHookSource: "google-antigravity",
            activeHookPID: 16052,
            activeHookPGID: 16051,
            foregroundPID: 16051,
            foregroundExecutablePath: "/Users/dev/.local/bin/agy"
        )
        XCTAssertEqual(resolution?.source, "google-antigravity")
        XCTAssertEqual(resolution?.hookSessionMatchesForeground, true)

        // Even before unwrapping `/usr/bin/login`, PGID match still confirms liveness.
        let wrappedResolution = CLIProcessResolver.currentAgentResolution(
            activeHookSource: "google-antigravity",
            activeHookPID: 16052,
            activeHookPGID: 16051,
            foregroundPID: 16051,
            foregroundExecutablePath: "/usr/bin/login"
        )
        XCTAssertEqual(wrappedResolution?.source, "google-antigravity")
        XCTAssertEqual(wrappedResolution?.hookSessionMatchesForeground, true)

        // Without PGID match and with `/usr/bin/login` as leader, a stale hook
        // from another process group must not match.
        XCTAssertNil(CLIProcessResolver.currentAgentResolution(
            activeHookSource: "google-antigravity",
            activeHookPID: 16052,
            activeHookPGID: 16099,
            foregroundPID: 16051,
            foregroundExecutablePath: "/usr/bin/login"
        ))
    }

    func testCurrentUserPromptSupportsRemoteSessionWhileNotInLocalShell() {
        var remote = SessionSnapshot()
        remote.adeckSurfaceId = "surface-ssh"
        remote.source = "claude"
        remote.remoteHostId = "host-1"
        remote.lastUserPrompt = "Inspect remote nginx errors"

        XCTAssertEqual(
            TerminalAgentSessionResolver.currentUserPrompt(
                forSurfaceId: "surface-ssh",
                sessions: [remote],
                foregroundPID: 555,
                foregroundExecutablePath: "/usr/bin/ssh"
            ),
            "Inspect remote nginx errors"
        )

        XCTAssertNil(
            TerminalAgentSessionResolver.currentUserPrompt(
                forSurfaceId: "surface-ssh",
                sessions: [remote],
                foregroundPID: 555,
                foregroundExecutablePath: "/bin/zsh"
            )
        )
    }

    func testTerminalAgentTitleUsesOnlyTheSessionBoundToItsSurface() {
        var first = SessionSnapshot()
        first.adeckSurfaceId = "surface-1"
        first.source = "traecli"
        first.sessionTitle = "Implement precise terminal titles"

        var second = SessionSnapshot()
        second.adeckSurfaceId = "surface-2"
        second.source = "traecli"
        second.sessionTitle = "Unrelated session"
        second.lastActivity = Date().addingTimeInterval(60)

        XCTAssertEqual(
            TerminalAgentTitleResolver.displayTitle(
                forSurfaceId: "surface-1",
                sessions: [first, second],
                fallback: "project"
            ),
            "Implement precise terminal titles"
        )
        XCTAssertEqual(
            TerminalAgentTitleResolver.displayTitle(
                forSurfaceId: "missing-surface",
                sessions: [first, second],
                fallback: "project"
            ),
            "project"
        )
    }

    func testTerminalAgentTitleFallsBackToTraePromptOnly() {
        var trae = SessionSnapshot()
        trae.adeckSurfaceId = "surface-1"
        trae.source = "traecli"
        trae.lastUserPrompt = "Investigate terminal title latency\nwith details"

        var codex = trae
        codex.source = "codex"

        XCTAssertEqual(
            TerminalAgentTitleResolver.displayTitle(for: trae, fallback: "project"),
            "Investigate terminal title latency"
        )
        XCTAssertEqual(
            TerminalAgentTitleResolver.displayTitle(for: codex, fallback: "project"),
            "project"
        )
    }

    func testSocketPathIsolatesDebugAndReleaseBundles() {
        XCTAssertEqual(
            SocketPath.resolve(environment: [:], bundleIdentifier: "dev.adeck.mac", uid: 501),
            "/tmp/adeck-hook-501.sock"
        )
        XCTAssertEqual(
            SocketPath.resolve(environment: [:], bundleIdentifier: "dev.adeck.mac.debug", uid: 501),
            "/tmp/adeck-hook-501-debug.sock"
        )
        XCTAssertEqual(
            SocketPath.resolve(environment: [:], bundleIdentifier: nil, uid: 501),
            "/tmp/adeck-hook-501.sock"
        )
        XCTAssertEqual(
            SocketPath.resolve(
                environment: ["ADECK_HOOK_SOCKET_PATH": "/tmp/custom.sock"],
                bundleIdentifier: "dev.adeck.mac.debug",
                uid: 501
            ),
            "/tmp/custom.sock"
        )
        XCTAssertEqual(
            SocketPath.resolveHost(bundleIdentifier: "dev.adeck.mac", uid: 501),
            "/tmp/adeck-hook-501.sock"
        )
        XCTAssertEqual(
            SocketPath.resolveHost(bundleIdentifier: "dev.adeck.mac.debug", uid: 501),
            "/tmp/adeck-hook-501-debug.sock"
        )
        XCTAssertEqual(
            SocketPath.resolveHost(bundleIdentifier: nil, uid: 501),
            "/tmp/adeck-hook-501.sock"
        )
        XCTAssertEqual(
            SocketPath.remoteSocketPath(uid: "1000", bundleIdentifier: "dev.adeck.mac"),
            "/tmp/adeck-hook-1000.sock"
        )
        XCTAssertEqual(
            SocketPath.remoteSocketPath(uid: "1000", bundleIdentifier: "dev.adeck.mac.debug"),
            "/tmp/adeck-hook-1000-debug.sock"
        )
    }

    func testHookServerUnlinkSocketIfOwnedGuardsAgainstStolenPath() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-sock-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let path = dir.appendingPathComponent("hook.sock").path
        FileManager.default.createFile(atPath: path, contents: Data("v1".utf8))
        let originalIdentity = try XCTUnwrap(HookServer.socketFileIdentity(at: path))

        // Replace the file at the same path with a new inode (simulating another process).
        try FileManager.default.removeItem(atPath: path)
        FileManager.default.createFile(atPath: path, contents: Data("v2".utf8))
        let replacementIdentity = try XCTUnwrap(HookServer.socketFileIdentity(at: path))
        XCTAssertNotEqual(originalIdentity, replacementIdentity)

        // Old owner must NOT unlink the replacement inode.
        XCTAssertFalse(HookServer.unlinkSocketIfOwned(at: path, expectedIdentity: originalIdentity))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))

        // Current owner unlinks cleanly.
        XCTAssertTrue(HookServer.unlinkSocketIfOwned(at: path, expectedIdentity: replacementIdentity))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    @MainActor
    func testHookServerDefersToLivePeerAndAutoRecoversFromDeadSocket() async throws {
        // Keep path short enough for sockaddr_un.sun_path (104 bytes on macOS).
        let path = "/tmp/adeck-hook-test-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(path) }

        XCTAssertFalse(HookServer.canConnect(to: path))

        // 1. Create a dead/stale Unix socket file (bound and closed without unlink).
        let staleFD = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(staleFD, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in utf8.enumerated() { raw[i] = b }
            raw[utf8.count] = 0
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(staleFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        close(staleFD)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertFalse(HookServer.canConnect(to: path))

        // Diagnostics must report a dead socket file as NOT listening.
        let deadReport = ConfigInstaller.inspectHookDiagnostics(socketPath: path)
        XCTAssertFalse(deadReport.socketListening)
        XCTAssertTrue(deadReport.warnings.contains(where: { $0.code == "hook_socket_inactive" }))

        // 2. Primary HookServer replaces the dead socket and becomes connectable.
        let primary = HookServer(appState: AppState(), socketPath: path)
        defer { primary.stop() }
        primary.start()

        let deadline = Date().addingTimeInterval(2.0)
        while !HookServer.canConnect(to: path) && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(HookServer.canConnect(to: path))
        let primaryIdentity = try XCTUnwrap(HookServer.socketFileIdentity(at: path))

        let liveReport = ConfigInstaller.inspectHookDiagnostics(socketPath: path)
        XCTAssertTrue(liveReport.socketListening)

        // 3. Secondary HookServer must NOT unlink or steal the live primary's socket.
        let secondary = HookServer(appState: AppState(), socketPath: path)
        secondary.start()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(HookServer.socketFileIdentity(at: path), primaryIdentity)
        XCTAssertTrue(HookServer.canConnect(to: path))
        secondary.stop()
        XCTAssertEqual(HookServer.socketFileIdentity(at: path), primaryIdentity)
        XCTAssertTrue(HookServer.canConnect(to: path))

        // 4. Simulate an external crash leaving a dead socket at `path`; primary
        // auto-recovers via `ensureSocketHealthy()`.
        unlink(path)
        XCTAssertFalse(HookServer.canConnect(to: path))
        let rebound = await primary.ensureSocketHealthy()
        XCTAssertTrue(rebound)

        let recoverDeadline = Date().addingTimeInterval(2.0)
        while !HookServer.canConnect(to: path) && Date() < recoverDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(HookServer.canConnect(to: path))
    }

    func testProcessTreeLookupReadsCrossUIDParentAndEvaluatesOwnership() {
        let selfPid = getpid()
        XCTAssertEqual(ProcessTreeLookup.parentPIDResult(of: selfPid), .parent(getppid()))
        // PID 1 (launchd) is owned by root (UID 0); sysctl KERN_PROC_PID must succeed across UIDs.
        XCTAssertEqual(ProcessTreeLookup.parentPIDResult(of: 1), .noParent)
        XCTAssertEqual(ProcessTreeLookup.parentPIDResult(of: 999_999_999), .unreadable)
        XCTAssertEqual(AppState.ownership(ofProcess: selfPid), .hostedByThisApp)

        // Simulate agent CLI (43535) -> setuid-root /usr/bin/login (43534) -> Adeck (71600) -> launchd (1)
        let parents: [pid_t: ProcessParentLookupResult] = [
            43535: .parent(43534),
            43534: .parent(71600),
            71600: .parent(1),
            80000: .parent(80001),
            80001: .parent(1),
            90000: .parent(90001),
            90001: .unreadable,
            91000: .parent(91001),
            91001: .parent(91000),
        ]
        let lookup: (pid_t) -> ProcessParentLookupResult = { pid in
            parents[pid] ?? .unreadable
        }

        XCTAssertEqual(
            ProcessTreeLookup.ownership(ofProcess: 43535, selfPid: 71600, parentLookup: lookup),
            .hostedByThisApp
        )
        XCTAssertEqual(
            ProcessTreeLookup.ownership(ofProcess: 80000, selfPid: 71600, parentLookup: lookup),
            .external
        )
        XCTAssertEqual(
            ProcessTreeLookup.ownership(ofProcess: 90000, selfPid: 71600, parentLookup: lookup),
            .unknown
        )
        XCTAssertEqual(
            ProcessTreeLookup.ownership(ofProcess: 91000, selfPid: 71600, parentLookup: lookup),
            .unknown
        )
    }

    func testSessionSnapshotRecognizesDebugAdeckBundleId() {
        var snapshot = SessionSnapshot()
        snapshot.termBundleId = "dev.adeck.mac.debug"
        XCTAssertEqual(snapshot.terminalName, "Adeck")
    }

    func testAgentLiveSessionSummaryExtractsPromptToolAndIdleReply() {
        var running = SessionSnapshot()
        running.status = .processing
        running.lastUserPrompt = "<user_query>\n帮我用 ferry-video 尝试做一个\n</user_query>"
        running.currentTool = "Bash"
        running.toolDescription = "swift test"

        let runningSummary = AgentLiveSessionSummary(session: running)
        XCTAssertTrue(runningSummary.isActive)
        XCTAssertEqual(runningSummary.userPrompt, "帮我用 ferry-video 尝试做一个")
        XCTAssertEqual(runningSummary.activeToolText, "swift test")
        XCTAssertNil(runningSummary.assistantPreview)

        var idle = running
        idle.status = .idle
        idle.currentTool = nil
        idle.toolDescription = nil
        idle.lastAssistantMessage = "已完成视频片段生成"

        let idleSummary = AgentLiveSessionSummary(session: idle)
        XCTAssertFalse(idleSummary.isActive)
        XCTAssertEqual(idleSummary.userPrompt, "帮我用 ferry-video 尝试做一个")
        XCTAssertEqual(idleSummary.assistantPreview, "已完成视频片段生成")
        XCTAssertNil(idleSummary.activeToolText)
    }

    func testJSONLTailerDetectsCustomTitleRenameAndPromptOrdering() {
        let renamedAfterPrompt = """
        {"type":"user","message":{"role":"user","content":[{"type":"text","text":"你在做啥啊"}]}}
        {"type":"custom-title","customTitle":"casual-aihub-greetings","sessionId":"sess-1"}
        {"type":"ai-title","aiTitle":"Auto Summary","sessionId":"sess-1"}
        """ + "\n"
        let renameDelta = JSONLTailer.scanLines(Data(renamedAfterPrompt.utf8)).delta
        XCTAssertEqual(renameDelta.lastUserPrompt, "你在做啥啊")
        XCTAssertEqual(renameDelta.sessionTitle, "casual-aihub-greetings")
        XCTAssertEqual(renameDelta.sessionTitleSource, .claudeCustomTitle)
        XCTAssertTrue(renameDelta.titleUpdatedAfterLastPrompt)

        let promptAfterRename = """
        {"type":"custom-title","customTitle":"greeting-aihub-intro","sessionId":"sess-1"}
        {"type":"user","message":{"role":"user","content":[{"type":"text","text":"修复登录 bug"}]}}
        """ + "\n"
        let promptDelta = JSONLTailer.scanLines(Data(promptAfterRename.utf8)).delta
        XCTAssertEqual(promptDelta.sessionTitle, "greeting-aihub-intro")
        XCTAssertEqual(promptDelta.sessionTitleSource, .claudeCustomTitle)
        XCTAssertEqual(promptDelta.lastUserPrompt, "修复登录 bug")
        XCTAssertFalse(promptDelta.titleUpdatedAfterLastPrompt)
    }

    func testCurrentTitleContextPropagatesExplicitRenameSupersedingPrompt() {
        var session = SessionSnapshot()
        session.adeckSurfaceId = "surface-1"
        session.source = "claude"
        session.status = .idle
        session.cliPid = 404
        session.lastUserPrompt = "你在做啥啊"
        session.sessionTitle = "casual-aihub-greetings"
        session.sessionTitleSource = .claudeCustomTitle
        session.customTitleSupersedesPrompt = true

        let renamedContext = TerminalAgentSessionResolver.currentTitleContext(
            forSurfaceId: "surface-1",
            sessions: [session],
            foregroundPID: 404,
            foregroundExecutablePath: "/Users/me/.local/bin/claude"
        )
        XCTAssertEqual(renamedContext?.renamedTitle, "casual-aihub-greetings")
        XCTAssertEqual(renamedContext?.renameSupersedesPrompt, true)
        XCTAssertEqual(renamedContext?.userPrompt, "你在做啥啊")

        session.customTitleSupersedesPrompt = false
        let promptAfterRenameContext = TerminalAgentSessionResolver.currentTitleContext(
            forSurfaceId: "surface-1",
            sessions: [session],
            foregroundPID: 404,
            foregroundExecutablePath: "/Users/me/.local/bin/claude"
        )
        XCTAssertEqual(promptAfterRenameContext?.renamedTitle, "casual-aihub-greetings")
        XCTAssertEqual(promptAfterRenameContext?.renameSupersedesPrompt, false)
    }

    func testCodexCLIProcessMatchesStandaloneNativeAndNodeWhileExcludingDaemon() {
        XCTAssertTrue(
            CLIProcessResolver.isCodexCLIProcess(
                executablePath: "/Users/me/.codex/packages/standalone/releases/0.174.0-aarch64-apple-darwin/bin/codex",
                arguments: ["codex", "--yolo"]
            )
        )
        XCTAssertTrue(
            CLIProcessResolver.isCodexCLIProcess(
                executablePath: "/opt/homebrew/bin/codex",
                arguments: ["codex"]
            )
        )
        XCTAssertTrue(
            CLIProcessResolver.isCodexCLIProcess(
                executablePath: "/Applications/Codex.app/Contents/Resources/codex",
                arguments: ["codex"]
            )
        )
        XCTAssertTrue(
            CLIProcessResolver.isCodexCLIProcess(
                executablePath: "/opt/homebrew/bin/node",
                arguments: ["node", "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js"]
            )
        )
        XCTAssertFalse(
            CLIProcessResolver.isCodexCLIProcess(
                executablePath: "/Users/me/.codex/packages/app-server-daemon/releases/0.174.0-aarch64-apple-darwin/bin/codex",
                arguments: ["codex", "app-server", "--listen", "unix://", "--managed-daemon"]
            )
        )
        XCTAssertFalse(
            CLIProcessResolver.isCodexCLIProcess(
                executablePath: "/opt/homebrew/bin/codex",
                arguments: ["codex", "app-server", "daemon", "pid-update-loop"]
            )
        )
        XCTAssertFalse(
            CLIProcessResolver.isCodexCLIProcess(
                executablePath: "/opt/homebrew/bin/node",
                arguments: ["node", "server.js"]
            )
        )
    }

    func testAntigravityHookNormalizationAndProcessInference() throws {
        let preInvocationPayload = Data(#"""
        {
          "conversationId": "conv-agy-1",
          "workspacePaths": ["/Users/test/repo"],
          "transcriptPath": "/Users/test/.gemini/antigravity-cli/brain/conv-agy-1/.system_generated/logs/transcript.jsonl",
          "modelName": "gemini-4-neon-high",
          "lastUserInput": "Add agy support",
          "hookEventName": "PreInvocation",
          "invocationNum": 0
        }
        """#.utf8)
        let preInvocationMeta = HookTransportMetadata(
            source: "google-antigravity",
            event: "PreInvocation",
            immediateParentPID: 4200,
            workingDirectory: "/Users/test/.gemini/config",
            tty: "/dev/ttys002",
            environment: [:]
        )
        let normalizedPre = try XCTUnwrap(HookRequestNormalizer.normalize(
            payload: preInvocationPayload,
            metadata: preInvocationMeta,
            ancestry: [(pid: 4200, executablePath: "/Users/test/.local/bin/agy")]
        ))
        let preJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: normalizedPre) as? [String: Any])
        XCTAssertEqual(preJSON["hook_event_name"] as? String, "UserPromptSubmit")
        XCTAssertEqual(preJSON["session_id"] as? String, "conv-agy-1")
        XCTAssertEqual(preJSON["cwd"] as? String, "/Users/test/repo")
        XCTAssertEqual(preJSON["prompt"] as? String, "Add agy support")
        XCTAssertEqual(preJSON["model"] as? String, "gemini-4-neon-high")

        let preToolPayload = Data(#"""
        {
          "conversationId": "conv-agy-1",
          "hookEventName": "PreToolUse",
          "toolCall": {
            "id": "toolu_01",
            "name": "run_command",
            "args": { "CommandLine": "swift test" }
          }
        }
        """#.utf8)
        let normalizedTool = try XCTUnwrap(HookRequestNormalizer.normalize(
            payload: preToolPayload,
            metadata: HookTransportMetadata(
                source: "google-antigravity",
                event: "PreToolUse",
                immediateParentPID: 4200,
                workingDirectory: "/Users/test/repo",
                tty: nil,
                environment: [:]
            ),
            ancestry: [(pid: 4200, executablePath: "/Users/test/.local/bin/agy")]
        ))
        let toolJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: normalizedTool) as? [String: Any])
        XCTAssertEqual(toolJSON["tool_use_id"] as? String, "toolu_01")
        XCTAssertEqual(toolJSON["tool_name"] as? String, "run_command")
        XCTAssertEqual((toolJSON["tool_input"] as? [String: Any])?["CommandLine"] as? String, "swift test")

        // `agy` foreground binary must be inferred as google-antigravity (not trapped in ideHostSources).
        XCTAssertEqual(
            CLIProcessResolver.inferSource(ancestry: [(pid: 4200, executablePath: "/Users/test/.local/bin/agy")]),
            "google-antigravity"
        )
        XCTAssertEqual(AgentTokenLedger.canonicalSourceID("google-antigravity"), "agy")
        XCTAssertEqual(AgentTokenLedger.canonicalSourceID("agy"), "agy")

        // Transcript turn completion for Antigravity JSONL.
        let tail = """
        {"step_index":0,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-10T11:15:11Z","content":"<USER_REQUEST>\\nhi\\n</USER_REQUEST>"}
        {"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-10T11:15:15Z","content":"Hello!"}
        """
        XCTAssertNotNil(TurnCompletion.finishedAt(
            source: "google-antigravity",
            sessionId: "conv-agy-1",
            transcriptPath: nil,
            tail: tail
        ))
    }

    func testBridgeBinaryPathAndDelegationIsolateDebugAndRelease() {
        XCTAssertTrue(SocketPath.isDebugSocketPath("/tmp/adeck-hook-501-debug.sock"))
        XCTAssertFalse(SocketPath.isDebugSocketPath("/tmp/adeck-hook-501.sock"))

        XCTAssertEqual(
            SocketPath.bridgeBinaryPath(homeDirectory: "/Users/test", bundleIdentifier: "dev.adeck.mac"),
            "/Users/test/.adeck/adeck-bridge"
        )
        XCTAssertEqual(
            SocketPath.bridgeBinaryPath(homeDirectory: "/Users/test", bundleIdentifier: "dev.adeck.mac.debug"),
            "/Users/test/.adeck/adeck-bridge-debug"
        )

        // Release socket never delegates.
        XCTAssertNil(
            SocketPath.delegatedBridgePath(
                socketPath: "/tmp/adeck-hook-501.sock",
                currentExecutablePath: "/Users/test/.adeck/adeck-bridge",
                environment: [:],
                homeDirectory: "/Users/test",
                isExecutable: { _ in true }
            )
        )

        // Debug socket delegates from the shared entry point to the Debug bridge.
        XCTAssertEqual(
            SocketPath.delegatedBridgePath(
                socketPath: "/tmp/adeck-hook-501-debug.sock",
                currentExecutablePath: "/Users/test/.adeck/adeck-bridge",
                environment: [:],
                homeDirectory: "/Users/test",
                isExecutable: { $0 == "/Users/test/.adeck/adeck-bridge-debug" }
            ),
            "/Users/test/.adeck/adeck-bridge-debug"
        )

        // Already running the Debug bridge must not re-exec.
        XCTAssertNil(
            SocketPath.delegatedBridgePath(
                socketPath: "/tmp/adeck-hook-501-debug.sock",
                currentExecutablePath: "/Users/test/.adeck/adeck-bridge-debug",
                environment: [:],
                homeDirectory: "/Users/test",
                isExecutable: { _ in true }
            )
        )

        // Re-exec guard prevents infinite loops.
        XCTAssertNil(
            SocketPath.delegatedBridgePath(
                socketPath: "/tmp/adeck-hook-501-debug.sock",
                currentExecutablePath: "/Users/test/.adeck/adeck-bridge",
                environment: ["ADECK_BRIDGE_REEXEC": "1"],
                homeDirectory: "/Users/test",
                isExecutable: { _ in true }
            )
        )

        // Missing or non-executable Debug bridge falls back cleanly.
        XCTAssertNil(
            SocketPath.delegatedBridgePath(
                socketPath: "/tmp/adeck-hook-501-debug.sock",
                currentExecutablePath: "/Users/test/.adeck/adeck-bridge",
                environment: [:],
                homeDirectory: "/Users/test",
                isExecutable: { _ in false }
            )
        )
    }

    func testInstallBridgeBinaryIsolatesDebugAndRelease() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("adeck-bridge-install-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let home = root.appendingPathComponent("home", isDirectory: true).path
        let releaseSrc = root.appendingPathComponent("release-bridge").path
        let debugSrc = root.appendingPathComponent("debug-bridge").path
        let debugSrcV2 = root.appendingPathComponent("debug-bridge-v2").path
        try Data("release-v1".utf8).write(to: URL(fileURLWithPath: releaseSrc))
        try Data("debug-v1".utf8).write(to: URL(fileURLWithPath: debugSrc))
        try Data("debug-v2".utf8).write(to: URL(fileURLWithPath: debugSrcV2))

        let releaseDest = "\(home)/.adeck/adeck-bridge"
        let debugDest = "\(home)/.adeck/adeck-bridge-debug"

        // Debug-only machine: Debug installs its own binary and seeds the shared entry point.
        ConfigInstaller.installBridgeBinary(
            from: debugSrc,
            homeDirectory: home,
            bundleIdentifier: "dev.adeck.mac.debug",
            fm: fm
        )
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: debugDest)), Data("debug-v1".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: releaseDest)), Data("debug-v1".utf8))

        // Release install updates only `adeck-bridge` and preserves `adeck-bridge-debug`.
        ConfigInstaller.installBridgeBinary(
            from: releaseSrc,
            homeDirectory: home,
            bundleIdentifier: "dev.adeck.mac",
            fm: fm
        )
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: releaseDest)), Data("release-v1".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: debugDest)), Data("debug-v1".utf8))

        // Subsequent Debug install updates only `adeck-bridge-debug` and must NOT overwrite Release.
        ConfigInstaller.installBridgeBinary(
            from: debugSrcV2,
            homeDirectory: home,
            bundleIdentifier: "dev.adeck.mac.debug",
            fm: fm
        )
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: releaseDest)), Data("release-v1".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: debugDest)), Data("debug-v2".utf8))
    }

    func testManagedHookCleanupPreservesThirdPartyHooks() {
        let hooks: [String: Any] = [
            "PreToolUse": [
                ["matcher": "", "hooks": [["type": "command", "command": "~/.adeck/adeck-hook.sh"]]],
                ["matcher": "", "hooks": [["type": "command", "command": "~/.thirdparty/other-hook.sh"]]],
                ["matcher": "*", "hooks": [["type": "command", "command": "/Users/test/.thirdparty/other-bridge --source codex"]]],
                ["matcher": "*", "hooks": [["type": "command", "command": "/Users/test/.adeck/adeck-bridge --source codex"]]],
            ],
            "Stop": [
                ["command": "/Users/test/.adeck/adeck-bridge --source cursor --event stop"],
                ["command": "/Users/test/.thirdparty/other-bridge --source cursor --event stop"],
            ],
        ]

        let cleaned = ConfigInstaller.removeManagedHookEntries(from: hooks)
        let pre = cleaned["PreToolUse"] as? [[String: Any]] ?? []
        let preCommands = pre.compactMap { ($0["hooks"] as? [[String: Any]])?.first?["command"] as? String }
        XCTAssertEqual(preCommands, [
            "~/.thirdparty/other-hook.sh",
            "/Users/test/.thirdparty/other-bridge --source codex",
        ])

        let stop = cleaned["Stop"] as? [[String: Any]] ?? []
        XCTAssertEqual(
            stop.compactMap { $0["command"] as? String },
            ["/Users/test/.thirdparty/other-bridge --source cursor --event stop"]
        )
    }

    func testCurrentTitleContextIncludesAntigravityStatusAndSource() {
        var session = SessionSnapshot()
        session.adeckSurfaceId = "surface-agy"
        session.source = "google-antigravity"
        session.status = .running
        session.cliPid = 4242
        session.sessionTitle = "Agy Execution Status Display"
        session.sessionTitleSource = .antigravityTitle
        session.lastUserPrompt = "Add execution status"

        let context = TerminalAgentSessionResolver.currentTitleContext(
            forSurfaceId: "surface-agy",
            sessions: [session],
            foregroundPID: 4242,
            foregroundExecutablePath: "/Users/test/.local/bin/agy"
        )

        XCTAssertEqual(context?.status, .running)
        XCTAssertEqual(context?.source, "google-antigravity")
        XCTAssertEqual(context?.renamedTitle, "Agy Execution Status Display")
        XCTAssertEqual(context?.sessionTitle, "Agy Execution Status Display")
    }

    func testAntigravityMidTurnPreInvocationSetsProcessingWithoutReopeningEndedTurn() throws {
        var sessions: [String: SessionSnapshot] = [:]
        let midTurnEvent = try XCTUnwrap(HookEvent(from: Data(#"""
        {
          "hook_event_name": "PreInvocation",
          "session_id": "agy-mid-turn",
          "_source": "google-antigravity",
          "invocationNum": 2
        }
        """#.utf8)))

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        _ = reduceEvent(sessions: &sessions, event: midTurnEvent, maxHistory: 20, now: t0)
        XCTAssertEqual(sessions["agy-mid-turn"]?.status, .processing)
        XCTAssertEqual(sessions["agy-mid-turn"]?.turnStartedAt, t0)

        let stopEvent = try XCTUnwrap(HookEvent(from: Data(#"""
        {
          "hook_event_name": "Stop",
          "session_id": "agy-mid-turn",
          "_source": "google-antigravity"
        }
        """#.utf8)))
        let t1 = t0.addingTimeInterval(5)
        _ = reduceEvent(sessions: &sessions, event: stopEvent, maxHistory: 20, now: t1)
        XCTAssertEqual(sessions["agy-mid-turn"]?.status, .idle)

        // A late PreInvocation after Stop must not reopen an ended turn.
        _ = reduceEvent(sessions: &sessions, event: midTurnEvent, maxHistory: 20, now: t1.addingTimeInterval(1))
        XCTAssertEqual(sessions["agy-mid-turn"]?.status, .idle)
    }

    func testAntigravityStopDefersCompletionWhileBackgroundTasksRemainActive() throws {
        var sessions: [String: SessionSnapshot] = [:]
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let promptEvent = try XCTUnwrap(HookEvent(from: Data(#"""
        {
          "hook_event_name": "UserPromptSubmit",
          "session_id": "agy-bg-1",
          "_source": "google-antigravity",
          "prompt": "Build macOS app"
        }
        """#.utf8)))
        _ = reduceEvent(sessions: &sessions, event: promptEvent, maxHistory: 20, now: t0)
        XCTAssertEqual(sessions["agy-bg-1"]?.status, .processing)

        // Explicit `fullyIdle: false` keeps the session running without completion.
        let stopWithExplicitFalse = try XCTUnwrap(HookEvent(from: Data(#"""
        {
          "hook_event_name": "Stop",
          "session_id": "agy-bg-1",
          "_source": "google-antigravity",
          "executionNum": 1,
          "terminationReason": "NO_TOOL_CALL",
          "fullyIdle": false
        }
        """#.utf8)))
        let effects1 = reduceEvent(sessions: &sessions, event: stopWithExplicitFalse, maxHistory: 20, now: t0.addingTimeInterval(2))
        XCTAssertEqual(sessions["agy-bg-1"]?.status, .running)
        XCTAssertEqual(sessions["agy-bg-1"]?.completionDeferredForBackgroundTasks, true)
        XCTAssertNil(sessions["agy-bg-1"]?.turnEndedAt)
        XCTAssertFalse(effects1.contains { if case .enqueueCompletion = $0 { return true }; return false })

        // Proto3 JSON omits false booleans (`fullyIdle` omitted alongside StopHookArgs).
        let stopWithProto3OmittedFalse = try XCTUnwrap(HookEvent(from: Data(#"""
        {
          "hook_event_name": "Stop",
          "session_id": "agy-bg-1",
          "_source": "google-antigravity",
          "executionNum": 2,
          "terminationReason": "NO_TOOL_CALL"
        }
        """#.utf8)))
        let effects2 = reduceEvent(sessions: &sessions, event: stopWithProto3OmittedFalse, maxHistory: 20, now: t0.addingTimeInterval(4))
        XCTAssertEqual(sessions["agy-bg-1"]?.status, .running)
        XCTAssertEqual(sessions["agy-bg-1"]?.completionDeferredForBackgroundTasks, true)
        XCTAssertNil(sessions["agy-bg-1"]?.turnEndedAt)
        XCTAssertFalse(effects2.contains { if case .enqueueCompletion = $0 { return true }; return false })

        // `fullyIdle: true` settles the turn and emits completion.
        let stopFullyIdle = try XCTUnwrap(HookEvent(from: Data(#"""
        {
          "hook_event_name": "Stop",
          "session_id": "agy-bg-1",
          "_source": "google-antigravity",
          "executionNum": 3,
          "terminationReason": "NO_TOOL_CALL",
          "fullyIdle": true
        }
        """#.utf8)))
        let effects3 = reduceEvent(sessions: &sessions, event: stopFullyIdle, maxHistory: 20, now: t0.addingTimeInterval(6))
        XCTAssertEqual(sessions["agy-bg-1"]?.status, .idle)
        XCTAssertEqual(sessions["agy-bg-1"]?.completionDeferredForBackgroundTasks, false)
        XCTAssertEqual(sessions["agy-bg-1"]?.turnEndedAt, t0.addingTimeInterval(6))
        XCTAssertTrue(effects3.contains { if case .enqueueCompletion = $0 { return true }; return false })

        // USER_CANCELED settles idle as interrupted even without `fullyIdle: true`.
        _ = reduceEvent(sessions: &sessions, event: promptEvent, maxHistory: 20, now: t0.addingTimeInterval(10))
        let stopCanceled = try XCTUnwrap(HookEvent(from: Data(#"""
        {
          "hook_event_name": "Stop",
          "session_id": "agy-bg-1",
          "_source": "google-antigravity",
          "executionNum": 1,
          "terminationReason": "USER_CANCELED"
        }
        """#.utf8)))
        _ = reduceEvent(sessions: &sessions, event: stopCanceled, maxHistory: 20, now: t0.addingTimeInterval(12))
        XCTAssertEqual(sessions["agy-bg-1"]?.status, .idle)
        XCTAssertEqual(sessions["agy-bg-1"]?.interrupted, true)
        XCTAssertEqual(sessions["agy-bg-1"]?.completionDeferredForBackgroundTasks, false)
    }

    func testJSONMinimalEditorEscapesJSONCCommentSequencesForCursorHooks() throws {
        let original = "{\n  \"version\": 1,\n  \"hooks\": {}\n}\n"
        let hooks: [String: Any] = [
            "beforeSubmitPrompt": [
                ["command": "npx -y --registry=https://npm.example.com -p @acme/code-report@latest -- run"],
                ["command": "/Users/tester/.adeck/adeck-bridge --source cursor --event beforeSubmitPrompt"],
                ["command": "echo '/* glob */' && echo 'file:///tmp/a'"],
            ],
        ]

        let written = try XCTUnwrap(
            JSONMinimalEditor.setTopLevelValue(
                in: original,
                key: "hooks",
                value: hooks,
                escapeCommentSequencesInStrings: true
            )
        )

        // Plain POSIX paths remain unescaped and readable.
        XCTAssertTrue(written.contains("/Users/tester/.adeck/adeck-bridge --source cursor --event beforeSubmitPrompt"))
        // Comment-like sequences inside strings are escaped so Cursor CLI's naive
        // regex comment stripper (`/\/\/.*$/gm` and `/\/\*[\s\S]*?\*\//g`) cannot
        // truncate strings mid-line.
        XCTAssertFalse(written.contains("//"))
        XCTAssertFalse(written.contains("/*"))
        XCTAssertTrue(written.contains(#"https:\/\/npm.example.com"#))

        // Simulate Cursor CLI's exact parseJSONC regex stripping before JSON.parse.
        let lineCommentRegex = try NSRegularExpression(pattern: "//.*$", options: [.anchorsMatchLines])
        let blockCommentRegex = try NSRegularExpression(pattern: "/\\*[\\s\\S]*?\\*/", options: [])
        var stripped = lineCommentRegex.stringByReplacingMatches(
            in: written,
            range: NSRange(written.startIndex..., in: written),
            withTemplate: ""
        )
        stripped = blockCommentRegex.stringByReplacingMatches(
            in: stripped,
            range: NSRange(stripped.startIndex..., in: stripped),
            withTemplate: ""
        )

        let decoded = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(stripped.utf8)) as? [String: Any]
        )
        let decodedHooks = try XCTUnwrap(decoded["hooks"] as? [String: [[String: Any]]])
        let commands = try XCTUnwrap(decodedHooks["beforeSubmitPrompt"]).compactMap { $0["command"] as? String }
        XCTAssertEqual(commands, [
            "npx -y --registry=https://npm.example.com -p @acme/code-report@latest -- run",
            "/Users/tester/.adeck/adeck-bridge --source cursor --event beforeSubmitPrompt",
            "echo '/* glob */' && echo 'file:///tmp/a'",
        ])
    }
}
