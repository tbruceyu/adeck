import Darwin
import Foundation

// MARK: - Zero-ObjC-Bridge Wire Envelope Extractor & Background Decoder

/// Extracted top-level fields of an E2EE device-channel wire envelope with the
/// raw UTF-8 slice of `"data"` preserved intact so `agents.detail`,
/// `agents.history`, and `"agents"` snapshots never pay the 4-pass
/// `JSONSerialization.jsonObject -> isValidJSONObject -> JSONSerialization.data -> JSONDecoder`
/// tax on `@MainActor`.
struct RawWireEnvelope: Sendable {
    let type: String
    let id: String?
    let ok: Bool?
    let error: String?
    let topic: String?
    let dataSlice: Data?
}

/// Fast single-pass UTF-8 scanner for top-level JSON object fields in RFC 8259
/// wire envelopes. Uses `memchr` SIMD scanning across string literals and raw
/// pointer indexing so nested `{...}` and `[...]` payloads skip in microseconds
/// with zero `NSDictionary`/`NSArray` allocations.
enum RawJSONEnvelopeExtractor {
    static func extract(from data: Data) -> RawWireEnvelope? {
        data.withUnsafeBytes { rawBuffer -> RawWireEnvelope? in
            let count = rawBuffer.count
            guard count >= 2, let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }
            var idx = 0

            while idx < count {
                let b = base[idx]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { idx += 1 } else { break }
            }
            guard idx < count, base[idx] == 0x7B else { return nil } // '{'
            idx += 1

            var typeValue: String?
            var idValue: String?
            var okValue: Bool?
            var errorValue: String?
            var topicValue: String?
            var dataRange: Range<Int>?

            while idx < count {
                while idx < count {
                    let b = base[idx]
                    if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { idx += 1 } else { break }
                }
                guard idx < count else { return nil }
                if base[idx] == 0x7D { // '}'
                    idx += 1
                    break
                }
                guard base[idx] == 0x22 else { return nil } // '"'
                let keyStart = idx + 1
                guard let keyEnd = Self.findStringClosingQuote(base: base, count: count, afterOpenQuote: keyStart) else {
                    return nil
                }
                idx = keyEnd + 1

                while idx < count {
                    let b = base[idx]
                    if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { idx += 1 } else { break }
                }
                guard idx < count, base[idx] == 0x3A else { return nil } // ':'
                idx += 1

                while idx < count {
                    let b = base[idx]
                    if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { idx += 1 } else { break }
                }
                guard idx < count else { return nil }

                let valStart = idx
                let valEnd: Int
                let first = base[idx]
                if first == 0x7B || first == 0x5B { // '{' or '['
                    guard let end = Self.scanCompositeEnd(base: base, count: count, start: idx) else {
                        return nil
                    }
                    valEnd = end
                    idx = end
                } else if first == 0x22 { // '"'
                    guard let closeQuote = Self.findStringClosingQuote(base: base, count: count, afterOpenQuote: idx + 1) else {
                        return nil
                    }
                    valEnd = closeQuote + 1
                    idx = valEnd
                } else {
                    while idx < count {
                        let b = base[idx]
                        if b == 0x2C || b == 0x7D || b == 0x5D
                            || b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                            break
                        }
                        idx += 1
                    }
                    guard idx > valStart else { return nil }
                    valEnd = idx
                }

                let valLen = valEnd - valStart
                let keyLen = keyEnd - keyStart
                switch keyLen {
                case 2:
                    if base[keyStart] == 0x69, base[keyStart + 1] == 0x64 { // "id"
                        if valLen >= 2, base[valStart] == 0x22 {
                            idValue = Self.decodeJSONString(
                                data: data,
                                base: base,
                                start: valStart + 1,
                                end: valEnd - 1
                            )
                        }
                    } else if base[keyStart] == 0x6F, base[keyStart + 1] == 0x6B { // "ok"
                        if valLen == 4, base[valStart] == 0x74 {
                            okValue = true
                        } else if valLen == 5, base[valStart] == 0x66 {
                            okValue = false
                        }
                    }
                case 4:
                    if base[keyStart] == 0x74, base[keyStart + 1] == 0x79,
                       base[keyStart + 2] == 0x70, base[keyStart + 3] == 0x65 { // "type"
                        if valLen >= 2, base[valStart] == 0x22 {
                            typeValue = Self.decodeJSONString(
                                data: data,
                                base: base,
                                start: valStart + 1,
                                end: valEnd - 1
                            )
                        }
                    } else if base[keyStart] == 0x64, base[keyStart + 1] == 0x61,
                              base[keyStart + 2] == 0x74, base[keyStart + 3] == 0x61 { // "data"
                        let isNull = valLen == 4
                            && base[valStart] == 0x6E
                            && base[valStart + 1] == 0x75
                            && base[valStart + 2] == 0x6C
                            && base[valStart + 3] == 0x6C
                        if !isNull {
                            dataRange = valStart..<valEnd
                        }
                    }
                case 5:
                    if base[keyStart] == 0x74, base[keyStart + 1] == 0x6F,
                       base[keyStart + 2] == 0x70, base[keyStart + 3] == 0x69,
                       base[keyStart + 4] == 0x63 { // "topic"
                        if valLen >= 2, base[valStart] == 0x22 {
                            topicValue = Self.decodeJSONString(
                                data: data,
                                base: base,
                                start: valStart + 1,
                                end: valEnd - 1
                            )
                        }
                    } else if base[keyStart] == 0x65, base[keyStart + 1] == 0x72,
                              base[keyStart + 2] == 0x72, base[keyStart + 3] == 0x6F,
                              base[keyStart + 4] == 0x72 { // "error"
                        if valLen >= 2, base[valStart] == 0x22 {
                            errorValue = Self.decodeJSONString(
                                data: data,
                                base: base,
                                start: valStart + 1,
                                end: valEnd - 1
                            )
                        }
                    }
                default:
                    break
                }

                while idx < count {
                    let b = base[idx]
                    if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { idx += 1 } else { break }
                }
                if idx < count, base[idx] == 0x2C { // ','
                    idx += 1
                    continue
                }
                if idx < count, base[idx] == 0x7D { // '}'
                    idx += 1
                    break
                }
                return nil
            }

