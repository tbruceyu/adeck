#if os(macOS)
import AdeckCore
import Darwin
import Foundation

/// Unified HTTP/1.1 + SSE client communicating with the local AdeckDaemon
/// service via the cross-platform Rust `Desktop/AdeckDeskCore` client
/// (`daemon_client.rs`), using authenticated loopback TCP/IP (`127.0.0.1:<port>`,
/// discovered from `<data_dir>/http.endpoint`) with transparent fallback to
/// the private Unix domain socket (`control.sock`).
final class AdeckDaemonClient: @unchecked Sendable {
    static let shared = AdeckDaemonClient()

    private static let ioQueue = DispatchQueue(
        label: "dev.adeck.desk-core.daemon-client",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Request timeout for fetching a fresh WeChat Claw QR ticket (exceeds daemon's 15s upstream timeout).
    static let weChatQRRequestTimeout: TimeInterval = 20
    /// Long-poll timeout for WeChat Claw QR status checks (exceeds daemon's 40s upstream timeout
    /// and WeChat iLink's ~30s server-side hold).
    static let weChatQRPollTimeout: TimeInterval = 55

    private let socketPathOverride: String?
    private let endpointFileOverride: String?
    private let expectedDataDirOverride: String?
    private let timeout: TimeInterval
    private let turnTimeout: TimeInterval
    private let rawClient: OpaquePointer?

    init(
        socketPath: String? = nil,
        endpointFilePath: String? = nil,
        expectedDataDir: String? = nil,
        timeout: TimeInterval = 8,
        turnTimeout: TimeInterval = 600
    ) {
        self.socketPathOverride = socketPath
        self.endpointFileOverride = endpointFilePath
        self.expectedDataDirOverride = expectedDataDir
        self.timeout = timeout
        self.turnTimeout = turnTimeout

        let effectiveEndpointFile: String? =
            (socketPath != nil && endpointFilePath == nil)
            ? nil
            : (endpointFilePath ?? SocketPath.adeckDaemonHTTPEndpointFilePath())
        let effectiveDataDir: String? =
            (socketPath != nil && endpointFilePath == nil)
            ? nil
            : (expectedDataDir ?? SocketPath.adeckDaemonDataDirectoryPath())
        let effectiveSocket: String = socketPath ?? Self.controlSocketPath

        self.rawClient = Self.makeRawClient(
            endpointFile: effectiveEndpointFile,
            expectedDataDir: effectiveDataDir,
            socketPath: effectiveSocket
        )
    }

    deinit {
        if let rawClient {
            adeck_desk_daemon_client_free(rawClient)
        }
    }

    static var controlSocketPath: String {
        SocketPath.adeckDaemonControlSocketPath()
    }

    private static func makeRawClient(
        endpointFile: String?,
        expectedDataDir: String?,
        socketPath: String?
    ) -> OpaquePointer? {
        func withOptCString<T>(_ s: String?, _ body: (UnsafePointer<CChar>?) -> T) -> T {
            if let s {
                return s.withCString(body)
            }
            return body(nil)
        }
        return withOptCString(endpointFile) { epPtr in
            withOptCString(expectedDataDir) { dirPtr in
                withOptCString(socketPath) { sockPtr in
                    adeck_desk_daemon_client_new(epPtr, dirPtr, sockPtr)
                }
            }
        }
    }

    func activeHTTPEndpoint() -> AdeckDaemonHTTPEndpoint? {
        if socketPathOverride != nil && endpointFileOverride == nil {
            return nil
        }
        let path = endpointFileOverride ?? SocketPath.adeckDaemonHTTPEndpointFilePath()
        let expected = expectedDataDirOverride ?? SocketPath.adeckDaemonDataDirectoryPath()
        return AdeckDaemonHTTPEndpoint.loadLive(fromFile: path, expectedDataDir: expected)
    }

    // MARK: - Rust AdeckDeskCore HTTP/1.1 + Chunked Utilities

    struct ParsedHTTPHeaders: Sendable {
        let statusCode: Int
        let isChunked: Bool
        let contentLength: Int?
    }

    static func parseHTTPHeaders(from headerData: Data) throws -> ParsedHTTPHeaders {
        struct RawHeaders: Decodable {
            let status_code: Int
            let is_chunked: Bool
            let content_length: Int?
        }
        let rawJSON = headerData.withUnsafeBytes { buf -> String? in
            guard let ptr = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            return DeskCoreFFIJSON.takeString(adeck_desk_daemon_parse_http_headers_json(ptr, buf.count))
        }
        guard let rawJSON,
              let parsed = DeskCoreFFIJSON.decode(RawHeaders.self, from: rawJSON) else {
            throw URLError(.badServerResponse)
        }
        return ParsedHTTPHeaders(
            statusCode: parsed.status_code,
            isChunked: parsed.is_chunked,
            contentLength: parsed.content_length
        )
    }

    static func decodeChunkedBody(_ raw: Data) throws -> Data {
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen: Int = 0
        let ok = raw.withUnsafeBytes { buf -> Bool in
            let ptr = buf.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return adeck_desk_daemon_decode_chunked_body(ptr, buf.count, &outPtr, &outLen)
        }
        guard ok else {
            throw URLError(.cannotDecodeContentData)
        }
        return DeskCoreFFIJSON.takeBytes(outPtr, count: outLen)
    }

    private final class DeskCancelHandle: @unchecked Sendable {
        let ptr: OpaquePointer?
        init() { self.ptr = adeck_desk_cancel_token_new() }
        func cancel() {
            if let ptr { adeck_desk_cancel_token_cancel(ptr) }
        }
        deinit {
            if let ptr { adeck_desk_cancel_token_free(ptr) }
        }
    }

    private func requestData(
        _ path: String,
        method: String = "GET",
        body: [String: Any]? = nil,
        longRunning: Bool = false,
        timeoutOverride: TimeInterval? = nil
    ) async throws -> Data {
        let requestTimeout = timeoutOverride ?? (longRunning ? turnTimeout : timeout)
        let bodyData = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        guard let clientPtr = rawClient else {
            throw URLError(.cannotConnectToHost)
        }

        let cancelHandle = DeskCancelHandle()
        let timeoutMs = UInt64(max(0.05, requestTimeout) * 1000.0)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.ioQueue.async {
                    var httpStatus: Int32 = 0
                    var outETag: UnsafeMutablePointer<CChar>?
                    var outBodyPtr: UnsafeMutablePointer<UInt8>?
                    var outBodyLen: Int = 0
                    var outErrCode: UnsafeMutablePointer<CChar>?
                    var outErr: UnsafeMutablePointer<CChar>?

                    let status: Int32 = method.withCString { methodPtr in
                        path.withCString { pathPtr in
                            if let bodyData {
                                return bodyData.withUnsafeBytes { rawBuf in
                                    let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                                    return adeck_desk_daemon_client_request(
                                        clientPtr,
                                        methodPtr,
                                        pathPtr,
                                        nil,
                                        base,
                                        rawBuf.count,
                                        timeoutMs,
                                        true,
                                        cancelHandle.ptr,
                                        nil,
                                        &httpStatus,
                                        &outETag,
                                        &outBodyPtr,
                                        &outBodyLen,
                                        &outErrCode,
                                        &outErr
                                    )
                                }
                            }
                            return adeck_desk_daemon_client_request(
                                clientPtr,
                                methodPtr,
                                pathPtr,
                                nil,
                                nil,
                                0,
                                timeoutMs,
                                true,
                                cancelHandle.ptr,
                                nil,
                                &httpStatus,
                                &outETag,
                                &outBodyPtr,
                                &outBodyLen,
                                &outErrCode,
                                &outErr
                            )
                        }
                    }

                    _ = DeskCoreFFIJSON.takeString(outETag)
                    let respBody = DeskCoreFFIJSON.takeBytes(outBodyPtr, count: outBodyLen)
                    let errCode = DeskCoreFFIJSON.takeString(outErrCode)
                    let errMessage = DeskCoreFFIJSON.takeString(outErr)

                    switch status {
                    case Int32(ADECK_DESK_OK.rawValue):
                        continuation.resume(returning: respBody)
                    case Int32(ADECK_DESK_ERR_CANCELLED.rawValue):
                        continuation.resume(throwing: CancellationError())
                    case Int32(ADECK_DESK_ERR_TIMEOUT.rawValue):
                        continuation.resume(throwing: URLError(.timedOut))
                    case Int32(ADECK_DESK_ERR_HTTP.rawValue):
                        var userInfo: [String: Any] = [
                            NSLocalizedDescriptionKey: errMessage ?? "HTTP \(httpStatus)",
                        ]
                        if let errCode, !errCode.isEmpty {
                            userInfo["AdeckDaemonErrorCode"] = errCode
                        }
                        continuation.resume(throwing: NSError(
                            domain: "AdeckDaemon",
                            code: Int(httpStatus),
                            userInfo: userInfo
                        ))
                    default:
                        continuation.resume(throwing: NSError(
                            domain: "AdeckDaemon",
                            code: Int(status),
                            userInfo: [
                                NSLocalizedDescriptionKey: errMessage ?? "AdeckDaemon request failed",
                            ]
                        ))
                    }
                }
            }
        } onCancel: {
            cancelHandle.cancel()
        }
    }

