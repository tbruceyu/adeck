import Foundation
import Combine
import Network

struct TerminalFrame: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case snapshot
        case delta
    }

    let terminalID: String
    let kind: Kind
    let data: Data
    let cols: Int
    let rows: Int
    let seq: Int?
    let streamToken: String?
}

struct TerminalResumeCursor: Equatable, Sendable {
    let streamToken: String
    var lastSeq: Int
    var cols: Int
    var rows: Int
}

struct TerminalRetryBudget: Equatable, Sendable {
    static let maxAttempts = 5
    private static let backoffSeconds = [1, 2, 4, 8, 12]

    private(set) var attempts = 0

    var isExhausted: Bool {
        attempts >= Self.maxAttempts
    }

    mutating func nextDelaySeconds() -> Int? {
        guard attempts < Self.maxAttempts else { return nil }
        let index = min(attempts, Self.backoffSeconds.count - 1)
        attempts += 1
        return Self.backoffSeconds[index]
    }

    mutating func reset() {
        attempts = 0
    }
}

@MainActor
final class MobileTerminalConnection: ObservableObject {
    enum State: Equatable { case disconnected, connecting, connected, ended }
    enum InputSendResult: Equatable, Sendable { case sent, notConnected, payloadTooLarge, failed }

    @Published private(set) var state: State = .disconnected
    @Published private(set) var error: String?
    @Published private(set) var transport = ""
    @Published private(set) var cols = 80
    @Published private(set) var rows = 24
    @Published private(set) var selected: RemoteTerminal?
    @Published private(set) var isCatchingUp = false
    @Published private(set) var retryExhausted = false
    @Published private(set) var isReconnecting = false
    @Published private(set) var userDisconnected = false
    @Published private(set) var hostKeyMismatch: RemoteHostKeyMismatchInfo?

    var modeProvider: (() -> String)?
    var resizePolicyProvider: (() -> TerminalResizePolicy)?
    var onUnauthorized: ((String) -> Void)?

    /// Hook for tests to observe outgoing protocol payloads without a live socket.
    var testOutgoingPacketObserver: (([String: Any]) -> Void)?

