import Foundation
import os
import Security

enum RemoteTransport {
    private final class SessionBox: @unchecked Sendable {
        var session: URLSession
        var lastResetAt: Date = .distantPast
        init(session: URLSession) {
            self.session = session
        }
    }

    private static let box = OSAllocatedUnfairLock(initialState: SessionBox(session: makeSession()))

    private static func makeSession() -> URLSession {
        // Ephemeral session without shared cookies, disk cache, or credentials
        // prevents HTTP state from leaking across simultaneously logged-in accounts.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }

    static var session: URLSession {
        box.withLock { $0.session }
    }

    /// Replaces the shared `URLSession` with a fresh ephemeral instance so wedged
    /// iOS CFNetwork TCP/HTTP2 pools and negative DNS caches left behind by a
    /// network outage or background suspension are bypassed immediately.
    /// Existing in-flight tasks finish cleanly via `finishTasksAndInvalidate()`.
    @discardableResult
    static func resetSession(force: Bool = false) -> Bool {
        let oldSession: URLSession? = box.withLock { state in
            let now = Date()
            if !force && now.timeIntervalSince(state.lastResetAt) < 1.0 {
                return nil
            }
            let previous = state.session
            state.session = makeSession()
            state.lastResetAt = now
            return previous
        }
        oldSession?.finishTasksAndInvalidate()
        return oldSession != nil
    }
}

struct RemoteUser: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let username: String
    let email: String?
    let email_verified: Bool?
    let requires_email_binding: Bool?

    init(
        id: String,
        username: String,
        email: String? = nil,
        email_verified: Bool? = nil,
        requires_email_binding: Bool? = nil
    ) {
        self.id = id
        self.username = username
        self.email = email
        self.email_verified = email_verified
        self.requires_email_binding = requires_email_binding
    }
}
struct RemoteLogin: Codable, Equatable, Sendable {
    let token: String
    let auth_session_id: String
    let user: RemoteUser
}
struct RemoteIdentity: Codable, Sendable { let user: RemoteUser; let auth_session_id: String }
struct RemoteDevice: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let host_name: String?
    let label: String?
    let e2ee_public_key: String?
    let e2ee_key_fingerprint: String?
    let online: Bool
    let last_seen: String
    let terminal_count: Int
    let capabilities: [String]?

    var supportsEncryptedDeviceChannel: Bool {
        online && (capabilities?.contains("device_e2ee_v2") == true)
    }

    init(
        id: String,
        name: String,
        host_name: String? = nil,
        label: String? = nil,
        e2ee_public_key: String? = nil,
        e2ee_key_fingerprint: String? = nil,
        online: Bool,
        last_seen: String,
        terminal_count: Int,
        capabilities: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.host_name = host_name
        self.label = label
        self.e2ee_public_key = e2ee_public_key
        self.e2ee_key_fingerprint = e2ee_key_fingerprint
        self.online = online
        self.last_seen = last_seen
        self.terminal_count = terminal_count
        self.capabilities = capabilities
    }
}
struct RemoteDeviceSummary: Codable, Sendable, Equatable {
    let id: String
    let name: String
    let host_name: String?
    let label: String?
    let e2ee_public_key: String?
    let e2ee_key_fingerprint: String?
}
struct RemoteDeviceUpdate: Codable, Sendable, Equatable {
    let device_id: String
    let name: String
    let host_name: String?
    let label: String?
}
struct RemoteDevicePresence: Codable, Sendable, Equatable {
    let device_id: String
    let online: Bool
    let capabilities: [String]
    let host_public_key_b64: String?

    init(device_id: String, online: Bool, capabilities: [String], host_public_key_b64: String? = nil) {
        self.device_id = device_id
        self.online = online
        self.capabilities = capabilities
        self.host_public_key_b64 = host_public_key_b64
    }
}

