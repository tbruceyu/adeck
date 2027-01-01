#if os(macOS)
import AdeckHUD
import AppKit
import Combine
import Foundation

/// Host-side reactive adapter projecting local `PersonalAIVaultService` and
/// `RemoteAccessController` state into the open-source `MacCloudSyncStoreBridge`
/// consumed by optional `Private/Cloud` (`AdeckCloudMacUI`) sync views via SPI.
///
/// Contains zero Cloud Sync UI; in pure open-source builds (`ADECK_OPEN_SOURCE_BUILD=1`),
/// `CloudSyncExtensionRegistry.shared.service` stays on `NoopCloudSyncExtensionService`.
@MainActor
final class PersonalAIVaultCloudSyncBridge {
    static let shared = PersonalAIVaultCloudSyncBridge()

    let bridge: MacCloudSyncStoreBridge
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        let vault = PersonalAIVaultService.shared
        let remote = RemoteAccessController.shared

        self.bridge = MacCloudSyncStoreBridge(
            snapshot: Self.makeSnapshot(vault: vault, remote: remote),
            languageProvider: { AdeckAppLanguage.loadAndMigrate().rawValue },
            isFeatureEnabled: { ExperimentalFeaturesSettings.isPersonalAIVaultEnabled() },
            syncNow: { forceUpload in
                await PersonalAIVaultService.shared.syncWithCloud(forceDaemonUpload: forceUpload)
            },
            refresh: { forceProjects in
                await PersonalAIVaultService.shared.refreshLocalDaemon()
                await PersonalAIVaultService.shared.refreshCloudProjects(force: forceProjects)
            },
            setProjectWhitelisted: { path, enabled in
                await PersonalAIVaultService.shared.setProjectWhitelisted(path, whitelisted: enabled)
            },
            setAutoSyncEnabled: { enabled in
                PersonalAIVaultService.shared.autoSyncEnabled = enabled
            },
            startDaemon: {
                _ = await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 4.0)
                await PersonalAIVaultService.shared.refreshLocalDaemon()
                await PersonalAIVaultService.shared.refreshCloudProjects(force: true)
            },
            openCloudWorkspace: {
                Self.openVaultWindow()
            }
        )

        vault.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.publishSnapshot()
            }
            .store(in: &cancellables)

        remote.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.publishSnapshot()
            }
            .store(in: &cancellables)
    }

    private func publishSnapshot() {
        let next = Self.makeSnapshot(
            vault: PersonalAIVaultService.shared,
            remote: RemoteAccessController.shared
        )
        if bridge.snapshot != next {
            bridge.snapshot = next
        }
    }

    private static func mapPhase(_ phase: VaultCloudSyncPhase) -> MacCloudSyncPhase {
        switch phase {
        case .unconfigured: .unconfigured
        case .idle: .idle
        case .syncing: .syncing
        case .synced: .synced
        case .error: .error
        }
    }

    private static func makeSnapshot(
        vault: PersonalAIVaultService,
        remote: RemoteAccessController
    ) -> MacCloudSyncSnapshot {
        let progress = vault.effectiveSyncProgress.map {
            MacCloudSyncProgress(
                totalSessions: $0.totalSessions,
                completedSessions: $0.completedSessions,
                currentProject: $0.currentProject
            )
        }
        let relativeSynced: String? = vault.effectiveLastSyncedAt.flatMap { syncedAt in
            let rel = VaultDateCodec.relativeLabel(for: syncedAt)
            return rel.isEmpty ? nil : rel
        }
        let projects = vault.daemonProjects.map { item in
            MacCloudSyncProjectItem(
                path: item.path,
                displayName: item.displayName,
                abbreviatedPath: item.abbreviatedPath(),
                exists: item.exists,
                whitelisted: item.whitelisted,
                sessionCount: item.sessionCount,
                uploadedSessionCount: item.uploadedSessionCount,
                pendingSessionCount: item.pendingSessionCount,
                providers: item.providers
            )
        }
        return MacCloudSyncSnapshot(
            daemonReachable: vault.daemonReachable,
            isSignedIn: vault.isCloudSignedIn,
            username: vault.daemonCloudStatus?.username ?? remote.username,
            syncPhase: mapPhase(vault.effectiveSyncPhase),
            isSyncing: vault.effectiveIsSyncing,
            isLoadingProjects: vault.isLoadingProjects,
            isUpdatingWhitelist: vault.isUpdatingWhitelist,
            syncRevision: vault.effectiveSyncRevision,
            lastSyncedRelativeLabel: relativeSynced,
            lastError: vault.effectiveSyncError,
            progress: progress,
            autoSyncEnabled: vault.autoSyncEnabled,
            whitelistedProjectsCount: vault.whitelistedProjectsCount,
            uploadedSessionsCount: vault.uploadedSessionsCount,
            pendingSessionsCount: vault.pendingSessionsCount,
            projects: projects
        )
    }

    private static func openVaultWindow() {
        if !ExperimentalFeaturesSettings.shared.adeckDaemonEnabled {
            ExperimentalFeaturesSettings.shared.adeckDaemonEnabled = true
        }
        if CloudAccountExtensionRegistry.shared.isCloudAccountAvailable,
           !ExperimentalFeaturesSettings.shared.personalAIVaultEnabled {
            ExperimentalFeaturesSettings.shared.personalAIVaultEnabled = true
        }
        NSApp.sendAction(#selector(AppDelegate.showAdeckDaemon(_:)), to: nil, from: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            NotificationCenter.default.post(
                name: PersonalAIVaultNotificationKeys.openVaultNotification,
                object: nil
            )
        }
    }
}
#endif
