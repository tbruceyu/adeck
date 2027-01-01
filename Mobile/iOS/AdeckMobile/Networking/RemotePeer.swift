import Foundation
import os
@preconcurrency import WebRTC

/// Thread-safe FIFO length-prefixed frame reassembler for WebRTC DataChannel chunks,
/// backed by Rust `adeck-protocol::FrameReassembler` via `AdeckRemoteCoreFFI`.
/// Keeping chunk reassembly synchronous on WebRTC's signaling thread prevents
/// Swift `Task { @MainActor }` hops from reordering consecutive 12 KB chunks
/// during large `agents.detail` responses.
internal final class RemotePeerChunkReassembler: Sendable {
    enum Step {
        case needMore
        case complete(Data)
        case protocolError
    }

    private struct State: @unchecked Sendable {
        var handle: OpaquePointer?
        var closed = false
    }

    private let state: OSAllocatedUnfairLock<State>

    init(maxWireFrameBytes: Int) {
        let handle = adeck_rc_frame_reassembler_new(maxWireFrameBytes)
        self.state = OSAllocatedUnfairLock(initialState: State(handle: handle, closed: false))
    }

    deinit {
        state.withLock { s in
            if let handle = s.handle {
                adeck_rc_frame_reassembler_free(handle)
                s.handle = nil
            }
        }
    }

    func push(_ data: Data) -> Step {
        state.withLock { s in
            guard !s.closed, let handle = s.handle else { return .needMore }
            var outPtr: UnsafeMutablePointer<UInt8>?
            var outLen: Int = 0
            let result = data.withUnsafeBytes { buf in
                adeck_rc_frame_reassembler_push(
                    handle,
                    buf.bindMemory(to: UInt8.self).baseAddress,
                    data.count,
                    &outPtr,
                    &outLen
                )
            }
            switch result {
            case Int32(ADECK_RC_REASSEMBLE_NEED_MORE.rawValue):
                return .needMore
            case Int32(ADECK_RC_REASSEMBLE_COMPLETE.rawValue):
                return .complete(AdeckRemoteCoreFFI.takeBytes(outPtr, count: outLen))
            default:
                s.closed = true
                adeck_rc_frame_reassembler_reset_and_close(handle)
                return .protocolError
            }
        }
    }

    func resetAndClose() {
        state.withLock { s in
            s.closed = true
            if let handle = s.handle {
                adeck_rc_frame_reassembler_reset_and_close(handle)
            }
        }
    }
}

@MainActor
final class RemotePeer: NSObject {
    struct E2EEClientConfig {
        let serverOrigin: String
        let deviceID: String
        let connectionID: String
        let advertisedHostPublicKeyBase64: String?
    }