struct RemoteTerminal: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let ended: Bool
    let cwd: String?
    let agent_name: String?
    let remote_host: String?

    init(
        id: String,
        name: String,
        ended: Bool,
        cwd: String? = nil,
        agent_name: String? = nil,
        remote_host: String? = nil
    ) {
        self.id = id
        self.name = name
        self.ended = ended
        self.cwd = cwd
        self.agent_name = agent_name
        self.remote_host = remote_host
    }

    struct Presentation: Equatable, Sendable {
        let title: String
        let subtitle: String
        let hasLiveAgent: Bool
    }

    /// Resolves a clean, disambiguated title and subtitle for mobile terminal lists
    /// and navigation bars, preferring live Agent session titles and stripping
    /// Ghostty's `"👻"` placeholder, raw `/Users/...` paths, and bare `user@host`
    /// shell prompt titles even when connected to an older Mac host.
    ///
    /// Backed by the single cross-platform Rust implementation in
    /// `adeck-protocol::remote_title` via `AdeckRemoteCoreFFI`.
    func resolvedPresentation(
        matchingAgent: RemoteAgent?,
        deviceName: String
    ) -> Presentation {
        let fallback = String(localized: "Terminal")
        if let resolved = AdeckRemoteCoreFFI.resolveTerminalPresentation(
            name: name,
            cwd: cwd,
            agentName: agent_name,
            remoteHost: remote_host,
            matchingAgentTitle: matchingAgent?.title,
            matchingAgentCwd: matchingAgent?.cwd,
            matchingAgentDisplayName: matchingAgent?.display_name,
            hasMatchingAgent: matchingAgent != nil,
            deviceName: deviceName,
            fallbackTitle: fallback
        ) {
            return Presentation(
                title: resolved.title,
                subtitle: resolved.subtitle,
                hasLiveAgent: resolved.has_live_agent
            )
        }
        return Presentation(
            title: fallback,
            subtitle: deviceName,
            hasLiveAgent: matchingAgent != nil || agent_name != nil
        )
    }
}
struct RemoteServerProvidersPayload: Codable, Equatable, Sendable {
    let mode: String?
    let password_auth: Bool?
    let registration_enabled: Bool?