    private let socket = RemoteSocket()
    private let splice = RemoteE2EESpliceClientChannel()
    private var currentAPI: RemoteAPI?
    private var currentDeviceID: String?
    private var hostPublicKeyBase64: String?
    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "dev.adeck.ios.terminal.path-monitor", qos: .utility)
    private var lastPathSatisfied = true
    private var peer: RemotePeer?
    private var connectionID: String?
    private var fallback: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var catchUpHintTask: Task<Void, Never>?
    private var outputAckTask: Task<Void, Never>?
    private var inputTimeout: Task<Void, Never>?

    private var retryBudget = TerminalRetryBudget()
    private var reconnectAction: (() -> Void)?
    private var pendingInputs: [String: Date] = [:]
    private var generation = UUID()
    private var isScreenAttached = false
    private var relayRequested = false
    private var desiredSize: (Int, Int)?
    private var usedMode = "auto"
    private var syncSentForCurrentTransport = false
    private var lastResyncRequestAt = Date.distantPast
    private var unackedDeltaCount = 0
    private var latestAckableSeq = 0

    // Imperative frame pipeline: avoids SwiftUI @Published coalescing dropping intermediate deltas.
    private var frameSink: ((TerminalFrame) -> Void)?
    private var pendingFrames: [TerminalFrame] = []
    private static let maxQueuedFrames = 128

    // Resume state keyed by terminalID. Only terminals with a live rendered view
    // in the LRU pool are eligible to issue an incremental `resume`.
    private var resumeCursors: [String: TerminalResumeCursor] = [:]
    private var mountedTerminalIDs: Set<String> = []

    func attachFrameSink(_ sink: ((TerminalFrame) -> Void)?) {
        frameSink = sink
        guard let sink, !pendingFrames.isEmpty else { return }
        let queued = pendingFrames
        pendingFrames.removeAll(keepingCapacity: true)
        for frame in queued {
            sink(frame)
        }
    }

    func markViewMounted(terminalID: String, mounted: Bool) {
        if mounted {
            mountedTerminalIDs.insert(terminalID)
        } else {
            mountedTerminalIDs.remove(terminalID)
            resumeCursors.removeValue(forKey: terminalID)
        }
    }

    func invalidateResumeCursor(terminalID: String) {
        resumeCursors.removeValue(forKey: terminalID)
    }

    func resumeCursor(for terminalID: String) -> TerminalResumeCursor? {
        resumeCursors[terminalID]
    }

    func connect(api: RemoteAPI, device: RemoteDevice, terminal: RemoteTerminal, mode: String) {
        connect(api: api, device: device, terminal: terminal, mode: mode, keepRetryBudget: false)
    }

    private func connect(
        api: RemoteAPI,
        device: RemoteDevice,
        terminal: RemoteTerminal,
        mode: String,
        keepRetryBudget: Bool
    ) {
        if state == .connecting || state == .connected, selected?.id == terminal.id { return }
        disconnect(keepRetryBudget: keepRetryBudget)
        isScreenAttached = true
        userDisconnected = false
        currentAPI = api
        currentDeviceID = device.id
        hostPublicKeyBase64 = device.e2ee_public_key
        hostKeyMismatch = nil
        reconnectAction = { [weak self] in
            guard let self else { return }
            self.connect(
                api: api,
                device: device,
                terminal: terminal,
                mode: self.modeProvider?() ?? mode,
                keepRetryBudget: true
            )
        }
        selected = terminal
        state = .connecting
        isReconnecting = keepRetryBudget
        if !keepRetryBudget {
            error = nil
        }
        retryExhausted = false
        transport = ""
        usedMode = mode
        syncSentForCurrentTransport = false
        if let cursor = resumeCursors[terminal.id], mountedTerminalIDs.contains(terminal.id) {
            if cols != cursor.cols { cols = cursor.cols }
            if rows != cursor.rows { rows = cursor.rows }
        }
        let current = generation
        socket.onMessage = { [weak self] message in
            guard let self, self.generation == current else { return }
            self.message(message)
        }
        socket.onClose = { [weak self] _ in
            guard let self, self.generation == current else { return }
            self.fail("network")
        }
        socket.open(api: api, role: "mobile")
        startNetworkMonitorIfNeeded()
        socket.send(["type": "connect", "device_id": device.id, "terminal_id": terminal.id, "mode": mode])
        armConnectDeadline(generation: current, seconds: 20)
    }

    private func armConnectDeadline(generation current: UUID, seconds: Int) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.generation == current, self.state != .connected else { return }
            self.fail("network")
        }
    }

    func trustUpdatedHostKeyAndReconnect() {
        guard let mismatch = hostKeyMismatch else { return }
        RemoteHostKeyPinStore.commitPin(
            serverOrigin: mismatch.serverOrigin,
            deviceID: mismatch.deviceID,
            publicKeyBase64: mismatch.receivedPublicKeyBase64
        )
        hostKeyMismatch = nil
        manualRetry()
    }

    func manualRetry() {
        retryBudget.reset()
        retryExhausted = false
        userDisconnected = false
        isReconnecting = false
        error = nil
        reconnectAction?()
    }

    /// Tears down any wedged or half-open transport before reconnecting immediately.
    func forceReconnect() {
        disconnect(keepRetryBudget: false)
        userDisconnected = false
        isReconnecting = false
        error = nil
        reconnectAction?()
    }

    func handleForegroundResume() {
        guard isScreenAttached, selected != nil, !userDisconnected, state != .ended else { return }
        if state == .disconnected || retryExhausted {
            manualRetry()
        } else if state == .connected || state == .connecting {
            socket.probeNow(timeout: 2.5)
        }
    }

    /// Detaches from an active TerminalScreen lifecycle without discarding cached
    /// resume cursors so returning to the terminal can resume smoothly while
    /// preventing background `NWPathMonitor` callbacks from ghost-reconnecting.
    func detachFromScreen() {
        isScreenAttached = false
        stopNetworkMonitor()
        disconnect(keepRetryBudget: false)
    }

    /// Marks the currently selected terminal as ended when reported by the terminal list observer.
    func markEnded(terminalID: String) {
        guard selected?.id == terminalID else { return }
        resumeCursors.removeValue(forKey: terminalID)
        stopNetworkMonitor()
        disconnect(keepRetryBudget: false)
        state = .ended
    }

    func dismissError() {
        error = nil
    }

    /// Requests a fresh full snapshot after the local WebView engine recovers from a reload.
    func requestFreshSnapshot() {
        guard let terminalID = selected?.id else { return }
        resumeCursors.removeValue(forKey: terminalID)
        guard state == .connected else { return }
        startCatchUpHintTimer()
        _ = send(["type": "sync"])
    }

    private func startNetworkMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = (path.status == .satisfied)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasUnsatisfied = !self.lastPathSatisfied
                self.lastPathSatisfied = satisfied
                guard satisfied,
                      self.isScreenAttached,
                      !self.userDisconnected,
                      self.selected != nil,
                      self.state != .ended else { return }
                if self.state == .disconnected || self.retryExhausted {
                    if wasUnsatisfied {
                        RemoteTransport.resetSession()
                    }
                    self.manualRetry()
                } else if wasUnsatisfied && self.state == .connecting {
                    RemoteTransport.resetSession()
                    self.forceReconnect()
                } else if wasUnsatisfied && self.state == .connected {
                    self.socket.probeNow(timeout: 2.0)
                }
            }
        }
        monitor.start(queue: pathMonitorQueue)
        pathMonitor = monitor
    }

    private func stopNetworkMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    func disconnect(keepRetryBudget: Bool = false, userInitiated: Bool = false) {
        generation = UUID()
        retryTask?.cancel()
        retryTask = nil
        fallback?.cancel()
        fallback = nil
        deadline?.cancel()
        deadline = nil
        catchUpHintTask?.cancel()
        catchUpHintTask = nil
        outputAckTask?.cancel()
        outputAckTask = nil
        inputTimeout?.cancel()
        inputTimeout = nil
        if isCatchingUp { isCatchingUp = false }
        if let id = connectionID { socket.send(["type": "detach", "connection_id": id]) }
        socket.close()
        splice.close()
        peer?.close()
        peer = nil
        connectionID = nil
        relayRequested = false
        syncSentForCurrentTransport = false
        unackedDeltaCount = 0
        latestAckableSeq = 0
        pendingInputs.removeAll()
        if userInitiated {
            userDisconnected = true
            stopNetworkMonitor()
        }
        if !keepRetryBudget {
            retryBudget.reset()
            retryExhausted = false
            isReconnecting = false
        }
        state = .disconnected
    }

    func clear() {
        isScreenAttached = false
        userDisconnected = false
        stopNetworkMonitor()
        disconnect()
        pendingFrames.removeAll()
        resumeCursors.removeAll()
        mountedTerminalIDs.removeAll()
        selected = nil
        error = nil
        reconnectAction = nil
    }