            guard let typeValue else { return nil }
            let slice: Data? = dataRange.map { data.subdata(in: $0) }
            return RawWireEnvelope(
                type: typeValue,
                id: idValue,
                ok: okValue,
                error: errorValue,
                topic: topicValue,
                dataSlice: slice
            )
        }
    }

    /// SIMD-accelerated search (`Darwin.memchr`) for the unescaped closing `"`
    /// of a JSON string literal starting at `afterOpenQuote`.
    @inline(__always)
    private static func findStringClosingQuote(
        base: UnsafePointer<UInt8>,
        count: Int,
        afterOpenQuote start: Int
    ) -> Int? {
        var p = start
        while p < count {
            guard let found = Darwin.memchr(base.advanced(by: p), 0x22, count - p) else {
                return nil
            }
            let quotePos = UnsafeRawPointer(found) - UnsafeRawPointer(base)
            var backslashes = 0
            var scan = quotePos - 1
            while scan >= start && base[scan] == 0x5C {
                backslashes += 1
                scan -= 1
            }
            if (backslashes & 1) == 0 {
                return quotePos
            }
            p = quotePos + 1
        }
        return nil
    }

    /// Scans a nested `{...}` or `[...]` JSON value using `memchr` to leap across
    /// string literals at hardware SIMD speed, returning the exclusive end index.
    private static func scanCompositeEnd(
        base: UnsafePointer<UInt8>,
        count: Int,
        start: Int
    ) -> Int? {
        var depth = 0
        var idx = start
        while idx < count {
            let b = base[idx]
            if b == 0x22 { // '"' -> jump straight over the entire string literal
                guard let closeQuote = findStringClosingQuote(base: base, count: count, afterOpenQuote: idx + 1) else {
                    return nil
                }
                idx = closeQuote + 1
                continue
            }
            if b == 0x7B || b == 0x5B {
                depth += 1
            } else if b == 0x7D || b == 0x5D {
                depth -= 1
                if depth == 0 {
                    return idx + 1
                }
            }
            idx += 1
        }
        return nil
    }

    private static func decodeJSONString(
        data: Data,
        base: UnsafePointer<UInt8>,
        start: Int,
        end: Int
    ) -> String? {
        let len = end - start
        if len == 0 { return "" }
        if Darwin.memchr(base.advanced(by: start), 0x5C, len) == nil {
            return String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: len), as: UTF8.self)
        }
        let slice = data.subdata(in: (start - 1)..<(end + 1))
        return try? JSONDecoder().decode(String.self, from: slice)
    }
}

/// Decodes large JSON payloads (e.g. `agents.detail`, `agents.history`, `"agents"`
/// snapshots) off `@MainActor` on the cooperative thread pool.
enum RemoteBackgroundJSONDecoder {
    private static let offloadThresholdBytes = 4_096

    static func decode<T: Decodable & Sendable>(
        _ type: T.Type,
        from data: Data
    ) async throws -> T {
        if data.count < offloadThresholdBytes {
            return try JSONDecoder().decode(T.self, from: data)
        }
        return try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode(T.self, from: data)
        }.value
    }
}

/// Device-level multiplexed end-to-end encrypted WebRTC P2P (`e2ee_p2p_v2`,
/// `"adeck-device-v1"`) with automatic opaque WebSocket Splice Relay fallback
/// (`e2ee_splice_v2`) connecting iOS directly to a unified `AdeckDaemon` or
/// macOS `Adeck.app` host (`device_e2ee_v2`).
///
/// Supports RPC requests (`rpc_request` / `rpc_response`), real-time encrypted
/// topic subscriptions (`agents`, `bots`, `terminals`, `providers`), and
/// interactive terminal frames over a single peer session negotiated via
/// `connect_device`.
@MainActor
final class MobileDevicePeerSession: ObservableObject {
    enum State: Equatable, Sendable {
        case disconnected
        case connecting
        case connected
    }

    enum ConnectionStage: Equatable, Sendable {
        case idle
        case connectingControl
        case negotiatingP2P
        case negotiatingRelay
        case handshakingE2EE
        case connected
        case reconnecting

        var localizedDescription: String {
            switch self {
            case .idle:
                return String(localized: "Disconnected")
            case .connectingControl:
                return String(localized: "Connecting to remote host…")
            case .negotiatingP2P:
                return String(localized: "Establishing direct link…")
            case .negotiatingRelay:
                return String(localized: "Connecting via encrypted relay…")
            case .handshakingE2EE:
                return String(localized: "Verifying encryption…")
            case .connected:
                return String(localized: "Connected")
            case .reconnecting:
                return String(localized: "Reconnecting…")
            }
        }
    }

    enum Transport: String, Equatable, Sendable {
        case none = ""
        case p2p = "p2p"
        case wsRelay = "ws_relay"
    }

    @Published private(set) var state: State = .disconnected
    @Published private(set) var stage: ConnectionStage = .idle
    @Published private(set) var transport: Transport = .none
    @Published private(set) var error: String?
    @Published private(set) var deviceID: String?
    @Published private(set) var hostKeyFingerprint: String?
    @Published private(set) var hostKeyMismatch: RemoteHostKeyMismatchInfo?
    @Published private(set) var isP2PCircuitOpen = false

    var modeProvider: (() -> String)?
    var onEvent: ((String, Any) -> Void)?
    var onRawEvent: ((String, Data) -> Void)?
    var hasLegacyEventListener: ((String) -> Bool)?
    var onTerminalFrame: (([String: Any]) -> Void)?
    var onStateChange: (() -> Void)?
    var onUnauthorized: ((String) -> Void)?

    private static let reconnectDelaysSeconds: [Double] = [0.8, 1.8, 3.5, 7, 12]
    private static let offlineReconnectDelaySeconds: Double = 15
    private static let connectDeadlineSeconds: TimeInterval = 14
    private static let relayDeadlineSeconds: TimeInterval = 10
    private static let p2pCircuitThreshold = 2
    private static let p2pCircuitDurationSeconds: TimeInterval = 600
    private static let p2pShortLivedThresholdSeconds: TimeInterval = 15
    private static let dataPlaneKeepaliveSeconds = 25
    private static let dataPlaneIdleSkipSeconds: TimeInterval = 15