    init(
        mode: String? = nil,
        password_auth: Bool? = nil,
        registration_enabled: Bool? = nil
    ) {
        self.mode = mode
        self.password_auth = password_auth
        self.registration_enabled = registration_enabled
    }
}
struct RemoteIdentitiesResponse: Codable, Equatable, Sendable {
    let has_password: Bool
}
struct RemoteLoginSession: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let device_name: String
    let platform: String
    let last_seen: String
    let is_current: Bool
}
struct RemoteUsernameAvailability: Codable, Equatable, Sendable {
    let username: String
    let valid: Bool
    let available: Bool
    let is_current: Bool
    let reason: String?
}
struct RemoteUpdateCredentialsResponse: Codable, Equatable, Sendable {
    let user: RemoteUser
    let has_password: Bool
}
struct RemoteResponse<T: Decodable>: Decodable { let data: T }
struct RemoteAPIError: Error, LocalizedError {
    let code: String
    let status: Int
    var unauthorized: Bool { status == 401 }
    var errorDescription: String? {
        switch code {
        case "invalid_credentials": return String(localized: "Incorrect username or password.")
        case "username_taken": return String(localized: "This username is already taken.")
        case "registration_disabled": return String(localized: "New account registration is disabled on this server.")
        case "invalid_username": return String(localized: "Use 3–64 letters, numbers, dots, dashes or underscores.")
        case "invalid_password": return String(localized: "Use a password with 8–256 characters.")
        case "invalid_current_password": return String(localized: "Current password is incorrect.")
        case "invalid_label": return String(localized: "Use 1–128 characters without line breaks.")
        case "session_revoked", "unauthorized": return String(localized: "This login was revoked. Please log in again.")
        case "account_disabled": return String(localized: "Your account has been disabled.")
        case "device_offline": return String(localized: "This remote host is offline.")
        case "terminal_ended": return String(localized: "This terminal has ended.")
        case "terminal_busy": return String(localized: "This terminal is being controlled by another device.")
        case "agent_busy": return String(localized: "The Agent is still working. Wait for it to finish, then send again.")
        case "agent_target_changed", "invalid_agent_target":
            return String(localized: "The Agent moved or restarted. Return to the Agent list and try again.")
        case "agent_input_rejected":
            return String(localized: "The instruction could not be delivered. Your text has been kept for retrying.")
        case "question_terminal_required":
            return String(localized: "This Agent’s interactive prompt needs to be answered directly in Terminal.")
        case "question_prompt_not_visible":
            return String(localized: "The interactive prompt is no longer visible in Terminal. Open Terminal to verify or answer.")
        case "invalid_agent_answer":
            return String(localized: "Please select an option or enter an answer before submitting.")
        case "agent_launch_failed", "invalid_agent_launch":
            return String(localized: "The Agent could not be started with the selected execution permissions.")
        case "agent_close_failed":
            return String(localized: "The Agent session could not be closed. Refresh and try again.")
        case "invalid_resume_session_id":
            return String(localized: "The selected session is no longer available. Choose another session.")
        case "resume_session_unavailable":
            return String(localized: "This session cannot be resumed or is already running.")
        case "invalid_reasoning_effort":
            return String(localized: "The selected thinking depth is not supported by this Agent or model.")
        case "agent_sessions_timeout":
            return String(localized: "Session loading timed out. Try again.")
        case "bot_busy":
            return String(localized: "A Bot is already working. Wait for the current run to finish.")
        case "conversation_changed":
            return String(localized: "The Bot conversation changed. Your message has been kept for retrying.")
        case "bot_unsupported":
            return String(localized: "Update Adeck on this remote host to use Bots.")
        case "bots_disabled":
            return String(localized: "Bots is disabled on this remote host. Enable it in Adeck Settings to run remote Bot tasks.")
        case "adeck_daemon_unavailable":
            return String(localized: "Adeck Daemon is not running on this remote host. Start Adeck and try again.")
        case "provider_offline":
            return String(localized: "Adeck desktop app is not open on this remote host. Open Adeck on your Mac and try again.")
        case "bot_rpc_failed", "rpc_failed", "internal_error", "encode_failed":
            return String(localized: "The remote host could not complete this Bot request. Try again.")
        case "conversation_not_found":
            return String(localized: "This Bot session no longer exists. Refresh to load the latest session.")
        case "invalid_conversation_id":
            return String(localized: "This Bot session is invalid. Refresh and try again.")
        case "invalid_bot_message", "invalid_text", "empty_message":
            return String(localized: "This message can’t be sent. Review it and try again.")
        case "remote_access_disabled":
            return String(localized: "Remote Access is disabled on this remote host.")
        case "device_online":
            return String(localized: "This remote host is currently online. Disconnect or sign out on the host before removing it.")
        case "timeout":
            return String(localized: "The remote host took too long to respond. Try again.")
        case "invalid_directory_path": return String(localized: "This directory path is invalid.")
        case "directory_not_found": return String(localized: "This directory no longer exists.")
        case "directory_unreadable": return String(localized: "This directory can’t be opened.")
        case "directory_timeout": return String(localized: "Directory loading timed out. Try again.")
        case "invalid_file_path", "invalid_file_range": return String(localized: "This file path or range is invalid.")
        case "file_not_found": return String(localized: "This file no longer exists.")
        case "file_unreadable": return String(localized: "This file can’t be read on the remote host.")
        case "is_directory": return String(localized: "This item is a folder, not a file.")
        case "file_too_large": return String(localized: "Files larger than 1 GB cannot be transferred.")
        case "file_timeout": return String(localized: "File transfer timed out. Try again.")
        case "file_changed": return String(localized: "The file changed on the remote host during transfer. Try again.")
        case "operation_unknown": return String(localized: "The operation could not be confirmed. Refresh the terminal list before trying again.")
        case "host_key_mismatch": return String(localized: "This remote host’s encryption key changed since you last connected. Re-trust the new key if you reinstalled Adeck on this remote host.")
        case "e2ee_required", "plaintext_relay_disabled": return String(localized: "Update Adeck on this remote host to enable end-to-end encrypted relay.")
        case "e2ee_handshake_failed": return String(localized: "End-to-end encryption handshake failed. Check your connection and try again.")
        case "forbidden", "not_found": return String(localized: "You do not have access to this device or terminal.")
        default: return String(localized: "Unable to connect. Check your connection and try again.")
        }
    }
}

