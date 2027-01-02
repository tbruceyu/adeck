import Foundation
import Security

/// Orca-aligned Adeck E2EE v2 client crypto, TOFU host-key pinning store,
/// and dedicated opaque Splice WebSocket channel for iOS (`adeck-e2ee/v2`).
///
/// All cryptographic primitives, handshake transcripts, HKDF-SHA256 key schedules,
/// AES-256-GCM AEAD framing, TOFU evaluation, and P2P E2EE state machines are
/// delegated to the shared Rust `adeck-protocol` crate via `AdeckRemoteCoreFFI`.
enum RemoteE2EEClientError: Error, LocalizedError, Equatable {
    case invalidBase64
    case invalidKeyLength
    case allZeroKey
    case invalidHandshake
    case hostKeyMismatch(pinnedFingerprint: String, receivedFingerprint: String)
    case authenticationFailed
    case counterOverflow
    case sessionNotReady
    case missingHostKey

    var errorDescription: String? {
        switch self {
        case .hostKeyMismatch:
            return String(localized: "This remote host’s encryption key changed since you last connected. If you reinstalled Adeck on this remote host, re-trust the new key before reconnecting.")
        case .missingHostKey:
            return String(localized: "Update Adeck on this remote host to enable end-to-end encrypted relay.")
        case .authenticationFailed:
            return String(localized: "End-to-end encrypted frame authentication failed.")
        default:
            return String(localized: "End-to-end encryption handshake failed.")
        }
    }
}

struct RemoteHostKeyMismatchInfo: Equatable, Sendable {
    let serverOrigin: String
    let deviceID: String
    let pinnedFingerprint: String
    let receivedFingerprint: String
    let receivedPublicKeyBase64: String
}

enum RemoteHostKeyPinDecision: Equatable, Sendable {
    case matched(String)
    case tofuPending(String)
    case mismatch(RemoteHostKeyMismatchInfo)
}

/// Keychain-backed Trust-On-First-Use (TOFU) host X25519 public key pin store.
/// Pins are persisted per `(serverOrigin, deviceID)` ONLY after an E2EE v2
/// handshake is cryptographically confirmed (`e2ee_confirmed`).
enum RemoteHostKeyPinStore {
    private static let keychainAccount = "e2ee.pinned_hosts.v1"

    private static func storageKey(serverOrigin: String, deviceID: String) -> String {
        "\(serverOrigin.lowercased())|\(deviceID.lowercased())"
    }

    private static func loadMap() -> [String: String] {
        guard let data = RemoteKeychain.read(account: keychainAccount),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return map
    }

    private static func saveMap(_ map: [String: String]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        try? RemoteKeychain.save(data, account: keychainAccount)
    }

    static func pinnedKey(serverOrigin: String, deviceID: String) -> String? {
        loadMap()[storageKey(serverOrigin: serverOrigin, deviceID: deviceID)]
    }

    static func evaluate(
        serverOrigin: String,
        deviceID: String,
        advertisedPublicKeyBase64: String
    ) throws -> RemoteHostKeyPinDecision {
        let key = storageKey(serverOrigin: serverOrigin, deviceID: deviceID)
        let pinned = loadMap()[key]
        let decision = try AdeckRemoteCoreFFI.evaluateTofuPin(
            pinnedKeyBase64: pinned,
            advertisedKeyBase64: advertisedPublicKeyBase64
        )
        switch decision.status {
        case "matched":
            return .matched(decision.public_key_b64 ?? advertisedPublicKeyBase64)
        case "tofu_pending":
            return .tofuPending(decision.public_key_b64 ?? advertisedPublicKeyBase64)
        case "mismatch":
            return .mismatch(RemoteHostKeyMismatchInfo(
                serverOrigin: serverOrigin,
                deviceID: deviceID,
                pinnedFingerprint: decision.pinned_fingerprint ?? "unknown",
                receivedFingerprint: decision.received_fingerprint ?? "unknown",
                receivedPublicKeyBase64: decision.received_public_key_b64 ?? advertisedPublicKeyBase64
            ))
        default:
            throw RemoteE2EEClientError.invalidHandshake
        }
    }

    static func commitPin(serverOrigin: String, deviceID: String, publicKeyBase64: String) {
        guard (try? RemoteE2EECrypto.decodePublicKeyBase64(publicKeyBase64)) != nil else { return }
        var map = loadMap()
        let key = storageKey(serverOrigin: serverOrigin, deviceID: deviceID)
        if map[key] != publicKeyBase64 {
            map[key] = publicKeyBase64
            saveMap(map)
        }
    }