    private let socket = RemoteSocket()
    private let splice = RemoteE2EESpliceClientChannel()
    private var peer: RemotePeer?
    private var currentAPI: RemoteAPI?
    private var desiredDeviceID: String?
    private var hostPublicKeyBase64: String?
    private var connectionID: String?
    private var generation = UUID()
    private var usedMode = "auto"
    private var relayRequested = false
    private var retryCount = 0
    private var attemptStartedAt = Date.distantPast
    private var connectedAt = Date.distantPast
    private var consecutiveP2PFailures = 0
    private var p2pCircuitOpenUntil = Date.distantPast
    private var lastNetworkSignature = ""
    private var hostConfirmedDevicePing = false
    private var lastDataPlanePongAt = Date.distantPast
    private var lastDataPlaneActivityAt = Date.distantPast
    private var fallbackTask: Task<Void, Never>?
    private var connectDeadlineTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var dataPlaneKeepaliveTask: Task<Void, Never>?
    private var dataPlaneProbeTask: Task<Void, Never>?
    private var pendingRPCs: [String: CheckedContinuation<Data, Error>] = [:]
    private var connectWaiters: [(id: UUID, deviceID: String, cont: CheckedContinuation<Void, Error>)] = []
    private var subscribedTopics: Set<String> = []

    /// Exposed for unit testing & diagnostics.
    var currentConnectDeadlineSeconds: TimeInterval = MobileDevicePeerSession.connectDeadlineSeconds
    var currentRelayDeadlineSeconds: TimeInterval = MobileDevicePeerSession.relayDeadlineSeconds

    func connect(api: RemoteAPI, deviceID: String, mode: String? = nil) {
        let resolvedMode = mode ?? modeProvider?() ?? "auto"
        if desiredDeviceID == deviceID,
           currentAPI === api,
           (state == .connected || state == .connecting) {
            return
        }
        teardownActiveTransport(error: RemoteAPIError(code: "device_switched", status: 0))
        reconnectTask?.cancel()
        reconnectTask = nil
        retryCount = 0
        self.currentAPI = api
        self.desiredDeviceID = deviceID
        self.deviceID = deviceID
        self.usedMode = resolvedMode
        self.hostKeyFingerprint = nil
        self.hostKeyMismatch = nil
        self.error = nil
        openAttempt()
    }

    func disconnect() {
        desiredDeviceID = nil
        currentAPI = nil
        retryCount = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        teardownActiveTransport(error: RemoteAPIError(code: "disconnected", status: 0))
        rejectConnectWaiters(with: RemoteAPIError(code: "disconnected", status: 0))
        deviceID = nil
        hostKeyFingerprint = nil
        hostKeyMismatch = nil
        error = nil
        updateState(.disconnected, transport: .none, stage: .idle)
    }

    /// Tears down any active or wedged connection attempt, resets the P2P circuit
    /// breaker, shared URLSession pool, and retry backoff, and starts a clean attempt immediately.
    func forceReconnect() {
        guard desiredDeviceID != nil, currentAPI != nil, hostKeyMismatch == nil else { return }
        resetP2PCircuit()
        reconnectTask?.cancel()
        reconnectTask = nil
        retryCount = 0
        error = nil
        teardownActiveTransport(error: RemoteAPIError(code: "reconnecting", status: 0))
        RemoteTransport.resetSession()
        openAttempt()
    }

    /// Applies a user transport-mode switch (`"auto"` <-> `"relay"`) immediately
    /// without leaving the active device stuck on the prior transport.
    func reconnectForModeChange(mode: String) {
        usedMode = mode
        guard desiredDeviceID != nil, currentAPI != nil, hostKeyMismatch == nil else { return }
        forceReconnect()
    }

    /// Called when the iOS network path interface changes (e.g. Wi-Fi <-> 5G) or
    /// recovers from an offline/unsatisfied outage (`recoveredFromOutage == true`,
    /// even when returning to the same interface). Resets the P2P circuit breaker
    /// and probes or reconnects immediately.
    func handleNetworkPathChanged(signature: String, recoveredFromOutage: Bool = false) {
        let changed = !signature.isEmpty && signature != lastNetworkSignature
        if changed {
            lastNetworkSignature = signature
        }
        let shouldReset = changed || recoveredFromOutage
        if shouldReset {
            resetP2PCircuit()
        }
        guard desiredDeviceID != nil, currentAPI != nil, hostKeyMismatch == nil else { return }
        switch state {
        case .connected:
            if shouldReset {
                // Rebind or verify promptly on Wi-Fi <-> Cellular handoff or post-outage recovery.
                probeDataPlaneNow(timeout: 2.0)
                if socket.isOpen {
                    socket.probeNow(timeout: 2.0)
                }
            }
        case .connecting:
            if shouldReset || Date().timeIntervalSince(attemptStartedAt) >= 1.5 {
                forceReconnect()
            }
        case .disconnected:
            reconnectTask?.cancel()
            reconnectTask = nil
            retryCount = 0
            if shouldReset {
                RemoteTransport.resetSession()
            }
            openAttempt()
        }
    }

    func probeNow() {
        guard desiredDeviceID != nil, hostKeyMismatch == nil else { return }
        switch state {
        case .connected:
            if socket.isOpen {
                socket.probeNow(timeout: 2.5)
            }
            probeDataPlaneNow(timeout: 2.5)
        case .connecting:
            // Break out of any stalled `.connecting` attempt (e.g. dropped `relay_ready`
            // after foreground resume) instead of ignoring it forever.
            if Date().timeIntervalSince(attemptStartedAt) >= 2.5 {
                forceReconnect()
            }
        case .disconnected:
            reconnectTask?.cancel()
            reconnectTask = nil
            retryCount = 0
            openAttempt()
        }
    }