enum RemoteKeychain {
    static let legacyLoginAccount = "login"
    static let accountsVaultAccount = "accounts.v1"
    static let service = (Bundle.main.bundleIdentifier ?? "dev.adeck.ios") + ".remote-access"

    static func read(account: String = legacyLoginAccount) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess else { return nil }
        return value as? Data
    }

    static func save(_ data: Data?, account: String = legacyLoginAccount) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        guard let data else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw RemoteAPIError(code: "keychain", status: 0)
            }
            return
        }
        let values: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else {
                throw RemoteAPIError(code: "keychain", status: 0)
            }
        } else if status != errSecSuccess {
            throw RemoteAPIError(code: "keychain", status: 0)
        }
    }
}

@MainActor
final class RemoteAPI {
    var baseURL: URL
    var token: String?
    /// Optional E2EE v2 Device Channel RPC hook (`device_e2ee_v2`). When returning
    /// non-nil JSON bytes for `data`, direct device RPCs bypass plaintext HTTP.
    var deviceRPCRouter: ((_ deviceID: String, _ method: String, _ params: [String: Any]) async throws -> Data?)?
    init(baseURL: URL, token: String? = nil) { self.baseURL = baseURL; self.token = token }
    nonisolated static func serverURL(_ value: String) throws -> URL {
        guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.host != nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.scheme == "http" || url.scheme == "https"
        else { throw RemoteAPIError(code: "invalid_server", status: 0) }
        return url
    }
    func requestURL(for path: String) -> URL {
        let parts = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let base = baseURL.appendingPathComponent("api/" + String(parts[0]))
        guard parts.count == 2,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return base
        }
        components.percentEncodedQuery = String(parts[1])
        return components.url ?? base
    }

    func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> T {
        var request = URLRequest(url: requestURL(for: path))
        request.httpMethod = method
        request.timeoutInterval = 15
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await RemoteTransport.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw RemoteAPIError(code: "network", status: 0) }
        guard (200..<300).contains(http.statusCode) else {
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let code = (object?["error"] as? [String: Any])?["code"] as? String ?? "network"
            throw RemoteAPIError(code: code, status: http.statusCode)
        }
        return try JSONDecoder().decode(RemoteResponse<T>.self, from: data).data
    }

    /// Lightweight unauthenticated reachability check used at launch to trigger
    /// the iOS Wireless Data permission prompt before the user attempts to sign in.
    func probeHealth() async throws {
        var request = URLRequest(url: requestURL(for: "health"))
        request.httpMethod = "GET"
        request.timeoutInterval = 8
        let (_, response) = try await RemoteTransport.session.data(for: request)
        guard response is HTTPURLResponse else {
            throw RemoteAPIError(code: "network", status: 0)
        }
    }

    nonisolated static func isNetworkPermissionOrOfflineError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .notConnectedToInternet, .dataNotAllowed, .networkConnectionLost, .internationalRoamingOff:
            return true
        default:
            return false
        }
    }

    nonisolated static func userFacingErrorMessage(for error: Error) -> String {
        if isNetworkPermissionOrOfflineError(error) {
            return String(localized: "Unable to access the network. Allow Wireless Data for Adeck in Settings and try again.")
        }
        return error.localizedDescription
    }

    func directories(
        deviceID: String,
        path: String?,
        includeHidden: Bool
    ) async throws -> RemoteDirectoryListing {
        var body: [String: Any] = ["include_hidden": includeHidden]
        if let path { body["path"] = path }
        if let data = try await deviceRPCRouter?(deviceID, "directories.list", body) {
            return try JSONDecoder().decode(RemoteDirectoryListing.self, from: data)
        }
        return try await request(
            "devices/" + deviceID + "/directories",
            method: "POST",
            body: body
        )
    }

    func filesList(
        deviceID: String,
        path: String?,
        includeHidden: Bool,
        offset: Int = 0,
        limit: Int = 200
    ) async throws -> RemoteFileListing {
        var body: [String: Any] = [
            "include_hidden": includeHidden,
            "offset": offset,
            "limit": limit,
        ]
        if let path { body["path"] = path }
        if let data = try await deviceRPCRouter?(deviceID, "files.list", body) {
            return try JSONDecoder().decode(RemoteFileListing.self, from: data)
        }
        return try await request(
            "devices/" + deviceID + "/files/list",
            method: "POST",
            body: body
        )
    }

    func fileStat(deviceID: String, path: String) async throws -> RemoteFileStat {
        if let data = try await deviceRPCRouter?(deviceID, "files.stat", ["path": path]) {
            return try JSONDecoder().decode(RemoteFileStat.self, from: data)
        }
        return try await request(
            "devices/" + deviceID + "/files/stat",
            method: "POST",
            body: ["path": path]
        )
    }

    func fileChunk(
        deviceID: String,
        path: String,
        offset: UInt64,
        length: Int,
        compress: Bool = true
    ) async throws -> RemoteFileChunk {
        try await request(
            "devices/" + deviceID + "/files/chunk",
            method: "POST",
            body: [
                "path": path,
                "offset": NSNumber(value: offset),
                "length": length,
                "compress": compress,
            ]
        )
    }

    func agentDetail(
        deviceID: String,
        sessionID: String,
        terminalID: String?,
        source: String?,
        cwd: String?,
        transcriptPath: String? = nil,
        maxTurns: Int = 30,
        beforeTurnIndex: Int? = nil
    ) async throws -> RemoteAgentExecutionDetail {
        switch try await agentDetailResult(
            deviceID: deviceID,
            sessionID: sessionID,
            terminalID: terminalID,
            source: source,
            cwd: cwd,
            transcriptPath: transcriptPath,
            maxTurns: maxTurns,
            beforeTurnIndex: beforeTurnIndex,
            knownContentSignature: nil
        ) {
        case .detail(let detail):
            return detail
        case .unchanged:
            throw RemoteAPIError(code: "invalid_response", status: 502)
        }
    }

    func agentDetailResult(
        deviceID: String,
        sessionID: String,
        terminalID: String?,
        source: String?,
        cwd: String?,
        transcriptPath: String? = nil,
        maxTurns: Int = 30,
        beforeTurnIndex: Int? = nil,
        knownContentSignature: Int? = nil
    ) async throws -> RemoteAgentDetailFetchResult {
        var body: [String: Any] = [
            "session_id": sessionID,
            "max_turns": maxTurns,
        ]
        if let terminalID, !terminalID.isEmpty { body["terminal_id"] = terminalID }
        if let source, !source.isEmpty { body["source"] = source }
        if let cwd, !cwd.isEmpty { body["cwd"] = cwd }
        if let transcriptPath, !transcriptPath.isEmpty { body["transcript_path"] = transcriptPath }
        if let beforeTurnIndex, beforeTurnIndex >= 0 {
            body["before_turn_index"] = beforeTurnIndex
        } else if let knownContentSignature {
            body["known_content_signature"] = knownContentSignature
        }
        if let data = try await deviceRPCRouter?(deviceID, "agents.detail", body) {
            return try await RemoteBackgroundJSONDecoder.decode(RemoteAgentDetailFetchResult.self, from: data)
        }
        return try await request(
            "devices/" + deviceID + "/agent-detail",
            method: "POST",
            body: body
        )
    }

    /// Fetches the lightweight machine-wide historical session metadata index
    /// over the encrypted device channel (`agents.history`).
    func agentHistory(
        deviceID: String,
        maxTotal: Int? = nil,
        limitPerDir: Int? = nil,
        knownSignature: Int64? = nil
    ) async throws -> RemoteHistoryIndexResponse? {
        var body: [String: Any] = [:]
        if let maxTotal, maxTotal > 0 { body["max_total"] = maxTotal }
        if let limitPerDir, limitPerDir > 0 { body["limit_per_dir"] = limitPerDir }
        if let knownSignature { body["known_signature"] = NSNumber(value: knownSignature) }
        guard let data = try await deviceRPCRouter?(deviceID, "agents.history", body) else {
            return nil
        }
        return try await RemoteBackgroundJSONDecoder.decode(RemoteHistoryIndexResponse.self, from: data)
    }

    /// Runs unified full-text session search across running Agents, Bots, and
    /// historical CLI transcripts over the encrypted device channel (`sessions.search`).
    func searchUnifiedSessions(
        deviceID: String,
        query: String,
        scope: String = "all",
        limit: Int = 50
    ) async throws -> RemoteUnifiedSessionSearchResponse? {
        let body: [String: Any] = [
            "query": query,
            "scope": scope,
            "limit": limit,
        ]
        guard let data = try await deviceRPCRouter?(deviceID, "sessions.search", body) else {
            return nil
        }
        return try await RemoteBackgroundJSONDecoder.decode(RemoteUnifiedSessionSearchResponse.self, from: data)
    }
}

