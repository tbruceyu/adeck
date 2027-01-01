import Foundation
import AdeckCore

@MainActor
final class RemoteManager: ObservableObject {
    static let shared = RemoteManager()
    public static let bridgeStateDidChangeNotification = Notification.Name("dev.adeck.remoteBridgeStateDidChange")

    @Published private(set) var hosts: [RemoteHost] = []
    @Published private(set) var connectionStatus: [String: SSHForwarder.Status] = [:]
    @Published private(set) var installRunning: [String: Bool] = [:]
    @Published private(set) var lastMessage: [String: String] = [:]

    var onDisconnect: ((String) -> Void)?
    var onHooksUninstalled: (([String]) -> Void)?
    var onHostUpserted: ((RemoteHost) -> Void)?
    var onHostRemoved: ((String) -> Void)?
    var onHostHooksInstalled: ((RemoteHost) -> Void)?
    var onHostHooksUninstalled: ((RemoteHost) -> Void)?

    private var forwarders: [String: SSHForwarder] = [:]
    // Per-user remote socket path resolved at connect time (#193). Keyed by host id;
    // reused by installHooks so the SSH -R forward and the remote hooks agree.
    private var remoteSocketPaths: [String: String] = [:]
    private let defaults = UserDefaults.standard
    private let hostsKey = "remoteHosts"
    private let remoteSocketsKey = "remoteHostSocketPaths"
    private let hooksInstalledKey = "remoteHostHooksInstalled"
    @Published private(set) var hooksInstalled: Set<String> = []
    @Published private(set) var diagnosticsOutput: [String: String] = [:]
    @Published private(set) var diagnosticsRunning: [String: Bool] = [:]

    // Auto-reconnect (#92): when an ssh tunnel drops without the user asking for
    // it (laptop sleep / network blip / server bounce), schedule a retry with
    // exponential backoff instead of leaving the host silently disconnected.
    private var reconnectTasks: [String: Task<Void, Never>] = [:]
    private var reconnectAttempts: [String: Int] = [:]

    private static let reconnectBackoffSeconds: [Int] = [5, 15, 45, 120, 300]
    private static let reconnectMaxAttempts = 10

    /// Delay (seconds) before the nth reconnect attempt (1-based). Clamped to the
    /// last entry for attempts beyond the table.
    static func reconnectDelay(attempt: Int) -> Int {
        guard attempt >= 1 else { return reconnectBackoffSeconds[0] }
        let idx = min(attempt - 1, reconnectBackoffSeconds.count - 1)
        return reconnectBackoffSeconds[idx]
    }

    private init() {
        load()
    }

    func startup() {
        for host in hosts where host.autoConnect {
            connect(id: host.id)
        }
    }

    func shutdown() {
        for host in hosts {
            disconnect(id: host.id)
        }
    }

