import Foundation
import Network
import os.log
import Darwin
import AdeckCore

private let log = Logger(subsystem: "dev.adeck.hud", category: "HookServer")

private final class WeakHookServerBox: @unchecked Sendable {
    weak var value: HookServer?

    init(_ value: HookServer) {
        self.value = value
    }
}

struct SocketFileIdentity: Equatable, Sendable {
    let dev: dev_t
    let ino: ino_t
}

private final class SocketIdentityBox: @unchecked Sendable {
    private let lock = NSLock()
    private var identity: SocketFileIdentity?

    func set(_ newValue: SocketFileIdentity?) {
        lock.lock()
        identity = newValue
        lock.unlock()
    }

    func current() -> SocketFileIdentity? {
        lock.lock()
        defer { lock.unlock() }
        return identity
    }

    func take() -> SocketFileIdentity? {
        lock.lock()
        defer { lock.unlock() }
        let current = identity
        identity = nil
        return current
    }
}

@MainActor
class HookServer {
    enum RouteKind: Equatable {
        case permission
        case question
        case event
    }

    enum SocketHealth: Equatable, Sendable {
        case healthy
        case missingOrDead
        case replacedByLivePeer
    }

    private let appState: AppState
    let instanceSocketPath: String
    var onHookEventObserved: (@Sendable (AgentHookMirrorEvent) -> Void)?
    nonisolated static var socketPath: String { SocketPath.hostPath }
    private var listener: NWListener?
    private let ownedSocketIdentity = SocketIdentityBox()
    private let listenerQueue = DispatchQueue(
        label: "dev.adeck.mac.hook-server",
        qos: .userInitiated
    )

    init(appState: AppState, socketPath: String = HookServer.socketPath) {
        self.appState = appState
        self.instanceSocketPath = socketPath
    }

