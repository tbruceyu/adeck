import Foundation
import Testing
@testable import Adeck

@Suite
struct VaultCloudSyncTests {
    @Test
    func decodesDaemonCloudStatusWithWhitelistAndProgress() throws {
        let json = """
        {
          "configured": true,
          "server_url": "https://relay.example.com",
          "username": "alice",
          "device_id": "sa-mac-1",
          "device_name": "WorkMac",
          "last_sync_revision": 19,
          "last_synced_at": "2026-12-26T06:00:00Z",
          "last_error": null,
          "auto_sync_enabled": true,
          "redact_secrets": true,
          "upload_scope": {
            "agents": true,
            "memories": true,
            "configs": true,
            "sessions": true,
            "project_whitelist": ["/Users/dev/adeck1", "/Users/dev/web"]
          },
          "sync_phase": "syncing",
          "is_syncing": true,
          "sync_progress": {
            "phase_detail": "uploading",
            "completed_sessions": 4,
            "total_sessions": 10,
            "uploaded_sessions": 4,
            "skipped_sessions": 2,
            "current_project": "adeck1"
          },
          "whitelisted_project_count": 2,
          "uploaded_session_count": 12,
          "pending_session_count": 6
        }
        """
        let status = try JSONDecoder().decode(AdeckDaemonCloudStatus.self, from: Data(json.utf8))
        #expect(status.configured)
        #expect(status.syncPhase == .syncing)
        #expect(status.isSyncing)
        #expect(status.redactSecrets)
        #expect(status.whitelistedProjectCount == 2)
        #expect(status.uploadedSessionCount == 12)
        #expect(status.pendingSessionCount == 6)
        #expect(status.uploadScope?.projectWhitelist == ["/Users/dev/adeck1", "/Users/dev/web"])
        #expect(status.syncProgress?.completedSessions == 4)
        #expect(status.syncProgress?.totalSessions == 10)
        #expect(status.syncProgress?.currentProject == "adeck1")
    }

    @Test
    func decodesRankedProjectCandidateAndAbbreviatesHomePath() throws {
        let json = """
        {
          "path": "/Users/tester/Projects/adeck1",
          "canonical_key": "/users/tester/projects/adeck1",
          "display_name": "adeck1",
          "session_count": 28,
          "last_modified": "2026-12-26T06:10:00Z",
          "providers": ["claude", "codex"],
          "exists": true,
          "whitelisted": true,
          "uploaded_session_count": 25,
          "pending_session_count": 3
        }
        """
        let item = try JSONDecoder().decode(VaultSyncProjectItem.self, from: Data(json.utf8))
        #expect(item.displayName == "adeck1")
        #expect(item.sessionCount == 28)
        #expect(item.whitelisted)
        #expect(item.uploadedSessionCount == 25)
        #expect(item.pendingSessionCount == 3)
        #expect(item.abbreviatedPath(homePath: "/Users/tester") == "~/Projects/adeck1")
        #expect(item.abbreviatedPath(homePath: "/Users/other") == "/Users/tester/Projects/adeck1")
    }

    @MainActor
    @Test
    func applyingDaemonSnapshotUpdatesCanonicalServiceStateWithoutLoop() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-sync-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let service = PersonalAIVaultService(storageURL: tempURL, observeRemoteAccount: false)
        let json = """
        {
          "configured": true,
          "server_url": "https://relay.example.com",
          "username": "bob",
          "device_id": "sa-linux-1",
          "device_name": "BuildServer",
          "last_sync_revision": 7,
          "last_synced_at": "2026-12-26T07:00:00Z",
          "last_error": null,
          "auto_sync_enabled": true,
          "redact_secrets": true,
          "upload_scope": {
            "agents": true,
            "memories": true,
            "configs": true,
            "sessions": true,
            "project_whitelist": ["/srv/repo-a"]
          },
          "sync_phase": "synced",
          "is_syncing": false,
          "whitelisted_project_count": 1,
          "uploaded_session_count": 5,
          "pending_session_count": 0
        }
        """
        let snapshot = try JSONDecoder().decode(AdeckDaemonCloudStatus.self, from: Data(json.utf8))
        service.applyDaemonCloudStatusSnapshot(snapshot)

        #expect(service.daemonReachable)
        #expect(service.effectiveSyncPhase == .synced)
        #expect(service.whitelistedProjectsCount == 1)
        #expect(service.uploadedSessionsCount == 5)
        #expect(service.pendingSessionsCount == 0)
        #expect(service.effectiveSyncRevision == 7)
        #expect(service.uploadScope.projectWhitelist == ["/srv/repo-a"])
    }

    @MainActor
    @Test
    func disabledExperimentalGateSuppressesDaemonAutoSyncAndPreservesUserPreference() async throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-gate-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        var gateEnabled = false
        let service = PersonalAIVaultService(
            storageURL: tempURL,
            observeRemoteAccount: false,
            isFeatureEnabled: { gateEnabled }
        )
        service.autoSyncEnabled = true

        // While the experimental Adeck Cloud toggle is OFF, daemon auto-sync must stay off.
        #expect(!service.desiredDaemonAutoSyncEnabled)

        // Receiving a daemon snapshot with auto_sync_enabled=false while gated off
        // must not overwrite the user's saved autoSyncEnabled preference.
        let pausedJSON = """
        {
          "configured": true,
          "server_url": "https://relay.example.com",
          "username": "alice",
          "device_id": "sa-mac-2",
          "device_name": "StudioMac",
          "last_sync_revision": 42,
          "last_synced_at": "2026-12-26T08:00:00Z",
          "last_error": null,
          "auto_sync_enabled": false,
          "redact_secrets": true,
          "upload_scope": {
            "agents": true,
            "memories": true,
            "configs": true,
            "sessions": false,
            "project_whitelist": []
          },
          "sync_phase": "synced",
          "is_syncing": false,
          "whitelisted_project_count": 0,
          "uploaded_session_count": 0,
          "pending_session_count": 0
        }
        """
        let pausedSnapshot = try JSONDecoder().decode(AdeckDaemonCloudStatus.self, from: Data(pausedJSON.utf8))
        service.applyDaemonCloudStatusSnapshot(pausedSnapshot)
        #expect(service.autoSyncEnabled)

        // Calling syncWithCloud while disabled must be a clean no-op.
        await service.syncWithCloud()
        #expect(!service.isSyncing)
        #expect(service.lastSyncError == nil)

        // Once the experimental toggle is turned ON, desiredDaemonAutoSyncEnabled reflects the preference
        // and daemon snapshots can update autoSyncEnabled canonically.
        gateEnabled = true
        #expect(service.desiredDaemonAutoSyncEnabled)
        service.applyDaemonCloudStatusSnapshot(pausedSnapshot)
        #expect(!service.autoSyncEnabled)
        #expect(!service.desiredDaemonAutoSyncEnabled)
    }
}
