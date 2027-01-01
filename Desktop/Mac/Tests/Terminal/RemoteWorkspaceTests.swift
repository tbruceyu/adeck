import AdeckCore
import Foundation
import Testing
@testable import Adeck

@Suite
struct RemoteWorkspaceTests {
    @Test
    func sshControlSessionMetadataRejectsGroupWritableFiles() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ssh-meta-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let surfaceId = "SURF-TEST-1"
        let metaURL = SSHControlSessionStore.metadataURL(forSurfaceId: surfaceId, tmpdir: dir.path)
        let json = """
        {"version":1,"alias":"devbox","user":"alice","hostname":"10.0.0.5","port":22,"host_key":"alice@10.0.0.5","control_path":"/tmp/adeck-ssh-abc/s","control_owned":true,"surface_id":"SURF-TEST-1","remote_socket":"/tmp/adeck-hook-1000.sock","local_pid":1234}
        """
        try Data(json.utf8).write(to: metaURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metaURL.path)

        let loaded = try #require(SSHControlSessionStore.load(forSurfaceId: surfaceId, tmpdir: dir.path))
        #expect(loaded.alias == "devbox")
        #expect(loaded.hasDistinctAlias)
        #expect(loaded.displayHost == "devbox")
        #expect(loaded.sshTarget == "devbox")
        #expect(loaded.hostKey == "alice@10.0.0.5")
        #expect(loaded.controlPath == "/tmp/adeck-ssh-abc/s")

        // Direct user@host connections (where `ssh -G` echoes `host <ip>` as alias)
        // must preserve the username and non-default port instead of dropping them.
        let directMeta = SSHSessionMetadata(
            version: 1,
            alias: "198.51.100.10",
            user: "alice",
            hostname: "198.51.100.10",
            port: 2222,
            hostKey: "alice@198.51.100.10:2222",
            controlPath: nil,
            controlOwned: false,
            surfaceId: "SURF-DIRECT",
            remoteSocket: nil,
            rpcChannel: true,
            localPid: 4321
        )
        #expect(!directMeta.hasDistinctAlias)
        #expect(directMeta.displayHost == "alice@198.51.100.10:2222")
        #expect(directMeta.sshTarget == "alice@198.51.100.10")