    private static let maxWireFrameBytes = 2_097_152
    private static let maxBufferedBytes: UInt64 = 4_194_304
    private static let handshakeTimeoutSeconds = 5

    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory()
    }()
    var onSignal: (([String: Any]) -> Void)?
    var onData: ((Data) -> Void)?
    /// Fires when the underlying WebRTC DataChannel opens (before E2EE v2 completes),
    /// allowing callers to cancel their short ICE fallback timer.
    var onTransportOpen: (() -> Void)?
    /// Fires only after the Adeck E2EE v2 handshake + TOFU verification completes.
    var onOpen: (() -> Void)?
    /// Fires on TOFU host public key mismatch; callers MUST halt instead of falling back.
    var onHostKeyMismatch: ((RemoteHostKeyMismatchInfo) -> Void)?
    /// Fires on ordinary ICE/DataChannel/E2EE handshake failure for relay fallback.
    var onFailure: (() -> Void)?

    private var connection: RTCPeerConnection?
    private var channel: RTCDataChannel?
    private var candidates: [RTCIceCandidate] = []
    private var remoteSet = false
    private let reassembler = RemotePeerChunkReassembler(maxWireFrameBytes: RemotePeer.maxWireFrameBytes)
    private var closed = false
    private var disconnectGraceTask: Task<Void, Never>?
    private var handshakeTimeoutTask: Task<Void, Never>?
    private var helloSent = false
    private let e2eeCodec: RemoteE2EEP2PClientCodec?
    private var preInitHostKeyMismatch: RemoteHostKeyMismatchInfo?

    init(
        servers: [String],
        initiator: Bool,
        channelLabel: String = "adeck-terminal-v1",
        e2ee: E2EEClientConfig
    ) {
        switch RemoteE2EEP2PClientCodec.create(
            serverOrigin: e2ee.serverOrigin,
            deviceID: e2ee.deviceID,
            connectionID: e2ee.connectionID,
            advertisedHostPublicKeyBase64: e2ee.advertisedHostPublicKeyBase64
        ) {
        case .ready(let codec):
            self.e2eeCodec = codec
            self.preInitHostKeyMismatch = nil
        case .hostKeyMismatch(let info):
            self.e2eeCodec = nil
            self.preInitHostKeyMismatch = info
        case .missingHostKey, .failed:
            self.e2eeCodec = nil
            self.preInitHostKeyMismatch = nil
        }
        super.init()
        guard self.e2eeCodec != nil else { return }
        let configuration = RTCConfiguration()
        configuration.iceServers = servers.isEmpty ? [] : [RTCIceServer(urlStrings: servers)]
        configuration.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        connection = Self.factory.peerConnection(with: configuration, constraints: constraints, delegate: self)
        if initiator {
            let config = RTCDataChannelConfiguration()
            config.isOrdered = true
            channel = connection?.dataChannel(forLabel: channelLabel, configuration: config)
            channel?.delegate = self
        }
    }

    func offer() {
        guard !closed else { return }
        if let mismatch = preInitHostKeyMismatch {
            preInitHostKeyMismatch = nil
            close()
            onHostKeyMismatch?(mismatch)
            return
        }
        guard e2eeCodec != nil else {
            failAndClose()
            return
        }
        description(answer: false)
    }

    private func description(answer: Bool) {
        let constraints = RTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": "false", "OfferToReceiveVideo": "false"], optionalConstraints: nil)
        Task { [weak self] in
            guard let self, !self.closed, let connection = self.connection else { return }
            do {
                let sdp = try await (answer ? connection.answer(for: constraints) : connection.offer(for: constraints))
                try await connection.setLocalDescription(sdp)
                guard !self.closed else { return }
                self.onSignal?(["kind": answer ? "answer" : "offer", "sdp": sdp.sdp])
            } catch {
                self.failAndClose()
            }
        }
    }

    func signal(_ object: [String: Any]) {
        guard !closed else { return }
        if let kind = object["kind"] as? String, ["offer", "answer"].contains(kind), let sdp = object["sdp"] as? String {
            Task { [weak self] in
                guard let self, !self.closed, let connection = self.connection else { return }
                do {
                    try await connection.setRemoteDescription(RTCSessionDescription(type: kind == "offer" ? .offer : .answer, sdp: sdp))
                    self.remoteSet = true
                    for candidate in self.candidates {
                        try? await connection.add(candidate)
                    }
                    self.candidates.removeAll()
                    if kind == "offer" { self.description(answer: true) }
                } catch {
                    self.failAndClose()
                }
            }
        } else if let value = object["candidate"] as? String, let line = object["line"] as? Int32 {
            let candidate = RTCIceCandidate(sdp: value, sdpMLineIndex: line, sdpMid: object["mid"] as? String)
            if remoteSet {
                Task { [weak self] in
                    // Individual link-local/mDNS/IPv6 candidates routinely fail on iOS; do not abort P2P.
                    try? await self?.connection?.add(candidate)
                }
            }
            else if candidates.count < 128 { candidates.append(candidate) }
        }
    }

    var bufferedAmount: UInt64 { channel?.bufferedAmount ?? 0 }
    var isOpen: Bool { !closed && (e2eeCodec?.isReady == true) && channel?.readyState == .open }

    @discardableResult
    func send(_ data: Data) -> Bool {
        // Verify transport capacity BEFORE sealing so the monotonic E2EE counter
        // never advances for an unsent frame.
        guard !closed,
              let codec = e2eeCodec,
              codec.isReady,
              let channel,
              channel.readyState == .open,
              data.count + RemoteE2EEP2PClientCodec.frameOverheadBytes <= Self.maxWireFrameBytes,
              channel.bufferedAmount < Self.maxBufferedBytes else {
            return false
        }
        guard let sealed = try? codec.sealOutbound(data, maxWireBytes: Self.maxWireFrameBytes) else {
            return false
        }
        guard sendRaw(sealed) else {
            // Tear down immediately if wire send failed after counter incremented.
            failAndClose()
            return false
        }
        return true
    }

    private func sendRaw(_ data: Data) -> Bool {
        guard !closed, let channel, channel.readyState == .open, data.count <= Self.maxWireFrameBytes, channel.bufferedAmount < Self.maxBufferedBytes else { return false }
        // Prefix complete messages so SCTP frame size limits do not truncate snapshots.
        var length = UInt32(data.count).bigEndian
        let header = withUnsafeBytes(of: &length) { Data($0) }
        guard channel.sendData(RTCDataBuffer(data: header, isBinary: true)) else { return false }
        for offset in stride(from: 0, to: data.count, by: 12_000) {
            guard channel.sendData(RTCDataBuffer(data: data.subdata(in: offset..<min(offset + 12_000, data.count)), isBinary: true)) else {
                return false
            }
        }
        return true
    }

    private func handleTransportOpen() {
        guard !closed, let codec = e2eeCodec, !helloSent else { return }
        helloSent = true
        onTransportOpen?()
        handshakeTimeoutTask?.cancel()
        handshakeTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.handshakeTimeoutSeconds))
            guard !Task.isCancelled, let self, !self.closed, self.e2eeCodec?.isReady != true else { return }
            self.failAndClose()
        }
        if !sendRaw(codec.helloJSONData) {
            failAndClose()
        }
    }

    private func failAndClose() {
        guard !closed else { return }
        close()
        onFailure?()
    }

    func close() {
        closed = true
        reassembler.resetAndClose()
        disconnectGraceTask?.cancel()
        disconnectGraceTask = nil
        handshakeTimeoutTask?.cancel()
        handshakeTimeoutTask = nil
        channel?.delegate = nil; channel?.close(); channel = nil
        connection?.delegate = nil; connection?.close(); connection = nil
        candidates.removeAll()
    }

    private func handleReassembledMessage(_ complete: Data) {
        guard !closed, let codec = e2eeCodec else { return }
        do {
            switch try codec.handleIncoming(complete) {
            case .sendConfirm(let confirmBytes):
                if !sendRaw(confirmBytes) { failAndClose() }
            case .confirmed:
                handshakeTimeoutTask?.cancel()
                handshakeTimeoutTask = nil
                onOpen?()
            case .plaintext(let plaintext):
                onData?(plaintext)
            case .hostKeyMismatch(let info):
                close()
                onHostKeyMismatch?(info)
            case .decryptWarning:
                break
            }
        } catch {
            failAndClose()
        }
    }
}