    static func clearPin(serverOrigin: String, deviceID: String) {
        var map = loadMap()
        if map.removeValue(forKey: storageKey(serverOrigin: serverOrigin, deviceID: deviceID)) != nil {
            saveMap(map)
        }
    }
}

enum RemoteE2EEConstants {
    static let protocolName = "adeck-e2ee"
    static let transcriptDomain = "adeck-e2ee/v2/transcript"
    static let saltLabel = Data("adeck-e2ee/v2/salt\0".utf8)
    static let sessionInfoLabel = Data("adeck-e2ee/v2/session\0".utf8)
    static let cipherAES256GCM = "aes-256-gcm"
    static let frameVersion: UInt8 = 2
    static let maxConsecutiveDecryptFailures = 5
    static let maxSpliceMessageBytes = 2 * 1024 * 1024
}

enum RemoteE2EEDirection: UInt8, Sendable {
    case clientToHost = 1
    case hostToClient = 2
}

enum RemoteE2EEPayloadKind: UInt8, Sendable {
    case text = 1
    case binary = 2
}

struct RemoteE2EEKeypair: Sendable {
    let rawSecret: Data
    let rawPublic: Data
    let publicKeyBase64: String

    init() {
        let generated = AdeckRemoteCoreFFI.generateKeypair()
        self.rawSecret = Data(base64Encoded: generated.secret_key_b64) ?? Data()
        self.rawPublic = Data(base64Encoded: generated.public_key_b64) ?? Data()
        self.publicKeyBase64 = generated.public_key_b64
    }

    init(rawSecretBytes: Data) throws {
        let derived = try AdeckRemoteCoreFFI.keypair(fromSecretBytes: rawSecretBytes)
        self.rawSecret = rawSecretBytes
        self.rawPublic = Data(base64Encoded: derived.public_key_b64) ?? Data()
        self.publicKeyBase64 = derived.public_key_b64
    }
}

enum RemoteE2EECrypto {
    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return Data(bytes)
    }

    static func decodeCanonicalBase64(_ value: String, expectedLength: Int? = nil) throws -> Data {
        try AdeckRemoteCoreFFI.decodeCanonicalBase64(value, expectedLength: expectedLength)
    }

    static func decodePublicKeyBase64(_ value: String) throws -> Data {
        try AdeckRemoteCoreFFI.decodePublicKeyBase64(value)
    }

    static func fingerprintHex(publicKey: Data) -> String {
        AdeckRemoteCoreFFI.fingerprintHex(publicKey: publicKey)
    }

    static func shortFingerprint(publicKey: Data) -> String {
        AdeckRemoteCoreFFI.shortFingerprint(publicKey: publicKey)
    }
}

struct RemoteE2EEV2Context: Codable, Equatable, Sendable {
    let protocolName: String
    let initiator: String
    let responder: String
    let transport: String
    let device_id: String
    let connection_id: String

    enum CodingKeys: String, CodingKey {
        case protocolName = "protocol"
        case initiator
        case responder
        case transport
        case device_id
        case connection_id
    }

    static func relay(deviceID: String, connectionID: String) -> Self {
        Self(
            protocolName: RemoteE2EEConstants.protocolName,
            initiator: "client",
            responder: "host",
            transport: "relay",
            device_id: deviceID,
            connection_id: connectionID
        )
    }

    static func p2p(deviceID: String, connectionID: String) -> Self {
        Self(
            protocolName: RemoteE2EEConstants.protocolName,
            initiator: "client",
            responder: "host",
            transport: "p2p",
            device_id: deviceID,
            connection_id: connectionID
        )
    }
}

struct RemoteE2EEV2Capabilities: Codable, Equatable, Sendable {
    let framing: [UInt32]
    let payload_kinds: [String]
    let ciphers: [String]
}

struct RemoteE2EEV2Selection: Codable, Equatable, Sendable {
    let framing: UInt32
    let payload_kinds: [String]
    let cipher: String
}

struct RemoteE2EEV2Hello: Codable, Equatable, Sendable {
    let type: String
    let v: UInt32
    let client_public_key_b64: String
    let client_nonce_b64: String
    let capabilities: RemoteE2EEV2Capabilities
    let context: RemoteE2EEV2Context
}

