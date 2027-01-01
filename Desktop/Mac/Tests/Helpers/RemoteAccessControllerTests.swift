import Combine
import AdeckCore
import AdeckHUD
import Foundation
import Testing
@testable import Adeck

@Suite
struct RemoteAccessControllerTests {
    @MainActor
    @Test
    func settingsBindingSyncsLatestPublishedValuesAndClearsErrorOnReconnect() {
        final class FakeState: ObservableObject {
            @Published var server = "https://relay.example.com"
            @Published var username = "dev.user"
            @Published var signedIn = true
            @Published var connected = false
            @Published var enabled = true
            @Published var error: String?
        }

        let state = FakeState()
        let integration = RemoteAccessIntegration()
        let cancellable = RemoteAccessController.bindSettings(
            .init(
                server: state.$server.eraseToAnyPublisher(),
                username: state.$username.eraseToAnyPublisher(),
                signedIn: state.$signedIn.eraseToAnyPublisher(),
                connected: state.$connected.eraseToAnyPublisher(),
                enabled: state.$enabled.eraseToAnyPublisher(),
                error: state.$error.eraseToAnyPublisher()
            ),
            to: integration
        )
        defer { cancellable.cancel() }

        #expect(integration.serverURL == "https://relay.example.com")
        #expect(integration.signedIn)
        #expect(!integration.connected)
        #expect(integration.errorMessage == nil)

        // Setting an error on a disconnected session surfaces immediately.
        state.error = "Unable to connect. Check your connection and try again."
        #expect(!integration.connected)
        #expect(integration.errorMessage == "Unable to connect. Check your connection and try again.")

        // Reconnecting clears the error message even if connected flips before error is cleared.
        state.connected = true
        #expect(integration.connected)
        #expect(integration.errorMessage == nil)
        state.error = nil
        #expect(integration.connected)
        #expect(integration.errorMessage == nil)

        // Disconnecting updates integration immediately instead of lagging by one willSet.
        state.connected = false
        #expect(!integration.connected)
        #expect(integration.errorMessage == nil)

        // Disabling Mobile Remote Access marks Mobile integration disconnected even when the
        // shared AdeckDaemon transport socket stays connected for Feishu/WeChat.
        state.connected = true
        #expect(integration.connected)
        state.enabled = false
        #expect(!integration.connected)
        #expect(!integration.enabled)
        #expect(integration.errorMessage == nil)
    }

    @MainActor
    @Test
    func settingsBindingSyncsDeviceLabelAndFallsBackToDefaultHostName() {
        final class FakeState: ObservableObject {
            @Published var server = "https://relay.example.com"
            @Published var username = "dev.user"
            @Published var signedIn = true
            @Published var connected = true
            @Published var enabled = true
            @Published var error: String?
            @Published var deviceLabel = ""
            @Published var defaultDeviceName = "Adeck-MacBook"
        }

        let state = FakeState()
        let integration = RemoteAccessIntegration()
        let cancellable = RemoteAccessController.bindSettings(
            .init(
                server: state.$server.eraseToAnyPublisher(),
                username: state.$username.eraseToAnyPublisher(),
                signedIn: state.$signedIn.eraseToAnyPublisher(),
                connected: state.$connected.eraseToAnyPublisher(),
                enabled: state.$enabled.eraseToAnyPublisher(),
                error: state.$error.eraseToAnyPublisher(),
                deviceLabel: state.$deviceLabel.eraseToAnyPublisher(),
                defaultDeviceName: state.$defaultDeviceName.eraseToAnyPublisher()
            ),
            to: integration
        )
        defer { cancellable.cancel() }

        #expect(integration.effectiveDeviceLabel == "Adeck-MacBook")

        state.deviceLabel = "Studio Mac"
        #expect(integration.deviceLabel == "Studio Mac")
        #expect(integration.effectiveDeviceLabel == "Studio Mac")

        state.deviceLabel = ""
        #expect(integration.effectiveDeviceLabel == "Adeck-MacBook")
    }