        // Group-writable metadata file must be rejected.
        try FileManager.default.setAttributes([.posixPermissions: 0o660], ofItemAtPath: metaURL.path)
        #expect(SSHControlSessionStore.load(forSurfaceId: surfaceId, tmpdir: dir.path) == nil)
    }

    @Test
    func controlMasterCleanupOnlyRemovesOwnedAdeckSockets() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ssh-cleanup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // User-owned ControlPath outside `/tmp/adeck-ssh-` must never be touched.
        let userSock = dir.appendingPathComponent("user-cm.sock")
        try Data().write(to: userSock)
        let userSurfaceId = "SURF-USER-OWNED"
        let userMetaURL = SSHControlSessionStore.metadataURL(forSurfaceId: userSurfaceId, tmpdir: dir.path)
        let userJSON = """
        {"version":1,"alias":"devbox","user":"alice","hostname":"10.0.0.5","port":22,"host_key":"alice@10.0.0.5","control_path":"\(userSock.path)","control_owned":false,"surface_id":"\(userSurfaceId)","remote_socket":null,"local_pid":1234}
        """
        try Data(userJSON.utf8).write(to: userMetaURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: userMetaURL.path)

        // Adeck-owned `/tmp/adeck-ssh-*` socket & meta must be cleaned up on quit.
        let ownedDir = "/tmp/adeck-ssh-test-\(UUID().uuidString.prefix(8).lowercased())"
        try FileManager.default.createDirectory(atPath: ownedDir, withIntermediateDirectories: true)
        let ownedSock = "\(ownedDir)/s"
        FileManager.default.createFile(atPath: ownedSock, contents: Data())
        let ownedSurfaceId = "SURF-ADECK-OWNED"
        let ownedMetaURL = SSHControlSessionStore.metadataURL(forSurfaceId: ownedSurfaceId, tmpdir: dir.path)
        let ownedJSON = """
        {"version":1,"alias":"devbox","user":"alice","hostname":"10.0.0.5","port":22,"host_key":"alice@10.0.0.5","control_path":"\(ownedSock)","control_owned":true,"surface_id":"\(ownedSurfaceId)","remote_socket":null,"local_pid":1234}
        """
        try Data(ownedJSON.utf8).write(to: ownedMetaURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ownedMetaURL.path)

        SSHControlSessionStore.cleanupOwnedControlSockets(
            forSurfaceIds: [userSurfaceId, ownedSurfaceId],
            tmpdir: dir.path
        )

        #expect(FileManager.default.fileExists(atPath: userSock.path))
        #expect(FileManager.default.fileExists(atPath: userMetaURL.path))
        #expect(!FileManager.default.fileExists(atPath: ownedSock))
        #expect(!FileManager.default.fileExists(atPath: ownedDir))
        #expect(!FileManager.default.fileExists(atPath: ownedMetaURL.path))
    }

    @Test
    func controlMasterImageUploadCommandStreamsSafelyWithoutPython() throws {
        let cmd = RemoteWorkspaceFS.buildControlMasterImageUploadCommand(filename: "pasted-abc123.png")
        #expect(cmd.contains("umask 077"))
        #expect(cmd.contains("cat > \"$tmp\""))
        #expect(cmd.contains("chmod 600 \"$tmp\""))
        #expect(cmd.contains("'pasted-abc123.png'"))
        #expect(!cmd.contains("python3"))
    }

    @Test
    func remoteSSHNetworkGuardPausesPollingDuringVPNTransitionsAndWake() {
        let guardObj = RemoteSSHNetworkGuard(cooldownSeconds: 6.0, autoStart: false)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Initial steady-state snapshot must not artificially delay startup polling.
        guardObj.handleNetworkPathUpdate(satisfied: true, signature: "true|en8:wiredEthernet", now: t0)
        #expect(!guardObj.shouldPauseRemotePolling(at: t0))

        // Identical path snapshot keeps polling active.
        guardObj.handleNetworkPathUpdate(satisfied: true, signature: "true|en8:wiredEthernet", now: t0.addingTimeInterval(1))
        #expect(!guardObj.shouldPauseRemotePolling(at: t0.addingTimeInterval(1)))

        // VPN utun interface toggle enters stabilization cooldown.
        let tSwitch = t0.addingTimeInterval(10)
        guardObj.handleNetworkPathUpdate(satisfied: true, signature: "true|en8:wiredEthernet,utun4:other", now: tSwitch)
        #expect(guardObj.shouldPauseRemotePolling(at: tSwitch))
        #expect(guardObj.shouldPauseRemotePolling(at: tSwitch.addingTimeInterval(5.9)))
        #expect(!guardObj.shouldPauseRemotePolling(at: tSwitch.addingTimeInterval(6.1)))

        // Offline path pauses polling indefinitely until satisfied again.
        let tOffline = t0.addingTimeInterval(30)
        guardObj.handleNetworkPathUpdate(satisfied: false, signature: "false|", now: tOffline)
        #expect(guardObj.shouldPauseRemotePolling(at: tOffline.addingTimeInterval(120)))

        // Wake from sleep enters cooldown even when online.
        let tOnline = t0.addingTimeInterval(200)
        guardObj.handleNetworkPathUpdate(satisfied: true, signature: "true|en8:wiredEthernet", now: tOnline)
        let tWake = tOnline.addingTimeInterval(20)
        #expect(!guardObj.shouldPauseRemotePolling(at: tWake))
        guardObj.recordTransientDisruption(now: tWake)
        #expect(guardObj.shouldPauseRemotePolling(at: tWake.addingTimeInterval(2)))
        #expect(!guardObj.shouldPauseRemotePolling(at: tWake.addingTimeInterval(6.5)))
    }

    @Test
    func remoteSSHExecutorQuotesAndBuildsNonInteractiveArgs() {
        #expect(RemoteSSHExecutor.shellQuote("a'b c") == "'a'\\''b c'")
        let args = RemoteSSHExecutor.buildSSHArguments(
            controlSocketPath: "/tmp/adeck-ssh-001/s",
            target: "alice@devbox",
            port: 2222,
            remoteCommand: "git status"
        )
        #expect(args.contains("BatchMode=yes"))
        #expect(args.contains("ControlMaster=no"))
        #expect(args.contains("ControlPath=/tmp/adeck-ssh-001/s"))
        #expect(args.contains("-p"))
        #expect(args.contains("2222"))
        #expect(args.last == "git status")
    }

    @Test
    func parseRemoteDirectoryListingHandlesNulDelimitedEntriesAndTruncation() {
        let payload = [
            "1",
            "d\t0\t4096\t1700000000.000\tsrc\t/srv/app/src",
            "f\t0\t128\t1700000001.500\tmy file.swift\t/srv/app/my file.swift",
            "d\t1\t0\t1700000002.000\tlinkdir\t/srv/app/linkdir",
        ].joined(separator: "\0")

        let parsed = RemoteWorkspaceFS.parseDirectoryListing(Data(payload.utf8))
        #expect(parsed.isTruncated)
        #expect(parsed.entries.count == 3)
        #expect(parsed.entries[0].isDirectory)
        #expect(!parsed.entries[0].isSymlink)
        #expect(parsed.entries[1].name == "my file.swift")
        #expect(parsed.entries[1].size == 128)
        #expect(parsed.entries[2].isSymlink)
    }

    @Test @MainActor
    func remoteFileCachePreservesFilenameAndIsolatesHosts() {
        let a = RemoteFileCache.shared.localCacheURL(for: "/srv/app/main.swift", hostKey: "alice@hostA")
        let b = RemoteFileCache.shared.localCacheURL(for: "/srv/app/main.swift", hostKey: "alice@hostB")
        #expect(a.lastPathComponent == "main.swift")
        #expect(b.lastPathComponent == "main.swift")
        #expect(a.path != b.path)
    }

    @Test
    func normalizeRemotePathTrimsTrailingSlashesSafely() {
        #expect(WorkspaceTargetResolver.normalizeRemotePath("/") == "/")
        #expect(WorkspaceTargetResolver.normalizeRemotePath("/srv/app/") == "/srv/app")
        #expect(WorkspaceTargetResolver.normalizeRemotePath("") == "~")
    }

    @Test
    func parseRemoteAgentSessionListDecodesEntries() {
        let payload = [
            "claude\tsess-1\t1700000100.500\t1\tFix remote hooks\t/srv/home/u/.claude/projects/-srv/sess-1.jsonl",
            "codex\tsess-2\t1700000050.000\t0\tInvestigate build\t/srv/home/u/.codex/sessions/2026/12/09/sess-2.jsonl",
        ].joined(separator: "\0")

        let entries = RemoteWorkspaceFS.parseAgentSessionList(Data(payload.utf8))
        #expect(entries.count == 2)
        #expect(entries[0].sourceID == "claude")
        #expect(entries[0].sessionID == "sess-1")
        #expect(entries[0].title == "Fix remote hooks")
        #expect(entries[0].titleIsSummary)
        #expect(entries[1].sourceID == "codex")
        #expect(!entries[1].titleIsSummary)
    }

    @Test @MainActor
    func agentHistorySidebarDisplaysRemoteTargetPath() {
        let endpoint = RemoteWorkspaceEndpoint(
            surfaceId: "SURF-REMOTE-1",
            hostKey: "user@256GB",
            displayHost: "256GB",
            sshTarget: "256GB",
            port: nil,
            controlSocketPath: nil,
            remotePath: "/srv/home/user/Projects/Works/sample-app"
        )
        let model = AgentHistorySidebarModel()
        model.setTarget(.remote(endpoint))

        #expect(model.directoryURL == nil)
        #expect(model.remoteEndpoint == endpoint)
        #expect(model.directoryPath == "@256GB:/srv/home/user/Projects/Works/sample-app")
        #expect(!model.isRemoteBridgeInjected)
        #expect(!model.shouldShowRemoteBridgePrompt)
        #expect(model.currentAgent == nil)
        #expect(model.sessions.isEmpty)

        // Explicit `user@host` endpoints already include `@` and must not render `@@` / `@user@host`.
        let directEndpoint = RemoteWorkspaceEndpoint(
            surfaceId: "SURF-REMOTE-DIRECT",
            hostKey: "alice@198.51.100.10",
            displayHost: "alice@198.51.100.10",
            sshTarget: "alice@198.51.100.10",
            port: nil,
            controlSocketPath: nil,
            remotePath: "/data/home/alice/repos/app"
        )
        #expect(endpoint.formattedHostLabel == "@256GB")
        #expect(directEndpoint.formattedHostLabel == "alice@198.51.100.10")
        model.setTarget(.remote(directEndpoint))
        #expect(model.directoryPath == "alice@198.51.100.10:/data/home/alice/repos/app")
    }

    @Test
    func parseInstalledRemoteAgentCLIsFiltersAndDeduplicates() {
        let output = Data("claude\nunknown-tool\nagy\nclaude\ncodex\n".utf8)
        #expect(RemoteWorkspaceFS.parseInstalledAgentCLIs(output) == ["claude", "agy", "codex"])
        #expect(RemoteWorkspaceFS.parseInstalledAgentCLIs(Data()).isEmpty)
    }

    @Test @MainActor
    func remoteBridgePromptOnlyAppearsAfterLoginWithSupportedAgentsInstalled() async {
        let unauthenticated = RemoteWorkspaceEndpoint(
            surfaceId: "SURF-GIT",
            hostKey: "git@git.example.com",
            displayHost: "git@git.example.com",
            sshTarget: "git@git.example.com",
            port: nil,
            controlSocketPath: nil,
            remotePath: "~"
        )
        let modelNoSocket = AgentHistorySidebarModel(
            remoteAgentCLIProber: { _ in ["claude"] },
            remoteControlSocketChecker: { _ in false }
        )
        modelNoSocket.setTarget(.remote(unauthenticated))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!modelNoSocket.shouldShowRemoteBridgePrompt)

        let devbox = RemoteWorkspaceEndpoint(
            surfaceId: "SURF-DEVBOX",
            hostKey: "user@devbox",
            displayHost: "devbox",
            sshTarget: "devbox",
            port: nil,
            controlSocketPath: "/tmp/fake-control.sock",
            remotePath: "/home/user/repo"
        )
        let modelNoAgents = AgentHistorySidebarModel(
            remoteAgentCLIProber: { _ in [] },
            remoteControlSocketChecker: { $0 != nil }
        )
        modelNoAgents.setTarget(.remote(devbox))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!modelNoAgents.shouldShowRemoteBridgePrompt)

        let modelWithAgents = AgentHistorySidebarModel(
            remoteAgentCLIProber: { _ in ["claude", "agy"] },
            remoteControlSocketChecker: { $0 != nil }
        )
        modelWithAgents.setTarget(.remote(devbox))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(modelWithAgents.remoteInstalledAgentCLIs == ["claude", "agy"])
        #expect(modelWithAgents.shouldShowRemoteBridgePrompt)
    }

    @MainActor
    @Test
    func remoteAgentSessionNeverWatchesOrDeletesLocalPaths() {
        let endpoint = RemoteWorkspaceEndpoint(
            surfaceId: "SURF-REMOTE-2",
            hostKey: "user@256GB",
            displayHost: "256GB",
            sshTarget: "256GB",
            port: 2222,
            controlSocketPath: nil,
            remotePath: "/srv/home/user/work"
        )
        let record = AgentSessionRecord(
            id: "87edbefc-1111-2222-3333-444444444444",
            source: AgentSessionRecord.source(forSessionSource: "claude"),
            title: "Remote Claude",
            transcriptPath: "/srv/home/user/.claude/projects/-srv/87edbefc.jsonl",
            lastModified: Date(),
            isRunning: false,
            isRemote: true,
            remoteEndpoint: endpoint
        )

        #expect(record.isRemote)
        #expect(AgentSubagentScanner.watchedSubagentDirectory(for: record) == nil)
        #expect(AgentSubagentScanner.quickCount(for: record, liveSubagents: []) == 0)
        #expect(AgentHistoryBatchOperations.deleteTranscripts(for: [record]).isEmpty)

        var snapshot = SessionSnapshot()
        snapshot.recentMessages = [
            ChatMessage(isUser: true, text: "hey"),
            ChatMessage(isUser: false, text: "Hi! How can I help?"),
        ]
        let fallback = AgentSessionDetailLoader.load(record: record, liveSnapshot: snapshot)
        #expect(fallback.messages.count == 2)
        #expect(fallback.messages[0].isUser)
        #expect(fallback.messages[0].text == "hey")
        #expect(!fallback.messages[1].isUser)
        #expect(fallback.messages[1].text == "Hi! How can I help?")
    }

    @Test @MainActor
    func remoteSSHResumeCommandQuotesDirectoryAndPort() {
        let endpoint = RemoteWorkspaceEndpoint(
            surfaceId: "SURF-REMOTE-3",
            hostKey: "user@256GB:2222",
            displayHost: "256GB",
            sshTarget: "user@256GB",
            port: 2222,
            controlSocketPath: nil,
            remotePath: "/srv/home/user/my dir"
        )
        let cmd = AgentSessionActions.remoteSSHCommand(
            "claude --resume abc123",
            endpoint: endpoint,
            remoteDirectory: nil
        )
        #expect(cmd.contains("ssh -t -p 2222"))
        #expect(cmd.contains("'user@256GB'"))
        #expect(cmd.contains("claude --resume abc123"))
    }

    @Test
    func deskCoreFFIProtocolAndPeerInspectorWork() {
        #expect(RemoteSSHChannelProtocol.maxSingleImageBytes == 20 * 1024 * 1024)
        #expect(RemoteSSHChannelProtocol.maxBatchImageBytes == 50 * 1024 * 1024)
        #expect(RemoteSSHChannelProtocol.clipboardAutoCompressThresholdBytes == 15 * 1024 * 1024)

        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
        #expect(RemoteSSHChannelProtocol.detectImageExtension(from: pngHeader) == "png")
        #expect(RemoteSSHChannelProtocol.detectImageExtension(from: Data("not-an-image-bytes".utf8)) == nil)

        let generatedName = RemoteSSHChannelProtocol.makeSafeRemoteImageFilename(
            preferredExtension: "../PNG",
            randomToken: "abc123"
        )
        #expect(generatedName.hasPrefix("pasted-"))
        #expect(generatedName.hasSuffix("-abc123.png"))
        #expect(!generatedName.contains(".."))
        #expect(!generatedName.contains("/"))
        #expect(
            RemoteSSHChannelProtocol.formatPathForTerminalPaste("/tmp/adeck/my photo.png")
                == "'/tmp/adeck/my photo.png'"
        )
        #expect(
            RemoteSSHChannelProtocol.formatPathForTerminalPaste("/tmp/adeck/pasted-1.png")
                == "/tmp/adeck/pasted-1.png"
        )
        #expect(!RemoteSSHChannelProtocol.helperScriptPython().isEmpty)

        #expect(RemoteSSHPeerInspector.isSSHClientExecutable("/usr/bin/ssh"))
        #expect(!RemoteSSHPeerInspector.isSSHClientExecutable("/usr/bin/python3"))
        #expect(RemoteSSHPeerInspector.executablePath(for: getpid()) != nil)
        #expect(RemoteSSHPeerInspector.parentPID(of: getpid()) != nil)
    }

    @Test
    func deskCoreFFIBrokerUploadsAndReadsThroughRustStaticlib() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else {
            return
        }

        let tmpRoot = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("adk-ffi-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let broker = RemoteSSHChannelBroker()
        let surfaceId = "SURF-FFI-TEST"
        broker.registerLiveSurface(surfaceId)
        defer { broker.stop() }

        let socketPath = try #require(broker.start(customDirectory: tmpRoot.path))
        let scriptURL = tmpRoot.appendingPathComponent("helper.py")
        try RemoteSSHChannelProtocol.helperScriptPython().write(
            to: scriptURL,
            atomically: true,
            encoding: .utf8
        )

        // Allow only the spawned helper PID so peer verification exercises the FFI callback.
        let allowedPIDLock = NSLock()
        var allowedPID: pid_t = -1
        broker.setPeerSurfaceResolver { peerPID, _ in
            allowedPIDLock.lock()
            let expected = allowedPID
            allowedPIDLock.unlock()
            return peerPID == expected ? surfaceId : nil
        }

        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        helper.arguments = [scriptURL.path, socketPath]
        helper.environment = [
            "HOME": tmpRoot.path,
            "ADECK_SSH_IMAGE_DIR": tmpRoot.appendingPathComponent("uploads").path,
        ]
        try helper.run()
        defer {
            if helper.isRunning { helper.terminate() }
        }

        allowedPIDLock.lock()
        allowedPID = helper.processIdentifier
        allowedPIDLock.unlock()

        // Wait up to 3s for helper connection + token handshake.
        let deadline = Date().addingTimeInterval(3.0)
        while !broker.hasLiveChannel(forSurfaceId: surfaceId) && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        let channel = try #require(broker.channel(forSurfaceId: surfaceId))

        var payload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        payload.append(Data(repeating: 0x5A, count: 32 * 1024))

        let progressLock = NSLock()
        var lastProgress: Double = 0
        let upload = try await channel.uploadImage(data: payload, preferredExtension: "png") { p in
            progressLock.lock()
            lastProgress = p
            progressLock.unlock()
        }
        #expect(upload.byteCount == payload.count)
        #expect(upload.remotePath.hasSuffix(".png"))

        progressLock.lock()
        let finalProgress = lastProgress
        progressLock.unlock()
        #expect(finalProgress >= 1.0)

        let stat = try #require(channel.statFileSync(upload.remotePath))
        #expect(stat.exists)
        #expect(!stat.isDirectory)
        #expect(stat.size == Int64(payload.count))

        let roundTrip = try #require(channel.readFileSync(upload.remotePath))
        #expect(roundTrip == payload)
    }

    @Test
    func deskCoreFFISSHConfigAndDaemonHelpersWork() throws {
        let config = """
        Host *
            User fallback
        Host gpu-box
            HostName 198.51.100.50
            User alice
            Port 2222
        """
        let rawJSON = try #require(
            DeskCoreFFIJSON.takeString(config.withCString { adeck_desk_ssh_config_parse_contents_json($0) })
        )
        #expect(rawJSON.contains("\"alias\":\"gpu-box\""))
        #expect(rawJSON.contains("\"port\":2222"))

        let headerRaw = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        let parsedHeaders = try AdeckDaemonClient.parseHTTPHeaders(from: headerRaw)
        #expect(parsedHeaders.statusCode == 200)
        #expect(parsedHeaders.isChunked)

        let chunked = Data("5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n".utf8)
        let decoded = try AdeckDaemonClient.decodeChunkedBody(chunked)
        #expect(String(data: decoded, encoding: .utf8) == "hello world")
    }

    @Test @MainActor
    func remoteFileTreeActivationNeverFallsBackToLocalFilesystem() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _reads = 0
            func increment() -> Int {
                lock.lock()
                defer { lock.unlock() }
                _reads += 1
                return _reads
            }
            var reads: Int {
                lock.lock()
                defer { lock.unlock() }
                return _reads
            }
        }

        let counter = Counter()
        let remoteRoot = "/srv/nonexistent-remote-host-\(UUID().uuidString)/Android"
        let endpoint = RemoteWorkspaceEndpoint(
            surfaceId: "SURF-REMOTE-ACTIVATE",
            hostKey: "alice@198.51.100.24",
            displayHost: "alice@198.51.100.24",
            sshTarget: "alice@198.51.100.24",
            port: 22,
            controlSocketPath: nil,
            remotePath: remoteRoot
        )
        let model = FileTreeSidebarModel(
            remotePathResolver: { path, _ in path },
            remoteDirectoryReader: { path, _ in
                let count = counter.increment()
                guard path == remoteRoot else { return nil }
                return ([
                    RemoteWorkspaceEntry(
                        name: "build.gradle",
                        fullPath: "\(remoteRoot)/build.gradle",
                        isDirectory: false,
                        isSymlink: false,
                        size: 512,
                        mtime: Double(count)
                    ),
                    RemoteWorkspaceEntry(
                        name: "app",
                        fullPath: "\(remoteRoot)/app",
                        isDirectory: true,
                        isSymlink: false,
                        size: 0,
                        mtime: Double(count)
                    ),
                ], false)
            },
            remoteControlSocketChecker: { _ in true }
        )

        model.setTarget(.remote(endpoint))
        // Reproduces FileTreeActivityObserver activating the model immediately after setTarget.
        model.setActive(true, owner: "tab-1")

        let deadline = Date().addingTimeInterval(2.0)
        while (model.isLoading || model.children.isEmpty) && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }

        #expect(model.errorMessage == nil)
        #expect(model.children.map(\.name) == ["app", "build.gradle"])

        let readsAfterFirstLoad = counter.reads
        // Deactivating and reactivating must refresh remotely rather than running local FileManager.
        model.setActive(false, owner: "tab-1")
        model.setActive(true, owner: "tab-2")

        let secondDeadline = Date().addingTimeInterval(2.0)
        while counter.reads == readsAfterFirstLoad && Date() < secondDeadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        try? await Task.sleep(for: .milliseconds(60))

        #expect(model.errorMessage == nil)
        #expect(model.children.map(\.name) == ["app", "build.gradle"])
        #expect(counter.reads > readsAfterFirstLoad)
    }

    @Test @MainActor
    func remoteFileTreePreservesLoadedChildrenOnTransientFailureAndUpdatesNodeEndpoint() async throws {
        final class MockRemoteFS: @unchecked Sendable {
            private let lock = NSLock()
            var shouldFail = false
            var allowedSurfaceId = "SURF-1"
            var extraSubdirFile: String? = nil

            func read(path: String, endpoint: RemoteWorkspaceEndpoint, root: String) -> ([RemoteWorkspaceEntry], Bool)? {
                lock.lock()
                let fail = shouldFail
                let allowed = allowedSurfaceId
                let extra = extraSubdirFile
                lock.unlock()

                guard !fail, endpoint.surfaceId == allowed else { return nil }
                if path == root {
                    return ([
                        RemoteWorkspaceEntry(
                            name: "src",
                            fullPath: "\(root)/src",
                            isDirectory: true,
                            isSymlink: false,
                            size: 0,
                            mtime: 1
                        ),
                        RemoteWorkspaceEntry(
                            name: "README.md",
                            fullPath: "\(root)/README.md",
                            isDirectory: false,
                            isSymlink: false,
                            size: 42,
                            mtime: 1
                        ),
                    ], false)
                }
                if path == "\(root)/src" {
                    var items = [
                        RemoteWorkspaceEntry(
                            name: "Main.kt",
                            fullPath: "\(root)/src/Main.kt",
                            isDirectory: false,
                            isSymlink: false,
                            size: 120,
                            mtime: 1
                        ),
                    ]
                    if let extra {
                        items.append(RemoteWorkspaceEntry(
                            name: extra,
                            fullPath: "\(root)/src/\(extra)",
                            isDirectory: false,
                            isSymlink: false,
                            size: 64,
                            mtime: 2
                        ))
                    }
                    return (items, false)
                }
                return nil
            }
        }

        let fs = MockRemoteFS()
        let remoteRoot = "/srv/remote-\(UUID().uuidString)/Android"
        let endpoint1 = RemoteWorkspaceEndpoint(
            surfaceId: "SURF-1",
            hostKey: "alice@198.51.100.24",
            displayHost: "alice@198.51.100.24",
            sshTarget: "alice@198.51.100.24",
            port: 22,
            controlSocketPath: nil,
            remotePath: remoteRoot
        )
        let endpoint2 = RemoteWorkspaceEndpoint(
            surfaceId: "SURF-2",
            hostKey: "alice@198.51.100.24",
            displayHost: "alice@198.51.100.24",
            sshTarget: "alice@198.51.100.24",
            port: 22,
            controlSocketPath: nil,
            remotePath: remoteRoot
        )

        let model = FileTreeSidebarModel(
            remotePathResolver: { path, _ in path },
            remoteDirectoryReader: { path, ep in fs.read(path: path, endpoint: ep, root: remoteRoot) },
            remoteControlSocketChecker: { _ in true }
        )

        model.setTarget(.remote(endpoint1))
        model.setActive(true, owner: "tab-1")
        let deadline1 = Date().addingTimeInterval(2.0)
        while model.children.isEmpty && Date() < deadline1 {
            try? await Task.sleep(for: .milliseconds(15))
        }

        let srcNode = try #require(model.children.first(where: { $0.name == "src" }))
        model.toggleExpanded(srcNode)
        srcNode.loadChildrenIfNeeded()
        let deadline2 = Date().addingTimeInterval(2.0)
        while srcNode.children.isEmpty && Date() < deadline2 {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(srcNode.children.map(\.name) == ["Main.kt"])

        // Simulate transient remote RPC/SSH failure during refresh: existing tree must remain intact.
        fs.shouldFail = true
        model.refreshAll()
        try? await Task.sleep(for: .milliseconds(120))
        #expect(model.errorMessage == nil)
        #expect(model.children.map(\.name) == ["src", "README.md"])
        #expect(srcNode.errorMessage == nil)
        #expect(srcNode.children.map(\.name) == ["Main.kt"])

        // Hand off transport to a second tab sharing the same remote directory.
        fs.shouldFail = false
        fs.allowedSurfaceId = "SURF-2"
        fs.extraSubdirFile = "Helper.kt"
        model.refreshRemoteEndpointIfNeeded(endpoint2)
        model.refreshAll()

        let deadline3 = Date().addingTimeInterval(2.0)
        while srcNode.children.count < 2 && Date() < deadline3 {
            try? await Task.sleep(for: .milliseconds(15))
        }

        let reconciledSrc = try #require(model.children.first(where: { $0.name == "src" }))
        #expect(reconciledSrc === srcNode)
        #expect(reconciledSrc.remoteEndpoint?.surfaceId == "SURF-2")
        #expect(reconciledSrc.children.map(\.name) == ["Helper.kt", "Main.kt"])
    }

    @Test @MainActor
    func remoteFileTreeRecoversWhenTransportBecomesLive() async {
        final class LiveFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var _isLive = false
            var isLive: Bool {
                get { lock.lock(); defer { lock.unlock() }; return _isLive }
                set { lock.lock(); _isLive = newValue; lock.unlock() }
            }
        }

        let flag = LiveFlag()
        let remoteRoot = "/srv/remote-\(UUID().uuidString)/project"
        let endpoint = RemoteWorkspaceEndpoint(
            surfaceId: "SURF-LATE-LIVE",
            hostKey: "alice@198.51.100.24",
            displayHost: "alice@198.51.100.24",
            sshTarget: "alice@198.51.100.24",
            port: 22,
            controlSocketPath: nil,
            remotePath: remoteRoot
        )
        let model = FileTreeSidebarModel(
            remotePathResolver: { path, _ in path },
            remoteDirectoryReader: { _, _ in
                ([
                    RemoteWorkspaceEntry(
                        name: "Cargo.toml",
                        fullPath: "\(remoteRoot)/Cargo.toml",
                        isDirectory: false,
                        isSymlink: false,
                        size: 100,
                        mtime: 1
                    ),
                ], false)
            },
            remoteControlSocketChecker: { _ in flag.isLive }
        )

        model.setTarget(.remote(endpoint))
        model.setActive(true, owner: "tab-1")
        #expect(model.children.isEmpty)
        #expect(model.errorMessage != nil)

        // Once transport comes online, re-notifying the same endpoint must recover and load.
        flag.isLive = true
        model.refreshRemoteEndpointIfNeeded(endpoint)

        let deadline = Date().addingTimeInterval(2.0)
        while model.children.isEmpty && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(model.errorMessage == nil)
        #expect(model.children.map(\.name) == ["Cargo.toml"])
    }
}