struct RemoteE2EEV2Ready: Codable, Equatable, Sendable {
    let type: String
    let v: UInt32
    let host_public_key_b64: String
    let host_ephemeral_public_key_b64: String
    let client_nonce_b64: String
    let host_nonce_b64: String
    let selection: RemoteE2EEV2Selection
    let context: RemoteE2EEV2Context
}

final class RemoteE2EEV2ClientSession {
    let hello: RemoteE2EEV2Hello
    let expectedHostPublicKeyBase64: String
    private let handle: OpaquePointer
    private let cachedHelloJSON: String

    init(
        expectedHostPublicKeyBase64: String,
        context: RemoteE2EEV2Context,
        clientEphemeral: RemoteE2EEKeypair? = nil,
        clientNonce: Data? = nil
    ) throws {
        self.expectedHostPublicKeyBase64 = expectedHostPublicKeyBase64
        var status: Int32 = -1
        let created: OpaquePointer?
        if let clientEphemeral, let clientNonce {
            guard clientNonce.count == 32 else { throw RemoteE2EEClientError.invalidKeyLength }
            created = expectedHostPublicKeyBase64.withCString { pubPtr in
                context.transport.withCString { trPtr in
                    context.device_id.withCString { devPtr in
                        context.connection_id.withCString { connPtr in
                            clientEphemeral.rawSecret.withUnsafeBytes { secBuf in
                                clientNonce.withUnsafeBytes { nonceBuf in
                                    adeck_rc_client_e2ee_new_deterministic(
                                        pubPtr,
                                        trPtr,
                                        devPtr,
                                        connPtr,
                                        secBuf.bindMemory(to: UInt8.self).baseAddress,
                                        clientEphemeral.rawSecret.count,
                                        nonceBuf.bindMemory(to: UInt8.self).baseAddress,
                                        clientNonce.count,
                                        &status
                                    )
                                }
                            }
                        }
                    }
                }
            }
        } else {
            created = expectedHostPublicKeyBase64.withCString { pubPtr in
                context.transport.withCString { trPtr in
                    context.device_id.withCString { devPtr in
                        context.connection_id.withCString { connPtr in
                            adeck_rc_client_e2ee_new(pubPtr, trPtr, devPtr, connPtr, &status)
                        }
                    }
                }
            }
        }
        guard status == Int32(ADECK_RC_OK.rawValue), let created else {
            throw AdeckRemoteCoreFFI.mapError(status)
        }
        guard let helloJSON = AdeckRemoteCoreFFI.takeString(adeck_rc_client_e2ee_hello_json(created)),
              let helloData = helloJSON.data(using: .utf8),
              let decodedHello = try? JSONDecoder().decode(RemoteE2EEV2Hello.self, from: helloData) else {
            adeck_rc_client_e2ee_free(created)
            throw RemoteE2EEClientError.invalidHandshake
        }
        self.handle = created
        self.cachedHelloJSON = helloJSON
        self.hello = decodedHello
    }

    deinit {
        adeck_rc_client_e2ee_free(handle)
    }

    var transcriptHashBase64: String? {
        AdeckRemoteCoreFFI.takeString(adeck_rc_client_e2ee_transcript_hash_b64(handle))
    }

    var isConfirmed: Bool {
        adeck_rc_client_e2ee_is_confirmed(handle)
    }

    var exceededDecryptFailures: Bool {
        adeck_rc_client_e2ee_exceeded_decrypt_failures(handle)
    }

    func helloJSONString() throws -> String {
        cachedHelloJSON
    }

    func acceptReady(_ ready: RemoteE2EEV2Ready) throws {
        let readyData = try JSONEncoder().encode(ready)
        guard let readyJSON = String(data: readyData, encoding: .utf8) else {
            throw RemoteE2EEClientError.invalidHandshake
        }
        var mismatchPtr: UnsafeMutablePointer<CChar>?
        let status = readyJSON.withCString { cstr in
            adeck_rc_client_e2ee_accept_ready_json(handle, cstr, &mismatchPtr)
        }
        let mismatchJSON = AdeckRemoteCoreFFI.takeString(mismatchPtr)
        if status == Int32(ADECK_RC_OK.rawValue) {
            return
        }
        if status == Int32(ADECK_RC_ERR_HOST_KEY_MISMATCH.rawValue) {
            if let mismatchJSON,
               let data = mismatchJSON.data(using: .utf8),
               let info = try? JSONDecoder().decode(AdeckRemoteCoreFFI.MismatchPayload.self, from: data) {
                throw RemoteE2EEClientError.hostKeyMismatch(
                    pinnedFingerprint: info.pinned_fingerprint,
                    receivedFingerprint: info.received_fingerprint
                )
            }
            throw RemoteE2EEClientError.hostKeyMismatch(
                pinnedFingerprint: "unknown",
                receivedFingerprint: "unknown"
            )
        }
        throw AdeckRemoteCoreFFI.mapError(status)
    }

