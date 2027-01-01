import XCTest
@testable import AdeckHUD
import AdeckCore

final class RemoteSSHTests: XCTestCase {
    func testProgramStatusStateTransitionsAndPromptClearing() {
        var surface = ProgramStatusSurfaceState()
        let t1 = Date(timeIntervalSince1970: 1000)

        let done1 = surface.apply(
            ProgramStatusReport(state: .working, progress: 40, app: "claude-code", message: "Editing files"),
            now: t1
        )
        XCTAssertFalse(done1)
        let agg1 = surface.aggregate()
        XCTAssertEqual(agg1?.agentStatus, .running)
        XCTAssertEqual(agg1?.source, "claude")
        XCTAssertEqual(agg1?.progress, 40)
        XCTAssertEqual(agg1?.message, "Editing files")

        // Child blocked record overrides parent working and inherits app="claude-code".
        _ = surface.apply(
            ProgramStatusReport(state: .blocked, kind: .permission, id: "tool/bash", message: "Run rm?"),
            now: t1.addingTimeInterval(2)
        )
        let agg2 = surface.aggregate()
        XCTAssertEqual(agg2?.agentStatus, .waitingApproval)
        XCTAssertEqual(agg2?.source, "claude")
        XCTAssertEqual(agg2?.message, "Run rm?")

        // Clearing child returns to parent working.
        _ = surface.apply(ProgramStatusReport(state: .clear, id: "tool"), now: t1.addingTimeInterval(3))
        XCTAssertEqual(surface.aggregate()?.agentStatus, .running)

        // Transitioning working -> idle (e.g. agy startup finishing or prompt return)
        // must NOT report turn completion.
        let idleOnly = surface.apply(
            ProgramStatusReport(state: .idle, app: "agy"),
            now: t1.addingTimeInterval(3.5)
        )
        XCTAssertFalse(idleOnly)
        XCTAssertEqual(surface.aggregate()?.agentStatus, .idle)

        // Transitioning working -> done reports completion.
        _ = surface.apply(
            ProgramStatusReport(state: .working, app: "claude-code", message: "Running tests"),
            now: t1.addingTimeInterval(3.8)
        )
        let done2 = surface.apply(
            ProgramStatusReport(state: .done, app: "claude-code", message: "All tests pass"),
            now: t1.addingTimeInterval(4)
        )
        XCTAssertTrue(done2)
        XCTAssertEqual(surface.aggregate()?.agentStatus, .idle)

        // OSC 133;A clears live working/blocked records without touching completed ones.
        _ = surface.apply(
            ProgramStatusReport(state: .working, id: "sub", app: "codex"),
            now: t1.addingTimeInterval(5)
        )
        XCTAssertEqual(surface.aggregate()?.agentStatus, .running)
        XCTAssertTrue(surface.clearLiveRecordsOnPromptReturn())
        XCTAssertEqual(surface.aggregate()?.agentStatus, .idle)
    }

    func testSSHConfigParserSkipsWildcardsAndRespectsFirstMatch() {
        let config = """
        # Global defaults
        Host *
            ServerAliveInterval 30

        Host devbox prod-gpu !badhost *.internal
            User alice
            Port 2222
            IdentityFile ~/.ssh/id_ed25519
            ProxyJump bastion

        Host devbox
            HostName 10.0.0.42
            User ignored-second-user
        """

        let entries = SSHConfigParser.parse(contents: config)
        XCTAssertEqual(entries.map(\.alias), ["devbox", "prod-gpu"])
        XCTAssertEqual(entries[0].user, "alice")
        XCTAssertEqual(entries[0].hostName, "10.0.0.42")
        XCTAssertEqual(entries[0].port, 2222)
        XCTAssertEqual(entries[0].proxyJump, "bastion")
        XCTAssertEqual(entries[0].displayAddress, "alice@10.0.0.42:2222")
        XCTAssertEqual(entries[1].user, "alice")
        XCTAssertEqual(entries[1].hostName, nil)
    }