    @MainActor
    @Test
    func migratedServerTrimsWhitespaceAndPreservesCustomEndpoints() {
        #expect(RemoteAccessController.migratedServer("  https://relay.example.com  ") == "https://relay.example.com")
        #expect(RemoteAccessController.migratedServer("https://relay.example.com") == "https://relay.example.com")
        #expect(RemoteAccessController.migratedServer("http://localhost:5101") == "http://localhost:5101")
    }

    @Test
    func outboundAgentSnapshotRevisionAdvancesForLocalEnrichment() {
        var revision = RemoteAgentSnapshotRevision()

        #expect(revision.advance(upstreamRevision: 1) == 1)
        #expect(revision.advance() == 2)
        #expect(revision.advance(upstreamRevision: 2) == 3)
        #expect(revision.advance(upstreamRevision: 10) == 10)
        #expect(revision.advance() == 11)
    }

    @Test
    func catalogIncludesCommonProjectDirectories() throws {
        let enriched = RemoteAgentCatalog.enriching(
            ["agents": [["id": "claude"]], "workspaces": ["/live"]],
            commonProjectDirectories: [
                AgentCommonProjectDirectory(path: "/projects/one", runCount: 7),
                AgentCommonProjectDirectory(path: "/projects/two", runCount: 3),
            ]
        )

        let directories = try #require(
            enriched["common_project_directories"] as? [[String: Any]]
        )
        #expect(directories.count == 2)
        #expect(directories[0]["path"] as? String == "/projects/one")
        #expect(directories[0]["run_count"] as? Int == 7)
        #expect(enriched["workspaces"] as? [String] == ["/live"])
    }

    @Test
    func catalogIncludesSkillsWithoutExposingLocalPaths() throws {
        let enriched = RemoteAgentCatalog.enriching(
            ["agents": [], "workspaces": []],
            commonProjectDirectories: [],
            skills: [
                RemoteAgentSkill(
                    name: "review",
                    description: "Review changes",
                    scope: "global",
                    workspace: nil
                ),
                RemoteAgentSkill(
                    name: "deploy",
                    description: "Deploy this workspace",
                    scope: "workspace",
                    workspace: "/projects/app"
                ),
            ]
        )

        let skills = try #require(enriched["skills"] as? [[String: Any]])
        #expect(skills.count == 2)
        #expect(skills[0]["name"] as? String == "review")
        #expect(skills[0]["workspace"] == nil)
        #expect(skills[1]["workspace"] as? String == "/projects/app")
        #expect(skills.allSatisfy { $0["path"] == nil })
    }

    @Test
    func remoteImageAttachmentIsBoundedAndWrittenPrivately() throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xDB, 0x00, 0x01])
        let releaseRoot = RemoteImageAttachment.rootDirectory(
            homeDirectory: URL(fileURLWithPath: "/Users/example"),
            isDebug: false
        )
        #expect(releaseRoot.path == "/Users/example/.adeck/attachments/remote")
        let debugRoot = RemoteImageAttachment.rootDirectory(
            homeDirectory: URL(fileURLWithPath: "/Users/example"),
            isDebug: true
        )
        #expect(debugRoot.path == "/Users/example/.adeck/attachments-debug/remote")

        let tempRoot = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let dec2026 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 27))!
        let scopedDir = RemoteImageAttachment.storageDirectory(
            date: dec2026,
            rootDirectory: tempRoot,
            calendar: calendar
        )
        #expect(scopedDir == tempRoot.appendingPathComponent("2026-12", isDirectory: true))

        let url = try #require(RemoteImageAttachment.materialize([
            "filename": "ignored.jpg",
            "media_type": "image/jpeg",
            "data": jpeg.base64EncodedString(),
        ], rootDirectory: tempRoot, directory: scopedDir, now: dec2026))
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(url.deletingLastPathComponent().standardizedFileURL == scopedDir.standardizedFileURL)
        #expect(try Data(contentsOf: url) == jpeg)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(RemoteImageAttachment.materialize([
            "filename": "image.jpg",
            "media_type": "image/jpeg",
            "data": (Data([0xFF, 0xD8, 0xFF])
                + Data(repeating: 0, count: RemoteImageAttachment.maximumBytes))
                .base64EncodedString(),
        ], rootDirectory: tempRoot, directory: scopedDir, now: dec2026) == nil)

        // Evicts oldest files only when total size exceeds maximumTotalBytes,
        // and cleans up emptied YYYY-MM folders.
        let oldMonth = tempRoot.appendingPathComponent("2025-01", isDirectory: true)
        try FileManager.default.createDirectory(at: oldMonth, withIntermediateDirectories: true)
        let oldFile = oldMonth.appendingPathComponent("old.jpg")
        try Data([0xFF, 0xD8, 0xFF] + Array(repeating: 0, count: 60)).write(to: oldFile)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
            ofItemAtPath: oldFile.path
        )
        let keptURL = try #require(RemoteImageAttachment.materialize([
            "media_type": "image/jpeg",
            "data": (Data([0xFF, 0xD8, 0xFF]) + Data(repeating: 1, count: 20)).base64EncodedString(),
        ], rootDirectory: tempRoot, directory: scopedDir, now: dec2026, maximumTotalBytes: 40))
        #expect(FileManager.default.fileExists(atPath: keptURL.path))
        #expect(!FileManager.default.fileExists(atPath: oldFile.path))
        #expect(!FileManager.default.fileExists(atPath: oldMonth.path))
    }

    @Test
    func remoteImageAttachmentAppliesAttachmentsToBothSendMessageAndLaunchPayloads() throws {
        let tempRoot = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xDB, 0x00, 0x02])
        let validAttachment: [String: Any] = [
            "filename": "photo.jpg",
            "media_type": "image/jpeg",
            "data": jpeg.base64EncodedString(),
        ]

        // Launch payload writes materialized attachment paths into `task`, returns
        // attachment_paths for local preview seeding, and strips raw binary fields.
        let launchResult = try #require(RemoteImageAttachment.applyingAttachments(
            to: [
                "task": "Inspect these screenshots",
                "attachments": [validAttachment, validAttachment],
            ],
            textKey: "task",
            rootDirectory: tempRoot
        ))
        #expect(launchResult.payload["attachment"] == nil)
        #expect(launchResult.payload["attachments"] == nil)
        #expect(launchResult.attachmentPaths.count == 2)
        let launchTask = try #require(launchResult.payload["task"] as? String)
        #expect(launchTask.hasPrefix("Inspect these screenshots\n\n"))
        for path in launchResult.attachmentPaths {
            #expect(launchTask.contains(path))
            #expect(FileManager.default.fileExists(atPath: path))
        }

        // Partial failure cleans up any already-materialized file and returns nil.
        let beforeFiles = (try? FileManager.default.subpathsOfDirectory(atPath: tempRoot.path)) ?? []
        #expect(RemoteImageAttachment.applyingAttachments(
            to: [
                "task": "Bad batch",
                "attachments": [validAttachment, ["media_type": "image/png", "data": "not-jpeg"]],
            ],
            textKey: "task",
            rootDirectory: tempRoot
        ) == nil)
        let afterFiles = (try? FileManager.default.subpathsOfDirectory(atPath: tempRoot.path)) ?? []
        #expect(afterFiles.filter { $0.hasSuffix(".jpg") }.count == beforeFiles.filter { $0.hasSuffix(".jpg") }.count)
    }

    @Test
    func uploadedPathAttachmentsValidateContainmentAndFormatVideoAndFileLines() throws {
        let tempRoot = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let bucket = tempRoot.appendingPathComponent("2026-04", isDirectory: true)
        try FileManager.default.createDirectory(at: bucket, withIntermediateDirectories: true)

        let videoURL = bucket.appendingPathComponent("clip.mp4")
        let pdfURL = bucket.appendingPathComponent("spec.pdf")
        try Data("fake-mp4".utf8).write(to: videoURL)
        try Data("%PDF-1.7".utf8).write(to: pdfURL)

        let result = try #require(RemoteImageAttachment.applyingAttachments(
            to: [
                "text": "Review these uploads",
                "attachments": [
                    ["kind": "uploaded_path", "path": videoURL.path, "filename": "clip.mp4", "media_type": "video/mp4"],
                    ["kind": "uploaded_path", "path": pdfURL.path, "filename": "spec.pdf", "media_type": "application/pdf"],
                ],
            ],
            textKey: "text",
            rootDirectory: tempRoot
        ))
        #expect(result.attachmentPaths.count == 2)
        let text = try #require(result.payload["text"] as? String)
        #expect(text.contains("Attached video: \(videoURL.resolvingSymlinksInPath().path)"))
        #expect(text.contains("Attached file: \(pdfURL.resolvingSymlinksInPath().path)"))

        // Reject paths outside the remote attachments root.
        let outside = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: outside) }
        let outsideFile = outside.appendingPathComponent("secret.txt")
        try Data("nope".utf8).write(to: outsideFile)
        #expect(RemoteImageAttachment.applyingAttachments(
            to: [
                "text": "Escape attempt",
                "attachments": [
                    ["kind": "uploaded_path", "path": outsideFile.path, "filename": "secret.txt", "media_type": "text/plain"],
                ],
            ],
            textKey: "text",
            rootDirectory: tempRoot
        ) == nil)
    }

    @Test
    func directoryBrowserListsOnlyDirectoriesAndControlsHiddenEntries() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["zeta", "Beta", "alpha", ".secret"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(name, isDirectory: true),
                withIntermediateDirectories: false
            )
        }
        try Data("not a directory".utf8).write(to: root.appendingPathComponent("file.txt"))

        let visible = try success(RemoteDirectoryBrowser.browse(
            path: root.path,
            includeHidden: false
        ))
        #expect(visible.path == root.path)
        #expect(visible.parentPath == root.deletingLastPathComponent().path)
        #expect(visible.entries.map(\.name) == ["alpha", "Beta", "zeta"])
        #expect(visible.entries.allSatisfy { !$0.hidden })

        let all = try success(RemoteDirectoryBrowser.browse(
            path: root.path,
            includeHidden: true
        ))
        #expect(Set(all.entries.map(\.name)) == [".secret", "alpha", "Beta", "zeta"])
        #expect(all.entries.first(where: { $0.name == ".secret" })?.hidden == true)
    }

    @Test
    func directoryBrowserDefaultsToHomeAndRejectsInvalidTargets() throws {
        let home = try success(RemoteDirectoryBrowser.browse(path: nil, includeHidden: false))
        #expect(home.path == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path)

        #expect(RemoteDirectoryBrowser.browse(
            path: "relative/path",
            includeHidden: false
        ) == .failure("invalid_directory_path"))

        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        #expect(RemoteDirectoryBrowser.browse(
            path: missing.path,
            includeHidden: false
        ) == .failure("directory_not_found"))

        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file.txt")
        try Data().write(to: file)
        #expect(RemoteDirectoryBrowser.browse(
            path: file.path,
            includeHidden: false
        ) == .failure("invalid_directory_path"))
    }

    @Test
    func directoryBrowserBoundsEntries() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<(RemoteDirectoryBrowser.maximumEntries + 5) {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(String(format: "entry-%03d", index), isDirectory: true),
                withIntermediateDirectories: false
            )
        }

        let listing = try success(RemoteDirectoryBrowser.browse(
            path: root.path,
            includeHidden: false
        ))
        #expect(listing.entries.count == RemoteDirectoryBrowser.maximumEntries)
        #expect(listing.entries.first?.name == "entry-000")
        #expect(listing.entries.last?.name == "entry-499")
    }

    @Test
    func remoteTerminalStreamBufferResumesMissedDeltasAndDeduplicatesIdenticalFrames() {
        var buffer = RemoteTerminalStreamBuffer(streamToken: "stream-1", maxFrames: 3, maxBytes: 4096)

        let snap = buffer.recordSnapshot(data: Data("snap-1".utf8), cols: 80, rows: 24)
        #expect(snap.seq == 1)
        #expect(buffer.evaluateResume(streamToken: "stream-1", lastSeq: 1) == .resumed([]))

        let d2 = buffer.recordDelta(data: Data("row-1".utf8), cols: 80, rows: 24)
        #expect(d2?.seq == 2)
        // Exact duplicate delta with unchanged dimensions is suppressed.
        #expect(buffer.recordDelta(data: Data("row-1".utf8), cols: 80, rows: 24) == nil)

        let d3 = buffer.recordDelta(data: Data("row-2".utf8), cols: 80, rows: 24)
        let d4 = buffer.recordDelta(data: Data("row-3".utf8), cols: 80, rows: 24)
        #expect(d3?.seq == 3)
        #expect(d4?.seq == 4)

        // Client at seq 1 can resume cleanly with deltas 2, 3, 4.
        #expect(buffer.evaluateResume(streamToken: "stream-1", lastSeq: 1) == .resumed([d2!, d3!, d4!]))
        // Wrong stream token forces a snapshot.
        #expect(buffer.evaluateResume(streamToken: "stale-token", lastSeq: 4) == .needsSnapshot)

        // Pushing a 4th delta evicts seq 2 from the 3-frame ring buffer.
        let d5 = buffer.recordDelta(data: Data("row-4".utf8), cols: 80, rows: 24)
        #expect(d5?.seq == 5)
        #expect(buffer.evaluateResume(streamToken: "stream-1", lastSeq: 1) == .needsSnapshot)
        #expect(buffer.evaluateResume(streamToken: "stream-1", lastSeq: 2) == .resumed([d3!, d4!, d5!]))
    }

    @Test
    func remoteTerminalResizePolicyParsesKnownAndLegacyValues() {
        #expect(RemoteTerminalResizePolicy.parse("preserve_desktop") == .preserveDesktop)
        #expect(RemoteTerminalResizePolicy.parse("fit_mobile") == .fitMobile)
        #expect(RemoteTerminalResizePolicy.parse(nil) == .fitMobile)
        #expect(RemoteTerminalResizePolicy.parse("unknown") == .fitMobile)
    }

    @Test
    func remoteTerminalTitleResolverPrioritizesMeaningfulTitlesAndStripsPlaceholders() {
        // Explicit user rename wins over everything else.
        #expect(RemoteTerminalTitleResolver.resolve(
            titleOverride: "Deploy Server",
            agentTitle: "ACP Protocol",
            surfaceTitle: "👻",
            workingDirectory: "/Users/dev/Projects/adeck1",
            remoteHost: nil
        ) == "Deploy Server")

        // Active Agent session title replaces raw path / placeholder surface titles.
        #expect(RemoteTerminalTitleResolver.resolve(
            titleOverride: nil,
            agentTitle: "Fix iOS reconnect recovery",
            surfaceTitle: "/Users/dev/Projects/Personal/adeck1",
            workingDirectory: "/Users/dev/Projects/Personal/adeck1",
            remoteHost: nil
        ) == "Fix iOS reconnect recovery")

        // Ghostty placeholder falls back to folder basename (never "👻").
        #expect(RemoteTerminalTitleResolver.resolve(
            titleOverride: nil,
            agentTitle: nil,
            surfaceTitle: "👻",
            workingDirectory: "/Users/dev/Projects/Personal/adeck1",
            remoteHost: nil
        ) == "adeck1")

        // Bare raw path and user@host defaults resolve to folder basename.
        #expect(RemoteTerminalTitleResolver.resolve(
            titleOverride: nil,
            agentTitle: nil,
            surfaceTitle: "/Users/dev/Projects/Personal/adeck1",
            workingDirectory: "/Users/dev/Projects/Personal/adeck1",
            remoteHost: nil
        ) == "adeck1")
        #expect(RemoteTerminalTitleResolver.resolve(
            titleOverride: nil,
            agentTitle: nil,
            surfaceTitle: "alice@macbook-pro",
            workingDirectory: "/Users/dev/Projects/Personal/adeck1",
            remoteHost: nil
        ) == "adeck1")
        #expect(RemoteTerminalTitleResolver.resolve(
            titleOverride: nil,
            agentTitle: nil,
            surfaceTitle: "alice@devbox: ~/workspace/backend",
            workingDirectory: nil,
            remoteHost: "devbox"
        ) == "backend")

        // Real running command / custom OSC titles stay intact.
        #expect(RemoteTerminalTitleResolver.resolve(
            titleOverride: nil,
            agentTitle: nil,
            surfaceTitle: "npm run dev",
            workingDirectory: "/Users/dev/Projects/web",
            remoteHost: nil
        ) == "npm run dev")
    }

    @MainActor
    @Test
    func accountPayloadsDecodeAndSyncIntoRemoteAccessIntegration() throws {
        let identitiesJSON = """
        {
          "has_password": true
        }
        """
        let decoded = try JSONDecoder().decode(
            RemoteIdentitiesResponsePayload.self,
            from: Data(identitiesJSON.utf8)
        )
        #expect(decoded.has_password == true)

        let integration = RemoteAccessIntegration()
        integration.updateAccountDetails(
            email: "alice@example.com",
            emailVerified: true,
            hasPassword: decoded.has_password,
            sessions: [
                RemoteAccountSession(
                    id: "sess-1",
                    deviceName: "MacBook Pro",
                    platform: "macos",
                    lastSeen: "2026-12-26T01:02:00Z",
                    isCurrent: true
                ),
                RemoteAccountSession(
                    id: "sess-2",
                    deviceName: "iPhone 16 Pro",
                    platform: "ios",
                    lastSeen: "2026-12-26T00:55:00Z",
                    isCurrent: false
                ),
            ],
            isLoading: false,
            errorMessage: nil
        )

        #expect(integration.hasPassword == true)
        #expect(integration.email == "alice@example.com")
        #expect(integration.emailVerified == true)
        #expect(integration.activeSessions.count == 2)
        #expect(integration.activeSessions.first?.isCurrent == true)

        integration.clearAccountDetails()
        #expect(integration.hasPassword == false)
        #expect(integration.email == nil)
        #expect(integration.emailVerified == false)
        #expect(integration.activeSessions.isEmpty)

        let avail = try JSONDecoder().decode(
            RemoteUsernameAvailabilityPayload.self,
            from: Data(#"{"username":"dev.user","valid":true,"available":false,"is_current":false,"reason":"username_taken"}"#.utf8)
        )
        #expect(avail.username == "dev.user")
        #expect(avail.valid == true)
        #expect(avail.available == false)
        #expect(avail.reason == "username_taken")

        let updated = try JSONDecoder().decode(
            RemoteUpdateCredentialsPayload.self,
            from: Data(#"{"user":{"id":"u-1","username":"dev.user"},"has_password":true}"#.utf8)
        )
        #expect(updated.user.username == "dev.user")
        #expect(updated.has_password == true)
    }

    @MainActor
    @Test
    func botsCapabilitiesAndTransportFollowExperimentalSetting() {
        #expect(!RemoteAccessController.isBotsTransportAllowed(hasAPI: true, botsEnabled: false))
        #expect(!RemoteAccessController.isBotsTransportAllowed(hasAPI: false, botsEnabled: true))
        #expect(RemoteAccessController.isBotsTransportAllowed(hasAPI: true, botsEnabled: true))

        let disabledCaps = RemoteAccessController.advertisedCapabilities(botsEnabled: false)
        #expect(disabledCaps.contains("files_v1"))
        #expect(disabledCaps.contains("agent_detail_v1"))
        #expect(disabledCaps.contains("e2ee_splice_v2"))
        #expect(disabledCaps.contains("e2ee_p2p_v2"))
        #expect(disabledCaps.contains("device_p2p_v1"))
        #expect(disabledCaps.contains("device_e2ee_v2"))
        #expect(!disabledCaps.contains("bots_v1"))
        #expect(!disabledCaps.contains("adeck_daemon_v1"))

        let enabledCaps = RemoteAccessController.advertisedCapabilities(botsEnabled: true)
        #expect(enabledCaps.contains("bots_v1"))
        #expect(enabledCaps.contains("adeck_daemon_v1"))
    }

    @Test
    func remoteAgentDetailServicePaginatesFullHistoryWithoutGaps() {
        var snapshot = SessionSnapshot()
        snapshot.source = "claude"
        snapshot.status = .idle
        snapshot.cwd = "/tmp/repo"
        snapshot.recentMessages = (0..<60).flatMap { idx in
            [
                ChatMessage(isUser: true, text: "Prompt \(idx)"),
                ChatMessage(isUser: false, text: "Reply \(idx)"),
            ]
        }

        func loadPage(maxTurns: Int, before: Int?, maxBytes: Int = RemoteAgentDetailService.encryptedChannelMaxPayloadBytes) -> [String: Any] {
            let ctx = RemoteAgentDetailService.LookupContext(
                sessionID: "sess-page",
                terminalID: nil,
                source: "claude",
                cwd: "/tmp/repo",
                hookSessionID: nil,
                liveSnapshot: snapshot,
                remoteEndpoint: nil,
                maxTurns: maxTurns,
                beforeTurnIndex: before,
                maxPayloadBytes: maxBytes,
                snapshotRevision: 5
            )
            return RemoteAgentDetailService.loadDetailDictionary(context: ctx)
        }

        let page1 = loadPage(maxTurns: 20, before: nil)
        #expect(page1["total_turns"] as? Int == 60)
        #expect(page1["start_turn_index"] as? Int == 40)
        #expect(page1["has_more"] as? Bool == true)
        let turns1 = (page1["turns"] as? [[String: Any]]) ?? []
        #expect(turns1.count == 20)
        #expect(turns1.first?["prompt"] as? String == "Prompt 40")
        #expect(turns1.last?["prompt"] as? String == "Prompt 59")

        let page2 = loadPage(maxTurns: 20, before: 40)
        #expect(page2["start_turn_index"] as? Int == 20)
        #expect(page2["has_more"] as? Bool == true)
        let turns2 = (page2["turns"] as? [[String: Any]]) ?? []
        #expect(turns2.count == 20)
        #expect(turns2.first?["prompt"] as? String == "Prompt 20")
        #expect(turns2.last?["prompt"] as? String == "Prompt 39")

        let page3 = loadPage(maxTurns: 25, before: 20)
        #expect(page3["start_turn_index"] as? Int == 0)
        #expect(page3["has_more"] as? Bool == false)
        let turns3 = (page3["turns"] as? [[String: Any]]) ?? []
        #expect(turns3.count == 20)
        #expect(turns3.first?["prompt"] as? String == "Prompt 0")
        #expect(turns3.last?["prompt"] as? String == "Prompt 19")
    }

    @Test func resolveDaemonInstallationIDPreservesMacLegacyAndAdoptsCLIFirst() {
        let macUUID = "113917D4-8533-4FA0-940F-0FB4D4052BBA"
        let daemonUUID = "58246b3b-7a3c-5c6d-b265-9dd4fb7a6f98"
        let generatedUUID = "99999999-8888-4777-8666-555555555555"

        // 1. Existing macOS install keeps macOS remote.installation even when daemon has a different cloud UUID.
        #expect(
            RemoteAccessController.resolveDaemonInstallationID(
                hadPersistedLocalInstallation: true,
                localInstallation: macUUID,
                hasLegacyE2EEKeypair: true,
                daemonCredentialSource: "cloud",
                daemonInstallationID: daemonUUID,
                fallbackGenerator: { generatedUUID }
            ) == macUUID
        )

        // 2. CLI-first machine (fresh macOS launch, no legacy keypair, daemon already signed in) adopts daemon UUID.
        #expect(
            RemoteAccessController.resolveDaemonInstallationID(
                hadPersistedLocalInstallation: false,
                localInstallation: macUUID,
                hasLegacyE2EEKeypair: false,
                daemonCredentialSource: "cloud",
                daemonInstallationID: daemonUUID,
                fallbackGenerator: { generatedUUID }
            ) == daemonUUID
        )

        // 3. Brand-new macOS install with unconfigured daemon uses local macOS UUID.
        #expect(
            RemoteAccessController.resolveDaemonInstallationID(
                hadPersistedLocalInstallation: false,
                localInstallation: macUUID,
                hasLegacyE2EEKeypair: false,
                daemonCredentialSource: nil,
                daemonInstallationID: nil,
                fallbackGenerator: { generatedUUID }
            ) == macUUID
        )

        // 4. Invalid/empty local UUID falls back to generator.
        #expect(
            RemoteAccessController.resolveDaemonInstallationID(
                hadPersistedLocalInstallation: true,
                localInstallation: "not-a-uuid",
                hasLegacyE2EEKeypair: false,
                daemonCredentialSource: nil,
                daemonInstallationID: nil,
                fallbackGenerator: { generatedUUID }
            ) == generatedUUID
        )
    }

    @Test func providerBridgeUsesProcessScopedIDAndDetectsZombieConnections() {
        #expect(
            AdeckDaemonProviderBridge.providerID(installation: "inst-1", pid: 4242)
                == "adeck-macos-inst-1-4242"
        )
        #expect(
            AdeckDaemonProviderBridge.providerID(installation: "  ", pid: 7)
                == "adeck-macos-local-7"
        )

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(
            !AdeckDaemonProviderBridge.shouldForceReconnectOnMissedPong(
                isMounted: true,
                lastInboundAt: t0,
                now: t0.addingTimeInterval(30)
            )
        )
        #expect(
            AdeckDaemonProviderBridge.shouldForceReconnectOnMissedPong(
                isMounted: true,
                lastInboundAt: t0,
                now: t0.addingTimeInterval(46)
            )
        )
        #expect(
            !AdeckDaemonProviderBridge.shouldForceReconnectOnMissedPong(
                isMounted: false,
                lastInboundAt: t0,
                now: t0.addingTimeInterval(120)
            )
        )

        let ep1 = AdeckDaemonHTTPEndpoint(
            url: "http://127.0.0.1:49835",
            host: "127.0.0.1",
            port: 49835,
            token: "tok-a",
            pid: 1001,
            dataDir: "/tmp/adeck-daemon"
        )
        let ep2 = AdeckDaemonHTTPEndpoint(
            url: "http://127.0.0.1:49836",
            host: "127.0.0.1",
            port: 49836,
            token: "tok-b",
            pid: 1002,
            dataDir: "/tmp/adeck-daemon"
        )
        #expect(!AdeckDaemonProviderBridge.hasEndpointChanged(connected: ep1, live: ep1))
        #expect(AdeckDaemonProviderBridge.hasEndpointChanged(connected: ep1, live: ep2))
        #expect(!AdeckDaemonProviderBridge.hasEndpointChanged(connected: ep1, live: nil))

        #expect(AdeckDaemonProviderBridge.isFatalProviderError(code: "provider_superseded"))
        #expect(AdeckDaemonProviderBridge.isFatalProviderError(code: "provider_not_registered"))
        #expect(!AdeckDaemonProviderBridge.isFatalProviderError(code: "server_busy"))
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func success(_ result: RemoteDirectoryBrowseResult) throws -> RemoteDirectoryListing {
        guard case .success(let listing) = result else {
            Issue.record("Expected a successful directory listing, got \(result)")
            throw RemoteDirectoryTestError.expectedSuccess
        }
        return listing
    }
}

private enum RemoteDirectoryTestError: Error {
    case expectedSuccess
}