@MainActor
final class RemoteSocket {
    var onMessage: (([String: Any]) -> Void)?
    var onClose: ((Error?) -> Void)?
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var sends: Task<Void, Never>?
    private var queuedSendCount = 0
    enum HeartbeatDecision: Equatable, Sendable {
        case healthy
        case probeNow
        case staleClose
    }

    private static let maxQueuedSends = 512
    private var generation = UUID()
    private var openedAt = Date.distantPast
    private(set) var lastPong = Date.distantPast
    private(set) var lastActivityAt = Date.distantPast
    private var probeGraceUntil = Date.distantPast

    /// Evaluates whether the heartbeat loop should stay healthy, delegate to an
    /// active probe after an iOS suspension / wall-clock jump, or close a stale socket.
    /// Backed by the shared Rust `adeck-protocol::client_policy::evaluate_socket_heartbeat`.
    nonisolated static func evaluateHeartbeat(
        now: Date,
        openedAt: Date,
        lastPong: Date,
        lastActivityAt: Date,
        lastTickAt: Date,
        probeGraceUntil: Date,
        tickIndex: Int
    ) -> HeartbeatDecision {
        switch AdeckRemoteCoreFFI.evaluateSocketHeartbeat(
            now: now,
            openedAt: openedAt,
            lastPong: lastPong,
            lastActivityAt: lastActivityAt,
            lastTickAt: lastTickAt,
            probeGraceUntil: probeGraceUntil,
            tickIndex: tickIndex
        ) {
        case Int32(ADECK_RC_HEARTBEAT_PROBE_NOW.rawValue):
            return .probeNow
        case Int32(ADECK_RC_HEARTBEAT_STALE_CLOSE.rawValue):
            return .staleClose
        default:
            return .healthy
        }
    }