    func testSSHConfigParserSupportsIncludeAndCycleGuard() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ssh-config-test-\(UUID().uuidString)", isDirectory: true)
        let subDir = dir.appendingPathComponent("config.d", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mainConfig = """
        Include config.d/*.conf
        Host local-alias
            HostName 192.168.1.5
        """
        // Self-including file verifies cycle protection.
        let subConfig = """
        Include config.d/*.conf
        Host gpu-01
            HostName 198.51.100.40
            User ml
        """
        try mainConfig.write(to: dir.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        try subConfig.write(to: subDir.appendingPathComponent("work.conf"), atomically: true, encoding: .utf8)

        let entries = SSHConfigParser.parseFile(at: dir.appendingPathComponent("config"), sshDirectory: dir)
        XCTAssertEqual(entries.map(\.alias), ["gpu-01", "local-alias"])
        XCTAssertEqual(entries[0].displayAddress, "ml@198.51.100.40")
    }

    @MainActor
    func testAppStateDeduplicatesHookOverOSC7501OnSameSurface() {
        let state = AppState()
        let surfaceId = "SURFACE-1"

        state.handleProgramStatus(
            surfaceId: surfaceId,
            report: ProgramStatusReport(state: .working, progress: 55, app: "claude-code", message: "Building"),
            remoteHostId: "alice@devbox",
            remoteHostName: "devbox",
            workingDirectory: "/srv/app"
        )
        let oscKey = AppState.osc7501SessionKey(forSurfaceId: surfaceId)
        XCTAssertNotNil(state.sessions[oscKey])
        XCTAssertEqual(state.sessions[oscKey]?.status, .running)
        XCTAssertEqual(state.sessions[oscKey]?.remoteHostName, "devbox")
        XCTAssertEqual(state.sessions[oscKey]?.cwd, "/srv/app")

        // When a richer hook session arrives on the same surface, the synthetic OSC 7501 card is dropped.
        let hookPayload: [String: Any] = [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "sess-123",
            "cwd": "/srv/app",
            "_source": "claude",
            "_remote_host_id": "alice@devbox",
            "_remote_host_name": "devbox",
            "_adeck_surface_id": surfaceId,
            "prompt": "Fix the tests",
        ]
        let data = try! JSONSerialization.data(withJSONObject: hookPayload)
        let event = HookEvent(from: data)!
        state.handleEvent(event)

        XCTAssertNil(state.sessions[oscKey])
        let hookKey = "remote:alice@devbox:sess-123"
        XCTAssertNotNil(state.sessions[hookKey])
        XCTAssertEqual(state.sessions[hookKey]?.adeckSurfaceId, surfaceId)

        // Subsequent OSC 7501 progress updates merge onto the hook session without recreating a second card.
        state.handleProgramStatus(
            surfaceId: surfaceId,
            report: ProgramStatusReport(state: .working, progress: 80, app: "claude-code", message: "Testing"),
            remoteHostId: "alice@devbox",
            remoteHostName: "devbox",
            workingDirectory: "/srv/app"
        )
        XCTAssertNil(state.sessions[oscKey])
        XCTAssertEqual(state.sessions[hookKey]?.programStatusProgress, 80)
        XCTAssertEqual(state.sessions[hookKey]?.programStatusMessage, "Testing")
    }

    @MainActor
    func testChannelCoordinatorDiscoversInPaneAndHeadlessRemoteAgents() {
        let sshTerminal = ChannelTerminalIdentity(
            surfaceID: "SURF-SSH-1",
            coreSurfaceID: "CORE-SSH-1",
            foregroundPID: 4200,
            executablePath: "/usr/bin/ssh",
            arguments: ["ssh", "devbox"],
            processes: [ChannelProcessIdentity(pid: 4201, executablePath: "/usr/bin/ssh", arguments: ["ssh", "devbox"])],
            title: "devbox",
            cwd: "/srv/repo",
            isRemoteSSH: true,
            remoteHost: "devbox"
        )

        var inPane = SessionSnapshot()
        inPane.source = "claude"
        inPane.status = .running
        inPane.adeckSurfaceId = "SURF-SSH-1"
        inPane.remoteHostId = "alice@devbox"
        inPane.remoteHostName = "devbox"
        inPane.cwd = "/srv/repo"

        var headless = SessionSnapshot()
        headless.source = "codex"
        headless.status = .waitingApproval
        headless.remoteHostId = "ml@gpu-01"
        headless.remoteHostName = "gpu-01"
        headless.cwd = "/data/train"

        let discovered = ChannelCoordinator.discoverLocalAgents(
            terminals: [sshTerminal],
            sessions: [
                "remote:alice@devbox:s1": inPane,
                "remote:ml@gpu-01:s2": headless,
            ]
        )

        XCTAssertEqual(discovered.count, 2)
        let first = discovered.first { $0.remoteHostName == "devbox" }
        XCTAssertEqual(first?.isRemote, true)
        XCTAssertEqual(first?.agentPID, 4201)
        XCTAssertEqual(first?.coreSurfaceID, "CORE-SSH-1")

        let second = discovered.first { $0.remoteHostName == "gpu-01" }
        XCTAssertEqual(second?.isRemote, true)
        XCTAssertEqual(second?.agentPID, 0)
        XCTAssertEqual(second?.foregroundPID, 0)
        XCTAssertEqual(second?.coreSurfaceID, "")
    }

    @MainActor
    func testRemoteSessionWithRemotePPIDSurvivesStopAndCleanup() {
        let state = AppState()
        let surfaceId = "SURFACE-SSH-STOP"
        let bogusRemoteLinuxPid = 999_991

        let startPayload: [String: Any] = [
            "hook_event_name": "SessionStart",
            "session_id": "sess-remote-1",
            "cwd": "/srv/home/user/project",
            "transcript_path": "/srv/home/user/.claude/projects/-srv/sess-remote-1.jsonl",
            "_source": "claude",
            "_ppid": bogusRemoteLinuxPid,
            "_remote_host_id": "user@256GB",
            "_remote_host_name": "256GB",
            "_adeck_surface_id": surfaceId,
        ]
        let promptPayload: [String: Any] = [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "sess-remote-1",
            "cwd": "/srv/home/user/project",
            "prompt": "hey",
            "_source": "claude",
            "_ppid": bogusRemoteLinuxPid,
            "_remote_host_id": "user@256GB",
            "_remote_host_name": "256GB",
            "_adeck_surface_id": surfaceId,
        ]
        let stopPayload: [String: Any] = [
            "hook_event_name": "Stop",
            "session_id": "sess-remote-1",
            "cwd": "/srv/home/user/project",
            "_source": "claude",
            "_ppid": bogusRemoteLinuxPid,
            "_remote_host_id": "user@256GB",
            "_remote_host_name": "256GB",
            "_adeck_surface_id": surfaceId,
        ]

        for payload in [startPayload, promptPayload, stopPayload] {
            let data = try! JSONSerialization.data(withJSONObject: payload)
            state.handleEvent(HookEvent(from: data)!)
        }

        let hookKey = "remote:user@256GB:sess-remote-1"
        XCTAssertNotNil(state.sessions[hookKey])
        XCTAssertEqual(state.sessions[hookKey]?.status, .idle)
        XCTAssertNil(state.sessions[hookKey]?.cliPid, "Remote Linux _ppid must never be stored as local cliPid")

        // Cleanup tick right after Stop must keep the idle remote session alive.
        state.cleanupIdleSessions()
        XCTAssertNotNil(state.sessions[hookKey], "Remote session must survive cleanupIdleSessions after Stop")

        // Even if a pre-existing remote snapshot somehow had a stale cliPid, cleanup must skip it.
        state.sessions[hookKey]?.cliPid = pid_t(bogusRemoteLinuxPid)
        state.cleanupIdleSessions()
        XCTAssertNotNil(state.sessions[hookKey], "Remote session must never be reaped by local PID liveness checks")
    }

    @MainActor
    func testUninjectedRemoteHostRejectsBothHooksAndOSC7501Monitoring() {
        let state = AppState()
        state.isRemoteHostBridgeInjected = { hostId, hostName in
            hostId == "alice@injected-box" || hostName == "injected-box"
        }

        // 1. Uninjected host OSC 7501 must NOT create any synthetic session.
        state.handleProgramStatus(
            surfaceId: "SURF-UNINJECTED",
            report: ProgramStatusReport(state: .working, progress: 50, app: "claude-code", message: "Working"),
            remoteHostId: "alice@plain-box",
            remoteHostName: "plain-box",
            workingDirectory: "/srv/app"
        )
        XCTAssertTrue(state.sessions.isEmpty, "Uninjected SSH host must not activate OSC 7501 monitoring")

        // 2. Uninjected host hook event must NOT create any session.
        let uninjectedHook: [String: Any] = [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "sess-plain",
            "cwd": "/srv/app",
            "prompt": "hello",
            "_source": "claude",
            "_remote_host_id": "alice@plain-box",
            "_remote_host_name": "plain-box",
            "_adeck_surface_id": "SURF-UNINJECTED",
        ]
        state.handleEvent(HookEvent(from: try! JSONSerialization.data(withJSONObject: uninjectedHook))!)
        XCTAssertTrue(state.sessions.isEmpty, "Uninjected SSH host must not activate hook monitoring")

        // 3. Injected host hook + OSC 7501 ARE accepted.
        let injectedHook: [String: Any] = [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "sess-injected",
            "cwd": "/srv/app",
            "prompt": "hello",
            "_source": "claude",
            "_remote_host_id": "alice@injected-box",
            "_remote_host_name": "injected-box",
            "_adeck_surface_id": "SURF-INJECTED",
        ]
        state.handleEvent(HookEvent(from: try! JSONSerialization.data(withJSONObject: injectedHook))!)
        let injectedKey = "remote:alice@injected-box:sess-injected"
        XCTAssertNotNil(state.sessions[injectedKey])

        // 4. Uninstalling bridge purges existing sessions for that remote host.
        state.removeRemoteSessions(matchingIdentifiers: ["injected-box", "alice@injected-box"])
        XCTAssertNil(state.sessions[injectedKey])
    }

    func testConfigureAndUninstallRemoteHooksScriptHandlesTraecliToml() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-installer-traecli-\(UUID().uuidString)", isDirectory: true)
        let traeDir = tempHome.appendingPathComponent(".trae", isDirectory: true)
        try FileManager.default.createDirectory(at: traeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let traeConfigURL = traeDir.appendingPathComponent("traecli.toml")
        let initialToml = """
        [features]
        hooks = false

        [[hooks.SessionStart]]
        [[hooks.SessionStart.hooks]]
        type = "command"
        command = "/usr/local/bin/custom-user-hook"
        """
        try initialToml.write(to: traeConfigURL, atomically: true, encoding: .utf8)

        let host = RemoteHost(
            id: "host-10-37-243-64",
            name: "@198.51.100.42",
            host: "198.51.100.42",
            user: "alice"
        )
        let installScript = RemoteInstaller.configureRemoteHooksScript(
            host: host,
            remoteSocketPath: "/tmp/adeck-remote-1000.sock",
            customCLIs: []
        )

        func runPython(_ script: String) throws -> (status: Int32, stdout: String, stderr: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["python3", "-"]
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = tempHome.path
            // Ensure CODEX_HOME doesn't leak from the developer's environment.
            env.removeValue(forKey: "CODEX_HOME")
            process.environment = env

            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardInput = stdinPipe
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            try process.run()
            stdinPipe.fileHandleForWriting.write(Data(script.utf8))
            stdinPipe.fileHandleForWriting.closeFile()
            process.waitUntilExit()

            let out = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let err = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (process.terminationStatus, out, err)
        }

        // First install against a traecli.toml containing an existing non-Adeck hook block.
        let firstRun = try runPython(installScript)
        XCTAssertEqual(firstRun.status, 0, "Install script failed: \(firstRun.stderr)")
        XCTAssertTrue(firstRun.stdout.contains("Traecli ok"), "Unexpected output: \(firstRun.stdout)")

        let afterFirst = try String(contentsOf: traeConfigURL, encoding: .utf8)
        XCTAssertTrue(afterFirst.contains("hooks = true"))
        XCTAssertTrue(afterFirst.contains("/usr/local/bin/custom-user-hook"))
        XCTAssertTrue(afterFirst.contains("adeck-remote-hook.py"))

        // Second install must be idempotent without duplicating Adeck hook blocks.
        let secondRun = try runPython(installScript)
        XCTAssertEqual(secondRun.status, 0, "Second install failed: \(secondRun.stderr)")
        let afterSecond = try String(contentsOf: traeConfigURL, encoding: .utf8)
        XCTAssertEqual(afterSecond, afterFirst)

        // Validate the emitted TOML parses cleanly and preserves the exact command string.
        let validateScript = """
        import pathlib, sys
        text = pathlib.Path(\(String(reflecting: traeConfigURL.path))).read_text(encoding="utf-8")
        if sys.version_info >= (3, 11):
            import tomllib
            data = tomllib.loads(text)
            assert data["features"]["hooks"] is True
            session_start = data["hooks"]["SessionStart"]
            cmds = [h["command"] for group in session_start for h in group["hooks"]]
            assert "/usr/local/bin/custom-user-hook" in cmds
            adeck_cmds = [c for c in cmds if "adeck-remote-hook.py" in c]
            assert len(adeck_cmds) == 1, f"Expected 1 managed SessionStart hook, got {len(adeck_cmds)}"
            assert 'ADECK_REMOTE_HOST_NAME="@198.51.100.42"' in adeck_cmds[0]
        """
        let validation = try runPython(validateScript)
        XCTAssertEqual(validation.status, 0, "TOML validation failed: \(validation.stderr)")

        // Uninstall must remove Adeck hooks while preserving the user's own hook.
        let uninstallRun = try runPython(RemoteInstaller.uninstallRemoteHooksScript())
        XCTAssertEqual(uninstallRun.status, 0, "Uninstall failed: \(uninstallRun.stderr)")
        let afterUninstall = try String(contentsOf: traeConfigURL, encoding: .utf8)
        XCTAssertTrue(afterUninstall.contains("/usr/local/bin/custom-user-hook"))
        XCTAssertFalse(afterUninstall.contains("adeck-remote-hook.py"))
    }
}