    func sealConfirmText() throws -> String {
        var status: Int32 = -1
        guard let ct = AdeckRemoteCoreFFI.takeString(adeck_rc_client_e2ee_seal_confirm_text(handle, &status)),
              status == Int32(ADECK_RC_OK.rawValue) else {
            throw AdeckRemoteCoreFFI.mapError(status)
        }
        return ct
    }

    func verifyConfirmedText(_ frameB64: String) throws {
        let status = frameB64.withCString { cstr in
            adeck_rc_client_e2ee_verify_confirmed_text(handle, cstr)
        }
        guard status == Int32(ADECK_RC_OK.rawValue) else {
            throw AdeckRemoteCoreFFI.mapError(status)
        }
    }

    func sealText(_ plaintext: String) throws -> String {
        var status: Int32 = -1
        let ct: String? = plaintext.withCString { cstr in
            AdeckRemoteCoreFFI.takeString(adeck_rc_client_e2ee_seal_text(handle, cstr, &status))
        }
        guard status == Int32(ADECK_RC_OK.rawValue), let ct else {
            throw AdeckRemoteCoreFFI.mapError(status)
        }
        return ct
    }

    func sealBinary(_ plaintext: Data) throws -> Data {
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen: Int = 0
        let status = plaintext.withUnsafeBytes { buf in
            adeck_rc_client_e2ee_seal_binary(
                handle,
                buf.bindMemory(to: UInt8.self).baseAddress,
                plaintext.count,
                &outPtr,
                &outLen
            )
        }
        guard status == Int32(ADECK_RC_OK.rawValue) else {
            throw AdeckRemoteCoreFFI.mapError(status)
        }
        return AdeckRemoteCoreFFI.takeBytes(outPtr, count: outLen)
    }

    func openText(_ frameB64: String) throws -> String {
        var status: Int32 = -1
        let pt: String? = frameB64.withCString { cstr in
            AdeckRemoteCoreFFI.takeString(adeck_rc_client_e2ee_open_text(handle, cstr, &status))
        }
        guard status == Int32(ADECK_RC_OK.rawValue), let pt else {
            throw AdeckRemoteCoreFFI.mapError(status)
        }
        return pt
    }

    func openBinary(_ frame: Data) throws -> Data {
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen: Int = 0
        let status = frame.withUnsafeBytes { buf in
            adeck_rc_client_e2ee_open_binary(
                handle,
                buf.bindMemory(to: UInt8.self).baseAddress,
                frame.count,
                &outPtr,
                &outLen
            )
        }
        guard status == Int32(ADECK_RC_OK.rawValue) else {
            throw AdeckRemoteCoreFFI.mapError(status)
        }
        return AdeckRemoteCoreFFI.takeBytes(outPtr, count: outLen)
    }
}

/// Dedicated iOS client-side E2EE v2 opaque Splice WebSocket channel (`/api/ws/relay/{conn_id}`).
@MainActor
final class RemoteE2EESpliceClientChannel {
    var onReady: (() -> Void)?
    var onJSONMessage: (([String: Any]) -> Void)?
    var onRawTextMessage: ((Data) -> Void)?
    var onBinaryMessage: ((Data) -> Void)?
    var onHostKeyMismatch: ((RemoteHostKeyMismatchInfo) -> Void)?
    var onClose: ((String) -> Void)?

    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var sends: Task<Void, Never>?
    private var handshakeTimeout: Task<Void, Never>?
    private var probeTask: Task<Void, Never>?
    private var lastPongAt = Date.distantPast
    private var lastActivityAt = Date.distantPast
    private var generation = UUID()
    private var queuedSendCount = 0
    private static let maxQueuedSends = 512

    private var session: RemoteE2EEV2ClientSession?
    private var pendingPinServerOrigin: String?
    private var pendingPinDeviceID: String?
    private var pendingPinPublicKeyBase64: String?
    private var spliceReady = false
    private var awaitingReady = false
    private(set) var isReady = false