    /// Probes the active data plane (encrypted P2P DataChannel or Splice WS) to detect
    /// silently dead cellular NAT bindings even when the control socket still receives pongs.
    /// Succeeds if either a `pong` or any encrypted payload arrives within `timeout` so
    /// active session downloads never trigger false disconnects.
    func probeDataPlaneNow(timeout: TimeInterval = 4.0) {
        guard state == .connected else { return }
        if !hostConfirmedDevicePing {
            if transport == .wsRelay {
                splice.probeNow(timeout: timeout)
            } else if transport == .p2p {
                let ts = Int64(Date().timeIntervalSince1970 * 1000)
                if !sendEnvelope(["type": "ping", "ts": ts]) {
                    handleSessionDrop("network")
                }
            }
            return
        }
        let baselinePong = lastDataPlanePongAt
        let baselineActivity = lastDataPlaneActivityAt
        let current = generation
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        guard sendEnvelope(["type": "ping", "ts": ts]) else {
            handleSessionDrop("network")
            return
        }
        dataPlaneProbeTask?.cancel()
        let nanos = UInt64(max(0.5, timeout) * 1_000_000_000)
        dataPlaneProbeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self,
                  self.generation == current,
                  self.state == .connected else { return }
            if self.lastDataPlanePongAt <= baselinePong
                && self.lastDataPlaneActivityAt <= baselineActivity {
                self.handleSessionDrop("data_plane_timeout")
            }
        }
    }

    /// Records a P2P failure on the current network interface and opens the 10-minute
    /// cellular/NAT circuit breaker once consecutive failures reach the threshold.
    func recordP2PFailure(now: Date = Date()) {
        consecutiveP2PFailures += 1
        if consecutiveP2PFailures >= Self.p2pCircuitThreshold {
            p2pCircuitOpenUntil = now.addingTimeInterval(Self.p2pCircuitDurationSeconds)
            updateCircuitPublishedFlag(now: now)
        }
    }

    func resetP2PCircuit() {
        consecutiveP2PFailures = 0
        p2pCircuitOpenUntil = .distantPast
        updateCircuitPublishedFlag()
    }

    private func isP2PCircuitActive(now: Date = Date()) -> Bool {
        let active = now < p2pCircuitOpenUntil
        if isP2PCircuitOpen != active {
            isP2PCircuitOpen = active
        }
        return active
    }

    private func updateCircuitPublishedFlag(now: Date = Date()) {
        let active = now < p2pCircuitOpenUntil
        if isP2PCircuitOpen != active {
            isP2PCircuitOpen = active
            onStateChange?()
        }
    }

    func trustUpdatedHostKeyAndReconnect() {
        guard let mismatch = hostKeyMismatch else { return }
        RemoteHostKeyPinStore.commitPin(
            serverOrigin: mismatch.serverOrigin,
            deviceID: mismatch.deviceID,
            publicKeyBase64: mismatch.receivedPublicKeyBase64
        )
        let targetDeviceID = desiredDeviceID ?? mismatch.deviceID
        let api = currentAPI
        hostKeyMismatch = nil
        error = nil
        retryCount = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        teardownActiveTransport(error: RemoteAPIError(code: "reconnecting", status: 0))
        desiredDeviceID = targetDeviceID
        deviceID = targetDeviceID
        if api != nil {
            openAttempt()
        } else {
            onStateChange?()
        }
    }

    func subscribe(topics: [String]) {
        guard !topics.isEmpty else { return }
        subscribedTopics.formUnion(topics)
        guard state == .connected else { return }
        _ = sendEnvelope(["type": "subscribe", "topics": topics])
    }

    func unsubscribe(topics: [String]) {
        guard !topics.isEmpty else { return }
        subscribedTopics.subtract(topics)
        guard state == .connected else { return }
        _ = sendEnvelope(["type": "unsubscribe", "topics": topics])
    }

    func waitUntilConnected(deviceID targetDeviceID: String, timeout: TimeInterval = 8.0) async throws {
        if let _ = hostKeyMismatch, deviceID == targetDeviceID {
            throw RemoteAPIError(code: "host_key_mismatch", status: 0)
        }
        if state == .connected && deviceID == targetDeviceID {
            return
        }
        if desiredDeviceID == targetDeviceID, state == .disconnected, hostKeyMismatch == nil, currentAPI != nil {
            reconnectTask?.cancel()
            reconnectTask = nil
            openAttempt()
        }
        let waiterID = UUID()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if state == .connected && deviceID == targetDeviceID {
                continuation.resume()
                return
            }
            connectWaiters.append((id: waiterID, deviceID: targetDeviceID, cont: continuation))
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0.5, timeout) * 1_000_000_000))
                guard let self else { return }
                if let idx = self.connectWaiters.firstIndex(where: { $0.id == waiterID }) {
                    let removed = self.connectWaiters.remove(at: idx)
                    removed.cont.resume(throwing: RemoteAPIError(code: "timeout", status: 504))
                }
            }
        }
    }

    /// Executes an encrypted device RPC and returns raw JSON bytes of the
    /// unwrapped `data` field from `rpc_response`.
    func callData(method: String, params: [String: Any] = [:], timeoutSeconds: Int = 20) async throws -> Data {
        guard let targetDeviceID = desiredDeviceID ?? deviceID else {
            throw RemoteAPIError(code: "disconnected", status: 0)
        }
        try await waitUntilConnected(deviceID: targetDeviceID)
        guard state == .connected else {
            throw RemoteAPIError(code: "disconnected", status: 0)
        }
        let reqID = UUID().uuidString.lowercased()
        return try await withCheckedThrowingContinuation { continuation in
            pendingRPCs[reqID] = continuation
            let sent = sendEnvelope([
                "type": "rpc_request",
                "id": reqID,
                "method": method,
                "params": params,
            ])
            if !sent {
                pendingRPCs.removeValue(forKey: reqID)
                continuation.resume(throwing: RemoteAPIError(code: "network", status: 0))
                return
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                guard let self, let timedOut = self.pendingRPCs.removeValue(forKey: reqID) else { return }
                timedOut.resume(throwing: RemoteAPIError(code: "timeout", status: 504))
                // Treat an RPC timeout on a supposedly `.connected` channel as a strong
                // signal of a silently dead data plane (zombie green badge) and probe immediately.
                if self.state == .connected {
                    self.probeDataPlaneNow(timeout: 2.5)
                    if self.socket.isOpen {
                        self.socket.probeNow(timeout: 2.5)
                    }
                }
            }
        }
    }

    func callDecodable<T: Decodable>(method: String, params: [String: Any] = [:]) async throws -> T {
        let data = try await callData(method: method, params: params)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func call(method: String, params: [String: Any] = [:]) async throws -> Data {
        try await callData(method: method, params: params)
    }

    func callJSON(method: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        let data = try await callData(method: method, params: params)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RemoteAPIError(code: "invalid_response", status: 502)
        }
        return object
    }

    @discardableResult
    func attachTerminal(terminalID: String, providerID: String? = nil) -> Bool {
        var payload: [String: Any] = ["type": "terminal_attach", "terminal_id": terminalID]
        if let providerID { payload["provider_id"] = providerID }
        return sendEnvelope(payload)
    }

    @discardableResult
    func detachTerminal() -> Bool {
        sendEnvelope(["type": "terminal_detach"])
    }

    @discardableResult
    func sendTerminalPayload(_ payload: [String: Any]) -> Bool {
        sendEnvelope(payload)
    }

    private func openAttempt() {
        guard let api = currentAPI, let targetID = desiredDeviceID else { return }
        usedMode = modeProvider?() ?? usedMode
        generation = UUID()
        let current = generation
        attemptStartedAt = Date()
        connectedAt = .distantPast
        connectionID = nil
        hostPublicKeyBase64 = nil
        relayRequested = false
        hostConfirmedDevicePing = false
        lastDataPlanePongAt = .distantPast
        lastDataPlaneActivityAt = .distantPast
        fallbackTask?.cancel()
        fallbackTask = nil
        connectDeadlineTask?.cancel()
        connectDeadlineTask = nil
        dataPlaneKeepaliveTask?.cancel()
        dataPlaneKeepaliveTask = nil
        dataPlaneProbeTask?.cancel()
        dataPlaneProbeTask = nil
        peer?.close()
        peer = nil
        splice.close()
        updateState(.connecting, transport: .none, stage: retryCount > 0 ? .reconnecting : .connectingControl)
        armConnectDeadline(generation: current, seconds: currentConnectDeadlineSeconds)

        socket.onMessage = { [weak self] msg in
            guard let self, self.generation == current else { return }
            self.handleSocketMessage(msg)
        }
        socket.onClose = { [weak self] _ in
            guard let self, self.generation == current else { return }
            guard self.hostKeyMismatch == nil else { return }
            self.handleSessionDrop("network")
        }
        socket.open(api: api, role: "mobile")
        socket.send([
            "type": "connect_device",
            "device_id": targetID,
            "mode": usedMode,
        ])
    }

    private func armConnectDeadline(generation current: UUID, seconds: TimeInterval) {
        connectDeadlineTask?.cancel()
        let nanos = UInt64(max(0.5, seconds) * 1_000_000_000)
        connectDeadlineTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self,
                  self.generation == current,
                  self.state != .connected,
                  self.hostKeyMismatch == nil else { return }
            self.handleSessionDrop("connect_timeout")
        }
    }

    private func teardownActiveTransport(error: Error) {
        generation = UUID()
        fallbackTask?.cancel()
        fallbackTask = nil
        connectDeadlineTask?.cancel()
        connectDeadlineTask = nil
        dataPlaneKeepaliveTask?.cancel()
        dataPlaneKeepaliveTask = nil
        dataPlaneProbeTask?.cancel()
        dataPlaneProbeTask = nil
        if let cid = connectionID {
            socket.send(["type": "detach", "connection_id": cid])
        }
        connectionID = nil
        hostPublicKeyBase64 = nil
        relayRequested = false
        hostConfirmedDevicePing = false
        splice.close()
        peer?.close()
        peer = nil
        socket.close()
        let pending = pendingRPCs
        pendingRPCs.removeAll()
        for (_, cont) in pending {
            cont.resume(throwing: error)
        }
    }

    private func rejectConnectWaiters(with error: Error) {
        let waiters = connectWaiters
        connectWaiters.removeAll()
        for waiter in waiters {
            waiter.cont.resume(throwing: error)
        }
    }

    @discardableResult
    private func sendEnvelope(_ payload: [String: Any]) -> Bool {
        switch transport {
        case .p2p:
            guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return false }
            return peer?.send(data) ?? false
        case .wsRelay:
            return splice.sendJSON(payload)
        case .none:
            return false
        }
    }

    private func updateFingerprint(from base64: String?) {
        guard let base64, !base64.isEmpty,
              let raw = try? RemoteE2EECrypto.decodePublicKeyBase64(base64) else { return }
        hostKeyFingerprint = RemoteE2EECrypto.shortFingerprint(publicKey: raw)
    }

    private func updateState(
        _ nextState: State,
        transport nextTransport: Transport,
        stage nextStage: ConnectionStage? = nil
    ) {
        let resolvedStage: ConnectionStage
        if let nextStage {
            resolvedStage = nextStage
        } else {
            switch nextState {
            case .connected: resolvedStage = .connected
            case .connecting: resolvedStage = .connectingControl
            case .disconnected: resolvedStage = .idle
            }
        }
        let changed = state != nextState || transport != nextTransport || stage != resolvedStage
        state = nextState
        transport = nextTransport
        stage = resolvedStage
        if changed {
            onStateChange?()
        }
    }

    private func handleSocketMessage(_ object: [String: Any]) {
        switch object["type"] as? String {
        case "device_connected":
            guard let cid = object["connection_id"] as? String else { return }
            connectionID = cid
            if let pub = object["host_public_key_b64"] as? String, !pub.isEmpty {
                hostPublicKeyBase64 = pub
                updateFingerprint(from: pub)
            }
            if usedMode == "relay"
                || isP2PCircuitActive()
                || RemoteE2EEP2PClientCodec.hostLacksP2PE2EECapability(object) {
                requestRelay()
                return
            }
            guard let api = currentAPI,
                  let devID = desiredDeviceID,
                  let pub = hostPublicKeyBase64, !pub.isEmpty else {
                handleSessionDrop("e2ee_required")
                return
            }
            updateState(.connecting, transport: .none, stage: .negotiatingP2P)
            peer?.close()
            let iceServers = object["ice_servers"] as? [String] ?? []
            let created = RemotePeer(
                servers: iceServers,
                initiator: true,
                channelLabel: "adeck-device-v1",
                e2ee: .init(
                    serverOrigin: api.baseURL.absoluteString,
                    deviceID: devID,
                    connectionID: cid,
                    advertisedHostPublicKeyBase64: pub
                )
            )
            peer = created
            let current = generation
            created.onSignal = { [weak self] signal in
                guard let self, self.generation == current else { return }
                self.socket.send(["type": "signal", "connection_id": cid, "signal": signal])
            }
            created.onTransportOpen = { [weak self] in
                guard let self, self.generation == current else { return }
                self.fallbackTask?.cancel()
                self.fallbackTask = nil
                self.updateState(.connecting, transport: .none, stage: .handshakingE2EE)
            }
            created.onOpen = { [weak self] in
                guard let self, self.generation == current, !self.relayRequested else { return }
                self.fallbackTask?.cancel()
                self.fallbackTask = nil
                self.consecutiveP2PFailures = 0
                self.markReady(transport: .p2p)
            }
            created.onData = { [weak self] data in
                guard let self, self.generation == current else { return }
                self.ingestRawPacket(data)
            }
            created.onHostKeyMismatch = { [weak self] info in
                guard let self, self.generation == current else { return }
                self.handleHostKeyMismatch(info)
            }
            created.onFailure = { [weak self] in
                guard let self, self.generation == current, self.hostKeyMismatch == nil else { return }
                if self.state == .connected {
                    // P2P dropped after establishing (e.g. SCTP ErrChunk or 5G NAT rebind).
                    if Date().timeIntervalSince(self.connectedAt) < Self.p2pShortLivedThresholdSeconds {
                        self.recordP2PFailure()
                    }
                    self.handleSessionDrop("p2p_dropped")
                } else {
                    self.recordP2PFailure()
                    self.requestRelay()
                }
            }
            fallbackTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(2200))
                guard !Task.isCancelled, let self,
                      self.generation == current,
                      self.state != .connected,
                      self.hostKeyMismatch == nil else { return }
                self.recordP2PFailure()
                self.requestRelay()
            }
            created.offer()
        case "signal":
            if !relayRequested, let sig = object["signal"] as? [String: Any] {
                peer?.signal(sig)
            }
        case "relay_ready":
            guard let api = currentAPI,
                  let devID = desiredDeviceID,
                  let cid = connectionID,
                  let relayPath = object["relay_path"] as? String,
                  let ticket = object["ticket"] as? String else {
                handleSessionDrop("network")
                return
            }
            if let pub = object["host_public_key_b64"] as? String, !pub.isEmpty {
                hostPublicKeyBase64 = pub
                updateFingerprint(from: pub)
            }
            fallbackTask?.cancel()
            fallbackTask = nil
            peer?.close()
            peer = nil
            relayRequested = true
            updateState(.connecting, transport: .none, stage: .handshakingE2EE)
            let current = generation
            armConnectDeadline(generation: current, seconds: currentRelayDeadlineSeconds)
            splice.onHostKeyMismatch = { [weak self] info in
                guard let self, self.generation == current else { return }
                self.handleHostKeyMismatch(info)
            }
            splice.onReady = { [weak self] in
                guard let self, self.generation == current else { return }
                self.markReady(transport: .wsRelay)
            }
            splice.onRawTextMessage = { [weak self] data in
                guard let self, self.generation == current else { return }
                self.ingestRawPacket(data)
            }
            splice.onJSONMessage = { [weak self] payload in
                guard let self, self.generation == current else { return }
                self.ingestEnvelope(payload)
            }
            splice.onBinaryMessage = { [weak self] data in
                guard let self, self.generation == current else { return }
                self.ingestRawPacket(data)
            }
            splice.onClose = { [weak self] code in
                guard let self, self.generation == current else { return }
                if ["session_revoked", "account_disabled", "unauthorized"].contains(code) {
                    self.disconnect()
                    self.onUnauthorized?(code)
                    return
                }
                guard self.hostKeyMismatch == nil else { return }
                self.handleSessionDrop(code)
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
            handleSessionDrop("disconnected")
        case "error":
            let code = object["code"] as? String ?? "network"
            if ["session_revoked", "account_disabled", "unauthorized"].contains(code) {
                disconnect()
                onUnauthorized?(code)
            } else {
                handleSessionDrop(code)
            }
        default:
            break
        }
    }

    private func requestRelay() {
        guard let cid = connectionID, !relayRequested, hostKeyMismatch == nil else { return }
        relayRequested = true
        fallbackTask?.cancel()
        fallbackTask = nil
        peer?.close()
        peer = nil
        updateState(.connecting, transport: .none, stage: .negotiatingRelay)
        armConnectDeadline(generation: generation, seconds: currentRelayDeadlineSeconds)
        var req: [String: Any] = ["type": "relay", "connection_id": cid]
        if let api = currentAPI, let devID = desiredDeviceID, let pub = hostPublicKeyBase64, !pub.isEmpty {
            do {
                req["e2ee_hello"] = try splice.prepareHello(
                    serverOrigin: api.baseURL.absoluteString,
                    deviceID: devID,
                    connectionID: cid,
                    advertisedHostPublicKeyBase64: pub
                )
            } catch RemoteE2EEClientError.hostKeyMismatch(let pinnedFP, let receivedFP) {
                handleHostKeyMismatch(RemoteHostKeyMismatchInfo(
                    serverOrigin: api.baseURL.absoluteString,
                    deviceID: devID,
                    pinnedFingerprint: pinnedFP,
                    receivedFingerprint: receivedFP,
                    receivedPublicKeyBase64: pub
                ))
                return
            } catch {}
        }
        socket.send(req)
    }

    private func markReady(transport nextTransport: Transport) {
        retryCount = 0
        connectedAt = Date()
        lastDataPlaneActivityAt = connectedAt
        connectDeadlineTask?.cancel()
        connectDeadlineTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        error = nil
        hostKeyMismatch = nil
        updateFingerprint(from: hostPublicKeyBase64)
        updateState(.connected, transport: nextTransport, stage: .connected)
        flushSubscriptions()
        startDataPlaneKeepalive(generation: generation)

        let readyDeviceID = desiredDeviceID
        var remaining: [(id: UUID, deviceID: String, cont: CheckedContinuation<Void, Error>)] = []
        for waiter in connectWaiters {
            if waiter.deviceID == readyDeviceID {
                waiter.cont.resume()
            } else {
                remaining.append(waiter)
            }
        }
        connectWaiters = remaining
    }

    private func startDataPlaneKeepalive(generation current: UUID) {
        dataPlaneKeepaliveTask?.cancel()
        dataPlaneKeepaliveTask = Task { [weak self] in
            // Defer capability-discovery ping briefly so initial `subscribe` flushes first;
            // updated hosts reply `pong` to unlock active data-plane liveness checks.
            try? await Task.sleep(for: .seconds(2.0))
            guard !Task.isCancelled, let self,
                  self.generation == current,
                  self.state == .connected else { return }
            _ = self.sendEnvelope(["type": "ping", "ts": Int64(Date().timeIntervalSince1970 * 1000)])
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.dataPlaneKeepaliveSeconds))
                guard !Task.isCancelled,
                      self.generation == current,
                      self.state == .connected else { return }
                // Skip probing when real data-plane traffic arrived recently.
                if Date().timeIntervalSince(self.lastDataPlaneActivityAt) < Self.dataPlaneIdleSkipSeconds {
                    continue
                }
                if self.hostConfirmedDevicePing {
                    self.probeDataPlaneNow(timeout: 8.0)
                } else if self.transport == .wsRelay {
                    self.splice.probeNow(timeout: 8.0)
                }
            }
        }
    }

    private func handleHostKeyMismatch(_ info: RemoteHostKeyMismatchInfo) {
        reconnectTask?.cancel()
        reconnectTask = nil
        teardownActiveTransport(error: RemoteAPIError(code: "host_key_mismatch", status: 0))
        rejectConnectWaiters(with: RemoteAPIError(code: "host_key_mismatch", status: 0))
        hostKeyMismatch = info
        error = RemoteAPIError(code: "host_key_mismatch", status: 0).localizedDescription
        updateState(.disconnected, transport: .none, stage: .idle)
        onStateChange?()
    }

    private func handleSessionDrop(_ code: String) {
        guard hostKeyMismatch == nil else { return }
        let apiErr = RemoteAPIError(code: code, status: 0)
        teardownActiveTransport(error: apiErr)
        error = code == "disconnected" ? nil : apiErr.localizedDescription
        updateState(.disconnected, transport: .none, stage: desiredDeviceID != nil ? .reconnecting : .idle)
        guard desiredDeviceID != nil, currentAPI != nil else {
            rejectConnectWaiters(with: apiErr)
            return
        }
        scheduleReconnect(code: code)
    }

    private func scheduleReconnect(code: String = "network") {
        guard desiredDeviceID != nil, hostKeyMismatch == nil, reconnectTask == nil else { return }
        let baseDelay: Double
        if code == "device_offline" {
            baseDelay = Self.offlineReconnectDelaySeconds
        } else {
            baseDelay = Self.reconnectDelaysSeconds[min(retryCount, Self.reconnectDelaysSeconds.count - 1)]
        }
        let jitter = Double.random(in: 0.85...1.15)
        let delay = max(0.3, baseDelay * jitter)
        retryCount += 1
        let shouldResetTransport = code != "device_offline" && retryCount >= 2
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self,
                  self.desiredDeviceID != nil,
                  self.hostKeyMismatch == nil else { return }
            self.reconnectTask = nil
            if shouldResetTransport {
                RemoteTransport.resetSession()
            }
            self.openAttempt()
        }
    }

    private func flushSubscriptions() {
        guard !subscribedTopics.isEmpty else { return }
        _ = sendEnvelope(["type": "subscribe", "topics": Array(subscribedTopics).sorted()])
    }

    private func ingestRawPacket(_ rawData: Data) {
        if let envelope = RawJSONEnvelopeExtractor.extract(from: rawData) {
            switch envelope.type {
            case "pong":
                lastDataPlaneActivityAt = Date()
                hostConfirmedDevicePing = true
                lastDataPlanePongAt = Date()
                dataPlaneProbeTask?.cancel()
                dataPlaneProbeTask = nil
                return
            case "rpc_response":
                lastDataPlaneActivityAt = Date()
                guard let id = envelope.id,
                      let cont = pendingRPCs.removeValue(forKey: id) else { return }
                if envelope.ok == true {
                    cont.resume(returning: envelope.dataSlice ?? Data("{}".utf8))
                } else {
                    let code = envelope.error ?? "rpc_failed"
                    cont.resume(throwing: RemoteAPIError(code: code, status: 500))
                }
                return
            case "event":
                lastDataPlaneActivityAt = Date()
                guard let topic = envelope.topic, let dataSlice = envelope.dataSlice else { return }
                onRawEvent?(topic, dataSlice)
                if hasLegacyEventListener?(topic) ?? true,
                   let obj = try? JSONSerialization.jsonObject(with: dataSlice) {
                    onEvent?(topic, obj)
                }
                return
            default:
                break
            }
        }
        if let packet = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] {
            ingestEnvelope(packet)
        }
    }

    private func ingestEnvelope(_ packet: [String: Any]) {
        lastDataPlaneActivityAt = Date()
        guard let kind = packet["type"] as? String else { return }
        switch kind {
        case "pong":
            hostConfirmedDevicePing = true
            lastDataPlanePongAt = Date()
            dataPlaneProbeTask?.cancel()
            dataPlaneProbeTask = nil
        case "rpc_response":
            guard let id = packet["id"] as? String,
                  let cont = pendingRPCs.removeValue(forKey: id) else { return }
            if packet["ok"] as? Bool == true {
                let dataValue = packet["data"]
                if let dataValue, !(dataValue is NSNull),
                   JSONSerialization.isValidJSONObject(dataValue),
                   let encoded = try? JSONSerialization.data(withJSONObject: dataValue) {
                    cont.resume(returning: encoded)
                } else {
                    cont.resume(returning: Data("{}".utf8))
                }
            } else {
                let code = packet["error"] as? String ?? "rpc_failed"
                cont.resume(throwing: RemoteAPIError(code: code, status: 500))
            }
        case "event":
            if let topic = packet["topic"] as? String, let data = packet["data"] {
                onEvent?(topic, data)
            }
        case "snapshot", "delta", "resumed", "ended", "ack", "error":
            onTerminalFrame?(packet)
        default:
            break
        }
    }
}

