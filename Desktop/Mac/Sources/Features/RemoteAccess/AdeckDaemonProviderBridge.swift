#if os(macOS)
import AdeckCore
import Foundation
import OSLog

/// Bidirectional local WebSocket client mounting macOS `Adeck.app` as an external
/// Agent & Terminal Provider on the local `adeck-daemon` (`/v1/providers/attach`).
///
/// Once mounted, AdeckDaemon aggregates all CLI Agents and Ghostty terminals opened
/// inside `Adeck.app` and routes remote control commands and terminal streams
/// (from mobile P2P clients or AdeckDaemon bots) back into this app.
@MainActor
final class AdeckDaemonProviderBridge {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "AdeckDaemonProviderBridge"
    )

    static let handshakeTimeoutSeconds: TimeInterval = 10
    static let heartbeatIntervalSeconds: TimeInterval = 15
    static let pongTimeoutSeconds: TimeInterval = 45
    static let ensureMountedCooldownSeconds: TimeInterval = 3

    var onRegistered: (() -> Void)?
    var onMessage: (([String: Any]) -> Void)?
    var onDisconnected: (() -> Void)?

    private(set) var isMounted = false
    private var started = false
    private var providerID = ""
    private var providerName = ""
    private var capabilities: [String] = []
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var handshakeTimeoutTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var generation = UUID()
    private var reconnectAttempts = 0
    private var pendingSends = 0
    private var connectedEndpoint: AdeckDaemonHTTPEndpoint?
    private var lastInboundAt: Date?
    private var lastEnsureReconnectAt: Date = .distantPast

    var isBackpressured: Bool { pendingSends >= 32 }

    /// Produces a process-scoped provider ID so transient or overlapping
    /// `Adeck.app` instances (such as upgrade handovers or secondary launches)
    /// cannot collide with and evict the active app's provider registration.
    nonisolated static func providerID(
        installation: String,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> String {
        let trimmed = installation.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "local" : trimmed
        return "adeck-macos-\(base)-\(pid)"
    }

    nonisolated static func shouldForceReconnectOnMissedPong(
        isMounted: Bool,
        lastInboundAt: Date?,
        now: Date = Date(),
        timeout: TimeInterval = pongTimeoutSeconds
    ) -> Bool {
        guard isMounted, let lastInboundAt else { return false }
        return now.timeIntervalSince(lastInboundAt) > timeout
    }

    nonisolated static func hasEndpointChanged(
        connected: AdeckDaemonHTTPEndpoint?,
        live: AdeckDaemonHTTPEndpoint?
    ) -> Bool {
        guard let connected, let live else { return false }
        return connected.pid != live.pid
            || connected.port != live.port
            || connected.token != live.token
    }

    nonisolated static func isFatalProviderError(code: String?) -> Bool {
        guard let code else { return false }
        return code == "provider_not_registered" || code == "provider_superseded"
    }

    func start(
        providerID: String,
        providerName: String,
        capabilities: [String] = ["agents", "prompts", "terminals"]
    ) {
        self.providerID = providerID
        self.providerName = providerName
        self.capabilities = capabilities
        guard !started else { return }
        started = true
        scheduleConnect(delaySeconds: 0)
    }

    func updateProviderName(_ name: String) {
        providerName = name
    }

    /// Forces an immediate reconnect when external health telemetry (such as
    /// `mounted_provider_count == 0` from `/v1/remote-host/status`) indicates
    /// the daemon no longer sees this provider mounted.
    func ensureMounted(reason: String) {
        guard started else { return }
        let now = Date()
        guard now.timeIntervalSince(lastEnsureReconnectAt) >= Self.ensureMountedCooldownSeconds else {
            return
        }
        lastEnsureReconnectAt = now
        if isMounted {
            Self.logger.warning(
                "Forcing provider bridge reconnect because daemon reports unmounted (\(reason, privacy: .public))"
            )
            reconnectAttempts = 0
            disconnectCurrent(notify: true)
            scheduleConnect(delaySeconds: 0)
        } else if task == nil {
            reconnectAttempts = 0
            scheduleConnect(delaySeconds: 0)
        }
    }

    func stop() {
        started = false
        reconnectTask?.cancel()
        reconnectTask = nil
        disconnectCurrent(notify: true)
    }

    func send(_ object: [String: Any]) {
        guard isMounted,
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        sendPreEncoded(text)
    }

    func sendPreEncoded(_ text: String) {
        guard isMounted, let task else { return }
        let current = generation
        pendingSends += 1
        task.send(.string(text)) { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.generation == current else { return }
                self.pendingSends = max(0, self.pendingSends - 1)
                if error != nil {
                    self.handleDrop(generation: current)
                }
            }
        }
    }

    private func scheduleConnect(delaySeconds: Double) {
        guard started else { return }
        reconnectTask?.cancel()
        let current = generation
        reconnectTask = Task { [weak self] in
            if delaySeconds > 0 {
                try? await Task.sleep(for: .seconds(delaySeconds))
            }
            guard !Task.isCancelled, let self, self.started, self.generation == current else { return }
            self.connectNow()
        }
    }

    private func connectNow() {
        guard started else { return }
        guard let endpoint = AdeckDaemonClient.shared.activeHTTPEndpoint(),
              let wsURL = makeWebSocketURL(from: endpoint.url) else {
            scheduleBackoffReconnect()
            return
        }

        disconnectCurrent(notify: false)
        let current = UUID()
        generation = current
        pendingSends = 0
        connectedEndpoint = endpoint
        lastInboundAt = nil

        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        // Bypass system proxies so loopback daemon WebSockets never route
        // through VPN/HTTP proxies.
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        self.session = session

        var request = URLRequest(url: wsURL)
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        let wsTask = session.webSocketTask(with: request)
        wsTask.maximumMessageSize = 4 * 1024 * 1024
        self.task = wsTask
        wsTask.resume()

        // Immediately send provider_register as the first frame.
        let registerFrame: [String: Any] = [
            "type": "provider_register",
            "provider_id": providerID,
            "provider_name": providerName,
            "host_kind": "adeck_macos",
            "capabilities": capabilities,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
        ]
        if let data = try? JSONSerialization.data(withJSONObject: registerFrame),
           let text = String(data: data, encoding: .utf8) {
            wsTask.send(.string(text)) { [weak self] error in
                if error != nil {
                    Task { @MainActor [weak self] in
                        self?.handleDrop(generation: current)
                    }
                }
            }
        }

        handshakeTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.handshakeTimeoutSeconds))
            guard !Task.isCancelled, let self, self.generation == current, !self.isMounted else { return }
            Self.logger.warning("Provider bridge registration handshake timed out; reconnecting")
            self.handleDrop(generation: current)
        }

        receiveTask = Task { [weak self] in
            await self?.receiveLoop(task: wsTask, generation: current)
        }
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.heartbeatIntervalSeconds))
                guard !Task.isCancelled, let self, self.generation == current else { return }

                let liveEndpoint = AdeckDaemonClient.shared.activeHTTPEndpoint()
                if Self.hasEndpointChanged(connected: self.connectedEndpoint, live: liveEndpoint) {
                    Self.logger.info("AdeckDaemon endpoint changed; reconnecting provider bridge")
                    self.handleDrop(generation: current)
                    return
                }

                if Self.shouldForceReconnectOnMissedPong(
                    isMounted: self.isMounted,
                    lastInboundAt: self.lastInboundAt
                ) {
                    Self.logger.warning("Provider bridge missed heartbeat pongs; reconnecting zombie socket")
                    self.handleDrop(generation: current)
                    return
                }

                if self.isMounted {
                    self.send(["type": "provider_heartbeat"])
                }
            }
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask, generation current: UUID) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                guard self.generation == current else { return }
                let text: String
                switch message {
                case .string(let s):
                    text = s
                case .data(let d):
                    guard let s = String(data: d, encoding: .utf8) else { continue }
                    text = s
                @unknown default:
                    continue
                }
                guard let data = text.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let kind = object["type"] as? String else {
                    continue
                }
                lastInboundAt = Date()
                if kind == "provider_registered" {
                    handshakeTimeoutTask?.cancel()
                    handshakeTimeoutTask = nil
                    reconnectAttempts = 0
                    isMounted = true
                    onRegistered?()
                } else if kind == "provider_pong" {
                    continue
                } else if kind == "error",
                          Self.isFatalProviderError(code: object["code"] as? String) {
                    let code = object["code"] as? String ?? "unknown"
                    Self.logger.warning("Provider bridge received fatal daemon error (\(code, privacy: .public)); reconnecting")
                    handleDrop(generation: current)
                    return
                } else {
                    onMessage?(object)
                }
            } catch {
                handleDrop(generation: current)
                return
            }
        }
    }

    private func handleDrop(generation current: UUID) {
        guard self.generation == current else { return }
        disconnectCurrent(notify: true)
        scheduleBackoffReconnect()
    }

    private func scheduleBackoffReconnect() {
        guard started else { return }
        let delays: [Double] = [1, 2, 4, 8, 15]
        let delay = delays[min(reconnectAttempts, delays.count - 1)]
        reconnectAttempts += 1
        scheduleConnect(delaySeconds: delay)
    }

    private func disconnectCurrent(notify: Bool) {
        let wasMounted = isMounted
        generation = UUID()
        isMounted = false
        pendingSends = 0
        connectedEndpoint = nil
        lastInboundAt = nil
        handshakeTimeoutTask?.cancel()
        handshakeTimeoutTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        if notify && wasMounted {
            onDisconnected?()
        }
    }

    private func makeWebSocketURL(from baseURLString: String) -> URL? {
        var trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed.hasPrefix("https://") {
            trimmed = "wss://" + trimmed.dropFirst("https://".count)
        } else if trimmed.hasPrefix("http://") {
            trimmed = "ws://" + trimmed.dropFirst("http://".count)
        } else {
            return nil
        }
        return URL(string: trimmed + "/v1/providers/attach")
    }
}
#endif