    /// Prepare a fresh E2EE v2 `e2ee_hello` before sending `relay` (enables 0-RTT splice).
    func prepareHello(
        serverOrigin: String,
        deviceID: String,
        connectionID: String,
        advertisedHostPublicKeyBase64: String?
    ) throws -> String {
        guard let advertised = advertisedHostPublicKeyBase64, !advertised.isEmpty else {
            throw RemoteE2EEClientError.missingHostKey
        }
        let decision = try RemoteHostKeyPinStore.evaluate(
            serverOrigin: serverOrigin,
            deviceID: deviceID,
            advertisedPublicKeyBase64: advertised
        )
        let expectedKey: String
        switch decision {
        case .matched(let key):
            expectedKey = key
            pendingPinPublicKeyBase64 = nil
        case .tofuPending(let key):
            expectedKey = key
            pendingPinServerOrigin = serverOrigin
            pendingPinDeviceID = deviceID
            pendingPinPublicKeyBase64 = key
        case .mismatch(let info):
            onHostKeyMismatch?(info)
            throw RemoteE2EEClientError.hostKeyMismatch(
                pinnedFingerprint: info.pinnedFingerprint,
                receivedFingerprint: info.receivedFingerprint
            )
        }
        let ctx = RemoteE2EEV2Context.relay(deviceID: deviceID, connectionID: connectionID)
        let created = try RemoteE2EEV2ClientSession(expectedHostPublicKeyBase64: expectedKey, context: ctx)
        self.session = created
        return try created.helloJSONString()
    }