/// Account-scoped coordinator maintaining the active `device_e2ee_v2` encrypted
/// Device Channel for the selected online Mac, multiplexing `"agents"` / `"bots"`
/// / `"terminals"` topic subscriptions and device RPCs across observers and views.
@MainActor
final class MobileDeviceChannelManager: ObservableObject {
    @Published private(set) var activeDeviceID: String?
    @Published private(set) var state: MobileDevicePeerSession.State = .disconnected
    @Published private(set) var stage: MobileDevicePeerSession.ConnectionStage = .idle
    @Published private(set) var transport: MobileDevicePeerSession.Transport = .none
    @Published private(set) var hostKeyFingerprint: String?
    @Published private(set) var hostKeyMismatch: RemoteHostKeyMismatchInfo?
    @Published private(set) var error: String?
    @Published private(set) var isP2PCircuitOpen = false

    var modeProvider: (() -> String)? {
        didSet { session.modeProvider = modeProvider }
    }
    var onUnauthorized: ((String) -> Void)? {
        didSet { session.onUnauthorized = onUnauthorized }
    }

    private let session = MobileDevicePeerSession()
    private var devicesByID: [String: RemoteDevice] = [:]
    private var currentAPI: RemoteAPI?
    private var topicListeners: [String: [UUID: (Any) -> Void]] = [:]
    private var rawTopicListeners: [String: [UUID: (Data) -> Void]] = [:]
    private var stateListeners: [UUID: () -> Void] = [:]

