import Foundation

/// Thin Swift 6 bridge over the cross-platform Rust `adeck-remote-core-ffi`
/// static library (`AdeckDaemon/crates/adeck-remote-core-ffi`), backed by
/// `adeck-protocol` as the single source of truth for E2EE v2, TOFU pinning
/// evaluation, P2P DataChannel chunk reassembly, socket heartbeat watchdogs,
/// and canonical terminal title/subtitle resolution.
enum AdeckRemoteCoreFFI {
    struct KeypairPayload: Decodable, Sendable {
        let secret_key_b64: String
        let public_key_b64: String
        let fingerprint_hex: String
        let short_fingerprint: String
    }

    struct TofuPinPayload: Decodable, Sendable {
        let status: String
        let public_key_b64: String?
        let pinned_fingerprint: String?
        let received_fingerprint: String?
        let received_public_key_b64: String?
    }

    struct MismatchPayload: Decodable, Sendable {
        let pinned_fingerprint: String
        let received_fingerprint: String
        let received_public_key_b64: String
    }

    struct TerminalPresentationPayload: Decodable, Sendable {
        let title: String
        let subtitle: String
        let has_live_agent: Bool
    }

    static func takeString(_ ptr: UnsafeMutablePointer<CChar>?) -> String? {
        guard let ptr else { return nil }
        defer { adeck_rc_string_free(ptr) }
        return String(cString: ptr)
    }

    static func takeBytes(_ ptr: UnsafeMutablePointer<UInt8>?, count: Int) -> Data {
        guard let ptr, count > 0 else { return Data() }
        defer { adeck_rc_bytes_free(ptr, count) }
        return Data(bytes: ptr, count: count)
    }

    static func withOptionalCString<R>(
        _ value: String?,
        _ body: (UnsafePointer<CChar>?) throws -> R
    ) rethrows -> R {
        guard let value else { return try body(nil) }
        return try value.withCString { try body($0) }
    }

    static func mapError(_ status: Int32) -> RemoteE2EEClientError {
        switch status {
        case Int32(ADECK_RC_ERR_INVALID_BASE64.rawValue):
            return .invalidBase64
        case Int32(ADECK_RC_ERR_INVALID_KEY_LENGTH.rawValue):
            return .invalidKeyLength
        case Int32(ADECK_RC_ERR_ALL_ZERO_KEY.rawValue):
            return .allZeroKey
        case Int32(ADECK_RC_ERR_AUTH_FAILED.rawValue):
            return .authenticationFailed
        case Int32(ADECK_RC_ERR_SESSION_NOT_READY.rawValue):
            return .sessionNotReady
        default:
            return .invalidHandshake
        }
    }

    static func generateKeypair() -> KeypairPayload {
        guard let json = takeString(adeck_rc_keypair_generate_json()),
              let data = json.data(using: .utf8),
              let payload = try? JSONDecoder().decode(KeypairPayload.self, from: data) else {
            preconditionFailure("AdeckRemoteCore keypair generation failed")
        }
        return payload
    }

    static func keypair(fromSecretBytes secret: Data) throws -> KeypairPayload {
        var status: Int32 = -1
        let json: String? = secret.withUnsafeBytes { buf in
            let ptr = buf.bindMemory(to: UInt8.self).baseAddress
            return takeString(adeck_rc_keypair_from_secret_json(ptr, secret.count, &status))
        }
        guard status == Int32(ADECK_RC_OK.rawValue),
              let json,
              let data = json.data(using: .utf8),
              let payload = try? JSONDecoder().decode(KeypairPayload.self, from: data) else {
            throw mapError(status)
        }
        return payload
    }

    static func decodeCanonicalBase64(_ value: String, expectedLength: Int? = nil) throws -> Data {
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen: Int = 0
        let status = value.withCString { cstr in
            adeck_rc_decode_canonical_b64(cstr, expectedLength ?? 0, &outPtr, &outLen)
        }
        guard status == Int32(ADECK_RC_OK.rawValue) else {
            throw mapError(status)
        }
        return takeBytes(outPtr, count: outLen)
    }