    func open(
        api: RemoteAPI,
        relayPath: String,
        ticket: String,
        deviceID: String,
        connectionID: String,
        advertisedHostPublicKeyBase64: String?
    ) {
        // Ensure we have a prepared E2EE session (creates one if prepareHello wasn't called upfront).
        let serverOrigin = api.baseURL.absoluteString
        if session == nil {
            do {
                _ = try prepareHello(
                    serverOrigin: serverOrigin,
                    deviceID: deviceID,
                    connectionID: connectionID,
                    advertisedHostPublicKeyBase64: advertisedHostPublicKeyBase64
                )
            } catch RemoteE2EEClientError.hostKeyMismatch {
                fail("host_key_mismatch")
                return
            } catch {
                fail("e2ee_handshake_failed")
                return
            }
        }

        let existingSession = self.session
        let existingOrigin = self.pendingPinServerOrigin
        let existingDevice = self.pendingPinDeviceID
        let existingPin = self.pendingPinPublicKeyBase64
        close(keepPreparedSession: true)
        self.session = existingSession
        self.pendingPinServerOrigin = existingOrigin
        self.pendingPinDeviceID = existingDevice
        self.pendingPinPublicKeyBase64 = existingPin

        generation = UUID()
        let current = generation

        let normalizedPath = relayPath.hasPrefix("/") ? String(relayPath.dropFirst()) : relayPath
        guard var components = URLComponents(
            url: api.baseURL.appendingPathComponent(normalizedPath),
            resolvingAgainstBaseURL: false
        ) else {
            fail("invalid_relay_path")
            return
        }
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        guard let url = components.url else {
            fail("invalid_relay_path")
            return
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        if let token = api.token {
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        let task = RemoteTransport.session.webSocketTask(with: request)
        task.maximumMessageSize = RemoteE2EEConstants.maxSpliceMessageBytes
        socket = task
        spliceReady = false
        awaitingReady = true
        isReady = false
        task.resume()

        let authPayload: [String: Any] = [
            "type": "splice_auth",
            "v": 1,
            "role": "client",
            "ticket": ticket,
        ]
        if let authData = try? JSONSerialization.data(withJSONObject: authPayload),
           let authText = String(data: authData, encoding: .utf8) {
            enqueueWire(.string(authText))
        }

        handshakeTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self, self.generation == current, !self.isReady else { return }
            self.fail("network")
        }

        reader = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await task.receive()
                    guard !Task.isCancelled, let self, self.generation == current else { return }
                    self.handleIncoming(message)
                }
            } catch {
                guard !Task.isCancelled, let self, self.generation == current else { return }
                let mappedCode = Self.mapCloseCode(task.closeCode)
                self.fail(mappedCode)
            }
        }
    }

    /// Probes the underlying Splice WebSocket with a protocol-level Ping to detect
    /// silently dead cellular NAT bindings within `timeout` seconds.
    /// Succeeds if either a Pong or any encrypted application frame arrives during
    /// the probe window so large session downloads never trigger false disconnects.
    func probeNow(timeout: TimeInterval = 4.0) {
        guard isReady, let socket else { return }
        let current = generation
        let baselinePong = lastPongAt
        let baselineActivity = lastActivityAt
        probeTask?.cancel()
        socket.sendPing { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.generation == current else { return }
                if error != nil {
                    if self.lastActivityAt <= baselineActivity {
                        self.fail("network")
                    }
                } else {
                    self.lastPongAt = Date()
                    self.lastActivityAt = Date()
                    self.probeTask?.cancel()
                    self.probeTask = nil
                }
            }
        }
        let nanos = UInt64(max(0.5, timeout) * 1_000_000_000)
        probeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self, self.generation == current, self.socket != nil else { return }
            if self.lastPongAt <= baselinePong && self.lastActivityAt <= baselineActivity {
                self.fail("network")
            }
        }
    }

    private static func mapCloseCode(_ closeCode: URLSessionWebSocketTask.CloseCode) -> String {
        AdeckRemoteCoreFFI.mapSpliceCloseCode(closeCode.rawValue)
    }

    @discardableResult
    func sendJSON(_ object: [String: Any]) -> Bool {
        guard isReady, let session, socket != nil, queuedSendCount < Self.maxQueuedSends,
              let data = try? JSONSerialization.data(withJSONObject: object),
              let plaintext = String(data: data, encoding: .utf8),
              let sealed = try? session.sealText(plaintext) else {
            return false
        }
        enqueueWire(.string(sealed))
        return true
    }

    @discardableResult
    func sendBinary(_ payload: Data) -> Bool {
        guard isReady, let session, socket != nil, queuedSendCount < Self.maxQueuedSends,
              let sealed = try? session.sealBinary(payload) else {
            return false
        }
        enqueueWire(.data(sealed))
        return true
    }

    func close(keepPreparedSession: Bool = false) {
        generation = UUID()
        queuedSendCount = 0
        spliceReady = false
        awaitingReady = false
        isReady = false
        if !keepPreparedSession {
            session = nil
            pendingPinServerOrigin = nil
            pendingPinDeviceID = nil
            pendingPinPublicKeyBase64 = nil
        }
        handshakeTimeout?.cancel(); handshakeTimeout = nil
        probeTask?.cancel(); probeTask = nil
        lastPongAt = .distantPast
        lastActivityAt = .distantPast
        reader?.cancel(); reader = nil
        sends?.cancel(); sends = nil
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
    }

    private func handleIncoming(_ message: URLSessionWebSocketTask.Message) {
        lastActivityAt = Date()
        guard let session else { fail("e2ee_handshake_failed"); return }

        if !spliceReady {
            guard case .string(let text) = message,
                  let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["type"] as? String == "splice_ready" else {
                fail("network")
                return
            }
            spliceReady = true
            let readyForwarded = obj["e2ee_ready_forwarded"] as? Bool ?? false
            if !readyForwarded {
                guard let helloText = try? session.helloJSONString() else {
                    fail("e2ee_handshake_failed")
                    return
                }
                enqueueWire(.string(helloText))
            }
            return
        }

        if awaitingReady {
            guard case .string(let text) = message,
                  let data = text.data(using: .utf8),
                  let ready = try? JSONDecoder().decode(RemoteE2EEV2Ready.self, from: data) else {
                fail("e2ee_handshake_failed")
                return
            }
            do {
                try session.acceptReady(ready)
                let confirmCT = try session.sealConfirmText()
                awaitingReady = false
                enqueueWire(.string(confirmCT))
            } catch RemoteE2EEClientError.hostKeyMismatch(let pinnedFP, let receivedFP) {
                if let origin = pendingPinServerOrigin, let devID = pendingPinDeviceID {
                    onHostKeyMismatch?(RemoteHostKeyMismatchInfo(
                        serverOrigin: origin,
                        deviceID: devID,
                        pinnedFingerprint: pinnedFP,
                        receivedFingerprint: receivedFP,
                        receivedPublicKeyBase64: ready.host_public_key_b64
                    ))
                }
                fail("host_key_mismatch")
            } catch {
                fail("e2ee_handshake_failed")
            }
            return
        }

        if !session.isConfirmed {
            guard case .string(let confirmedCT) = message else {
                fail("e2ee_handshake_failed")
                return
            }
            do {
                try session.verifyConfirmedText(confirmedCT)
            } catch {
                fail("e2ee_handshake_failed")
                return
            }
            // Commit TOFU pin only after cryptographic confirmation succeeds.
            if let origin = pendingPinServerOrigin,
               let devID = pendingPinDeviceID,
               let pub = pendingPinPublicKeyBase64 {
                RemoteHostKeyPinStore.commitPin(serverOrigin: origin, deviceID: devID, publicKeyBase64: pub)
                pendingPinPublicKeyBase64 = nil
            }
            handshakeTimeout?.cancel()
            handshakeTimeout = nil
            isReady = true
            lastActivityAt = Date()
            onReady?()
            return
        }

        switch message {
        case .string(let ct):
            do {
                let plaintext = try session.openText(ct)
                if let data = plaintext.data(using: .utf8) {
                    if let onRawTextMessage {
                        onRawTextMessage(data)
                    } else if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        onJSONMessage?(obj)
                    }
                }
            } catch {
                if session.exceededDecryptFailures {
                    fail("e2ee_handshake_failed")
                }
            }
        case .data(let raw):
            do {
                let plaintext = try session.openBinary(raw)
                onBinaryMessage?(plaintext)
            } catch {
                if session.exceededDecryptFailures {
                    fail("e2ee_handshake_failed")
                }
            }
        @unknown default:
            break
        }
    }

    private func enqueueWire(_ message: URLSessionWebSocketTask.Message) {
        guard let socket, queuedSendCount < Self.maxQueuedSends else { return }
        queuedSendCount += 1
        let previous = sends
        let current = generation
        sends = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self, self.generation == current else { return }
            defer {
                if self.generation == current {
                    self.queuedSendCount = max(0, self.queuedSendCount - 1)
                }
            }
            do {
                try await socket.send(message)
            } catch {
                guard !Task.isCancelled, self.generation == current else { return }
                self.fail("network")
            }
        }
    }

    private func fail(_ code: String) {
        close()
        onClose?(code)
    }
}