    init() {
        session.hasLegacyEventListener = { [weak self] topic in
            guard let self else { return false }
            return !(self.topicListeners[topic]?.isEmpty ?? true)
        }
        session.onRawEvent = { [weak self] topic, rawData in
            guard let self, let listeners = self.rawTopicListeners[topic] else { return }
            for handler in listeners.values {
                handler(rawData)
            }
        }
        session.onEvent = { [weak self] topic, data in
            guard let self, let listeners = self.topicListeners[topic] else { return }
            for handler in listeners.values {
                handler(data)
            }
        }
        session.onStateChange = { [weak self] in
            self?.syncPublishedState()
        }
    }

    func isEncrypted(for deviceID: String) -> Bool {
        activeDeviceID == deviceID && state == .connected && transport != .none
    }

    func supportsEncryptedChannel(deviceID: String) -> Bool {
        if let device = devicesByID[deviceID] {
            return device.supportsEncryptedDeviceChannel
        }
        return activeDeviceID == deviceID && (state == .connected || state == .connecting)
    }

    func updateDevices(_ devices: [RemoteDevice], selectedDeviceID: String?, api: RemoteAPI?) {
        currentAPI = api
        devicesByID = Dictionary(uniqueKeysWithValues: devices.map { ($0.id, $0) })
        guard let api,
              let selectedDeviceID,
              let selected = devicesByID[selectedDeviceID],
              selected.supportsEncryptedDeviceChannel else {
            if activeDeviceID != nil || state != .disconnected {
                session.disconnect()
                syncPublishedState()
            }
            return
        }
        session.connect(api: api, deviceID: selectedDeviceID)
        syncPublishedState()
    }