    static func decodePublicKeyBase64(_ value: String) throws -> Data {
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen: Int = 0
        let status = value.withCString { cstr in
            adeck_rc_decode_public_key_b64(cstr, &outPtr, &outLen)
        }
        guard status == Int32(ADECK_RC_OK.rawValue) else {
            throw mapError(status)
        }
        return takeBytes(outPtr, count: outLen)
    }

    static func fingerprintHex(publicKey: Data) -> String {
        publicKey.withUnsafeBytes { buf in
            let ptr = buf.bindMemory(to: UInt8.self).baseAddress
            return takeString(adeck_rc_fingerprint_hex(ptr, publicKey.count)) ?? ""
        }
    }

    static func shortFingerprint(publicKey: Data) -> String {
        publicKey.withUnsafeBytes { buf in
            let ptr = buf.bindMemory(to: UInt8.self).baseAddress
            return takeString(adeck_rc_short_fingerprint(ptr, publicKey.count)) ?? ""
        }
    }

    static func evaluateTofuPin(
        pinnedKeyBase64: String?,
        advertisedKeyBase64: String
    ) throws -> TofuPinPayload {
        var status: Int32 = -1
        let json: String? = withOptionalCString(pinnedKeyBase64) { pinnedPtr in
            advertisedKeyBase64.withCString { advPtr in
                takeString(adeck_rc_evaluate_tofu_pin_json(pinnedPtr, advPtr, &status))
            }
        }
        guard status == Int32(ADECK_RC_OK.rawValue),
              let json,
              let data = json.data(using: .utf8),
              let payload = try? JSONDecoder().decode(TofuPinPayload.self, from: data) else {
            throw mapError(status)
        }
        return payload
    }

    static func mapSpliceCloseCode(_ rawValue: Int) -> String {
        let code = UInt16(clamping: max(0, rawValue))
        return takeString(adeck_rc_splice_close_code_error(code)) ?? "network"
    }

    static func hostLacksP2PE2EECapability(_ capabilities: [String]?) -> Bool {
        guard let capabilities,
              let data = try? JSONEncoder().encode(capabilities),
              let json = String(data: data, encoding: .utf8) else {
            return false
        }
        return json.withCString { adeck_rc_host_lacks_p2p_e2ee_json($0) }
    }

    static func resolveTerminalPresentation(
        name: String,
        cwd: String?,
        agentName: String?,
        remoteHost: String?,
        matchingAgentTitle: String?,
        matchingAgentCwd: String?,
        matchingAgentDisplayName: String?,
        hasMatchingAgent: Bool,
        deviceName: String,
        fallbackTitle: String
    ) -> TerminalPresentationPayload? {
        let json: String? = name.withCString { namePtr in
            withOptionalCString(cwd) { cwdPtr in
                withOptionalCString(agentName) { agentNamePtr in
                    withOptionalCString(remoteHost) { hostPtr in
                        withOptionalCString(matchingAgentTitle) { mTitlePtr in
                            withOptionalCString(matchingAgentCwd) { mCwdPtr in
                                withOptionalCString(matchingAgentDisplayName) { mDisplayPtr in
                                    deviceName.withCString { devPtr in
                                        fallbackTitle.withCString { fbPtr in
                                            takeString(adeck_rc_resolve_terminal_presentation_json(
                                                namePtr,
                                                cwdPtr,
                                                agentNamePtr,
                                                hostPtr,
                                                mTitlePtr,
                                                mCwdPtr,
                                                mDisplayPtr,
                                                hasMatchingAgent,
                                                devPtr,
                                                fbPtr
                                            ))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(TerminalPresentationPayload.self, from: data)
    }

    static func evaluateSocketHeartbeat(
        now: Date,
        openedAt: Date,
        lastPong: Date,
        lastActivityAt: Date,
        lastTickAt: Date,
        probeGraceUntil: Date,
        tickIndex: Int
    ) -> Int32 {
        adeck_rc_evaluate_socket_heartbeat(
            now.timeIntervalSince1970,
            openedAt.timeIntervalSince1970,
            lastPong.timeIntervalSince1970,
            lastActivityAt.timeIntervalSince1970,
            lastTickAt.timeIntervalSince1970,
            probeGraceUntil.timeIntervalSince1970,
            lastPong != .distantPast,
            Int64(tickIndex)
        )
    }
}