    func fetchHealth() async throws -> AdeckDaemonHealth {
        let data = try await requestData("/v1/health")
        return try JSONDecoder().decode(AdeckDaemonHealth.self, from: data)
    }

    /// Raw read-only GET helper used by the AdeckDaemon Debug Panel to inspect
    /// rich dispatch metadata and passive host sessions without duplicating transport.
    func fetchDebugData(_ path: String) async throws -> Data {
        try await requestData(path)
    }

    func fetchConfig() async throws -> AdeckDaemonConfig {
        struct Envelope: Decodable { let config: AdeckDaemonConfig }
        let data = try await requestData("/v1/config")
        return try JSONDecoder().decode(Envelope.self, from: data).config
    }

    @discardableResult
    func updateConfig(
        defaultCoordinatorCLI: String? = nil,
        defaultModel: String? = nil,
        defaultReasoningEffort: String? = nil,
        defaultPermissionMode: String? = nil,
        defaultWorkspace: String? = nil,
        permissionPolicy: String? = nil,
        turnTimeoutMinutes: Int? = nil,
        runtimeHomeAutoCleanupEnabled: Bool? = nil,
        runtimeHomeTTLDays: Int? = nil
    ) async throws -> AdeckDaemonConfig {
        struct Envelope: Decodable { let config: AdeckDaemonConfig }
        var body: [String: Any] = [:]
        if let defaultCoordinatorCLI { body["default_coordinator_cli"] = defaultCoordinatorCLI }
        if let defaultModel { body["default_model"] = defaultModel }
        if let defaultReasoningEffort { body["default_reasoning_effort"] = defaultReasoningEffort }
        if let defaultPermissionMode { body["default_permission_mode"] = defaultPermissionMode }
        if let defaultWorkspace { body["default_workspace"] = defaultWorkspace }
        if let permissionPolicy { body["permission_policy"] = permissionPolicy }
        if let turnTimeoutMinutes { body["turn_timeout_minutes"] = max(0, turnTimeoutMinutes) }
        if let runtimeHomeAutoCleanupEnabled {
            body["runtime_home_auto_cleanup_enabled"] = runtimeHomeAutoCleanupEnabled
        }
        if let runtimeHomeTTLDays {
            body["runtime_home_ttl_days"] = max(0, min(365, runtimeHomeTTLDays))
        }
        let data = try await requestData("/v1/config", method: "PATCH", body: body)
        return try JSONDecoder().decode(Envelope.self, from: data).config
    }

    struct DaemonCloudSession: Decodable, Equatable, Sendable {
        let serverURL: String
        let username: String
        let userID: String?
        let authSessionID: String?
        let token: String
        let platform: String
        let deviceID: String
        let deviceName: String

        enum CodingKeys: String, CodingKey {
            case serverURL = "server_url"
            case username
            case userID = "user_id"
            case authSessionID = "auth_session_id"
            case token
            case platform
            case deviceID = "device_id"
            case deviceName = "device_name"
        }
    }

    func fetchCloudStatus() async throws -> AdeckDaemonCloudStatus {
        struct Envelope: Decodable { let cloud: AdeckDaemonCloudStatus }
        let data = try await requestData("/v1/cloud/status")
        return try JSONDecoder().decode(Envelope.self, from: data).cloud
    }

    /// Fetch active cloud authentication credentials strictly over the private
    /// `0600` local Unix socket so Adeck Mac shares AdeckDaemon's login state.
    func fetchCloudSession() async throws -> DaemonCloudSession? {
        struct Envelope: Decodable {
            let authenticated: Bool
            let session: DaemonCloudSession?
        }
        let data = try await requestData("/v1/cloud/session")
        let env = try JSONDecoder().decode(Envelope.self, from: data)
        return env.authenticated ? env.session : nil
    }

    func registerCloud(
        serverURL: String,
        username: String,
        password: String
    ) async throws {
        _ = try await requestData(
            "/v1/cloud/register",
            method: "POST",
            body: [
                "server_url": serverURL,
                "username": username,
                "password": password,
            ]
        )
    }

    private static func defaultPersistedMacInstallationID() -> String? {
        guard let raw = UserDefaults.standard.string(forKey: "remote.installation")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              UUID(uuidString: raw) != nil else {
            return nil
        }
        return raw
    }

    func loginCloud(
        serverURL: String,
        username: String,
        password: String,
        deviceName: String,
        platform: String = "macos",
        installationID: String? = nil,
        autoSyncEnabled: Bool? = nil
    ) async throws -> AdeckDaemonCloudStatus {
        struct Envelope: Decodable { let cloud: AdeckDaemonCloudStatus }
        var body: [String: Any] = [
            "server_url": serverURL,
            "username": username,
            "password": password,
            "device_name": deviceName,
            "platform": platform,
        ]
        if let resolvedInstall = installationID ?? Self.defaultPersistedMacInstallationID(),
           !resolvedInstall.isEmpty {
            body["installation_id"] = resolvedInstall
        }
        if let autoSyncEnabled {
            body["auto_sync_enabled"] = autoSyncEnabled
        }
        let data = try await requestData(
            "/v1/cloud/login",
            method: "POST",
            body: body
        )
        return try JSONDecoder().decode(Envelope.self, from: data).cloud
    }

    @discardableResult
    func logoutCloud() async throws -> Bool {
        struct Envelope: Decodable { let revoked: Bool? }
        let data = try await requestData("/v1/cloud/logout", method: "POST", body: [:])
        return (try? JSONDecoder().decode(Envelope.self, from: data).revoked) ?? false
    }

    func configureCloud(
        serverURL: String,
        username: String,
        token: String,
        deviceName: String,
        userID: String? = nil,
        authSessionID: String? = nil,
        platform: String? = "macos",
        installationID: String? = nil,
        autoSyncEnabled: Bool = true,
        uploadScope: VaultUploadScope? = nil
    ) async throws -> AdeckDaemonCloudStatus {
        struct Envelope: Decodable { let cloud: AdeckDaemonCloudStatus }
        var body: [String: Any] = [
            "server_url": serverURL,
            "username": username,
            "token": token,
            "device_name": deviceName,
            "auto_sync_enabled": autoSyncEnabled,
        ]
        if let uploadScope { body["upload_scope"] = uploadScope.toDictionary() }
        if let userID, !userID.isEmpty { body["user_id"] = userID }
        if let authSessionID, !authSessionID.isEmpty { body["auth_session_id"] = authSessionID }
        if let platform, !platform.isEmpty { body["platform"] = platform }
        if let resolvedInstall = installationID ?? Self.defaultPersistedMacInstallationID(),
           !resolvedInstall.isEmpty {
            body["installation_id"] = resolvedInstall
        }
        let data = try await requestData(
            "/v1/cloud/configure",
            method: "POST",
            body: body
        )
        return try JSONDecoder().decode(Envelope.self, from: data).cloud
    }

    func updateUploadScope(_ scope: VaultUploadScope) async throws -> AdeckDaemonCloudStatus {
        struct Envelope: Decodable { let cloud: AdeckDaemonCloudStatus }
        let data = try await requestData(
            "/v1/cloud/scope",
            method: "POST",
            body: scope.toDictionary()
        )
        return try JSONDecoder().decode(Envelope.self, from: data).cloud
    }

    struct DaemonRemoteHostStatus: Decodable, Equatable, Sendable {
        let enabled: Bool
        let bots_enabled: Bool?
        let connected: Bool
        let server_url: String?
        let server_device_id: String?
        let installation_id: String?
        let device_label: String?
        let host_e2ee_public_key_b64: String?
        let host_e2ee_fingerprint: String?
        let active_sessions: Int
        let active_p2p_sessions: Int
        let active_processing: Int?
        let mounted_provider_count: Int
        let credential_source: String?
        let username: String?
        let last_error: String?
    }

    func fetchRemoteHostStatus() async throws -> DaemonRemoteHostStatus {
        let data = try await requestData("/v1/remote-host/status")
        return try JSONDecoder().decode(DaemonRemoteHostStatus.self, from: data)
    }

    @discardableResult
    func updateRemoteHostConfig(
        enabled: Bool? = nil,
        botsEnabled: Bool? = nil,
        deviceLabel: String? = nil,
        installationID: String? = nil,
        e2eeSecretKeyB64: String? = nil
    ) async throws -> DaemonRemoteHostStatus {
        struct Envelope: Decodable { let remote_host: DaemonRemoteHostStatus }
        var body: [String: Any] = [:]
        if let enabled { body["enabled"] = enabled }
        if let botsEnabled { body["bots_enabled"] = botsEnabled }
        if let deviceLabel { body["device_label"] = deviceLabel }
        if let installationID, !installationID.isEmpty {
            body["installation_id"] = installationID
        }
        if let e2eeSecretKeyB64, !e2eeSecretKeyB64.isEmpty {
            body["e2ee_secret_key_b64"] = e2eeSecretKeyB64
        }
        let data = try await requestData(
            "/v1/remote-host/config",
            method: "POST",
            body: body
        )
        return try JSONDecoder().decode(Envelope.self, from: data).remote_host
    }

