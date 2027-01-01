import Foundation

@MainActor
final class MobileTerminalListObserver: ObservableObject {
    @Published private(set) var terminals: [RemoteTerminal] = []
    @Published private(set) var connected = false
    @Published private(set) var error: String?
    var onUnauthorized: ((String) -> Void)?
    private let socket = RemoteSocket()
    private var retryTask: Task<Void, Never>?
    private var retryCount = 0
    private var socketOpened = false
    private var generation = UUID()
    private var currentAPI: RemoteAPI?
    private var currentDeviceID: String?

    func start(api: RemoteAPI, deviceID: String, initialTerminals: [RemoteTerminal] = []) {
        if currentAPI === api, currentDeviceID == deviceID, (connected || socketOpened || retryTask != nil) {
            if !initialTerminals.isEmpty {
                terminals = initialTerminals
            }
            return
        }
        stop()
        terminals = initialTerminals
        currentAPI = api
        currentDeviceID = deviceID
        connected = false
        error = nil
        retryCount = 0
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
        open(api: api, deviceID: deviceID)
    }

    func probeNow() {
        guard let api = currentAPI, let deviceID = currentDeviceID else { return }
        if connected || socketOpened {
            socket.probeNow()
        } else if retryTask != nil {
            retryTask?.cancel()
            retryTask = nil
            open(api: api, deviceID: deviceID)
        }
    }

    func stop() {
        generation = UUID()
        retryTask?.cancel()
        retryTask = nil
        retryCount = 0
        socket.close()
        socketOpened = false
        connected = false
        currentAPI = nil
        currentDeviceID = nil
    }

    func replace(with terminals: [RemoteTerminal]) {
        self.terminals = terminals
    }

    private func open(api: RemoteAPI, deviceID: String) {
        socketOpened = true
        socket.open(api: api, role: "mobile")
        socket.send(["type": "watch_terminals", "device_id": deviceID])
    }

    private func handle(_ message: [String: Any]) {
        switch message["type"] as? String {
        case "pong":
            connected = true
            retryCount = 0
            error = nil
        case "terminal_update":
            guard message["device_id"] as? String == currentDeviceID,
                  let items = message["items"] as? [[String: Any]],
                  let data = try? JSONSerialization.data(withJSONObject: items),
                  let values = try? JSONDecoder().decode([RemoteTerminal].self, from: data)
            else { return }
            terminals = values
            connected = true
            retryCount = 0
            error = nil
        case "error":
            let code = message["code"] as? String ?? "network"
            if ["session_revoked", "account_disabled", "unauthorized"].contains(code) {
                stop()
                onUnauthorized?(code)
            } else {
                error = RemoteAPIError(code: code, status: 0).localizedDescription
                scheduleReconnect()
            }
        default:
            break
        }
    }

    private func scheduleReconnect() {
        guard retryTask == nil, let api = currentAPI, let deviceID = currentDeviceID else { return }
        connected = false
        socketOpened = false
        socket.close()
        retryCount += 1
        let exponent = min(retryCount - 1, 4)
        let delay = min(Double(1 << exponent), 15)
        let current = generation
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.generation == current else { return }
            self.retryTask = nil
            self.open(api: api, deviceID: deviceID)
        }
    }
}
