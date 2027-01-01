#if os(macOS)
import AdeckHUD
import Foundation
import OSLog

/// Bridges Adeck's canonical Remote SSH host registry (`RemoteManager`) and
/// unified `HookServer` event stream into the always-on AdeckDaemon core service.
///
/// The `adeck-daemon` daemon always runs alongside Adeck even when the
/// experimental AdeckDaemon UI surface is disabled, carrying two responsibilities:
/// 1. Unified local + remote SSH status tracking and scoped remote worker kit
///    readiness without duplicating remote global hooks or SSH host lists.
/// 2. Full AdeckDaemon orchestration capabilities whenever the user enables the
///    upper-layer AdeckDaemon UI or bot channels.
@MainActor
final class AdeckDaemonRemoteBridge {
    static let shared = AdeckDaemonRemoteBridge()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "AdeckDaemonRemoteBridge"
    )

    private var started = false
    private let client = AdeckDaemonClient.shared

    func start() {
        guard !started else { return }
        started = true

        AdeckHUDManager.shared.configureAdeckDaemonBridge { bridge in
            bridge.onRemoteHostUpserted = { host in
                Task { @MainActor in
                    await AdeckDaemonRemoteBridge.shared.syncHost(host)
                }
            }
            bridge.onRemoteHostRemoved = { id in
                Task { @MainActor in
                    await AdeckDaemonRemoteBridge.shared.removeHost(id: id)
                }
            }
            bridge.onRemoteHostHooksInstalled = { host in
                Task { @MainActor in
                    await AdeckDaemonRemoteBridge.shared.prepareAdeckDaemonRemoteKit(for: host)
                }
            }
            bridge.onRemoteHostHooksUninstalled = { host in
                Task { @MainActor in
                    await AdeckDaemonRemoteBridge.shared.disconnectAdeckDaemonTarget(for: host)
                }
            }
            bridge.onHookEventObserved = { event in
                AdeckDaemonRemoteBridge.forwardHookEvent(event)
            }
        }

        Task { @MainActor in
            let ready = await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 5.0)
            guard ready else { return }
            await syncAllConfiguredHosts()
        }
    }

    /// Synchronizes all Remote SSH hosts from Settings → Remote SSH into the
    /// always-on AdeckDaemon daemon's targets table (1:1 by stable host ID).
    func syncAllConfiguredHosts() async {
        let hosts = AdeckHUDManager.shared.configuredRemoteHosts
        for host in hosts {
            await syncHost(host)
        }
        if ExperimentalFeaturesSettings.isAdeckDaemonEnabled() {
            AdeckDaemonStore.shared.refreshTargets()
        }
    }

    func syncHost(_ host: RemoteHost) async {
        guard await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 4.0) else { return }
        do {
            _ = try await client.createTarget(
                id: host.id,
                name: host.name,
                host: host.host,
                user: host.user.isEmpty ? nil : host.user,
                port: host.port,
                identityFile: host.identityFile.isEmpty ? nil : host.identityFile,
                authSocket: host.authSocket.isEmpty ? nil : host.authSocket,
                injectMode: "scoped",
                autoConnect: false
            )
            if ExperimentalFeaturesSettings.isAdeckDaemonEnabled() {
                AdeckDaemonStore.shared.refreshTargets()
            }
        } catch {
            Self.logger.debug("Failed to sync remote host \(host.name, privacy: .public) to AdeckDaemon: \(error.localizedDescription, privacy: .public)")
        }
    }

    func removeHost(id: String) async {
        guard AdeckDaemonSupervisor.shared.status.isRunning else { return }
        do {
            try await client.deleteTarget(id: id)
            if ExperimentalFeaturesSettings.isAdeckDaemonEnabled() {
                AdeckDaemonStore.shared.refreshTargets()
            }
        } catch {
            Self.logger.debug("Failed to remove target \(id, privacy: .public) from AdeckDaemon: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Uploads AdeckDaemon's scoped worker kit (`~/.adeck/daemon/engine/*`)
    /// and probes installed remote CLIs without duplicating global CLI hooks
    /// (passive monitoring is already handled by Adeck's unified remote hook).
    func prepareAdeckDaemonRemoteKit(for host: RemoteHost) async {
        await syncHost(host)
        guard AdeckDaemonSupervisor.shared.status.isRunning else { return }
        do {
            try await client.performTargetAction(id: host.id, action: "inject", body: ["global": false])
            try await client.performTargetAction(id: host.id, action: "probe", body: [:])
            if ExperimentalFeaturesSettings.isAdeckDaemonEnabled() {
                AdeckDaemonStore.shared.refreshTargets()
            }
            Self.logger.info("Prepared AdeckDaemon scoped kit & probed capabilities for \(host.name, privacy: .public)")
        } catch {
            Self.logger.debug("Scoped AdeckDaemon remote kit prep skipped for \(host.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    func disconnectAdeckDaemonTarget(for host: RemoteHost) async {
        guard AdeckDaemonSupervisor.shared.status.isRunning else { return }
        try? await client.performTargetAction(id: host.id, action: "disconnect", body: [:])
        if ExperimentalFeaturesSettings.isAdeckDaemonEnabled() {
            AdeckDaemonStore.shared.refreshTargets()
        }
    }

    /// Fire-and-forget bridge forwarding validated local and remote hook events
    /// from Adeck's `HookServer` into the always-on AdeckDaemon engine over UDS.
    nonisolated private static func forwardHookEvent(_ event: AgentHookMirrorEvent) {
        guard AdeckDaemonSupervisor.currentSharedDaemonPIDSync != nil else { return }
        Task.detached(priority: .utility) {
            try? await AdeckDaemonClient.shared.ingestHookEvent(
                event: event.event,
                source: event.source,
                cliSessionID: event.sessionID,
                cwd: event.cwd,
                targetID: event.targetID,
                targetName: event.targetName,
                toolName: event.toolName,
                tty: event.tty
            )
        }
    }
}

#endif