    @discardableResult
    func saveRemoteHostCredentials(
        serverURL: String,
        username: String,
        token: String,
        deviceName: String,
        userID: String? = nil,
        authSessionID: String? = nil,
        installationID: String? = nil,
        e2eeSecretKeyB64: String? = nil
    ) async throws -> DaemonRemoteHostStatus {
        struct Envelope: Decodable { let remote_host: DaemonRemoteHostStatus }
        var body: [String: Any] = [
            "server_url": serverURL,
            "username": username,
            "token": token,
            "device_name": deviceName,
            "platform": "macos",
        ]
        if let userID, !userID.isEmpty { body["user_id"] = userID }
        if let authSessionID, !authSessionID.isEmpty { body["auth_session_id"] = authSessionID }
        if let installationID, !installationID.isEmpty {
            body["installation_id"] = installationID
            body["device_id"] = installationID
        }
        if let e2eeSecretKeyB64, !e2eeSecretKeyB64.isEmpty {
            body["e2ee_secret_key_b64"] = e2eeSecretKeyB64
        }
        let data = try await requestData(
            "/v1/remote-host/credentials",
            method: "POST",
            body: body
        )
        return try JSONDecoder().decode(Envelope.self, from: data).remote_host
    }

    @discardableResult
    func clearRemoteHostCredentials() async throws -> DaemonRemoteHostStatus {
        struct Envelope: Decodable { let remote_host: DaemonRemoteHostStatus }
        let data = try await requestData("/v1/remote-host/credentials", method: "DELETE")
        return try JSONDecoder().decode(Envelope.self, from: data).remote_host
    }

    struct CloudProjectsEnvelope: Decodable, Sendable {
        let cloud: AdeckDaemonCloudStatus
        let projects: [VaultSyncProjectItem]
    }

    func fetchCloudProjects(refresh: Bool = false) async throws -> CloudProjectsEnvelope {
        let path = refresh ? "/v1/cloud/projects?refresh=true" : "/v1/cloud/projects"
        let data = try await requestData(path)
        return try JSONDecoder().decode(CloudProjectsEnvelope.self, from: data)
    }

    func updateCloudWhitelist(
        replace: [String]? = nil,
        add: [String] = [],
        remove: [String] = [],
        autoEnableSessions: Bool = true,
        triggerSync: Bool = true
    ) async throws -> CloudProjectsEnvelope {
        var body: [String: Any] = [
            "add": add,
            "remove": remove,
            "auto_enable_sessions": autoEnableSessions,
            "trigger_sync": triggerSync,
        ]
        if let replace {
            body["project_whitelist"] = replace
        }
        let data = try await requestData("/v1/cloud/whitelist", method: "POST", body: body)
        return try JSONDecoder().decode(CloudProjectsEnvelope.self, from: data)
    }

    func updateCloudSettings(
        autoSyncEnabled: Bool? = nil,
        redactSecrets: Bool? = nil,
        uploadScope: VaultUploadScope? = nil
    ) async throws -> AdeckDaemonCloudStatus {
        struct Envelope: Decodable { let cloud: AdeckDaemonCloudStatus }
        var body: [String: Any] = [:]
        if let autoSyncEnabled { body["auto_sync_enabled"] = autoSyncEnabled }
        if let redactSecrets { body["redact_secrets"] = redactSecrets }
        if let uploadScope { body["upload_scope"] = uploadScope.toDictionary() }
        let data = try await requestData("/v1/cloud/settings", method: "POST", body: body)
        return try JSONDecoder().decode(Envelope.self, from: data).cloud
    }

    func triggerCloudSync(force: Bool = false) async throws {
        let path = force ? "/v1/cloud/sync?force=true" : "/v1/cloud/sync"
        _ = try await requestData(path, method: "POST", body: [:])
    }

    func fetchTargets() async throws -> [AdeckDaemonTarget] {
        struct Envelope: Decodable { let targets: [AdeckDaemonTarget] }
        let data = try await requestData("/v1/targets")
        return try JSONDecoder().decode(Envelope.self, from: data).targets
    }

    func performTargetAction(id: String, action: String, body: [String: Any] = [:]) async throws {
        _ = try await requestData("/v1/targets/\(id)/\(action)", method: "POST", body: body)
    }

    func fetchChannels() async throws -> [AdeckDaemonChannel] {
        struct Envelope: Decodable { let channels: [AdeckDaemonChannel] }
        let data = try await requestData("/v1/channels")
        return try JSONDecoder().decode(Envelope.self, from: data).channels
    }

    func fetchAgents() async throws -> [VaultAgentProfile] {
        struct Envelope: Decodable { let agents: [VaultAgentProfile] }
        let data = try await requestData("/v1/agents")
        return try JSONDecoder().decode(Envelope.self, from: data).agents
    }

    @discardableResult
    func upsertAgent(_ profile: VaultAgentProfile) async throws -> VaultAgentProfile {
        struct Envelope: Decodable { let agent: VaultAgentProfile }
        var body: [String: Any] = [
            "name": profile.name,
            "title": profile.title,
            "description": profile.description,
            "system_prompt": profile.systemPrompt,
            "soul": profile.soul,
            "delegation_rules": profile.delegationRules.map { $0.toDictionary() },
            "enabled": profile.enabled,
        ]
        if let target = profile.defaultTargetID, !target.isEmpty {
            body["default_target_id"] = target
        }
        if let executor = profile.defaultExecutor, !executor.isEmpty {
            body["default_executor"] = executor
        }
        if let model = profile.defaultModel, !model.isEmpty {
            body["default_model"] = model
        }
        if let effort = profile.defaultReasoningEffort, !effort.isEmpty {
            body["default_reasoning_effort"] = effort
        }
        if let mode = profile.defaultPermissionMode, !mode.isEmpty {
            body["default_permission_mode"] = mode
        }
        if let workspace = profile.defaultWorkspace, !workspace.isEmpty {
            body["default_workspace"] = workspace
        }
        let data = try await requestData("/v1/agents", method: "POST", body: body)
        return try JSONDecoder().decode(Envelope.self, from: data).agent
    }

    @discardableResult
    func deleteAgent(id: String) async throws -> Bool {
        struct Envelope: Decodable { let deleted: Bool }
        let data = try await requestData("/v1/agents/\(id)", method: "DELETE")
        return try JSONDecoder().decode(Envelope.self, from: data).deleted
    }

    func fetchMemories() async throws -> [VaultMemoryItem] {
        struct Envelope: Decodable { let memories: [VaultMemoryItem] }
        let data = try await requestData("/v1/memories")
        return try JSONDecoder().decode(Envelope.self, from: data).memories
    }

    func fetchConfigs() async throws -> [VaultConfigAsset] {
        struct Envelope: Decodable { let configs: [VaultConfigAsset] }
        let data = try await requestData("/v1/vault/configs")
        return try JSONDecoder().decode(Envelope.self, from: data).configs
    }

    // MARK: - Sessions & Coordinator Turns

    struct DaemonSession: Decodable, Identifiable, Equatable, Sendable {
        let id: String
        let sessionKey: String
        let channelID: String?
        let channelKind: String
        let agentID: String?
        let title: String
        let defaultTargetID: String?
        let defaultWorkspace: String?
        let defaultExecutor: String?
        let coordinatorCLISessionID: String?
        let state: String
        let createdAt: String?
        let updatedAt: String?
        let hasActiveRun: Bool?
        let activeRunState: String?
        let transcriptAgentID: String?
        let transcriptPath: String?

        enum CodingKeys: String, CodingKey {
            case id
            case sessionKey = "session_key"
            case channelID = "channel_id"
            case channelKind = "channel_kind"
            case agentID = "agent_id"
            case title
            case defaultTargetID = "default_target_id"
            case defaultWorkspace = "default_workspace"
            case defaultExecutor = "default_executor"
            case coordinatorCLISessionID = "coordinator_cli_session_id"
            case state
            case createdAt = "created_at"
            case updatedAt = "updated_at"
            case hasActiveRun = "has_active_run"
            case activeRunState = "active_run_state"
            case transcriptAgentID = "transcript_agent_id"
            case transcriptPath = "transcript_path"
        }
    }

    struct DaemonActivity: Codable, Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let input: String
        let output: String?
        let hasOutput: Bool?
        let status: String
        let timestampSecs: Double?
        let checklistMeta: AgentChecklistToolMeta?

        enum CodingKeys: String, CodingKey {
            case id, name, input, output, status
            case hasOutput = "has_output"
            case timestampSecs = "timestamp_secs"
            case checklistMeta = "checklist_meta"
        }