// MARK: - Client-Side E2EE v2 P2P DataChannel Codec (`context.transport = "p2p"`)

enum RemoteE2EEP2PClientIncoming: Equatable {
    case sendConfirm(Data)
    case confirmed
    case plaintext(Data)
    case hostKeyMismatch(RemoteHostKeyMismatchInfo)
    case decryptWarning
}

enum RemoteE2EEP2PClientInitResult {
    case ready(RemoteE2EEP2PClientCodec)
    case hostKeyMismatch(RemoteHostKeyMismatchInfo)
    case missingHostKey
    case failed
}

/// Pure client-side state machine enforcing `adeck-e2ee/v2` (`transport = "p2p"`)
/// and TOFU host key pinning inside an ordered WebRTC DataChannel, backed by
/// Rust `adeck-protocol::client_policy::P2pClientE2eeCodec`.
final class RemoteE2EEP2PClientCodec {
    static let frameOverheadBytes = 28 // 12-byte IV + 16-byte GCM tag

    let helloJSONData: Data
    private let serverOrigin: String
    private let deviceID: String
    private var pendingPinPublicKeyBase64: String?
    private let handle: OpaquePointer

    var isReady: Bool {
        adeck_rc_p2p_client_is_ready(handle)
    }

    static func create(
        serverOrigin: String,
        deviceID: String,
        connectionID: String,
        advertisedHostPublicKeyBase64: String?
    ) -> RemoteE2EEP2PClientInitResult {
        guard let advertised = advertisedHostPublicKeyBase64, !advertised.isEmpty else {
            return .missingHostKey
        }
        do {
            let decision = try RemoteHostKeyPinStore.evaluate(
                serverOrigin: serverOrigin,
                deviceID: deviceID,
                advertisedPublicKeyBase64: advertised
            )
            let expectedKey: String
            let pendingPin: String?
            switch decision {
            case .matched(let key):
                expectedKey = key
                pendingPin = nil
            case .tofuPending(let key):
                expectedKey = key
                pendingPin = key
            case .mismatch(let info):
                return .hostKeyMismatch(info)
            }
            var status: Int32 = -1
            let created: OpaquePointer? = expectedKey.withCString { pubPtr in
                deviceID.withCString { devPtr in
                    connectionID.withCString { connPtr in
                        adeck_rc_p2p_client_new(pubPtr, devPtr, connPtr, &status)
                    }
                }
            }
            guard status == Int32(ADECK_RC_OK.rawValue), let created else {
                return .failed
            }
            var helloPtr: UnsafeMutablePointer<UInt8>?
            var helloLen: Int = 0
            let helloStatus = adeck_rc_p2p_client_hello_bytes(created, &helloPtr, &helloLen)
            guard helloStatus == Int32(ADECK_RC_OK.rawValue) else {
                adeck_rc_p2p_client_free(created)
                return .failed
            }
            let helloData = AdeckRemoteCoreFFI.takeBytes(helloPtr, count: helloLen)
            return .ready(RemoteE2EEP2PClientCodec(
                serverOrigin: serverOrigin,
                deviceID: deviceID,
                pendingPinPublicKeyBase64: pendingPin,
                handle: created,
                helloJSONData: helloData
            ))
        } catch {
            return .failed
        }
    }