#if DEBUG
    func presentDemo(snapshot: String, terminal: RemoteTerminal, cols: Int = 52, rows: Int = 30) {
        disconnect()
        selected = terminal
        self.cols = cols
        self.rows = rows
        state = .connected
        enqueueFrame(TerminalFrame(
            terminalID: terminal.id,
            kind: .snapshot,
            data: Data(snapshot.utf8),
            cols: cols,
            rows: rows,
            seq: 1,
            streamToken: "demo"
        ))
    }
#endif

    @discardableResult
    func sendInput(_ data: Data) -> InputSendResult {
        guard state == .connected else { return .notConnected }
        guard !data.isEmpty else { return .sent }
        guard data.count <= 64 * 1024 else { return .payloadTooLarge }
        let id = UUID().uuidString
        pendingInputs[id] = Date()
        guard send(["type": "input", "id": id, "data": data.base64EncodedString()]) else {
            if transport == "p2p" && !relayRequested {
                useRelay()
            } else {
                fail("network")
            }
            return .failed
        }
        scheduleNextInputTimeout()
        return .sent
    }

    private func scheduleNextInputTimeout() {
        inputTimeout?.cancel()
        inputTimeout = nil
        guard let oldestSentAt = pendingInputs.values.min() else { return }
        let elapsed = Date().timeIntervalSince(oldestSentAt)
        let remaining = max(0.05, 5.0 - elapsed)
        let current = generation
        inputTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            guard !Task.isCancelled, let self, self.generation == current else { return }
            self.inputTimeout = nil
            let now = Date()
            if self.pendingInputs.values.contains(where: { now.timeIntervalSince($0) >= 4.9 }) {
                self.error = String(localized: "Some input could not be confirmed. Check the terminal after reconnecting.")
                self.disconnect()
            } else {
                self.scheduleNextInputTimeout()
            }
        }
    }

    func resize(cols: Int, rows: Int) {
        guard (10...400).contains(cols), (3...200).contains(rows) else { return }
        if let current = desiredSize, current == (cols, rows) { return }
        desiredSize = (cols, rows)
        let policy = resizePolicyProvider?() ?? .preserveDesktop
        guard policy == .fitMobile, connectionID != nil, !transport.isEmpty else { return }
        _ = send([
            "type": "resize",
            "cols": cols,
            "rows": rows,
            "policy": policy.rawValue,
        ])
    }

    func applyResizePolicyChange(_ policy: TerminalResizePolicy) {
        guard policy == .fitMobile,
              let size = desiredSize,
              connectionID != nil,
              !transport.isEmpty else { return }
        _ = send([
            "type": "resize",
            "cols": size.0,
            "rows": size.1,
            "policy": policy.rawValue,
        ])
    }

    /// Exposed internally for deterministic unit testing of frame ordering,
    /// seq-gap resync, and resume cursor invalidation.
    func ingestFramePacket(_ object: [String: Any], terminalID overrideTerminalID: String? = nil) {
        let terminalID = overrideTerminalID ?? selected?.id ?? ""
        guard !terminalID.isEmpty else { return }

        switch object["type"] as? String {
        case "resumed":
            finishCatchUp()
            if let token = object["stream_token"] as? String, !token.isEmpty,
               let serverSeq = object["seq"] as? Int {
                let serverCols = (object["cols"] as? Int) ?? cols
                let serverRows = (object["rows"] as? Int) ?? rows
                if var existing = resumeCursors[terminalID], existing.streamToken == token {
                    existing.cols = serverCols
                    existing.rows = serverRows
                    resumeCursors[terminalID] = existing
                } else {
                    latestAckableSeq = 0
                    unackedDeltaCount = 0
                    resumeCursors[terminalID] = TerminalResumeCursor(
                        streamToken: token,
                        lastSeq: serverSeq,
                        cols: serverCols,
                        rows: serverRows
                    )
                }
                if cols != serverCols { cols = serverCols }
                if rows != serverRows { rows = serverRows }
            }
            state = .connected
            isReconnecting = false
            error = nil
            deadline?.cancel()
            retryBudget.reset()
            retryExhausted = false

        case "snapshot":
            guard let encoded = object["data"] as? String,
                  let bytes = Data(base64Encoded: encoded),
                  bytes.count <= 192 * 1024,
                  let newCols = object["cols"] as? Int,
                  let newRows = object["rows"] as? Int else { return }
            let seq = object["seq"] as? Int
            let token = object["stream_token"] as? String
            finishCatchUp()
            if let token, !token.isEmpty, let seq {
                if resumeCursors[terminalID]?.streamToken != token {
                    latestAckableSeq = 0
                    unackedDeltaCount = 0
                }
                resumeCursors[terminalID] = TerminalResumeCursor(
                    streamToken: token,
                    lastSeq: seq,
                    cols: newCols,
                    rows: newRows
                )
                noteAckableSeq(seq)
            } else {
                latestAckableSeq = 0
                unackedDeltaCount = 0
                resumeCursors.removeValue(forKey: terminalID)
            }
            if cols != newCols { cols = newCols }
            if rows != newRows { rows = newRows }
            state = .connected
            isReconnecting = false
            error = nil
            deadline?.cancel()
            retryBudget.reset()
            retryExhausted = false
            enqueueFrame(TerminalFrame(
                terminalID: terminalID,
                kind: .snapshot,
                data: bytes,
                cols: newCols,
                rows: newRows,
                seq: seq,
                streamToken: token
            ))

        case "delta":
            guard let encoded = object["data"] as? String,
                  let bytes = Data(base64Encoded: encoded),
                  bytes.count <= 192 * 1024,
                  let newCols = object["cols"] as? Int,
                  let newRows = object["rows"] as? Int else { return }
            let seq = object["seq"] as? Int
            let token = object["stream_token"] as? String
            if let token, !token.isEmpty, let seq {
                guard var cursor = resumeCursors[terminalID], cursor.streamToken == token else {
                    requestResync(for: terminalID)
                    return
                }
                if seq <= cursor.lastSeq {
                    return
                }
                if seq != cursor.lastSeq + 1 {
                    requestResync(for: terminalID)
                    return
                }
                cursor.lastSeq = seq
                cursor.cols = newCols
                cursor.rows = newRows
                resumeCursors[terminalID] = cursor
                noteAckableSeq(seq)
            }
            if cols != newCols { cols = newCols }
            if rows != newRows { rows = newRows }
            enqueueFrame(TerminalFrame(
                terminalID: terminalID,
                kind: .delta,
                data: bytes,
                cols: newCols,
                rows: newRows,
                seq: seq,
                streamToken: token
            ))

        case "ack":
            if let id = object["id"] as? String { pendingInputs.removeValue(forKey: id) }
            if object["success"] as? Bool == false {
                error = String(localized: "Input was not accepted by the remote terminal.")
            }
            scheduleNextInputTimeout()

        case "ended":
            resumeCursors.removeValue(forKey: terminalID)
            stopNetworkMonitor()
            disconnect()
            state = .ended

        default:
            break
        }
    }

    func enqueueFrame(_ frame: TerminalFrame) {
        if let frameSink {
            frameSink(frame)
            return
        }
        if frame.kind == .snapshot {
            pendingFrames.removeAll { $0.terminalID == frame.terminalID }
        }
        if pendingFrames.count >= Self.maxQueuedFrames {
            pendingFrames.removeAll { $0.terminalID == frame.terminalID }
            if frame.kind == .delta {
                requestResync(for: frame.terminalID)
                return
            }
        }
        pendingFrames.append(frame)
    }

    private func message(_ object: [String: Any]) {
        switch object["type"] as? String {
        case "pong":
            if state == .connecting && !transport.isEmpty && !syncSentForCurrentTransport {
                sync()
            }
        case "connected":
            guard let id = object["connection_id"] as? String else { return }
            connectionID = id
            if let pub = object["host_public_key_b64"] as? String, !pub.isEmpty {
                hostPublicKeyBase64 = pub
            }
            if usedMode == "relay" || RemoteE2EEP2PClientCodec.hostLacksP2PE2EECapability(object) {
                useRelay()
                return
            }
            guard let api = currentAPI,
                  let devID = currentDeviceID,
                  let pub = hostPublicKeyBase64, !pub.isEmpty else {
                fail("e2ee_required")
                return
            }
            self.peer?.close()
            self.peer = nil
            let peer = RemotePeer(
                servers: object["ice_servers"] as? [String] ?? [],
                initiator: true,
                e2ee: .init(
                    serverOrigin: api.baseURL.absoluteString,
                    deviceID: devID,
                    connectionID: id,
                    advertisedHostPublicKeyBase64: pub
                )
            )
            self.peer = peer
            let current = generation
            peer.onSignal = { [weak self] signal in
                guard let self, self.generation == current else { return }
                self.socket.send(["type": "signal", "connection_id": id, "signal": signal])
            }
            peer.onTransportOpen = { [weak self] in
                guard let self, self.generation == current else { return }
                self.fallback?.cancel()
            }
            peer.onData = { [weak self] data in
                guard let self, self.generation == current,
                      let packet = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                self.ingestFramePacket(packet)
            }
            peer.onOpen = { [weak self] in
                guard let self, self.generation == current, !self.relayRequested else { return }
                self.transport = "p2p"
                self.fallback?.cancel()
                self.syncSentForCurrentTransport = false
                self.sync()
            }
            peer.onHostKeyMismatch = { [weak self] info in
                guard let self, self.generation == current else { return }
                self.fallback?.cancel()
                self.hostKeyMismatch = info
                self.fail("host_key_mismatch")
            }
            peer.onFailure = { [weak self] in
                guard let self, self.generation == current else { return }
                self.useRelay()
            }
            fallback = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self, self.generation == current else { return }
                self.useRelay()
            }
            peer.offer()
        case "signal":
            if !relayRequested, let signal = object["signal"] as? [String: Any] { peer?.signal(signal) }
        case "relay_ready":
            guard let api = currentAPI,
                  let devID = currentDeviceID,
                  let cid = connectionID,
                  let relayPath = object["relay_path"] as? String,
                  let ticket = object["ticket"] as? String else {
                fail("network")
                return
            }
            if let pub = object["host_public_key_b64"] as? String, !pub.isEmpty {
                hostPublicKeyBase64 = pub
            }
            fallback?.cancel()
            peer?.close()
            peer = nil
            relayRequested = true
            let current = generation
            splice.onHostKeyMismatch = { [weak self] info in
                guard let self, self.generation == current else { return }
                self.hostKeyMismatch = info
            }
            splice.onReady = { [weak self] in
                guard let self, self.generation == current else { return }
                self.transport = "ws_relay"
                self.state = .connecting
                self.syncSentForCurrentTransport = false
                self.sync()
            }
            splice.onJSONMessage = { [weak self] payload in
                guard let self, self.generation == current else { return }
                self.ingestFramePacket(payload)
            }
            splice.onClose = { [weak self] code in
                guard let self, self.generation == current else { return }
                self.fail(code)
            }
            splice.open(
                api: api,
                relayPath: relayPath,
                ticket: ticket,
                deviceID: devID,
                connectionID: cid,
                advertisedHostPublicKeyBase64: hostPublicKeyBase64
            )
        case "detached":
            fail("network")
        case "error":
            let code = object["code"] as? String ?? "network"
            if ["session_revoked", "account_disabled", "unauthorized"].contains(code) {
                disconnect()
                onUnauthorized?(code)
            } else {
                fail(code)
            }
        default:
            break
        }
    }

    private func useRelay() {
        guard let id = connectionID, !relayRequested else { return }
        relayRequested = true
        if !pendingInputs.isEmpty {
            // Never replay unconfirmed input across transport switch; clear and notify user.
            pendingInputs.removeAll()
            inputTimeout?.cancel()
            inputTimeout = nil
            error = String(localized: "Some input could not be confirmed. Check the terminal after reconnecting.")
        }
        state = .connecting
        peer?.close()
        peer = nil
        var relayReq: [String: Any] = ["type": "relay", "connection_id": id]
        if let api = currentAPI, let devID = currentDeviceID, let pub = hostPublicKeyBase64, !pub.isEmpty {
            let current = generation
            splice.onHostKeyMismatch = { [weak self] info in
                guard let self, self.generation == current else { return }
                self.hostKeyMismatch = info
            }
            do {
                relayReq["e2ee_hello"] = try splice.prepareHello(
                    serverOrigin: api.baseURL.absoluteString,
                    deviceID: devID,
                    connectionID: id,
                    advertisedHostPublicKeyBase64: pub
                )
            } catch RemoteE2EEClientError.hostKeyMismatch {
                fail("host_key_mismatch")
                return
            } catch {
                // Fall back to standard in-splice e2ee_hello after splice_ready.
            }
        }
        armConnectDeadline(generation: generation, seconds: 12)
        socket.send(relayReq)
    }

    private func sync() {
        guard !syncSentForCurrentTransport else { return }
        let policy = resizePolicyProvider?() ?? .preserveDesktop
        if policy == .fitMobile, let size = desiredSize {
            _ = send([
                "type": "resize",
                "cols": size.0,
                "rows": size.1,
                "policy": policy.rawValue,
            ])
        }
        startCatchUpHintTimer()
        if let terminalID = selected?.id,
           mountedTerminalIDs.contains(terminalID),
           let cursor = resumeCursors[terminalID] {
            if send([
                "type": "resume",
                "stream_token": cursor.streamToken,
                "last_seq": cursor.lastSeq,
            ]) {
                syncSentForCurrentTransport = true
            }
        } else {
            if send(["type": "sync"]) {
                syncSentForCurrentTransport = true
            }
        }
    }

    private func requestResync(for terminalID: String) {
        resumeCursors.removeValue(forKey: terminalID)
        let now = Date()
        guard now.timeIntervalSince(lastResyncRequestAt) >= 0.5 else { return }
        lastResyncRequestAt = now
        startCatchUpHintTimer()
        _ = send(["type": "sync"])
    }

    private func startCatchUpHintTimer() {
        catchUpHintTask?.cancel()
        let current = generation
        catchUpHintTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, self.generation == current else { return }
            if !self.isCatchingUp {
                self.isCatchingUp = true
            }
        }
    }

    private func finishCatchUp() {
        catchUpHintTask?.cancel()
        catchUpHintTask = nil
        if isCatchingUp {
            isCatchingUp = false
        }
    }

    private func noteAckableSeq(_ seq: Int) {
        guard seq > latestAckableSeq else { return }
        latestAckableSeq = seq
        unackedDeltaCount += 1
        if unackedDeltaCount >= 8 {
            flushOutputAck()
            return
        }
        guard outputAckTask == nil else { return }
        let current = generation
        outputAckTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, self.generation == current else { return }
            self.flushOutputAck()
        }
    }

    private func flushOutputAck() {
        outputAckTask?.cancel()
        outputAckTask = nil
        guard latestAckableSeq > 0, unackedDeltaCount > 0 else { return }
        unackedDeltaCount = 0
        _ = send(["type": "output_ack", "seq": latestAckableSeq])
    }

    @discardableResult
    private func send(_ object: [String: Any]) -> Bool {
        testOutgoingPacketObserver?(object)
        let lastActive = max(socket.lastPong, socket.lastActivityAt)
        guard let id = connectionID, socket.isOpen, Date().timeIntervalSince(lastActive) <= 15 else { return false }
        if transport == "ws_relay" {
            return splice.sendJSON(object)
        }
        guard transport == "p2p", let data = try? JSONSerialization.data(withJSONObject: object) else { return false }
        return peer?.send(data) ?? false
    }

    private func fail(_ code: String) {
        let uncertain = !pendingInputs.isEmpty
        if code != "network", let id = selected?.id {
            resumeCursors.removeValue(forKey: id)
        }
        disconnect(keepRetryBudget: true)
        error = uncertain
            ? String(localized: "Some input could not be confirmed. Check the terminal after reconnecting.")
            : RemoteAPIError(code: code, status: 0).localizedDescription

        guard code == "network", isScreenAttached, !userDisconnected, let action = reconnectAction else {
            retryExhausted = false
            isReconnecting = false
            return
        }
        guard let delay = retryBudget.nextDelaySeconds() else {
            retryExhausted = true
            isReconnecting = false
            return
        }
        isReconnecting = true
        let current = generation
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.generation == current else { return }
            action()
        }
    }
}
