import Foundation

@MainActor
final class MobileDevicePresenceObserver: ObservableObject {
    @Published private(set) var connected = false
    @Published private(set) var states: [String: RemoteDevicePresence] = [:]

    var onPresenceChange: (([String: RemoteDevicePresence]) -> Void)?
    var onDeviceUpdated: ((RemoteDeviceUpdate) -> Void)?
    var onUnauthorized: ((String) -> Void)?

    private let socket = RemoteSocket()
    private var currentAPI: RemoteAPI?
    private var generation = UUID()
    private var retryTask: Task<Void, Never>?
    private var retryCount = 0
    private var socketOpened = false

    func start(api: RemoteAPI) {
        if currentAPI === api, (connected || socketOpened || retryTask != nil) { return }
        stop(clear: false)
        currentAPI = api
        generation = UUID()
        let current = generation
        socket.onMessage = { [weak self] message in
            guard let self, self.generation == current else { return }
            self.handle(message)
        }
        socket.onClose = { [weak self] _ in
            guard let self, self.generation == current else { return }
            self.socketOpened = false
            self.scheduleReconnect()
        }
        open(api: api)
    }

    func probeNow() {
        guard let api = currentAPI else { return }
        if connected {
            socket.probeNow(timeout: 2.5)
        } else {
            // If still handshaking or waiting in retry backoff after an outage,
            // tear down any wedged socket and dial fresh immediately.
            forceReconnect()
            _ = api
        }
    }

    func forceReconnect() {
        guard let api = currentAPI else { return }
        retryTask?.cancel()
        retryTask = nil
        retryCount = 0
        connected = false
        socketOpened = false
        socket.close()
        open(api: api)
    }

    func stop(clear: Bool = true) {
        generation = UUID()
        retryTask?.cancel()
        retryTask = nil
        socket.close()
        socketOpened = false
        currentAPI = nil
        connected = false
        retryCount = 0
        if clear {
            states = [:]
            onPresenceChange?(states)
        }
    }

    func state(deviceID: String) -> RemoteDevicePresence? {
        states[deviceID]
    }

    private func open(api: RemoteAPI) {
        socketOpened = true
        socket.open(api: api, role: "mobile")
        socket.send(["type": "watch_devices"])
    }

    func ingestSnapshot(_ values: [RemoteDevicePresence]) {
        states = Dictionary(uniqueKeysWithValues: values.map { ($0.device_id, $0) })
        connected = true
        retryCount = 0
        onPresenceChange?(states)
    }

    func ingest(_ value: RemoteDevicePresence) {
        states[value.device_id] = value
        connected = true
        retryCount = 0
        onPresenceChange?(states)
    }

    private func handle(_ message: [String: Any]) {
        switch message["type"] as? String {
        case "pong":
            connected = true
            retryCount = 0
        case "device_presence_snapshot":
            guard let values = decode(message["items"], as: [RemoteDevicePresence].self) else { return }
            ingestSnapshot(values)
        case "device_presence":
            guard let value = decode(message, as: RemoteDevicePresence.self) else { return }
            ingest(value)
        case "device_updated":
            guard let value = decode(message, as: RemoteDeviceUpdate.self) else { return }
            connected = true
            retryCount = 0
            onDeviceUpdated?(value)
        case "error":
            let code = message["code"] as? String ?? "network"
            if ["session_revoked", "account_disabled", "unauthorized"].contains(code) {
                stop(clear: false)
                states = [:]
                onUnauthorized?(code)
            } else {
                scheduleReconnect()
            }
        default:
            break
        }
    }

    private func decode<T: Decodable>(_ value: Any?, as type: T.Type) -> T? {
        guard let value,
              let data = try? JSONSerialization.data(withJSONObject: value),
              let decoded = try? JSONDecoder().decode(type, from: data)
        else { return nil }
        return decoded
    }

    private func scheduleReconnect() {
        guard retryTask == nil, let api = currentAPI else { return }
        connected = false
        socketOpened = false
        socket.close()
        retryCount += 1
        let exponent = min(retryCount - 1, 4)
        let delay = min(Double(1 << exponent), 15)
        let shouldResetTransport = retryCount >= 2
        let current = generation
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.generation == current else { return }
            self.retryTask = nil
            if shouldResetTransport {
                RemoteTransport.resetSession()
            }
            self.open(api: api)
        }
    }
}