    func ensureConnected(deviceID: String, api: RemoteAPI) {
        currentAPI = api
        guard supportsEncryptedChannel(deviceID: deviceID) else { return }
        session.connect(api: api, deviceID: deviceID)
        syncPublishedState()
    }

    func disconnect() {
        session.disconnect()
        syncPublishedState()
    }

    func probeNow() {
        session.probeNow()
    }

    func forceReconnect() {
        session.forceReconnect()
        syncPublishedState()
    }

    func reconnectForModeChange(mode: String) {
        session.reconnectForModeChange(mode: mode)
        syncPublishedState()
    }

    func handleNetworkPathChanged(signature: String, recoveredFromOutage: Bool = false) {
        session.handleNetworkPathChanged(signature: signature, recoveredFromOutage: recoveredFromOutage)
        syncPublishedState()
    }

    func trustUpdatedHostKeyAndReconnect() {
        session.trustUpdatedHostKeyAndReconnect()
        syncPublishedState()
    }

    @discardableResult
    func subscribe(topic: String, handler: @escaping (Any) -> Void) -> UUID {
        let token = UUID()
        var bucket = topicListeners[topic] ?? [:]
        bucket[token] = handler
        topicListeners[topic] = bucket
        session.subscribe(topics: [topic])
        return token
    }