extension RemotePeer: RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                switch newState {
                case .connected, .completed:
                    self.disconnectGraceTask?.cancel()
                    self.disconnectGraceTask = nil
                case .failed:
                    self.disconnectGraceTask?.cancel()
                    self.disconnectGraceTask = nil
                    self.failAndClose()
                case .disconnected:
                    guard self.disconnectGraceTask == nil else { return }
                    self.disconnectGraceTask = Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(2500))
                        guard !Task.isCancelled, let self, !self.closed else { return }
                        self.disconnectGraceTask = nil
                        if self.connection?.iceConnectionState == .disconnected || self.connection?.iceConnectionState == .failed {
                            self.failAndClose()
                        }
                    }
                default:
                    break
                }
            }
        }
    }
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let value = candidate.sdp, line = candidate.sdpMLineIndex, mid = candidate.sdpMid
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                var signal: [String: Any] = ["kind": "candidate", "candidate": value, "line": line]
                if let mid { signal["mid"] = mid }
                self.onSignal?(signal)
            }
        }
    }
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { dataChannel.close(); return }
                self.channel = dataChannel; dataChannel.delegate = self
                if dataChannel.readyState == .open { self.handleTransportOpen() }
            }
        }
    }
    nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        let state = dataChannel.readyState
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                if state == .open { self.handleTransportOpen() }
                if state == .closed { self.failAndClose() }
            }
        }
    }
    nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        // Reassemble chunks synchronously on WebRTC's ordered signaling thread and
        // dispatch complete frames via FIFO `DispatchQueue.main.async` so large
        // multi-chunk `agents.detail` responses can never reorder and corrupt framing.
        switch reassembler.push(buffer.data) {
        case .needMore:
            break
        case .complete(let complete):
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.handleReassembledMessage(complete)
                }
            }
        case .protocolError:
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.failAndClose()
                }
            }
        }
    }
}