    private init(
        serverOrigin: String,
        deviceID: String,
        pendingPinPublicKeyBase64: String?,
        handle: OpaquePointer,
        helloJSONData: Data
    ) {
        self.serverOrigin = serverOrigin
        self.deviceID = deviceID
        self.pendingPinPublicKeyBase64 = pendingPinPublicKeyBase64
        self.handle = handle
        self.helloJSONData = helloJSONData
    }

    deinit {
        adeck_rc_p2p_client_free(handle)
    }

    func handleIncoming(_ data: Data) throws -> RemoteE2EEP2PClientIncoming {
        var eventTag: Int32 = 0
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen: Int = 0
        var mismatchPtr: UnsafeMutablePointer<CChar>?
        let status = data.withUnsafeBytes { buf in
            adeck_rc_p2p_client_handle_incoming(
                handle,
                buf.bindMemory(to: UInt8.self).baseAddress,
                data.count,
                &eventTag,
                &outPtr,
                &outLen,
                &mismatchPtr
            )
        }
        let outBytes = AdeckRemoteCoreFFI.takeBytes(outPtr, count: outLen)
        let mismatchJSON = AdeckRemoteCoreFFI.takeString(mismatchPtr)
        guard status == Int32(ADECK_RC_OK.rawValue) else {
            throw AdeckRemoteCoreFFI.mapError(status)
        }
        switch eventTag {
        case Int32(ADECK_RC_P2P_SEND_CONFIRM.rawValue):
            return .sendConfirm(outBytes)
        case Int32(ADECK_RC_P2P_CONFIRMED.rawValue):
            if let pub = pendingPinPublicKeyBase64 {
                RemoteHostKeyPinStore.commitPin(
                    serverOrigin: serverOrigin,
                    deviceID: deviceID,
                    publicKeyBase64: pub
                )
                pendingPinPublicKeyBase64 = nil
            }
            return .confirmed
        case Int32(ADECK_RC_P2P_PLAINTEXT.rawValue):
            return .plaintext(outBytes)
        case Int32(ADECK_RC_P2P_HOST_KEY_MISMATCH.rawValue):
            if let mismatchJSON,
               let jsonData = mismatchJSON.data(using: .utf8),
               let info = try? JSONDecoder().decode(AdeckRemoteCoreFFI.MismatchPayload.self, from: jsonData) {
                return .hostKeyMismatch(RemoteHostKeyMismatchInfo(
                    serverOrigin: serverOrigin,
                    deviceID: deviceID,
                    pinnedFingerprint: info.pinned_fingerprint,
                    receivedFingerprint: info.received_fingerprint,
                    receivedPublicKeyBase64: info.received_public_key_b64
                ))
            }
            throw RemoteE2EEClientError.invalidHandshake
        case Int32(ADECK_RC_P2P_DECRYPT_WARNING.rawValue):
            return .decryptWarning
        default:
            throw RemoteE2EEClientError.invalidHandshake
        }
    }

    func sealOutbound(_ plaintext: Data, maxWireBytes: Int = 2_097_152) throws -> Data {
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen: Int = 0
        let status = plaintext.withUnsafeBytes { buf in
            adeck_rc_p2p_client_seal_outbound(
                handle,
                buf.bindMemory(to: UInt8.self).baseAddress,
                plaintext.count,
                maxWireBytes,
                &outPtr,
                &outLen
            )
        }
        guard status == Int32(ADECK_RC_OK.rawValue) else {
            throw AdeckRemoteCoreFFI.mapError(status)
        }
        return AdeckRemoteCoreFFI.takeBytes(outPtr, count: outLen)
    }

    static func hostLacksP2PE2EECapability(_ connectMessage: [String: Any]) -> Bool {
        AdeckRemoteCoreFFI.hostLacksP2PE2EECapability(connectMessage["host_capabilities"] as? [String])
    }
}