    func open(api: RemoteAPI, role: String) {
        close()
        generation = UUID()
        let current = generation
        guard var components = URLComponents(
            url: api.baseURL.appendingPathComponent("api/ws/" + role),
            resolvingAgainstBaseURL: false
        ) else {
            onClose?(RemoteAPIError(code: "invalid_server", status: 0))
            return
        }
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        guard let url = components.url else {
            onClose?(RemoteAPIError(code: "invalid_server", status: 0))
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("Bearer " + (api.token ?? ""), forHTTPHeaderField: "Authorization")
        let task = RemoteTransport.session.webSocketTask(with: request)
        task.maximumMessageSize = 400_000
        socket = task
        let now = Date()
        openedAt = now
        lastPong = .distantPast
        lastActivityAt = now
        task.resume()
        reader = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await task.receive()
                    guard let self, self.generation == current else { return }
                    let data: Data
                    switch message {
                    case .data(let bytes): data = bytes
                    case .string(let value): data = Data(value.utf8)
                    @unknown default: continue
                    }
                    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                    let now = Date()
                    self.lastActivityAt = now
                    if object["type"] as? String == "pong" { self.lastPong = now }
                    self.onMessage?(object)
                }
            } catch {
                guard let self, self.generation == current else { return }
                self.close()
                self.onClose?(error)
            }
        }
        heartbeat = Task { [weak self] in
            var lastTickAt = now
            for index in 0...Int.max {
                guard !Task.isCancelled, let self, self.generation == current else { return }
                let tickNow = Date()
                let decision = Self.evaluateHeartbeat(
                    now: tickNow,
                    openedAt: self.openedAt,
                    lastPong: self.lastPong,
                    lastActivityAt: self.lastActivityAt,
                    lastTickAt: lastTickAt,
                    probeGraceUntil: self.probeGraceUntil,
                    tickIndex: index
                )
                lastTickAt = tickNow
                switch decision {
                case .healthy:
                    self.send(["type": "ping"])
                case .probeNow:
                    self.probeNow(timeout: 2.5)
                case .staleClose:
                    self.close()
                    self.onClose?(RemoteAPIError(code: "network", status: 0))
                    return
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func send(_ object: [String: Any]) {
        guard let socket,
              queuedSendCount < Self.maxQueuedSends,
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        let previous = sends
        let current = generation
        queuedSendCount += 1
        sends = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer {
                if self.generation == current {
                    self.queuedSendCount = max(0, self.queuedSendCount - 1)
                }
            }
            guard !Task.isCancelled, self.generation == current else { return }
            do {
                try await socket.send(.string(text))
            } catch {
                guard self.generation == current else { return }
                self.close()
                self.onClose?(error)
            }
        }
    }
    private var probeTask: Task<Void, Never>?

    var isOpen: Bool { socket != nil }

    /// Sends an immediate application-level `ping` + WebSocket ping and verifies
    /// a `pong` arrives within `timeout` seconds. Used after iOS foreground resume
    /// or Wi-Fi/5G switch to reap silently half-open TCP sockets quickly.
    func probeNow(timeout: TimeInterval = 4.0) {
        guard let socket else { return }
        let baselinePong = lastPong
        let baselineActivity = lastActivityAt
        let current = generation
        probeGraceUntil = Date().addingTimeInterval(timeout + 1.0)
        send(["type": "ping"])
        socket.sendPing { [weak self] error in
            guard let error else { return }
            Task { @MainActor [weak self] in
                guard let self, self.generation == current, self.socket != nil else { return }
                if self.lastActivityAt <= baselineActivity && self.lastPong <= baselinePong {
                    self.close()
                    self.onClose?(error)
                }
            }
        }
        probeTask?.cancel()
        let nanos = UInt64(max(0.2, timeout) * 1_000_000_000)
        probeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self, self.generation == current, self.socket != nil else { return }
            if self.lastPong <= baselinePong && self.lastActivityAt <= baselineActivity {
                self.close()
                self.onClose?(RemoteAPIError(code: "network", status: 0))
            }
        }
    }

    func close() {
        generation = UUID()
        reader?.cancel(); heartbeat?.cancel(); sends?.cancel(); probeTask?.cancel()
        reader = nil; heartbeat = nil; sends = nil; probeTask = nil
        queuedSendCount = 0
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
        openedAt = .distantPast
        lastPong = .distantPast
        lastActivityAt = .distantPast
        probeGraceUntil = .distantPast
    }
}