    nonisolated static func socketFileIdentity(at path: String) -> SocketFileIdentity? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return SocketFileIdentity(dev: st.st_dev, ino: st.st_ino)
    }

    /// Probes whether a live listener is actively accepting connections on a
    /// Unix domain socket path. Returns `false` for missing paths, regular files,
    /// and stale/dead socket files left behind by crashed processes (`ECONNREFUSED`).
    nonisolated static func canConnect(to path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        guard !utf8.isEmpty, utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (index, byte) in utf8.enumerated() {
                raw[index] = byte
            }
            raw[utf8.count] = 0
        }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc == 0 { return true }
        return errno == EINPROGRESS || errno == EAGAIN
    }

    nonisolated static func inspectSocketHealth(
        at path: String,
        hasListener: Bool,
        ownedIdentity: SocketFileIdentity?
    ) -> SocketHealth {
        guard canConnect(to: path) else {
            return .missingOrDead
        }
        if hasListener,
           let ownedIdentity,
           socketFileIdentity(at: path) == ownedIdentity {
            return .healthy
        }
        return .replacedByLivePeer
    }

    /// Unlink `path` only when it still refers to the socket inode created by this server.
    @discardableResult
    nonisolated static func unlinkSocketIfOwned(
        at path: String,
        expectedIdentity: SocketFileIdentity?
    ) -> Bool {
        guard let expectedIdentity,
              let currentIdentity = socketFileIdentity(at: path),
              currentIdentity == expectedIdentity else {
            return false
        }
        return unlink(path) == 0
    }

    func start(forceRebind: Bool = false) {
        let path = instanceSocketPath
        if !forceRebind, Self.canConnect(to: path) {
            // Another live Adeck instance currently owns this hook socket. Never
            // unlink it out from under a running peer (otherwise if this secondary
            // process exits abnormally, the primary instance is orphaned on an
            // unlinked inode and all Agent execution status freezes).
            log.warning("HookServer socket already active at \(path, privacy: .public); deferring bind to live peer")
            return
        }

        listener?.cancel()
        listener = nil
        ownedSocketIdentity.set(nil)
        // Clean up stale/dead socket
        unlink(path)

        // Set umask to 0o077 BEFORE the listener creates the socket file,
        // ensuring it is never world-readable even briefly (closes TOCTOU window).
        let previousUmask = umask(0o077)

        let params = NWParameters()
        params.defaultProtocolStack.transportProtocol = NWProtocolTCP.Options()
        params.requiredLocalEndpoint = NWEndpoint.unix(path: path)

        do {
            listener = try NWListener(using: params)
        } catch {
            umask(previousUmask)
            log.error("Failed to create NWListener: \(error.localizedDescription)")
            return
        }

        let listenerQueue = self.listenerQueue
        let server = WeakHookServerBox(self)
        let ownedSocketIdentity = self.ownedSocketIdentity
        listener?.newConnectionHandler = { connection in
            connection.start(queue: listenerQueue)
            Self.receiveAll(connection: connection, accumulated: Data()) { data, oversized in
                let normalizedData = data.flatMap(Self.normalizeTransportRequest)
                Task { @MainActor in
                    guard let server = server.value else {
                        connection.cancel()
                        return
                    }
                    if oversized {
                        log.warning("Payload too large, dropping connection")
                        let denyResponse = Data(#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny"}}}"#.utf8)
                        server.sendResponse(connection: connection, data: denyResponse)
                        return
                    }
                    guard let normalizedData else {
                        connection.cancel()
                        return
                    }
                    server.processRequest(data: normalizedData, connection: connection)
                }
            }
        }

        listener?.stateUpdateHandler = { [previousUmask, ownedSocketIdentity, path] state in
            switch state {
            case .ready:
                // Restore previous umask now that the socket file exists with safe permissions
                umask(previousUmask)
                // Belt-and-suspenders: explicitly set 0o700 in case umask didn't take effect
                chmod(path, 0o700)
                ownedSocketIdentity.set(Self.socketFileIdentity(at: path))
                log.info("HookServer listening on \(path)")
            case .failed(let error):
                umask(previousUmask)
                log.error("HookServer failed: \(error.localizedDescription)")
            default:
                break
            }
        }

        listener?.start(queue: listenerQueue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        let path = instanceSocketPath
        let expectedIdentity = ownedSocketIdentity.take()
        Self.unlinkSocketIfOwned(at: path, expectedIdentity: expectedIdentity)
    }

    /// Probes the on-disk hook socket off the main actor and rebinds if the
    /// socket disappeared or became a dead/stale file (`ECONNREFUSED`).
    /// When `rebindOverLivePeer` is true (explicit user repair), reclaims the
    /// path even if another instance replaced it.
    @discardableResult
    func ensureSocketHealthy(rebindOverLivePeer: Bool = false) async -> Bool {
        let path = instanceSocketPath
        let hasListener = listener != nil
        let owned = ownedSocketIdentity.current()
        let health = await Task.detached(priority: .utility) {
            Self.inspectSocketHealth(at: path, hasListener: hasListener, ownedIdentity: owned)
        }.value

        switch health {
        case .healthy:
            return false
        case .missingOrDead:
            log.warning("HookServer socket unhealthy or missing at \(path, privacy: .public); rebinding")
            stop()
            start(forceRebind: true)
            return true
        case .replacedByLivePeer:
            guard rebindOverLivePeer else { return false }
            log.warning("HookServer socket replaced by another peer at \(path, privacy: .public); reclaiming on explicit repair")
            stop()
            start(forceRebind: true)
            return true
        }
    }

    nonisolated private static let maxPayloadSize = 10_485_760  // 10MB safety limit

    nonisolated private static func normalizeTransportRequest(_ data: Data) -> Data? {
        guard let envelope = HookTransportEnvelope.decode(data) else { return data }
        return HookRequestNormalizer.normalize(
            payload: envelope.payload,
            metadata: envelope.metadata,
            ancestry: processAncestry(startingAt: envelope.metadata.immediateParentPID),
            argumentsProvider: { AppState.processArguments(for: pid_t($0)) }
        )
    }

    nonisolated private static func processAncestry(
        startingAt pid: Int32,
        maxDepth: Int = 6
    ) -> [(pid: Int32, executablePath: String?)] {
        guard pid > 0 else { return [] }
        var result: [(pid: Int32, executablePath: String?)] = []
        var current: pid_t? = pid_t(pid)
        var visited = Set<pid_t>()

        while let currentPID = current,
              currentPID > 0,
              result.count < maxDepth,
              visited.insert(currentPID).inserted {
            result.append((
                pid: Int32(currentPID),
                executablePath: executablePath(for: currentPID)
            ))
            current = parentPID(of: currentPID)
        }
        return result
    }

    nonisolated private static func executablePath(for pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    nonisolated private static func parentPID(of pid: pid_t) -> pid_t? {
        ProcessTreeLookup.parentPID(of: pid)
    }

    /// Recursively receive all data until EOF, then process
    nonisolated private static func receiveAll(
        connection: NWConnection,
        accumulated: Data,
        completion: @escaping @Sendable (Data?, Bool) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { content, _, isComplete, error in
            // On error with no data, just drop the connection.
            if error != nil && accumulated.isEmpty && content == nil {
                completion(nil, false)
                return
            }

            var data = accumulated
            if let content { data.append(content) }

            // Safety: reject oversized payloads.
            if data.count > Self.maxPayloadSize {
                completion(nil, true)
                return
            }

            if isComplete || error != nil {
                completion(data.isEmpty ? nil : data, false)
            } else {
                Self.receiveAll(
                    connection: connection,
                    accumulated: data,
                    completion: completion
                )
            }
        }
    }

    /// Internal tools that are safe to auto-approve without user confirmation.
    /// Read from user settings; defaults to all known internal tools.
    private static var autoApproveTools: Set<String> {
        SettingsManager.shared.autoApproveTools
    }

    /// User-configured cwd substring blocklist for plugin/background hooks (e.g. claude-mem).
    /// Empty default = no filtering. Trimmed, blank entries skipped.
    private static func eventMatchesExcludedCwd(_ cwd: String) -> Bool {
        cwdMatchesAnyPattern(cwd, patternsCSV: SettingsManager.shared.excludedHookCwdSubstrings)
    }

    /// Pure substring blocklist match — returns true if `cwd` contains any
    /// non-empty trimmed entry of `patternsCSV`. Extracted for testability;
    /// `nonisolated` because it touches no actor state.
    nonisolated static func cwdMatchesAnyPattern(_ cwd: String, patternsCSV: String) -> Bool {
        guard !patternsCSV.isEmpty else { return false }
        for entry in patternsCSV.split(separator: ",", omittingEmptySubsequences: false) {
            let pattern = entry.trimmingCharacters(in: .whitespaces)
            if !pattern.isEmpty, cwd.contains(pattern) { return true }
        }
        return false
    }

    /// Fire-and-forget POST of the hook event to a user-configured webhook URL.
    /// Wraps the raw event in a small envelope (event/source/session/cwd/tool/raw)
    /// so users on the receiving side don't need to dig through bridge-internal
    /// fields. Optional event-name allow-list filters noisy event types. (#115)
    private static func forwardEventToWebhook(_ event: HookEvent) {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: SettingsKey.webhookEnabled) else { return }
        // Trim whitespace — users routinely paste URLs with leading/trailing space
        // and URL(string:) silently rejects those (RFC 3986 forbids whitespace).
        let urlString = (defaults.string(forKey: SettingsKey.webhookURL) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !urlString.isEmpty,
              let endpoint = URL(string: urlString) else { return }

        let normalizedName = EventNormalizer.normalize(event.eventName)

        // Event filter: comma-separated allow-list. Empty = forward all.
        // Match on either the normalized name (PreToolUse) or raw name (pre_tool_use).
        if let filter = defaults.string(forKey: SettingsKey.webhookEventFilter),
           !filter.trimmingCharacters(in: .whitespaces).isEmpty {
            let allowed = filter.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard allowed.contains(normalizedName) || allowed.contains(event.eventName) else { return }
        }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let envelope: [String: Any] = [
            "event": normalizedName,
            "raw_event": event.eventName,
            "session_id": event.sessionId ?? "",
            "source": event.rawJSON["_source"] as? String ?? "",
            "cwd": event.rawJSON["cwd"] as? String ?? "",
            "tool_name": event.toolName ?? "",
            "timestamp": isoFormatter.string(from: Date()),
            "raw": event.rawJSON,
        ]

        guard let body = try? JSONSerialization.data(withJSONObject: envelope) else { return }

        var request = URLRequest(url: endpoint, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Adeck-Webhook/1.0", forHTTPHeaderField: "User-Agent")
        request.httpBody = body

        URLSession.shared.dataTask(with: request) { _, _, _ in
            // Fire-and-forget. Failures are intentionally swallowed: a flaky
            // webhook should never break the hook event pipeline.
        }.resume()
    }

    private static func hiddenPluginResponse(for raw: [String: Any]) -> Data {
        // Hidden PermissionRequest must allow so the plugin's tool execution
        // doesn't block waiting on a UI prompt the user said to suppress.
        let eventName = (raw["hook_event_name"] as? String
            ?? raw["hookEventName"] as? String
            ?? raw["event_name"] as? String
            ?? "").lowercased()
        if eventName.contains("permission") {
            return Data(#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#.utf8)
        }
        return Data("{}".utf8)
    }

    private static func pluginPpid(from raw: [String: Any]) -> Int? {
        if let p = raw["_ppid"] as? Int { return p }
        if let p = raw["_ppid"] as? Int32 { return Int(p) }
        if let p = raw["_ppid"] as? NSNumber { return p.intValue }
        return nil
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : string
    }

    private static func rawSessionId(from raw: [String: Any]) -> String? {
        nonEmptyString(raw["session_id"]) ?? nonEmptyString(raw["sessionId"])
    }

    private static func adeckSurfaceId(from raw: [String: Any]) -> String? {
        if let surface = nonEmptyString(raw["_adeck_surface_id"]) {
            return surface
        }
        if let env = raw["_env"] as? [String: String] {
            return nonEmptyString(env["ADECK_SURFACE_ID"])
        }
        return nil
    }

    private static func rawEventName(from raw: [String: Any]) -> String? {
        nonEmptyString(raw["hook_event_name"])
            ?? nonEmptyString(raw["hookEventName"])
            ?? nonEmptyString(raw["event_name"])
            ?? nonEmptyString(raw["eventName"])
    }

    static func routeKind(for event: HookEvent) -> RouteKind {
        let normalizedEventName = EventNormalizer.normalize(event.eventName)
        // Antigravity (`google-antigravity` / `agy`) and Gemini CLI (`BeforeTool`)
        // fire observe-only PreToolUse hooks before tool calls; blocking approvals
        // arrive explicitly via `PermissionRequest`, while Gemini's native terminal
        // permission wait emits `Notification(notification_type: "ToolPermission")`.
        if normalizedEventName == "PermissionRequest" {
            return .permission
        }
        if normalizedEventName == "Notification", QuestionPayload.from(event: event) != nil {
            return .question
        }
        return .event
    }

    nonisolated static func shouldDeferPermissionRequestToProvider(_ event: HookEvent) -> Bool {
        guard EventNormalizer.normalize(event.eventName) == "PermissionRequest",
              event.toolName != "AskUserQuestion" else {
            return false
        }
        return CodexPermissionRules.shouldDeferToCodexAutoReview(for: event)
    }

    nonisolated static func shouldHandlePromptsInAgentStatus(
        defaults: UserDefaults = .standard,
        sessionID: String? = nil
    ) -> Bool {
        if defaults.bool(forKey: SettingsKey.channelInteractiveOnline),
           let sessionID,
           let routed = defaults.stringArray(forKey: SettingsKey.channelRoutedHookSessions),
           routed.contains(sessionID) {
            return true
        }
        guard defaults.object(forKey: SettingsKey.handleApprovalsInAgentStatus) != nil else {
            return SettingsDefaults.handleApprovalsInAgentStatus
        }
        return defaults.bool(forKey: SettingsKey.handleApprovalsInAgentStatus)
    }

    private static let pluginMarkerBytes = Data("_via_plugin".utf8)
    private static let sourceMarkerBytes = Data(#""_source""#.utf8)
    private static let codexMarkerBytes = Data("codex".utf8)

    private static func codexSubagentMetadata(from raw: [String: Any]) -> CodexSubagentMetadata? {
        guard let path = nonEmptyString(raw["transcript_path"]) else { return nil }
        return AppState.codexSubagentMetadata(inTranscriptPath: path)
    }

    private func codexNativeSubsessionParentId(from raw: [String: Any]) -> String? {
        guard (raw["_via_plugin"] as? Bool) != true,
              SessionSnapshot.normalizedSupportedSource(raw["_source"] as? String) == "codex",
              let childSessionId = Self.rawSessionId(from: raw) else {
            return nil
        }

        // Prefer explicit `parent_thread_id` / `parentThreadId` when Codex
        // payloads provide it, before falling back to reading the transcript on disk.
        if let explicitParentThreadId = Self.nonEmptyString(raw["parent_thread_id"])
            ?? Self.nonEmptyString(raw["parentThreadId"]),
           explicitParentThreadId != childSessionId,
           let parentSessionId = appState.findSessionId(providerSessionId: explicitParentThreadId) {
            return parentSessionId
        }

        if let metadata = Self.codexSubagentMetadata(from: raw),
           let parentSessionId = appState.findSessionId(providerSessionId: metadata.parentThreadId) {
            return parentSessionId
        }

        guard let ppid = Self.pluginPpid(from: raw) else { return nil }

        // Current Codex hook payloads do not expose parent session metadata for
        // native subagents, but child sessions run inside the same Codex CLI
        // process as their parent. Require an already-active same-PID Codex
        // session so a normal follow-up thread in an idle process stays separate.
        let hasExplicitSubagentMarker = Self.nonEmptyString(raw["agent_id"]) != nil
        return appState.findSessionId(
            forSource: "codex",
            ppid: ppid,
            excluding: childSessionId,
            requireActive: !hasExplicitSubagentMarker
        )
    }

    private func routeSubsessionPayloadIfNeeded(data: Data) -> (processedData: Data, responseData: Data?) {
        let mayNeedRouting = data.range(of: Self.pluginMarkerBytes) != nil
            || (data.range(of: Self.sourceMarkerBytes) != nil && data.range(of: Self.codexMarkerBytes) != nil)
        guard mayNeedRouting,
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (data, nil)
        }

        let mode = UserDefaults.standard.string(forKey: SettingsKey.pluginSessionMode)
            ?? SettingsDefaults.pluginSessionMode
        guard mode == "hide" || mode == "merge" else {
            return (data, nil)
        }

        if (raw["_via_plugin"] as? Bool) == true {
            switch mode {
            case "hide":
                return (data, Self.hiddenPluginResponse(for: raw))
            case "merge":
                if let source = raw["_source"] as? String,
                   let ppid = Self.pluginPpid(from: raw),
                   let mainSessionId = appState.findSessionId(forSource: source, ppid: ppid) {
                    var rewritten = raw
                    rewritten["session_id"] = mainSessionId
                    if let newData = try? JSONSerialization.data(withJSONObject: rewritten) {
                        return (newData, nil)
                    }
                }
            default:
                break
            }
            return (data, nil)
        }

        guard let childSessionId = Self.rawSessionId(from: raw) else {
            return (data, nil)
        }
        let codexMetadata = Self.codexSubagentMetadata(from: raw)
        let parentSessionId = codexNativeSubsessionParentId(from: raw)
        guard codexMetadata != nil || parentSessionId != nil else {
            return (data, nil)
        }

        switch mode {
        case "hide":
            return (data, Self.hiddenPluginResponse(for: raw))
        case "merge":
            guard let parentSessionId else { return (data, nil) }
            var rewritten = raw
            rewritten["session_id"] = parentSessionId
            rewritten["agent_id"] = Self.nonEmptyString(raw["agent_id"]) ?? childSessionId
            rewritten["agent_type"] = Self.nonEmptyString(raw["agent_type"])
                ?? codexMetadata?.agentType
                ?? "default"
            rewritten["_codex_subagent"] = true
            rewritten["_codex_subagent_session_id"] = childSessionId
            if let eventName = Self.rawEventName(from: raw) {
                rewritten["_codex_subagent_event"] = EventNormalizer.normalize(eventName)
            }
            if let newData = try? JSONSerialization.data(withJSONObject: rewritten) {
                return (newData, nil)
            }
        default:
            break
        }
        return (data, nil)
    }

    /// Stamp the Adeck pane's live directory onto the hook payload so
    /// session cards show the terminal cwd rather than a helper process cwd.
    /// Remote SSH hooks carry a remote path and must never be overwritten with
    /// the local Mac terminal's pre-SSH directory.
    private func applyTerminalWorkingDirectoryIfNeeded(_ data: Data) -> Data {
        guard var raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Self.nonEmptyString(raw["_remote_host_id"]) == nil,
              let surfaceId = Self.adeckSurfaceId(from: raw),
              let terminalCwd = TerminalWorkingDirectoryStore.directory(forSurfaceId: surfaceId),
              !terminalCwd.isEmpty else {
            return data
        }
        if let existing = raw["cwd"] as? String, !existing.isEmpty {
            raw["_process_cwd"] = existing
        }
        raw["cwd"] = terminalCwd
        raw["_adeck_cwd"] = terminalCwd
        return (try? JSONSerialization.data(withJSONObject: raw)) ?? data
    }

    /// Fold Cursor Task / explore children into the parent chat on the same
    /// Adeck surface so they don't become extra Agent Status cards.
    private func routeCursorChildSessionIfNeeded(data: Data) -> Data {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              InternalSessionRouting.isCursorFamily(raw["_source"] as? String),
              let childSessionId = Self.rawSessionId(from: raw) else {
            return data
        }
        let normalizedEventName = Self.rawEventName(from: raw).map(EventNormalizer.normalize)
        let transcriptPath = Self.nonEmptyString(raw["transcript_path"])
            ?? Self.nonEmptyString(raw["transcriptPath"])
        let explicitParentId = Self.nonEmptyString(raw["parent_conversation_id"])
            ?? Self.nonEmptyString(raw["parentConversationId"])
            ?? InternalSessionRouting.cursorSubagentParentId(fromTranscriptPath: transcriptPath)
        let existingAgentId = Self.nonEmptyString(raw["agent_id"])
            ?? Self.nonEmptyString(raw["agentId"])
            ?? Self.nonEmptyString(raw["subagent_id"])
            ?? Self.nonEmptyString(raw["subagentId"])
        if existingAgentId != nil,
           explicitParentId == nil || explicitParentId == childSessionId {
            // Event is already addressed to its parent session with subagent metadata intact.
            return data
        }
        let hasExplicitSubagentMarker = explicitParentId != nil
            || existingAgentId != nil
            || Self.nonEmptyString(raw["parent_tool_call_id"]) != nil
            || Self.nonEmptyString(raw["parentToolCallId"]) != nil
            || normalizedEventName == "SubagentStart"
            || normalizedEventName == "SubagentStop"
        let generationId = Self.nonEmptyString(raw["generation_id"])
            ?? Self.nonEmptyString(raw["generationId"])
        let cwd = Self.nonEmptyString(raw["_adeck_cwd"])
            ?? Self.nonEmptyString(raw["cwd"])
            ?? (raw["workspace_roots"] as? [String])?.compactMap(Self.nonEmptyString).first
        if let switched = InternalSessionRouting.cursorSwitchedToolConversation(
            source: raw["_source"] as? String,
            eventName: normalizedEventName,
            rawSessionId: childSessionId,
            generationId: generationId,
            transcriptPath: transcriptPath,
            hasExplicitSubagentMarker: hasExplicitSubagentMarker,
            sessions: appState.sessions,
            resolveTranscriptPath: { candidateId in
                let candidateCwd = cwd ?? appState.sessions[candidateId]?.cwd
                return AppState.cursorTranscriptPath(sessionId: candidateId, cwd: candidateCwd)
            }
        ) {
            var rewritten = raw
            rewritten["session_id"] = switched.sessionId
            rewritten["conversation_id"] = switched.sessionId
            rewritten["_cursor_switched_from_session_id"] = childSessionId
            rewritten.removeValue(forKey: "transcriptPath")
            if let resolvedPath = switched.transcriptPath {
                rewritten["transcript_path"] = resolvedPath
            } else {
                rewritten.removeValue(forKey: "transcript_path")
            }
            return (try? JSONSerialization.data(withJSONObject: rewritten)) ?? data
        }
        let surfaceId = Self.adeckSurfaceId(from: raw)
        if let parentSessionId = appState.reconcileCursorChildSession(
            incomingSessionId: childSessionId,
            source: raw["_source"] as? String,
            surfaceId: surfaceId,
            eventName: normalizedEventName,
            explicitParentConversationId: explicitParentId,
            hasExplicitSubagentMarker: hasExplicitSubagentMarker,
            isLiveHook: true
        ) {
            var rewritten = raw
            rewritten["session_id"] = parentSessionId
            rewritten["agent_id"] = existingAgentId ?? childSessionId
            rewritten["agent_type"] = Self.nonEmptyString(raw["agent_type"])
                ?? Self.nonEmptyString(raw["agentType"])
                ?? Self.nonEmptyString(raw["subagent_type"])
                ?? Self.nonEmptyString(raw["subagentType"])
                ?? "Task"
            return (try? JSONSerialization.data(withJSONObject: rewritten)) ?? data
        }
        return data
    }

    private func routeTraeCliInternalSessionIfNeeded(data: Data) -> Data {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              SessionSnapshot.normalizedSupportedSource(raw["_source"] as? String) == "traecli",
              let childSessionId = Self.rawSessionId(from: raw) else {
            return data
        }

        let cliPid = Self.pluginPpid(from: raw)
        let surfaceId = Self.adeckSurfaceId(from: raw)
        if let parentSessionId = appState.reconcileTraeCliSession(
            incomingSessionId: childSessionId,
            cliPid: cliPid,
            surfaceId: surfaceId
        ) {
            var rewritten = raw
            rewritten["session_id"] = parentSessionId
            rewritten["agent_id"] = childSessionId
            rewritten["agent_type"] = Self.nonEmptyString(raw["session_title"]) ?? raw["_source"]
            return (try? JSONSerialization.data(withJSONObject: rewritten)) ?? data
        }

        return data
    }

    private func processRequest(data: Data, connection: NWConnection) {
        // Sub-session mode pre-filter (#123, #151): events that arrived through a
        // plugin proxy (`_via_plugin`) or from a Codex native subagent can be
        // merged into the matching main session, hidden, or kept separate per
        // the user's setting. "separate" preserves prior behavior.
        //
        // Cheap byte probes first — JSONSerialization on every PostToolUse on
        // the main thread is not free.
        let routed = routeSubsessionPayloadIfNeeded(data: data)
        if let responseData = routed.responseData {
            sendResponse(connection: connection, data: responseData)
            return
        }
        var processedData = routeTraeCliInternalSessionIfNeeded(data: routed.processedData)
        processedData = applyTerminalWorkingDirectoryIfNeeded(processedData)
        processedData = routeCursorChildSessionIfNeeded(data: processedData)

        guard let event = HookEvent(from: processedData) else {
            sendResponse(connection: connection, data: Data("{\"error\":\"parse_failed\"}".utf8))
            return
        }

        // Capture real-time hook token usage (e.g. Cursor's afterAgentResponse /
        // stop payloads) before filtering out non-Adeck terminals so Cursor
        // sessions started outside Adeck still contribute accurate token
        // totals without creating spurious Agent Status cards.
        AgentTokenLedger.shared.recordHookPayload(event.rawJSON)

        // Diagnostics ring buffer (#103): record the post-merge view of the
        // event so the export reflects what was actually dispatched. Also
        // capture the field names the hook arrived with and a prompt preview
        // so future "prompt not showing" reports can be diagnosed without
        // round-tripping for more data.
        let payloadKeys = event.rawJSON.keys
            .filter { !$0.hasPrefix("_") }  // drop bridge-injected metadata fields
            .sorted()
        let promptPreview: String? = {
            let candidates = ["prompt", "user_prompt", "userPrompt", "message", "input", "content", "text"]
            for key in candidates {
                if let s = event.rawJSON[key] as? String {
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return String(trimmed.prefix(80))
                    }
                }
            }
            return nil
        }()
        appState.recordHookEvent(
            source: event.rawJSON["_source"] as? String,
            sessionId: event.sessionId,
            eventName: event.eventName,
            toolName: event.toolName,
            viaPlugin: (event.rawJSON["_via_plugin"] as? Bool) == true,
            payloadKeys: payloadKeys,
            promptPreview: promptPreview
        )

       if let rawSource = event.rawJSON["_source"] as? String,
          SessionSnapshot.normalizedSupportedSource(rawSource) == nil {
           sendResponse(connection: connection, data: Data("{}".utf8))
           return
       }

       // Only track agents launched inside Adeck's own terminal surfaces.
       // Events from other local terminals (Terminal.app, iTerm2, …) that
       // happen to have the AdeckHUD hooks installed are dropped so the
       // status bar exclusively reflects what the user started here.
       // Remote sessions (set up via RemoteInstaller) are allowed through
       // because the user explicitly configured them from Adeck.
       let isFromAdeckTerminal: Bool = {
           if let surface = event.rawJSON["_adeck_surface_id"] as? String, !surface.isEmpty {
               return true
           }
           if let env = event.rawJSON["_env"] as? [String: String],
              let surface = env["ADECK_SURFACE_ID"], !surface.isEmpty {
               return true
           }
           return false
       }()
       let isRemoteSession: Bool = {
           if let hostId = event.rawJSON["_remote_host_id"] as? String, !hostId.isEmpty {
               return true
           }
           return false
       }()
       if !isFromAdeckTerminal && !isRemoteSession {
           sendResponse(connection: connection, data: Data("{}".utf8))
           return
       }

       // `ADECK_SURFACE_ID` is an env var, so it is inherited by any process
       // spawned from an Adeck terminal — including external terminals the
       // user launches from here (e.g. `open -a Terminal`). Those inherit the
       // id and their agents would masquerade as local surfaces. Verify the CLI
       // process is actually a descendant of this app (AdeckHUD runs
       // in-process): a leaked env can't fake process ancestry. Remote sessions
       // never have a local CLI pid, so they skip this check. Fail open when the
       // pid is missing/unreadable so transient races never drop a real session.
       if isFromAdeckTerminal && !isRemoteSession {
           let cliPid = pid_t(event.rawJSON["_ppid"] as? Int ?? 0)
           if cliPid > 0, AppState.ownership(ofProcess: cliPid) == .external {
               sendResponse(connection: connection, data: Data("{}".utf8))
               return
           }
       }

       // User-configured cwd exclusion: drop hooks fired by background plugins
       // (e.g. claude-mem, agent loops) whose cwd matches any user-provided
       // substring. Default empty list = no filtering, matches existing behavior. (#125)
        if let cwd = event.rawJSON["cwd"] as? String,
           !cwd.isEmpty,
           Self.eventMatchesExcludedCwd(cwd) {
            sendResponse(connection: connection, data: Data("{}".utf8))
            return
        }

        // User-configured webhook forwarding: fire-and-forget POST to an external URL.
        // Runs *before* the route handlers so it doesn't add latency to user-facing
        // permission/question UI. Disabled by default. (#115)
        Self.forwardEventToWebhook(event)

        // Mirror validated local and remote hook events to the always-on AdeckDaemon
        // core service so AdeckDaemon shares one unified status view without duplicate
        // remote hooks or tunnels.
        if let onHookEventObserved,
           let sessionId = event.sessionId,
           !sessionId.isEmpty {
            let normalizedName = EventNormalizer.normalize(event.eventName)
            let rawSource = event.rawJSON["_source"] as? String ?? "unknown"
            let source = SessionSnapshot.normalizedSupportedSource(rawSource) ?? rawSource
            let cwd = event.rawJSON["cwd"] as? String ?? ""
            let remoteHostID = (event.rawJSON["_remote_host_id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let targetID = (remoteHostID?.isEmpty == false) ? remoteHostID! : "local"
            let targetName = (event.rawJSON["_remote_host_name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let tty = (event.rawJSON["tty"] as? String ?? event.rawJSON["_tty"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            onHookEventObserved(AgentHookMirrorEvent(
                event: normalizedName,
                source: source,
                sessionID: sessionId,
                cwd: cwd,
                targetID: targetID,
                targetName: (targetName?.isEmpty == false) ? targetName : nil,
                toolName: event.toolName,
                tty: (tty?.isEmpty == false) ? tty : nil
            ))
        }

        switch Self.routeKind(for: event) {
        case .permission:
            let sessionId = event.sessionId ?? "default"

            // By default Agent Status is a read-only mirror of provider-owned
            // prompts. Record the same waiting state and request details, then
            // return an empty hook response immediately so the CLI asks in the
            // terminal instead of waiting for buttons in this panel.
            guard Self.shouldHandlePromptsInAgentStatus(sessionID: sessionId) else {
                let kind: TerminalPromptKind = event.toolName == "AskUserQuestion"
                    ? .question : .permission
                appState.observeTerminalPrompt(event, kind: kind)
                sendResponse(connection: connection, data: Data("{}".utf8))
                return
            }

            // When the island UI is off there is no surface to approve/deny a
            // blocking PermissionRequest (ApprovalBar is island-only). Reply
            // with an empty body immediately so the CLI applies its own
            // fail-closed/fallback behavior — the same bytes it gets when no
            // socket exists — instead of hanging up to 24h on a continuation
            // nothing can resume. Auto-approve and provider-deferred paths
            // are non-blocking and stay as-is.
            guard AdeckHUDManager.shared.isIslandUIActive else {
                sendResponse(connection: connection, data: Data("{}".utf8))
                return
            }

            // Auto-approve safe internal tools without showing UI
            if let toolName = event.toolName, Self.autoApproveTools.contains(toolName) {
                let response = #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#
                sendResponse(connection: connection, data: Data(response.utf8))
                return
            }

            // AskUserQuestion is a question, not a permission — route to QuestionBar
            if event.toolName == "AskUserQuestion" {
                monitorPeerDisconnect(connection: connection, sessionId: sessionId)
                Task {
                    let responseBody = await withCheckedContinuation { continuation in
                        appState.handleAskUserQuestion(event, continuation: continuation)
                    }
                    self.sendResponse(connection: connection, data: responseBody)
                }
                return
            }

            if Self.shouldDeferPermissionRequestToProvider(event) {
                sendResponse(connection: connection, data: Data("{}".utf8))
                return
            }

            monitorPeerDisconnect(connection: connection, sessionId: sessionId)
            Task {
                let responseBody = await withCheckedContinuation { continuation in
                    appState.handlePermissionRequest(event, continuation: continuation)
                }
                self.sendResponse(connection: connection, data: responseBody)
            }

        case .question:
            let questionSessionId = event.sessionId ?? "default"
            guard Self.shouldHandlePromptsInAgentStatus(sessionID: questionSessionId) else {
                appState.observeTerminalPrompt(event, kind: .question)
                sendResponse(connection: connection, data: Data("{}".utf8))
                return
            }
            // Same rationale as .permission: no island UI means no QuestionBar
            // to resume the continuation. Short-circuit so the CLI isn't blocked.
            guard AdeckHUDManager.shared.isIslandUIActive else {
                sendResponse(connection: connection, data: Data("{}".utf8))
                return
            }
            monitorPeerDisconnect(connection: connection, sessionId: questionSessionId)
            Task {
                let responseBody = await withCheckedContinuation { continuation in
                    appState.handleQuestion(event, continuation: continuation)
                }
                self.sendResponse(connection: connection, data: responseBody)
            }

        case .event:
            appState.handleEvent(event)
            sendResponse(connection: connection, data: Data("{}".utf8))
        }
    }

    /// Per-connection state used by the disconnect monitor.
    /// `responded` flips to true once we've sent the response, so our own
    /// `connection.cancel()` inside `sendResponse` does not masquerade as a
    /// peer disconnect.
    private final class ConnectionContext {
        var responded: Bool = false
    }

    private var connectionContexts: [ObjectIdentifier: ConnectionContext] = [:]

    /// Watch for bridge process disconnect — indicates the bridge process actually died
    /// (e.g. user Ctrl-C'd Claude Code), NOT a normal half-close.
    ///
    /// Previously this used `connection.receive(min:1, max:1)` which triggered on EOF.
    /// But the bridge always does `shutdown(SHUT_WR)` after sending the request (see
    /// AdeckDaemon `hook_bridge.rs`), which produces an immediate EOF on the read side.
    /// That caused every PermissionRequest to be auto-drained as `deny` before the UI
    /// card was even visible. We now rely on `stateUpdateHandler` transitioning to
    /// `cancelled`/`failed` — which only happens on real socket teardown, not half-close.
    private func monitorPeerDisconnect(connection: NWConnection, sessionId: String) {
        let context = ConnectionContext()
        let connId = ObjectIdentifier(connection)
        connectionContexts[connId] = context

        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self = self else { return }
                switch state {
                case .cancelled, .failed:
                    if !context.responded {
                        self.appState.handlePeerDisconnect(sessionId: sessionId)
                    }
                    self.connectionContexts.removeValue(forKey: connId)
                default:
                    break
                }
            }
        }

        // Safety net: if the connection context is still around after 5 minutes
        // (e.g. stuck continuation, NWConnection never transitions), clean it up.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000_000)  // 5 minutes
            guard let self = self else { return }
            if self.connectionContexts.removeValue(forKey: connId) != nil {
                log.warning("Connection context for session \(sessionId) timed out — cleaning up")
                if !context.responded {
                    connection.cancel()
                }
            }
        }
    }

    private func sendResponse(connection: NWConnection, data: Data) {
        // Mark as responded BEFORE cancel() so the disconnect monitor ignores our own teardown.
        if let context = connectionContexts[ObjectIdentifier(connection)] {
            context.responded = true
        }
        connection.send(content: data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