    func addHost(_ host: RemoteHost) {
        if let idx = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[idx] = host
        } else {
            hosts.append(host)
        }
        save()
        onHostUpserted?(host)
    }

    func updateHost(_ host: RemoteHost) {
        guard let index = hosts.firstIndex(where: { $0.id == host.id }) else { return }
        let wasConnected = (connectionStatus[host.id] == .connected)
        hosts[index] = host
        save()
        onHostUpserted?(host)
        if wasConnected {
            reconnect(id: host.id)
        }
    }

    func removeHost(id: String) {
        let removedIdentifiers = hostIdentifiers(forHostId: id)
        disconnect(id: id)
        hosts.removeAll { $0.id == id }
        connectionStatus[id] = .disconnected
        installRunning[id] = false
        lastMessage[id] = nil
        hooksInstalled.remove(id)
        remoteSocketPaths[id] = nil
        diagnosticsOutput[id] = nil
        save()
        onHostRemoved?(id)
        if !removedIdentifiers.isEmpty {
            onHooksUninstalled?(removedIdentifiers)
        }
        NotificationCenter.default.post(name: Self.bridgeStateDidChangeNotification, object: nil)
    }

    func host(matchingHostIdOrAddress identifier: String) -> RemoteHost? {
        let needle = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        return hosts.first { host in
            host.id.lowercased() == needle
                || host.host.lowercased() == needle
                || host.sshTarget.lowercased() == needle
                || host.displayAddress.lowercased() == needle
                || host.name.lowercased() == needle
                || (!host.hostKey.isEmpty && host.hostKey.lowercased() == needle)
        }
    }

    func hasHooksInstalled(forHostKeyOrAlias identifier: String) -> Bool {
        guard let matched = host(matchingHostIdOrAddress: identifier) else { return false }
        return hooksInstalled.contains(matched.id)
    }

    func hasHooksInstalled(matchingIdentifiers identifiers: [String?]) -> Bool {
        for raw in identifiers {
            guard let id = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty else { continue }
            if hasHooksInstalled(forHostKeyOrAlias: id) {
                return true
            }
        }
        return false
    }

    private func hostIdentifiers(forHostId id: String) -> [String] {
        guard let host = hosts.first(where: { $0.id == id }) else { return [id] }
        return [host.id, host.name, host.host, host.sshTarget, host.displayAddress, host.hostKey]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// One-click remote hook installation riding an active SSH tab's ControlMaster
    /// socket (zero extra password/2FA prompts) when available, falling back to
    /// standard SSH otherwise. Also activates a live `-R` reverse Unix socket
    /// tunnel over the active ControlMaster socket so the current SSH tab starts
    /// delivering hook events immediately without reconnecting.
    @discardableResult
    func enableEnhancedHooksOverControlSocket(
        alias: String,
        hostKey: String,
        user: String,
        hostname: String,
        port: Int?,
        controlSocketPath: String?
    ) async -> RemoteInstallResult {
        let displayName = alias.isEmpty ? hostname : alias
        let effectiveHostKey = hostKey.trimmingCharacters(in: .whitespacesAndNewlines)
        var hostRecord: RemoteHost
        if let existing = host(matchingHostIdOrAddress: alias)
            ?? host(matchingHostIdOrAddress: effectiveHostKey)
            ?? host(matchingHostIdOrAddress: hostname) {
            hostRecord = existing
            if hostRecord.hostKey.isEmpty && !effectiveHostKey.isEmpty {
                hostRecord.hostKey = effectiveHostKey
                if let idx = hosts.firstIndex(where: { $0.id == hostRecord.id }) {
                    hosts[idx] = hostRecord
                }
            }
        } else {
            let hasDistinctAlias = !alias.isEmpty
                && alias.caseInsensitiveCompare(hostname) != .orderedSame
            let created = RemoteHost(
                name: displayName,
                host: hasDistinctAlias ? alias : (hostname.isEmpty ? alias : hostname),
                user: hasDistinctAlias ? "" : user,
                port: hasDistinctAlias ? nil : (port == 22 ? nil : port),
                autoConnect: false,
                hostKey: effectiveHostKey
            )
            addHost(created)
            hostRecord = created
        }

        let liveControlPath = (controlSocketPath?.isEmpty == false) ? controlSocketPath : nil
        installRunning[hostRecord.id] = true
        let remoteSocketPath = await RemoteInstaller.prepareRemoteSocketPath(
            host: hostRecord,
            controlSocketPath: liveControlPath
        )
        remoteSocketPaths[hostRecord.id] = remoteSocketPath
        let result = await RemoteInstaller.installAll(
            host: hostRecord,
            remoteSocketPath: remoteSocketPath,
            controlSocketPath: liveControlPath
        )
        installRunning[hostRecord.id] = false
        lastMessage[hostRecord.id] = result.message
        if result.ok {
            hooksInstalled.insert(hostRecord.id)
            save()
            // Activate reverse forwarding immediately on the active SSH tab so the
            // user doesn't have to disconnect and reconnect SSH to start monitoring.
            var tunnelActive = false
            if let liveControlPath {
                tunnelActive = await RemoteInstaller.activateControlSocketReverseForward(
                    host: hostRecord,
                    remoteSocketPath: remoteSocketPath,
                    localSocketPath: HookServer.socketPath,
                    controlSocketPath: liveControlPath
                )
            }
            if !tunnelActive && connectionStatus[hostRecord.id] != .connected {
                connect(id: hostRecord.id)
            }
            onHostHooksInstalled?(hostRecord)
            NotificationCenter.default.post(name: Self.bridgeStateDidChangeNotification, object: nil)
        }
        return result
    }

    @discardableResult
    func uninstallHooks(id: String, controlSocketPath: String? = nil) async -> RemoteInstallResult {
        guard let host = hosts.first(where: { $0.id == id }) else {
            return RemoteInstallResult(ok: false, message: L10n.shared["remote_invalid_host"])
        }
        installRunning[id] = true
        let liveControlPath = (controlSocketPath?.isEmpty == false) ? controlSocketPath : nil
        if let liveControlPath {
            let remoteSock = remoteSocketPaths[id] ?? host.remoteSocketPath
            await RemoteInstaller.cancelControlSocketReverseForward(
                host: host,
                remoteSocketPath: remoteSock,
                localSocketPath: HookServer.socketPath,
                controlSocketPath: liveControlPath
            )
        }
        let result = await RemoteInstaller.uninstallAll(host: host, controlSocketPath: liveControlPath)
        installRunning[id] = false
        lastMessage[id] = result.message
        if result.ok {
            let identifiers = hostIdentifiers(forHostId: id)
            hooksInstalled.remove(id)
            disconnect(id: id)
            save()
            onHostHooksUninstalled?(host)
            onHooksUninstalled?(identifiers)
            NotificationCenter.default.post(name: Self.bridgeStateDidChangeNotification, object: nil)
        }
        return result
    }

    @discardableResult
    func uninstallHooks(
        matchingIdentifiers identifiers: [String?],
        controlSocketPath: String? = nil
    ) async -> RemoteInstallResult {
        for raw in identifiers {
            guard let id = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty,
                  let matched = host(matchingHostIdOrAddress: id) else { continue }
            return await uninstallHooks(id: matched.id, controlSocketPath: controlSocketPath)
        }
        return RemoteInstallResult(ok: false, message: L10n.shared["remote_invalid_host"])
    }

    func runDiagnostics(id: String, controlSocketPath: String? = nil) async {
        guard let host = hosts.first(where: { $0.id == id }) else { return }
        diagnosticsRunning[id] = true
        let result = await RemoteInstaller.diagnose(host: host, controlSocketPath: controlSocketPath)
        diagnosticsRunning[id] = false
        diagnosticsOutput[id] = result.message
    }

    func reconnect(id: String) {
        disconnect(id: id)
        connect(id: id)
    }

    func connect(id: String) {
        // User-initiated connect (or autoConnect at startup): clear any pending
        // reconnect countdown and reset the backoff attempt counter.
        cancelScheduledReconnect(id: id)
        reconnectAttempts[id] = nil
        connectInternal(id: id)
    }

    private func connectInternal(id: String) {
        guard let host = hosts.first(where: { $0.id == id }) else { return }
        guard !host.sshTarget.isEmpty else {
            let message = L10n.shared["remote_invalid_host"]
            connectionStatus[id] = .failed(message)
            lastMessage[id] = message
            return
        }

        let forwarder = forwarders[id] ?? SSHForwarder()
        forwarders[id] = forwarder
        forwarder.onStatusChange = { [weak self] status in
            Task { @MainActor in
                self?.handleStatusChange(status, for: host)
            }
        }

        connectionStatus[id] = .connecting
        lastMessage[id] = host.displayAddress

        Task {
            let remoteSocketPath = await RemoteInstaller.prepareRemoteSocketPath(host: host)
            await MainActor.run {
                self.remoteSocketPaths[host.id] = remoteSocketPath
                forwarder.connect(host: host, localSocketPath: HookServer.socketPath, remoteSocketPath: remoteSocketPath)
            }
        }
    }

    func disconnect(id: String) {
        cancelScheduledReconnect(id: id)
        reconnectAttempts[id] = nil
        forwarders[id]?.disconnect()
        forwarders[id] = nil
        remoteSocketPaths[id] = nil
        connectionStatus[id] = .disconnected
        installRunning[id] = false
        onDisconnect?(id)
    }

    private func handleStatusChange(_ status: SSHForwarder.Status, for host: RemoteHost) {
        connectionStatus[host.id] = status

        switch status {
        case .connected:
            // Tunnel is up again — forget previous failure counter.
            reconnectAttempts[host.id] = nil
            cancelScheduledReconnect(id: host.id)
            Task { await installHooks(for: host) }
        case .failed(let message):
            installRunning[host.id] = false
            lastMessage[host.id] = message
            onDisconnect?(host.id)
            scheduleReconnect(for: host)
        case .disconnected:
            // User-initiated disconnects go through disconnect(id:) which already
            // cleared reconnect state before we get here.
            installRunning[host.id] = false
            onDisconnect?(host.id)
        case .connecting:
            break
        }
    }

    private func scheduleReconnect(for host: RemoteHost) {
        // Only auto-reconnect hosts the user opted into; otherwise a failing
        // manually-triggered connect would keep retrying forever.
        guard host.autoConnect else { return }

        cancelScheduledReconnect(id: host.id)
        let nextAttempt = (reconnectAttempts[host.id] ?? 0) + 1
        guard nextAttempt <= Self.reconnectMaxAttempts else {
            lastMessage[host.id] = String(
                format: L10n.shared["remote_reconnect_exhausted"],
                Self.reconnectMaxAttempts
            )
            return
        }
        reconnectAttempts[host.id] = nextAttempt
        let delay = Self.reconnectDelay(attempt: nextAttempt)
        lastMessage[host.id] = String(
            format: L10n.shared["remote_reconnecting"],
            delay,
            nextAttempt,
            Self.reconnectMaxAttempts
        )

        let hostId = host.id
        reconnectTasks[hostId] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                // Task may have been cancelled after the sleep; double-check.
                guard self.reconnectTasks[hostId] != nil else { return }
                self.reconnectTasks[hostId] = nil
                self.connectInternal(id: hostId)
            }
        }
    }

    private func cancelScheduledReconnect(id: String) {
        reconnectTasks[id]?.cancel()
        reconnectTasks[id] = nil
    }

    private func installHooks(for host: RemoteHost) async {
        installRunning[host.id] = true
        let remoteSocketPath = remoteSocketPaths[host.id] ?? host.remoteSocketPath
        let result = await RemoteInstaller.installAll(host: host, remoteSocketPath: remoteSocketPath)
        installRunning[host.id] = false
        lastMessage[host.id] = result.message
        if result.ok {
            hooksInstalled.insert(host.id)
            save()
            onHostHooksInstalled?(host)
            NotificationCenter.default.post(name: Self.bridgeStateDidChangeNotification, object: nil)
        } else {
            connectionStatus[host.id] = .failed(result.message)
        }
    }

    private func load() {
        if let savedSockets = defaults.dictionary(forKey: remoteSocketsKey) as? [String: String] {
            remoteSocketPaths = savedSockets
        }
        if let savedInstalled = defaults.stringArray(forKey: hooksInstalledKey) {
            hooksInstalled = Set(savedInstalled)
        }
        guard let data = defaults.data(forKey: hostsKey),
              let decoded = try? JSONDecoder().decode([RemoteHost].self, from: data) else {
            hosts = []
            syncHookHostIndexFile()
            return
        }
        hosts = decoded
        syncHookHostIndexFile()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(hosts) {
            defaults.set(data, forKey: hostsKey)
        }
        defaults.set(remoteSocketPaths, forKey: remoteSocketsKey)
        defaults.set(Array(hooksInstalled), forKey: hooksInstalledKey)
        syncHookHostIndexFile()
    }

    /// Writes `~/Library/Application Support/AdeckHUD/remote-hook-hosts.json`
    /// so `adeck +ssh` knows which hosts should piggyback `-R <remote>:<local>`
    /// onto interactive SSH logins.
    private func syncHookHostIndexFile() {
        struct IndexItem: Codable {
            let host_id: String
            let host_name: String
            let alias: String
            let host_key: String
            let remote_socket: String
        }

        let items: [IndexItem] = hosts.compactMap { host in
            guard hooksInstalled.contains(host.id) else { return nil }
            let sock = remoteSocketPaths[host.id] ?? host.remoteSocketPath
            return IndexItem(
                host_id: host.id,
                host_name: host.name,
                alias: host.host,
                host_key: host.hostKey.isEmpty ? host.displayAddress : host.hostKey,
                remote_socket: sock
            )
        }

        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AdeckHUD", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let filename = SocketPath.isDebugBundleIdentifier(Bundle.main.bundleIdentifier)
            ? "remote-hook-hosts-debug.json"
            : "remote-hook-hosts.json"
        let target = dir.appendingPathComponent(filename)
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: target, options: .atomic)
        }
    }
}