        init(
            id: String,
            name: String,
            input: String = "",
            output: String? = nil,
            hasOutput: Bool? = nil,
            status: String = "completed",
            timestampSecs: Double? = nil,
            checklistMeta: AgentChecklistToolMeta? = nil
        ) {
            self.id = id
            self.name = name
            self.input = input
            self.output = output
            self.hasOutput = hasOutput
            self.status = status
            self.timestampSecs = timestampSecs
            self.checklistMeta = checklistMeta
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decode(String.self, forKey: .name)
            input = (try? c.decodeIfPresent(String.self, forKey: .input)) ?? ""
            output = try? c.decodeIfPresent(String.self, forKey: .output)
            hasOutput = try? c.decodeIfPresent(Bool.self, forKey: .hasOutput)
            status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "completed"
            timestampSecs = try? c.decodeIfPresent(Double.self, forKey: .timestampSecs)
            checklistMeta = try? c.decodeIfPresent(AgentChecklistToolMeta.self, forKey: .checklistMeta)
        }
    }

    struct DaemonUsage: Codable, Equatable, Sendable {
        let inputTokens: UInt64
        let outputTokens: UInt64
        let cachedInputTokens: UInt64
        let cacheWriteTokens: UInt64
        let lastTurnInputTokens: UInt64
        let lastTurnCachedInputTokens: UInt64
        let contextWindow: UInt64?
        let model: String?
        let reportsCache: Bool

        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case cachedInputTokens = "cached_input_tokens"
            case cacheWriteTokens = "cache_write_tokens"
            case lastTurnInputTokens = "last_turn_input_tokens"
            case lastTurnCachedInputTokens = "last_turn_cached_input_tokens"
            case contextWindow = "context_window"
            case model
            case reportsCache = "reports_cache"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            inputTokens = (try? c.decodeIfPresent(UInt64.self, forKey: .inputTokens)) ?? 0
            outputTokens = (try? c.decodeIfPresent(UInt64.self, forKey: .outputTokens)) ?? 0
            cachedInputTokens = (try? c.decodeIfPresent(UInt64.self, forKey: .cachedInputTokens)) ?? 0
            cacheWriteTokens = (try? c.decodeIfPresent(UInt64.self, forKey: .cacheWriteTokens)) ?? 0
            lastTurnInputTokens = (try? c.decodeIfPresent(UInt64.self, forKey: .lastTurnInputTokens)) ?? 0
            lastTurnCachedInputTokens = (try? c.decodeIfPresent(UInt64.self, forKey: .lastTurnCachedInputTokens)) ?? 0
            contextWindow = try? c.decodeIfPresent(UInt64.self, forKey: .contextWindow)
            model = try? c.decodeIfPresent(String.self, forKey: .model)
            reportsCache = (try? c.decodeIfPresent(Bool.self, forKey: .reportsCache)) ?? false
        }
    }

    struct DaemonMessageMetadata: Decodable, Equatable, Sendable {
        let activities: [DaemonActivity]?
        let diffs: [AdeckDaemonCodeDiff]?
        let responses: [AdeckDaemonResponseSegment]?
        let usage: DaemonUsage?
        let clientOperationID: String?
        let turnStartedAtSecs: Double?
        let turnEndedAtSecs: Double?

        enum CodingKeys: String, CodingKey {
            case activities
            case diffs
            case responses
            case usage
            case clientOperationID = "client_operation_id"
            case turnStartedAtSecs = "turn_started_at_secs"
            case turnEndedAtSecs = "turn_ended_at_secs"
        }
    }

    struct DaemonMessage: Decodable, Identifiable, Equatable, Sendable {
        let id: String
        let sessionID: String
        let turnID: String?
        let role: String
        let content: String
        let metadata: DaemonMessageMetadata?
        let createdAt: String

        enum CodingKeys: String, CodingKey {
            case id
            case sessionID = "session_id"
            case turnID = "turn_id"
            case role
            case content
            case metadata
            case createdAt = "created_at"
        }
    }

    struct DaemonLiveTranscriptTurn: Decodable, Equatable, Sendable {
        let turnID: String?
        let startedAtSecs: Double?
        let activities: [DaemonActivity]
        let diffs: [AdeckDaemonCodeDiff]
        let responses: [AdeckDaemonResponseSegment]

        enum CodingKeys: String, CodingKey {
            case turnID = "turn_id"
            case startedAtSecs = "started_at_secs"
            case activities
            case diffs
            case responses
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            turnID = try? c.decodeIfPresent(String.self, forKey: .turnID)
            startedAtSecs = try? c.decodeIfPresent(Double.self, forKey: .startedAtSecs)
            activities = (try? c.decodeIfPresent([DaemonActivity].self, forKey: .activities)) ?? []
            diffs = (try? c.decodeIfPresent([AdeckDaemonCodeDiff].self, forKey: .diffs)) ?? []
            responses = (try? c.decodeIfPresent([AdeckDaemonResponseSegment].self, forKey: .responses)) ?? []
        }
    }

    struct DaemonSessionSearchHit: Decodable, Identifiable, Equatable, Sendable {
        let sessionID: String
        let sessionKey: String
        let sessionTitle: String
        let messageID: String
        let role: String
        let snippet: String
        let createdAt: String

        var id: String { "\(sessionID):\(messageID)" }

        private enum CodingKeys: String, CodingKey {
            case sessionID = "session_id"
            case sessionKey = "session_key"
            case sessionTitle = "session_title"
            case messageID = "message_id"
            case role
            case snippet
            case createdAt = "created_at"
        }
    }

    struct DaemonSessionDetail: Decodable, Equatable, Sendable {
        let session: DaemonSession
        let messages: [DaemonMessage]
        let liveTranscriptTurn: DaemonLiveTranscriptTurn?

        enum CodingKeys: String, CodingKey {
            case session
            case messages
            case liveTranscriptTurn = "live_transcript_turn"
        }

        init(
            session: DaemonSession,
            messages: [DaemonMessage],
            liveTranscriptTurn: DaemonLiveTranscriptTurn? = nil
        ) {
            self.session = session
            self.messages = messages
            self.liveTranscriptTurn = liveTranscriptTurn
        }
    }

    struct DaemonTurnResult: Decodable, Equatable, Sendable {
        let sessionID: String
        let coordinatorCLI: String
        let cliSessionID: String?
        let resumed: Bool
        let reply: String
        let exitCode: Int
        let activities: [DaemonActivity]
        let usage: DaemonUsage?

        enum CodingKeys: String, CodingKey {
            case sessionID = "session_id"
            case coordinatorCLI = "coordinator_cli"
            case cliSessionID = "cli_session_id"
            case resumed
            case reply
            case exitCode = "exit_code"
            case activities
            case usage
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            sessionID = try c.decode(String.self, forKey: .sessionID)
            coordinatorCLI = try c.decode(String.self, forKey: .coordinatorCLI)
            cliSessionID = try c.decodeIfPresent(String.self, forKey: .cliSessionID)
            resumed = (try? c.decodeIfPresent(Bool.self, forKey: .resumed)) ?? false
            reply = try c.decode(String.self, forKey: .reply)
            exitCode = try c.decode(Int.self, forKey: .exitCode)
            activities = (try? c.decodeIfPresent([DaemonActivity].self, forKey: .activities)) ?? []
            usage = try? c.decodeIfPresent(DaemonUsage.self, forKey: .usage)
        }
    }

    struct DaemonDispatch: Decodable, Identifiable, Equatable, Sendable {
        let id: String
        let sessionID: String
        let targetID: String
        let executor: String
        let model: String?
        let surface: String?
        let workspacePath: String
        let tmuxSession: String?
        let state: String
        let currentTool: String?
        let progressNote: String?
        let summary: String?
        let stopReason: String?
        let exitCode: Int?
        let diffStat: String?
        let modifiedFiles: [String]?
        let tailOutput: String?

        var hasAttachableTmux: Bool {
            guard let tmuxSession else { return false }
            return !tmuxSession.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        var isActiveState: Bool {
            switch state.lowercased() {
            case "preparing", "launching", "running", "waiting_permission", "waiting_input", "stalled":
                return true
            default:
                return false
            }
        }

        enum CodingKeys: String, CodingKey {
            case id, executor, model, surface, state, summary
            case sessionID = "session_id"
            case targetID = "target_id"
            case workspacePath = "workspace_path"
            case tmuxSession = "tmux_session"
            case currentTool = "current_tool"
            case progressNote = "progress_note"
            case stopReason = "stop_reason"
            case exitCode = "exit_code"
            case diffStat = "diff_stat"
            case modifiedFiles = "modified_files"
            case tailOutput = "tail_output"
        }
    }

    struct DaemonCronRun: Decodable, Identifiable, Equatable, Sendable {
        let id: Int64
        let jobID: String
        let sessionID: String?
        let status: String
        let attempt: Int
        let durationMs: Int64
        let output: String?
        let error: String?
        let startedAt: String
        let finishedAt: String?

        enum CodingKeys: String, CodingKey {
            case id, status, attempt, output, error
            case jobID = "job_id"
            case sessionID = "session_id"
            case durationMs = "duration_ms"
            case startedAt = "started_at"
            case finishedAt = "finished_at"
        }
    }

    struct DaemonAttention: Decodable, Identifiable, Equatable, Sendable {
        let id: String
        let sessionID: String?
        let dispatchID: String?
        let kind: String
        let title: String
        let detail: String?
        let state: String
        let createdAt: String?

        enum CodingKeys: String, CodingKey {
            case id, kind, title, detail, state
            case sessionID = "session_id"
            case dispatchID = "dispatch_id"
            case createdAt = "created_at"
        }
    }

    struct DaemonEvent: Sendable, Equatable {
        let seq: Int64
        let eventType: String
        let rawJSON: String
    }

    enum DaemonTurnStreamEvent: Sendable {
        case started(coordinatorCLI: String, resumed: Bool)
        case delta(String)
        case status(String)
        case activity(DaemonActivity)
        case usage(DaemonUsage)
        case reset
        case completed(DaemonTurnResult)
        case error(String)
    }

    struct SSEHTTPError: Error, LocalizedError, Sendable {
        let statusCode: Int
        let message: String

        var errorDescription: String? { message }
    }

    struct DaemonCronJob: Decodable, Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let enabled: Bool
        let scheduleKind: String
        let intervalSecs: Int
        let cronExpr: String?
        let runAt: String?
        let timezone: String
        let deleteAfterRun: Bool
        let retryMaxAttempts: Int
        let mode: String
        let agentID: String?
        let targetID: String
        let executor: String
        let workspacePath: String
        let prompt: String
        let deliveryChannelID: String?
        let deliveryTargetID: String?
        let deliveryTargetType: String?
        let lastRunAt: String?
        let nextRunAt: String?
        let lastStatus: String?
        let lastError: String?
        let createdAt: String?
        let updatedAt: String?

        /// Canonical owning Bot ID. Legacy rows without an explicit `agent_id`
        /// belong to the built-in `"assistant"` Bot.
        var effectiveBotID: String {
            let trimmed = agentID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "assistant" : trimmed
        }

        enum CodingKeys: String, CodingKey {
            case id, name, enabled, timezone, mode, executor, prompt
            case scheduleKind = "schedule_kind"
            case intervalSecs = "interval_secs"
            case cronExpr = "cron_expr"
            case runAt = "run_at"
            case deleteAfterRun = "delete_after_run"
            case retryMaxAttempts = "retry_max_attempts"
            case agentID = "agent_id"
            case targetID = "target_id"
            case workspacePath = "workspace_path"
            case deliveryChannelID = "delivery_channel_id"
            case deliveryTargetID = "delivery_target_id"
            case deliveryTargetType = "delivery_target_type"
            case lastRunAt = "last_run_at"
            case nextRunAt = "next_run_at"
            case lastStatus = "last_status"
            case lastError = "last_error"
            case createdAt = "created_at"
            case updatedAt = "updated_at"
        }

        init(
            id: String,
            name: String,
            enabled: Bool = true,
            scheduleKind: String = "cron",
            intervalSecs: Int = 3600,
            cronExpr: String? = nil,
            runAt: String? = nil,
            timezone: String = "local",
            deleteAfterRun: Bool = false,
            retryMaxAttempts: Int = 1,
            mode: String = "coordinator",
            agentID: String? = "assistant",
            targetID: String = "",
            executor: String = "",
            workspacePath: String = "",
            prompt: String,
            deliveryChannelID: String? = nil,
            deliveryTargetID: String? = nil,
            deliveryTargetType: String? = nil,
            lastRunAt: String? = nil,
            nextRunAt: String? = nil,
            lastStatus: String? = nil,
            lastError: String? = nil,
            createdAt: String? = nil,
            updatedAt: String? = nil
        ) {
            self.id = id
            self.name = name
            self.enabled = enabled
            self.scheduleKind = scheduleKind
            self.intervalSecs = intervalSecs
            self.cronExpr = cronExpr
            self.runAt = runAt
            self.timezone = timezone
            self.deleteAfterRun = deleteAfterRun
            self.retryMaxAttempts = retryMaxAttempts
            self.mode = mode
            self.agentID = agentID
            self.targetID = targetID
            self.executor = executor
            self.workspacePath = workspacePath
            self.prompt = prompt
            self.deliveryChannelID = deliveryChannelID
            self.deliveryTargetID = deliveryTargetID
            self.deliveryTargetType = deliveryTargetType
            self.lastRunAt = lastRunAt
            self.nextRunAt = nextRunAt
            self.lastStatus = lastStatus
            self.lastError = lastError
            self.createdAt = createdAt
            self.updatedAt = updatedAt
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decode(String.self, forKey: .name)
            enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
            scheduleKind = (try? c.decodeIfPresent(String.self, forKey: .scheduleKind)) ?? "interval"
            intervalSecs = (try? c.decodeIfPresent(Int.self, forKey: .intervalSecs)) ?? 3600
            cronExpr = try c.decodeIfPresent(String.self, forKey: .cronExpr)
            runAt = try c.decodeIfPresent(String.self, forKey: .runAt)
            timezone = (try? c.decodeIfPresent(String.self, forKey: .timezone)) ?? "local"
            deleteAfterRun = (try? c.decodeIfPresent(Bool.self, forKey: .deleteAfterRun)) ?? false
            retryMaxAttempts = (try? c.decodeIfPresent(Int.self, forKey: .retryMaxAttempts)) ?? 1
            mode = (try? c.decodeIfPresent(String.self, forKey: .mode)) ?? "coordinator"
            agentID = try c.decodeIfPresent(String.self, forKey: .agentID)
            targetID = (try? c.decodeIfPresent(String.self, forKey: .targetID)) ?? ""
            executor = (try? c.decodeIfPresent(String.self, forKey: .executor)) ?? ""
            workspacePath = (try? c.decodeIfPresent(String.self, forKey: .workspacePath)) ?? ""
            prompt = (try? c.decodeIfPresent(String.self, forKey: .prompt)) ?? ""
            deliveryChannelID = try c.decodeIfPresent(String.self, forKey: .deliveryChannelID)
            deliveryTargetID = try c.decodeIfPresent(String.self, forKey: .deliveryTargetID)
            deliveryTargetType = try c.decodeIfPresent(String.self, forKey: .deliveryTargetType)
            lastRunAt = try c.decodeIfPresent(String.self, forKey: .lastRunAt)
            nextRunAt = try c.decodeIfPresent(String.self, forKey: .nextRunAt)
            lastStatus = try c.decodeIfPresent(String.self, forKey: .lastStatus)
            lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
            createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
            updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
        }
    }

    struct DaemonCronJobDraft: Equatable, Sendable {
        var name: String
        var agentID: String
        var scheduleKind: String
        var intervalSecs: Int
        var cronExpr: String?
        var runAtISO8601: String?
        var timezone: String
        var deleteAfterRun: Bool
        var retryMaxAttempts: Int
        var mode: String
        var targetID: String?
        var executor: String?
        var workspacePath: String?
        var prompt: String
        var deliveryChannelID: String?
        var deliveryTargetID: String?
        var deliveryTargetType: String?
        var enabled: Bool

        init(
            name: String = "",
            agentID: String = "assistant",
            scheduleKind: String = "cron",
            intervalSecs: Int = 3600,
            cronExpr: String? = "0 9 * * 1-5",
            runAtISO8601: String? = nil,
            timezone: String = "local",
            deleteAfterRun: Bool = false,
            retryMaxAttempts: Int = 1,
            mode: String = "coordinator",
            targetID: String? = nil,
            executor: String? = nil,
            workspacePath: String? = nil,
            prompt: String = "",
            deliveryChannelID: String? = nil,
            deliveryTargetID: String? = nil,
            deliveryTargetType: String? = nil,
            enabled: Bool = true
        ) {
            self.name = name
            self.agentID = agentID
            self.scheduleKind = scheduleKind
            self.intervalSecs = intervalSecs
            self.cronExpr = cronExpr
            self.runAtISO8601 = runAtISO8601
            self.timezone = timezone
            self.deleteAfterRun = deleteAfterRun
            self.retryMaxAttempts = retryMaxAttempts
            self.mode = mode
            self.targetID = targetID
            self.executor = executor
            self.workspacePath = workspacePath
            self.prompt = prompt
            self.deliveryChannelID = deliveryChannelID
            self.deliveryTargetID = deliveryTargetID
            self.deliveryTargetType = deliveryTargetType
            self.enabled = enabled
        }

        func toRequestBody(isUpdate: Bool) -> [String: Any] {
            let trimmedAgent = agentID.trimmingCharacters(in: .whitespacesAndNewlines)
            var body: [String: Any] = [
                "name": name.trimmingCharacters(in: .whitespacesAndNewlines),
                "agent_id": trimmedAgent.isEmpty ? "assistant" : trimmedAgent,
                "schedule_kind": scheduleKind,
                "interval_secs": max(10, intervalSecs),
                "timezone": timezone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "local" : timezone.trimmingCharacters(in: .whitespacesAndNewlines),
                "delete_after_run": deleteAfterRun,
                "retry_max_attempts": max(1, min(5, retryMaxAttempts)),
                "mode": mode,
                "prompt": prompt,
                "enabled": enabled,
            ]
            let trimmedCron = cronExpr?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if scheduleKind == "cron", !trimmedCron.isEmpty {
                body["cron_expr"] = trimmedCron
            } else if isUpdate {
                body["cron_expr"] = NSNull()
            }
            let trimmedRunAt = runAtISO8601?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if scheduleKind == "once", !trimmedRunAt.isEmpty {
                body["run_at"] = trimmedRunAt
            } else if isUpdate {
                body["run_at"] = NSNull()
            }
            let trimmedTarget = targetID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedTarget.isEmpty {
                body["target_id"] = trimmedTarget
            } else if isUpdate {
                body["target_id"] = ""
            }
            let trimmedExecutor = executor?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedExecutor.isEmpty {
                body["executor"] = trimmedExecutor
            } else if isUpdate {
                body["executor"] = ""
            }
            let trimmedWorkspace = workspacePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedWorkspace.isEmpty {
                body["workspace_path"] = trimmedWorkspace
            } else if isUpdate {
                body["workspace_path"] = ""
            }
            let trimmedDeliveryChannel = deliveryChannelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedDeliveryChannel.isEmpty {
                body["delivery_channel_id"] = trimmedDeliveryChannel
            } else if isUpdate {
                body["delivery_channel_id"] = NSNull()
            }
            let trimmedDeliveryTarget = deliveryTargetID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedDeliveryTarget.isEmpty {
                body["delivery_target_id"] = trimmedDeliveryTarget
            } else if isUpdate {
                body["delivery_target_id"] = NSNull()
            }
            let trimmedDeliveryType = deliveryTargetType?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedDeliveryType.isEmpty {
                body["delivery_target_type"] = trimmedDeliveryType
            } else if isUpdate {
                body["delivery_target_type"] = NSNull()
            }
            return body
        }
    }

    struct WeChatQRResponse: Decodable, Equatable, Sendable {
        let qrcode: String
        let qrcodeImgContent: String?
        let baseURL: String?

        enum CodingKeys: String, CodingKey {
            case qrcode
            case qrcodeImgContent = "qrcode_img_content"
            case baseURL = "base_url"
        }
    }

    struct WeChatQRPollResult: Decodable, Equatable, Sendable {
        let status: String
        let accountID: String?
        let userID: String?

        enum CodingKeys: String, CodingKey {
            case status
            case accountID = "account_id"
            case userID = "user_id"
        }
    }

    func listSessions(limit: Int = 50) async throws -> [DaemonSession] {
        struct Envelope: Decodable { let sessions: [DaemonSession] }
        let data = try await requestData("/v1/sessions?limit=\(max(1, min(limit, 200)))")
        return try JSONDecoder().decode(Envelope.self, from: data).sessions
    }

    func searchSessions(query: String, limit: Int = 50) async throws -> [DaemonSessionSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
        struct Envelope: Decodable { let hits: [DaemonSessionSearchHit] }
        let data = try await requestData("/v1/sessions/search?q=\(encoded)&limit=\(max(1, min(limit, 50)))")
        return try JSONDecoder().decode(Envelope.self, from: data).hits
    }

    func fetchSessionDetail(id: String) async throws -> DaemonSessionDetail {
        let data = try await requestData("/v1/sessions/\(id)")
        return try JSONDecoder().decode(DaemonSessionDetail.self, from: data)
    }

    func fetchSessionMessages(sessionID: String) async throws -> [DaemonMessage] {
        struct Envelope: Decodable { let messages: [DaemonMessage] }
        let data = try await requestData("/v1/sessions/\(sessionID)/messages")
        return try JSONDecoder().decode(Envelope.self, from: data).messages
    }

    func updateSessionTitle(id: String, title: String) async throws -> DaemonSession {
        struct Envelope: Decodable { let session: DaemonSession }
        let data = try await requestData(
            "/v1/sessions/\(id)",
            method: "PATCH",
            body: ["title": title]
        )
        return try JSONDecoder().decode(Envelope.self, from: data).session
    }

    func deleteSession(id: String) async throws -> Bool {
        struct Envelope: Decodable { let deleted: Bool }
        let data = try await requestData("/v1/sessions/\(id)", method: "DELETE")
        return try JSONDecoder().decode(Envelope.self, from: data).deleted
    }

    func ensureSession(
        sessionKey: String,
        title: String? = nil,
        workspace: String? = nil,
        executor: String? = nil,
        agentID: String? = nil,
        targetID: String? = nil
    ) async throws -> DaemonSession {
        struct Envelope: Decodable { let session: DaemonSession }
        var body: [String: Any] = [
            "session_key": sessionKey,
            "channel_kind": "mac_client",
        ]
        if let title, !title.isEmpty { body["title"] = title }
        if let workspace, !workspace.isEmpty { body["default_workspace"] = workspace }
        if let executor, !executor.isEmpty { body["default_executor"] = executor }
        if let agentID, !agentID.isEmpty { body["agent_id"] = agentID }
        if let targetID, !targetID.isEmpty { body["default_target_id"] = targetID }
        let data = try await requestData("/v1/sessions", method: "POST", body: body)
        return try JSONDecoder().decode(Envelope.self, from: data).session
    }

    func runSessionTurn(
        sessionID: String,
        prompt: String,
        coordinatorCLI: String? = nil,
        model: String? = nil,
        reasoningEffort: String? = nil,
        permissionMode: String? = nil,
        workspacePath: String? = nil,
        agentID: String? = nil,
        clientOperationID: String? = nil
    ) async throws -> DaemonTurnResult {
        struct Envelope: Decodable { let turn: DaemonTurnResult }
        var body: [String: Any] = ["prompt": prompt]
        if let coordinatorCLI, !coordinatorCLI.isEmpty { body["coordinator_cli"] = coordinatorCLI }
        if let model, !model.isEmpty { body["model"] = model }
        if let reasoningEffort, !reasoningEffort.isEmpty { body["reasoning_effort"] = reasoningEffort }
        if let permissionMode, !permissionMode.isEmpty { body["permission_mode"] = permissionMode }
        if let workspacePath, !workspacePath.isEmpty { body["workspace_path"] = workspacePath }
        if let agentID, !agentID.isEmpty { body["agent_id"] = agentID }
        if let clientOperationID, !clientOperationID.isEmpty {
            body["client_operation_id"] = clientOperationID
        }
        let data = try await requestData(
            "/v1/sessions/\(sessionID)/turns",
            method: "POST",
            body: body,
            longRunning: true
        )
        return try JSONDecoder().decode(Envelope.self, from: data).turn
    }

    func fetchInterruptedTurns(sessionID: String? = nil) async throws -> [AdeckDaemonInterruptedTurn] {
        struct Envelope: Decodable {
            let interruptedTurns: [AdeckDaemonInterruptedTurn]
            enum CodingKeys: String, CodingKey {
                case interruptedTurns = "interrupted_turns"
            }
        }
        var path = "/v1/coordinator/turns/interrupted"
        if let sessionID, !sessionID.isEmpty,
           let encoded = sessionID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "?session_id=\(encoded)"
        }
        let data = try await requestData(path)
        return try JSONDecoder().decode(Envelope.self, from: data).interruptedTurns
    }

    @discardableResult
    func dismissInterruptedTurn(runID: String) async throws -> Bool {
        struct Envelope: Decodable { let dismissed: Bool }
        let encoded = runID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? runID
        let data = try await requestData(
            "/v1/coordinator/turns/\(encoded)/dismiss",
            method: "POST",
            body: [:]
        )
        return try JSONDecoder().decode(Envelope.self, from: data).dismissed
    }

    @discardableResult
    func stopSessionTurn(sessionID: String) async throws -> Bool {
        struct Envelope: Decodable { let stopped: Bool }
        let encoded = sessionID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionID
        let data = try await requestData(
            "/v1/sessions/\(encoded)/turns/stop",
            method: "POST",
            body: [:]
        )
        return try JSONDecoder().decode(Envelope.self, from: data).stopped
    }

    func streamSessionTurn(
        sessionID: String,
        prompt: String,
        coordinatorCLI: String? = nil,
        model: String? = nil,
        reasoningEffort: String? = nil,
        permissionMode: String? = nil,
        workspacePath: String? = nil,
        agentID: String? = nil,
        clientOperationID: String? = nil,
        detachOnDisconnect: Bool = true
    ) -> AsyncThrowingStream<DaemonTurnStreamEvent, Error> {
        var body: [String: Any] = [
            "prompt": prompt,
            "detach_on_disconnect": detachOnDisconnect,
        ]
        if let coordinatorCLI, !coordinatorCLI.isEmpty { body["coordinator_cli"] = coordinatorCLI }
        if let model, !model.isEmpty { body["model"] = model }
        if let reasoningEffort, !reasoningEffort.isEmpty { body["reasoning_effort"] = reasoningEffort }
        if let permissionMode, !permissionMode.isEmpty { body["permission_mode"] = permissionMode }
        if let workspacePath, !workspacePath.isEmpty { body["workspace_path"] = workspacePath }
        if let agentID, !agentID.isEmpty { body["agent_id"] = agentID }
        if let clientOperationID, !clientOperationID.isEmpty {
            body["client_operation_id"] = clientOperationID
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let bodyData = try JSONSerialization.data(withJSONObject: body)
                    for try await rawEvent in self.streamSSE(
                        method: "POST",
                        path: "/v1/sessions/\(sessionID)/turns/stream",
                        body: bodyData,
                        initialSeq: 0
                    ) {
                        if Task.isCancelled { break }
                        if let parsed = Self.decodeTurnStreamEvent(rawEvent) {
                            continuation.yield(parsed)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Streams a direct headless CLI turn via `adeck-daemon` (without Bot
    /// Coordinator prompt injection, isolated runtime homes, or Bots sidebar rows).
    func streamDirectAgentTurn(
        sessionID: String,
        agentID: String,
        prompt: String,
        workspacePath: String,
        resumeSessionID: String? = nil,
        model: String? = nil,
        reasoningEffort: String? = nil,
        permissionMode: String? = nil
    ) -> AsyncThrowingStream<DaemonTurnStreamEvent, Error> {
        var body: [String: Any] = [
            "session_id": sessionID,
            "agent_id": agentID,
            "prompt": prompt,
            "workspace_path": workspacePath,
        ]
        if let resumeSessionID, !resumeSessionID.isEmpty {
            body["resume_session_id"] = resumeSessionID
        }
        if let model, !model.isEmpty { body["model"] = model }
        if let reasoningEffort, !reasoningEffort.isEmpty {
            body["reasoning_effort"] = reasoningEffort
        }
        if let permissionMode, !permissionMode.isEmpty {
            body["permission_mode"] = permissionMode
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let bodyData = try JSONSerialization.data(withJSONObject: body)
                    for try await rawEvent in self.streamSSE(
                        method: "POST",
                        path: "/v1/agent-core/stream-turn",
                        body: bodyData,
                        initialSeq: 0
                    ) {
                        if Task.isCancelled { break }
                        if rawEvent.eventType == "turn.stopped" {
                            break
                        }
                        if let parsed = Self.decodeTurnStreamEvent(rawEvent) {
                            continuation.yield(parsed)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    @discardableResult
    func stopDirectAgentTurn(sessionID: String) async throws -> Bool {
        struct Envelope: Decodable { let stopped: Bool }
        let data = try await requestData(
            "/v1/agent-core/stream-turn/stop",
            method: "POST",
            body: ["session_id": sessionID]
        )
        return try JSONDecoder().decode(Envelope.self, from: data).stopped
    }

    static func decodeTurnStreamEvent(_ event: DaemonEvent) -> DaemonTurnStreamEvent? {
        guard let data = event.rawJSON.data(using: .utf8) else { return nil }
        switch event.eventType {
        case "turn.started":
            struct Payload: Decodable {
                let coordinatorCLI: String?
                let resumed: Bool?
                enum CodingKeys: String, CodingKey {
                    case coordinatorCLI = "coordinator_cli"
                    case resumed
                }
            }
            let decoded = try? JSONDecoder().decode(Payload.self, from: data)
            return .started(
                coordinatorCLI: decoded?.coordinatorCLI ?? "",
                resumed: decoded?.resumed ?? false
            )
        case "turn.delta":
            struct Payload: Decodable { let delta: String }
            guard let decoded = try? JSONDecoder().decode(Payload.self, from: data),
                  !decoded.delta.isEmpty else {
                return nil
            }
            return .delta(decoded.delta)
        case "turn.status":
            struct Payload: Decodable { let status: String }
            guard let decoded = try? JSONDecoder().decode(Payload.self, from: data),
                  !decoded.status.isEmpty else {
                return nil
            }
            return .status(decoded.status)
        case "turn.activity":
            struct Payload: Decodable { let activity: DaemonActivity }
            guard let decoded = try? JSONDecoder().decode(Payload.self, from: data) else {
                return nil
            }
            return .activity(decoded.activity)
        case "turn.usage":
            struct Payload: Decodable { let usage: DaemonUsage }
            guard let decoded = try? JSONDecoder().decode(Payload.self, from: data) else {
                return nil
            }
            return .usage(decoded.usage)
        case "turn.reset":
            return .reset
        case "turn.completed":
            struct Envelope: Decodable { let turn: DaemonTurnResult }
            guard let decoded = try? JSONDecoder().decode(Envelope.self, from: data) else {
                return nil
            }
            return .completed(decoded.turn)
        case "turn.error":
            struct Payload: Decodable { let error: String? }
            let decoded = try? JSONDecoder().decode(Payload.self, from: data)
            return .error(decoded?.error ?? "AdeckDaemon turn failed")
        default:
            return nil
        }
    }

    func listDispatches(sessionID: String? = nil, activeOnly: Bool = false) async throws -> [DaemonDispatch] {
        struct Envelope: Decodable { let dispatches: [DaemonDispatch] }
        var queryItems: [String] = []
        if let sessionID, !sessionID.isEmpty {
            queryItems.append("session_id=\(sessionID)")
        }
        if activeOnly {
            queryItems.append("active_only=true")
        }
        let suffix = queryItems.isEmpty ? "" : "?\(queryItems.joined(separator: "&"))"
        let data = try await requestData("/v1/dispatches\(suffix)")
        return try JSONDecoder().decode(Envelope.self, from: data).dispatches
    }

    func stopDispatch(id: String) async throws {
        _ = try await requestData("/v1/dispatches/\(id)/stop", method: "POST", body: [:])
    }

    func fetchDispatchDetail(id: String) async throws -> DaemonDispatch {
        struct Envelope: Decodable { let dispatch: DaemonDispatch }
        let data = try await requestData("/v1/dispatches/\(id)")
        return try JSONDecoder().decode(Envelope.self, from: data).dispatch
    }

    func steerDispatch(id: String, message: String) async throws {
        _ = try await requestData("/v1/dispatches/\(id)/steer", method: "POST", body: ["message": message])
    }

    func followupDispatch(id: String, prompt: String) async throws -> DaemonDispatch {
        struct Envelope: Decodable { let dispatch: DaemonDispatch }
        let data = try await requestData("/v1/dispatches/\(id)/followup", method: "POST", body: ["prompt": prompt])
        return try JSONDecoder().decode(Envelope.self, from: data).dispatch
    }

    func fetchDispatchAttachCommand(id: String) async throws -> String {
        struct Envelope: Decodable { let command: String }
        let data = try await requestData("/v1/dispatches/\(id)/attach")
        return try JSONDecoder().decode(Envelope.self, from: data).command
    }

    // MARK: - Targets (Local & SSH Inject 2.0)

    func createTarget(
        id: String? = nil,
        name: String,
        host: String,
        user: String? = nil,
        port: Int? = nil,
        identityFile: String? = nil,
        authSocket: String? = nil,
        injectMode: String = "scoped",
        autoConnect: Bool = false
    ) async throws -> AdeckDaemonTarget {
        struct Envelope: Decodable { let target: AdeckDaemonTarget }
        var body: [String: Any] = [
            "name": name,
            "host": host,
            "inject_mode": injectMode,
            "auto_connect": autoConnect,
        ]
        if let id, !id.isEmpty { body["id"] = id }
        if let user, !user.isEmpty { body["user"] = user }
        if let port, port > 0 { body["port"] = port }
        if let identityFile, !identityFile.isEmpty { body["identity_file"] = identityFile }
        if let authSocket, !authSocket.isEmpty { body["auth_socket"] = authSocket }
        let data = try await requestData("/v1/targets", method: "POST", body: body)
        return try JSONDecoder().decode(Envelope.self, from: data).target
    }

    func deleteTarget(id: String) async throws {
        _ = try await requestData("/v1/targets/\(id)", method: "DELETE")
    }

    /// Mirrors a validated local or remote CLI hook event from Adeck's
    /// `HookServer` into the always-on AdeckDaemon core service over UDS.
    func ingestHookEvent(
        event: String,
        source: String,
        cliSessionID: String,
        cwd: String,
        targetID: String = "local",
        targetName: String? = nil,
        toolName: String? = nil,
        tty: String? = nil
    ) async throws {
        var body: [String: Any] = [
            "event": event,
            "source": source,
            "cli_session_id": cliSessionID,
            "cwd": cwd,
            "target_id": targetID,
        ]
        if let targetName, !targetName.isEmpty { body["target_name"] = targetName }
        if let toolName, !toolName.isEmpty { body["tool_name"] = toolName }
        if let tty, !tty.isEmpty { body["tty"] = tty }
        _ = try await requestData("/v1/hooks/ingest", method: "POST", body: body)
    }

    // MARK: - Attentions (Approvals & Worker Questions)

    func listAttentions(openOnly: Bool = true) async throws -> [DaemonAttention] {
        struct Envelope: Decodable { let attentions: [DaemonAttention] }
        let data = try await requestData("/v1/attentions?open_only=\(openOnly ? "true" : "false")")
        return try JSONDecoder().decode(Envelope.self, from: data).attentions
    }

    func resolveAttention(
        id: String,
        allow: Bool = true,
        answer: String? = nil
    ) async throws {
        var body: [String: Any] = [
            "state": allow ? "resolved" : "dismissed",
            "decision": allow ? "allow" : "deny",
        ]
        if let answer, !answer.isEmpty {
            body["answer"] = answer
        }
        _ = try await requestData("/v1/attentions/\(id)/resolve", method: "POST", body: body)
    }

    // MARK: - Live SSE Event Stream (Over Unix Domain Socket)

    func streamEvents(sinceSeq: Int64 = 0, skipBacklog: Bool = false) -> AsyncThrowingStream<DaemonEvent, Error> {
        let suffix = (skipBacklog && sinceSeq <= 0) ? "&skip_backlog=true" : ""
        return streamSSE(
            method: "GET",
            path: "/v1/events/stream?since_seq=\(sinceSeq)\(suffix)",
            body: nil,
            initialSeq: sinceSeq
        )
    }

    private func streamSSE(
        method: String,
        path: String,
        body: Data?,
        initialSeq: Int64
    ) -> AsyncThrowingStream<DaemonEvent, Error> {
        final class StreamBox: @unchecked Sendable {
            let continuation: AsyncThrowingStream<DaemonEvent, Error>.Continuation
            init(_ continuation: AsyncThrowingStream<DaemonEvent, Error>.Continuation) {
                self.continuation = continuation
            }
        }

        let clientPtr = rawClient
        let connectTimeoutMs = UInt64(max(1.0, timeout) * 1000.0)

        return AsyncThrowingStream { continuation in
            guard let clientPtr else {
                continuation.finish(throwing: URLError(.cannotConnectToHost))
                return
            }
            let cancelHandle = DeskCancelHandle()
            continuation.onTermination = { _ in
                cancelHandle.cancel()
            }

            Self.ioQueue.async {
                let box = StreamBox(continuation)
                let boxCtx = Unmanaged.passRetained(box).toOpaque()
                defer { Unmanaged<StreamBox>.fromOpaque(boxCtx).release() }

                let cb: adeck_desk_sse_event_cb_fn = { seq, evTypePtr, rawJSONPtr, ctx in
                    guard let ctx, let evTypePtr, let rawJSONPtr else { return }
                    let holder = Unmanaged<StreamBox>.fromOpaque(ctx).takeUnretainedValue()
                    holder.continuation.yield(DaemonEvent(
                        seq: seq,
                        eventType: String(cString: evTypePtr),
                        rawJSON: String(cString: rawJSONPtr)
                    ))
                }

                var httpStatus: Int32 = 0
                var outErr: UnsafeMutablePointer<CChar>?

                let status: Int32 = method.withCString { methodPtr in
                    path.withCString { pathPtr in
                        if let body {
                            return body.withUnsafeBytes { rawBuf in
                                let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                                return adeck_desk_daemon_client_stream_sse(
                                    clientPtr,
                                    methodPtr,
                                    pathPtr,
                                    base,
                                    rawBuf.count,
                                    initialSeq,
                                    connectTimeoutMs,
                                    cancelHandle.ptr,
                                    nil,
                                    cb,
                                    boxCtx,
                                    &httpStatus,
                                    &outErr
                                )
                            }
                        }
                        return adeck_desk_daemon_client_stream_sse(
                            clientPtr,
                            methodPtr,
                            pathPtr,
                            nil,
                            0,
                            initialSeq,
                            connectTimeoutMs,
                            cancelHandle.ptr,
                            nil,
                            cb,
                            boxCtx,
                            &httpStatus,
                            &outErr
                        )
                    }
                }

                let errMessage = DeskCoreFFIJSON.takeString(outErr)
                switch status {
                case Int32(ADECK_DESK_OK.rawValue), Int32(ADECK_DESK_ERR_CANCELLED.rawValue):
                    continuation.finish()
                case Int32(ADECK_DESK_ERR_HTTP.rawValue):
                    continuation.finish(throwing: SSEHTTPError(
                        statusCode: Int(httpStatus),
                        message: errMessage ?? "HTTP \(httpStatus)"
                    ))
                default:
                    continuation.finish(throwing: NSError(
                        domain: "AdeckDaemon",
                        code: Int(status),
                        userInfo: [NSLocalizedDescriptionKey: errMessage ?? "SSE stream failed"]
                    ))
                }
            }
        }
    }

    // MARK: - Channels (Feishu CLI & WeChat Claw)

    func createChannel(
        name: String,
        kind: String,
        enabled: Bool = true,
        config: [String: Any] = [:],
        agentID: String? = nil,
        defaultTargetID: String? = nil,
        defaultExecutor: String? = nil
    ) async throws -> AdeckDaemonChannel {
        struct Envelope: Decodable { let channel: AdeckDaemonChannel }
        var body: [String: Any] = [
            "name": name,
            "kind": kind,
            "enabled": enabled,
            "config": config,
        ]
        if let agentID, !agentID.isEmpty {
            body["agent_id"] = agentID
        }
        if let defaultTargetID, !defaultTargetID.isEmpty {
            body["default_target_id"] = defaultTargetID
        }
        if let defaultExecutor, !defaultExecutor.isEmpty {
            body["default_executor"] = defaultExecutor
        }
        let data = try await requestData("/v1/channels", method: "POST", body: body)
        return try JSONDecoder().decode(Envelope.self, from: data).channel
    }

    func updateChannel(
        id: String,
        name: String? = nil,
        enabled: Bool? = nil,
        config: [String: Any]? = nil,
        agentID: String? = nil,
        defaultTargetID: String? = nil,
        defaultExecutor: String? = nil
    ) async throws -> AdeckDaemonChannel {
        struct Envelope: Decodable { let channel: AdeckDaemonChannel }
        var body: [String: Any] = [:]
        if let name, !name.isEmpty { body["name"] = name }
        if let enabled { body["enabled"] = enabled }
        if let config { body["config"] = config }
        if let agentID { body["agent_id"] = agentID }
        if let defaultTargetID { body["default_target_id"] = defaultTargetID }
        if let defaultExecutor { body["default_executor"] = defaultExecutor }
        let data = try await requestData("/v1/channels/\(id)", method: "PATCH", body: body)
        return try JSONDecoder().decode(Envelope.self, from: data).channel
    }

    func deleteChannel(id: String) async throws {
        _ = try await requestData("/v1/channels/\(id)", method: "DELETE")
    }

    func requestWeChatQR(baseURL: String? = nil) async throws -> WeChatQRResponse {
        struct Envelope: Decodable { let qr: WeChatQRResponse }
        var body: [String: Any] = [:]
        if let baseURL, !baseURL.isEmpty { body["base_url"] = baseURL }
        let data = try await requestData(
            "/v1/channels/wechat/qr",
            method: "POST",
            body: body,
            timeoutOverride: Self.weChatQRRequestTimeout
        )
        return try JSONDecoder().decode(Envelope.self, from: data).qr
    }

    func pollWeChatQR(
        channelID: String,
        baseURL: String,
        qrcode: String,
        timeout: TimeInterval? = nil
    ) async throws -> WeChatQRPollResult {
        struct Envelope: Decodable { let poll: WeChatQRPollResult }
        let data = try await requestData(
            "/v1/channels/\(channelID)/wechat/poll-qr",
            method: "POST",
            body: ["base_url": baseURL, "qrcode": qrcode],
            timeoutOverride: timeout ?? Self.weChatQRPollTimeout
        )
        return try JSONDecoder().decode(Envelope.self, from: data).poll
    }

    // MARK: - Cron v2 Scheduled Tasks (Bot-Bound)

    func listCronJobs(agentID: String? = nil) async throws -> [DaemonCronJob] {
        struct Envelope: Decodable { let jobs: [DaemonCronJob] }
        var path = "/v1/cron"
        if let agentID = agentID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !agentID.isEmpty,
           let encoded = agentID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path = "/v1/cron?agent_id=\(encoded)"
        }
        let data = try await requestData(path)
        return try JSONDecoder().decode(Envelope.self, from: data).jobs
    }

    func createCronJob(_ draft: DaemonCronJobDraft) async throws -> DaemonCronJob {
        struct Envelope: Decodable { let job: DaemonCronJob }
        let data = try await requestData(
            "/v1/cron",
            method: "POST",
            body: draft.toRequestBody(isUpdate: false)
        )
        return try JSONDecoder().decode(Envelope.self, from: data).job
    }

    func updateCronJob(id: String, draft: DaemonCronJobDraft) async throws -> DaemonCronJob {
        struct Envelope: Decodable { let job: DaemonCronJob }
        let data = try await requestData(
            "/v1/cron/\(id)",
            method: "PUT",
            body: draft.toRequestBody(isUpdate: true)
        )
        return try JSONDecoder().decode(Envelope.self, from: data).job
    }

    func reassignCronJob(id: String, agentID: String) async throws -> DaemonCronJob {
        struct Envelope: Decodable { let job: DaemonCronJob }
        let data = try await requestData(
            "/v1/cron/\(id)",
            method: "PATCH",
            body: ["agent_id": agentID]
        )
        return try JSONDecoder().decode(Envelope.self, from: data).job
    }

    func createCronJob(
        name: String,
        prompt: String,
        workspacePath: String,
        executor: String = "claude",
        targetID: String = "local",
        agentID: String = "assistant",
        intervalSecs: Int? = nil,
        cronExpr: String? = nil,
        enabled: Bool = true
    ) async throws -> DaemonCronJob {
        let trimmedCron = cronExpr?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let scheduleKind = !trimmedCron.isEmpty ? "cron" : "interval"
        let draft = DaemonCronJobDraft(
            name: name,
            agentID: agentID,
            scheduleKind: scheduleKind,
            intervalSecs: intervalSecs ?? 3600,
            cronExpr: !trimmedCron.isEmpty ? trimmedCron : nil,
            mode: "coordinator",
            targetID: targetID,
            executor: executor,
            workspacePath: workspacePath,
            prompt: prompt,
            enabled: enabled
        )
        return try await createCronJob(draft)
    }

    func toggleCronJob(id: String, enabled: Bool) async throws {
        _ = try await requestData("/v1/cron/\(id)/toggle", method: "POST", body: ["enabled": enabled])
    }

    func runCronJobNow(id: String) async throws {
        _ = try await requestData("/v1/cron/\(id)/run", method: "POST", body: [:], longRunning: true)
    }

    func stopCronJob(id: String) async throws {
        _ = try await requestData("/v1/cron/\(id)/stop", method: "POST", body: [:])
    }

    func listCronRuns(jobID: String) async throws -> [DaemonCronRun] {
        struct Envelope: Decodable { let runs: [DaemonCronRun] }
        let data = try await requestData("/v1/cron/\(jobID)/runs")
        return try JSONDecoder().decode(Envelope.self, from: data).runs
    }

    func deleteCronJob(id: String) async throws {
        _ = try await requestData("/v1/cron/\(id)", method: "DELETE")
    }
}

#endif