    func unsubscribe(topic: String, token: UUID) {
        guard var bucket = topicListeners[topic] else { return }
        bucket.removeValue(forKey: token)
        if bucket.isEmpty {
            topicListeners.removeValue(forKey: topic)
            if rawTopicListeners[topic]?.isEmpty ?? true {
                session.unsubscribe(topics: [topic])
            }
        } else {
            topicListeners[topic] = bucket
        }
    }

    /// Subscribes directly to the raw UTF-8 `"data"` JSON slice for `topic`,
    /// bypassing `JSONSerialization` on `@MainActor`.
    @discardableResult
    func subscribeRaw(topic: String, handler: @escaping (Data) -> Void) -> UUID {
        let token = UUID()
        var bucket = rawTopicListeners[topic] ?? [:]
        bucket[token] = handler
        rawTopicListeners[topic] = bucket
        session.subscribe(topics: [topic])
        return token
    }

    func unsubscribeRaw(topic: String, token: UUID) {
        guard var bucket = rawTopicListeners[topic] else { return }
        bucket.removeValue(forKey: token)
        if bucket.isEmpty {
            rawTopicListeners.removeValue(forKey: topic)
            if topicListeners[topic]?.isEmpty ?? true {
                session.unsubscribe(topics: [topic])
            }
        } else {
            rawTopicListeners[topic] = bucket
        }
    }

    @discardableResult
    func addStateListener(_ handler: @escaping () -> Void) -> UUID {
        let token = UUID()
        stateListeners[token] = handler
        return token
    }

    func removeStateListener(_ token: UUID) {
        stateListeners.removeValue(forKey: token)
    }

    /// Calls a device RPC over E2EE v2 when `deviceID` advertises `device_e2ee_v2`.
    /// Returns `nil` ONLY for legacy Macs lacking `device_e2ee_v2` so callers can
    /// fall back to legacy HTTP. Never falls back to plaintext on `host_key_mismatch`.
    func callRPCData(deviceID: String, method: String, params: [String: Any] = [:]) async throws -> Data? {
        guard supportsEncryptedChannel(deviceID: deviceID) else {
            return nil
        }
        if hostKeyMismatch != nil && activeDeviceID == deviceID {
            throw RemoteAPIError(code: "host_key_mismatch", status: 0)
        }
        if activeDeviceID != deviceID, let api = currentAPI {
            session.connect(api: api, deviceID: deviceID)
            syncPublishedState()
        }
        return try await session.callData(method: method, params: params)
    }

    func callDecodable<T: Decodable & Sendable>(
        deviceID: String,
        method: String,
        params: [String: Any] = [:]
    ) async throws -> T? {
        guard let data = try await callRPCData(deviceID: deviceID, method: method, params: params) else {
            return nil
        }
        return try await RemoteBackgroundJSONDecoder.decode(T.self, from: data)
    }

    private func syncPublishedState() {
        if activeDeviceID != session.deviceID {
            activeDeviceID = session.deviceID
        }
        if state != session.state {
            state = session.state
        }
        if stage != session.stage {
            stage = session.stage
        }
        if transport != session.transport {
            transport = session.transport
        }
        if hostKeyFingerprint != session.hostKeyFingerprint {
            hostKeyFingerprint = session.hostKeyFingerprint
        }
        if hostKeyMismatch != session.hostKeyMismatch {
            hostKeyMismatch = session.hostKeyMismatch
        }
        if error != session.error {
            error = session.error
        }
        if isP2PCircuitOpen != session.isP2PCircuitOpen {
            isP2PCircuitOpen = session.isP2PCircuitOpen
        }
        for listener in stateListeners.values {
            listener()
        }
    }
}
