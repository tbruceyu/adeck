#if os(macOS)
import AdeckHUD
import AdeckCore
import Darwin
import Foundation
import GhosttyKit
import OSLog

/// Private per-user Unix-domain socket server exposing Agent and AdeckDaemon
/// query, inter-agent messaging, and lifecycle control to `adeck +ctl`.
///
/// Wire protocol (matching `App/src/agentipc/Server.zig`):
///   Request:  {"name":"<capability>","params":{...}}\n
///   Response: {"ok":true,"result":...}\n
///         or: {"ok":false,"error":"..."}\n
final class AgentControlServer: @unchecked Sendable {
    static let shared = AgentControlServer()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "AgentControlServer"
    )

    private static let maxRequestBytes = 64 * 1024

    typealias DispatchHandler = @Sendable (String, [String: Any]) async -> Result<[String: Any], AgentControlError>

    struct AgentControlError: Error, Sendable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private let queue = DispatchQueue(label: "dev.adeck.agent-control-ipc", qos: .userInitiated)
    private let lock = NSLock()
    private let socketPath: String
    private let customHandler: DispatchHandler?
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?

    static func defaultSocketPath() -> String {
        SocketPath.agentHostPath()
    }

    init(
        socketPath: String = AgentControlServer.defaultSocketPath(),
        handler: DispatchHandler? = nil
    ) {
        self.socketPath = socketPath
        self.customHandler = handler
    }

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard listenFD < 0 else { return }

        // If another live instance already owns the socket, do not steal it.
        if Self.canConnect(to: socketPath) {
            Self.logger.info("Agent Control socket already active at \(self.socketPath, privacy: .public)")
            return
        }
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            Self.logger.error("Failed to create Agent Control Unix socket: errno=\(errno)")
            return
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(socketPath.utf8)
        guard utf8.count < maxPathLen else {
            close(fd)
            Self.logger.error("Agent Control socket path too long")
            return
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (index, byte) in utf8.enumerated() {
                raw[index] = byte
            }
            raw[utf8.count] = 0
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            Self.logger.error("Failed to bind Agent Control socket at \(self.socketPath, privacy: .public): errno=\(errno)")
            close(fd)
            return
        }
        _ = chmod(socketPath, 0o600)

        guard listen(fd, 32) == 0 else {
            Self.logger.error("Failed to listen on Agent Control socket: errno=\(errno)")
            close(fd)
            unlink(socketPath)
            return
        }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler { [path = socketPath] in
            close(fd)
            unlink(path)
        }
        listenFD = fd
        acceptSource = source
        source.resume()
        Self.logger.info("Agent Control host IPC listening at \(self.socketPath, privacy: .public)")
    }

    func stop() {
        lock.lock()
        let source = acceptSource
        acceptSource = nil
        listenFD = -1
        lock.unlock()
        source?.cancel()
    }

    private static func canConnect(to path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        guard utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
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
        return rc == 0
    }

    private func acceptPendingConnections() {
        while true {
            let serverFD: Int32 = lock.withLock { listenFD }
            guard serverFD >= 0 else { return }
            let clientFD = accept(serverFD, nil, nil)
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return }
                return
            }
            var noSigPipe: Int32 = 1
            _ = setsockopt(
                clientFD,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size)
            )
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        guard let requestData = Self.readLine(fd: fd, maxBytes: Self.maxRequestBytes) else {
            close(fd)
            return
        }
        Task { [weak self] in
            defer { close(fd) }
            guard let self else { return }
            let response = await self.processRequestData(requestData)
            Self.writeAll(fd: fd, data: response)
        }
    }

    private static func readLine(fd: Int32, maxBytes: Int) -> Data? {
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while collected.count < maxBytes {
            let n = read(fd, &buffer, min(buffer.count, maxBytes - collected.count))
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            collected.append(buffer, count: n)
            if let nl = collected.firstIndex(of: 0x0A) {
                return collected.subdata(in: 0..<nl)
            }
        }
        return collected.isEmpty ? nil : collected
    }

    private static func writeAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = write(fd, base.advanced(by: offset), data.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if written == 0 { return }
                offset += written
            }
        }
    }

    func processRequestData(_ data: Data) async -> Data {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = object["name"] as? String else {
            return Self.encodeError("invalid JSON request")
        }
        let params = object["params"] as? [String: Any] ?? [:]
        let result: Result<[String: Any], AgentControlError>
        if let customHandler {
            result = await customHandler(name, params)
        } else {
            result = await Self.dispatch(name: name, params: params)
        }
        switch result {
        case .success(let payload):
            return Self.encodeSuccess(payload)
        case .failure(let error):
            return Self.encodeError(error.message)
        }
    }

    private static func encodeSuccess(_ result: [String: Any]) -> Data {
        let envelope: [String: Any] = ["ok": true, "result": result]
        var data = (try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]))
            ?? Data("{\"ok\":true,\"result\":{}}".utf8)
        data.append(0x0A)
        return data
    }

    private static func encodeError(_ message: String) -> Data {
        let envelope: [String: Any] = ["ok": false, "error": message]
        var data = (try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]))
            ?? Data("{\"ok\":false,\"error\":\"internal error\"}".utf8)
        data.append(0x0A)
        return data
    }

    // MARK: - Canonical Capability Dispatcher

    @MainActor
    static func dispatch(
        name: String,
        params: [String: Any]
    ) async -> Result<[String: Any], AgentControlError> {
        switch name {
        case "agent_list":
            return .success(listLiveAgents(params))
        case "agent_read":
            return await readLiveAgent(params)
        case "agent_send":
            return await sendToLiveAgent(params)
        case "agent_launch":
            return launchLiveAgent(params)
        case "agent_interrupt":
            return interruptLiveAgent(params)
        case "agent_close":
            return await closeLiveAgent(params)
        case "agent_resolve_prompt":
            return resolveAgentPrompt(params)
        case "agent_sessions":
            return .success(await listRecentAgentSessions(params))
        case "agent_catalog":
            return .success(agentCatalog())
        case "daemon_status":
            return .success(adeckDaemonStatus())
        case "daemon_bots":
            return await listAdeckDaemonBots()
        case "daemon_list":
            return await listAdeckDaemonConversations(params)
        case "daemon_read":
            return await readAdeckDaemonConversation(params)
        case "daemon_send":
            return await sendToAdeckDaemon(params)
        case "daemon_stop":
            return await stopAdeckDaemon(params)
        case "bot_list":
            return await listBots(params)
        case "bot_show":
            return await showBot(params)
        case "bot_create":
            return await createBot(params)
        case "bot_update":
            return await updateBot(params)
        case "bot_delete":
            return await deleteBot(params)
        case "bot_rename_conversation":
            return await renameBotConversation(params)
        case "bot_delete_conversation":
            return await deleteBotConversation(params)
        case "bot_channels":
            return await listBotChannels(params)
        case "bot_bind_channel":
            return await bindBotChannel(params)
        case "bot_schedules":
            return await listBotSchedules(params)
        case "bot_run_schedule":
            return await runBotSchedule(params)
        case "bot_delete_schedule":
            return await deleteBotSchedule(params)
        case "config_list":
            return .success(listSettings(params))
        case "config_get":
            return getSetting(params)
        case "config_set":
            return await setSetting(params)
        case "config_reset":
            return await resetSetting(params)
        case "config_reload":
            return .success(AdeckSettingsRegistry.shared.reload())
        case "subproject_list":
            return listSubProjects(params)
        case "subproject_add":
            return addSubProject(params)
        case "subproject_remove":
            return removeSubProject(params)
        case "subproject_rename":
            return renameSubProject(params)
        case "worktree_list":
            return await listWorktrees(params)
        case "worktree_create":
            return await createWorktree(params)
        case "worktree_open":
            return await openWorktree(params)
        case "worktree_remove":
            return await removeWorktree(params)
        case "worktree_prune":
            return await pruneWorktrees(params)
        case "hooks_status":
            return .success(hooksStatus(params))
        case "hooks_repair":
            return .success(await repairHooks())
        default:
            return .failure(AgentControlError("unknown capability: \(name)"))
        }
    }

    // MARK: - Hook Diagnostics & Repair (`adeck +ctl hooks`)

    @MainActor
    private static func hooksStatus(_ params: [String: Any]) -> [String: Any] {
        let report = AdeckHUDManager.shared.hooksDiagnostics()
        let sourceFilter = nonEmpty(params["source"] as? String)?.lowercased()
        let installedOnly = (params["installed_only"] as? Bool) == true
        let formatter = ISO8601DateFormatter()

        let filteredCLIs = report.clis.filter { item in
            if installedOnly && !item.installedOnMachine { return false }
            if let sourceFilter {
                let normalizedFilter = SessionSnapshot.normalizedSupportedSource(sourceFilter) ?? sourceFilter
                let normalizedItem = SessionSnapshot.normalizedSupportedSource(item.source) ?? item.source
                return item.source.lowercased() == sourceFilter
                    || normalizedItem == normalizedFilter
                    || item.name.lowercased().contains(sourceFilter)
            }
            return true
        }

        let cliPayloads: [[String: Any]] = filteredCLIs.map { item in
            var dict: [String: Any] = [
                "source": item.source,
                "name": item.name,
                "hook_mode": item.hookMode,
                "config_path": item.configPath,
                "installed_on_machine": item.installedOnMachine,
                "enabled": item.enabled,
                "hook_installed": item.hookInstalled,
                "recent_event_count": item.recentEventCount,
                "warnings": item.warnings.map { [
                    "code": $0.code,
                    "severity": $0.severity.rawValue,
                    "message": $0.message,
                ] },
            ]
            if let binPath = item.detectedBinaryPath {
                dict["binary_path"] = binPath
            }
            if let version = item.detectedVersion {
                dict["version"] = version
            }
            if let lastAt = item.lastHookReceivedAt {
                dict["last_hook_received_at"] = formatter.string(from: lastAt)
            }
            return dict
        }

        let warningCount = report.warnings.count + filteredCLIs.reduce(0) { $0 + $1.warnings.count }
        var lines: [String] = []
        lines.append("Adeck Hooks: \(report.hooksEnabled ? "enabled" : "disabled")")
        lines.append("Socket: \(report.socketPath) (\(report.socketListening ? "listening" : "inactive"))")
        lines.append("Bridge: \(report.bridgePath) (\(report.bridgeReady ? "ready" : "missing"))")
        for w in report.warnings {
            lines.append("  [\(w.severity.rawValue.uppercased())] \(w.code): \(w.message)")
        }
        for item in filteredCLIs {
            let installBadge = item.installedOnMachine ? "installed" : "not-found"
            let hookBadge: String
            switch item.hookMode {
            case "process_only": hookBadge = "process-only"
            case "manual": hookBadge = "manual"
            default: hookBadge = item.hookInstalled ? "hooks:ok" : "hooks:missing"
            }
            let versionTag = item.detectedVersion.map { " v\($0)" } ?? ""
            let eventsTag = item.recentEventCount > 0 ? " events=\(item.recentEventCount)" : ""
            lines.append("- \(item.name) (\(item.source)\(versionTag)): \(installBadge), \(hookBadge)\(eventsTag)")
            for w in item.warnings {
                lines.append("    [\(w.severity.rawValue.uppercased())] \(w.code): \(w.message)")
            }
        }

        return [
            "hooks_enabled": report.hooksEnabled,
            "socket_path": report.socketPath,
            "socket_listening": report.socketListening,
            "bridge_path": report.bridgePath,
            "bridge_ready": report.bridgeReady,
            "warning_count": warningCount,
            "warnings": report.warnings.map { [
                "code": $0.code,
                "severity": $0.severity.rawValue,
                "message": $0.message,
            ] },
            "clis": cliPayloads,
            "summary": lines.joined(separator: "\n"),
        ]
    }

    @MainActor
    private static func repairHooks() async -> [String: Any] {
        let repaired = await AdeckHUDManager.shared.repairHooks()
        let report = AdeckHUDManager.shared.hooksDiagnostics()
        let summary: String
        if repaired.isEmpty {
            summary = "All detected Agent hooks are already up to date."
        } else {
            summary = "Repaired hooks for: \(repaired.joined(separator: ", "))"
        }
        return [
            "repaired": repaired,
            "repaired_count": repaired.count,
            "bridge_ready": report.bridgeReady,
            "warning_count": report.warnings.count + report.clis.reduce(0) { $0 + $1.warnings.count },
            "summary": summary,
        ]
    }

    // MARK: - Canonical Settings Control (`adeck +ctl config`)

    @MainActor
    private static func listSettings(_ params: [String: Any]) -> [String: Any] {
        let category = nonEmpty(params["category"] as? String)
        let query = nonEmpty(params["query"] as? String)
        return AdeckSettingsRegistry.shared.list(category: category, query: query)
    }

    @MainActor
    private static func getSetting(_ params: [String: Any]) -> Result<[String: Any], AgentControlError> {
        guard let key = nonEmpty(params["key"] as? String) else {
            return .failure(AgentControlError("missing required parameter 'key'"))
        }
        do {
            return .success(try AdeckSettingsRegistry.shared.get(key: key))
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    @MainActor
    private static func setSetting(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let key = nonEmpty(params["key"] as? String) else {
            return .failure(AgentControlError("missing required parameter 'key'"))
        }
        guard let rawValue = params["value"] else {
            return .failure(AgentControlError("missing required parameter 'value'"))
        }
        do {
            return .success(try await AdeckSettingsRegistry.shared.set(key: key, rawValue: rawValue))
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    @MainActor
    private static func resetSetting(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let key = nonEmpty(params["key"] as? String) else {
            return .failure(AgentControlError("missing required parameter 'key'"))
        }
        do {
            return .success(try await AdeckSettingsRegistry.shared.reset(key: key))
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    // MARK: - Sub Projects (`adeck +ctl subproject`)

    @MainActor
    static func resolveSubProjectWorkspaceURL(
        _ params: [String: Any]
    ) -> Result<URL, AgentControlError> {
        let callerSurfaceID = nonEmpty(params["caller_surface_id"] as? String)
        let callerCwd = nonEmpty(params["caller_cwd"] as? String)
        let rawWorkspace = nonEmpty(params["workspace"] as? String)
            ?? callerSurfaceID.flatMap(surfaceWorkingDirectory(forCoreSurfaceID:))
            ?? callerCwd
            ?? TerminalController.preferredParent?.focusedSurface?.effectivePwd

        guard let rawWorkspace else {
            return .failure(AgentControlError("unable to determine workspace directory; pass --workspace <path>"))
        }

        let expanded: String
        if rawWorkspace == "~" || rawWorkspace.hasPrefix("~/") {
            expanded = (rawWorkspace as NSString).expandingTildeInPath
        } else if rawWorkspace.hasPrefix("/") {
            expanded = rawWorkspace
        } else if let callerCwd {
            expanded = URL(fileURLWithPath: callerCwd, isDirectory: true)
                .appendingPathComponent(rawWorkspace, isDirectory: true)
                .standardizedFileURL
                .path(percentEncoded: false)
        } else {
            expanded = (rawWorkspace as NSString).expandingTildeInPath
        }

        let url = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDir),
              isDir.boolValue else {
            return .failure(AgentControlError("workspace directory does not exist: \(WorkspaceProject.trimmedPath(for: url))"))
        }
        return .success(url)
    }

    private static func serializeSubProject(
        _ project: WorkspaceProject,
        rootURL: URL
    ) -> [String: Any] {
        [
            "id": project.id,
            "name": project.name,
            "path": project.path,
            "display_path": project.displayPath,
            "configured_path": project.configuredPath ?? project.relativeDisplayPath(from: rootURL),
            "relative_path": project.relativeDisplayPath(from: rootURL),
            "exists": project.exists,
            "is_git_repo": project.exists && WorkspaceProjectActions.gitRepositoryRoot(for: project.url) != nil,
        ]
    }

    private static func serializeSubProjectConfig(
        _ config: WorkspaceProjectConfig
    ) -> [String: Any] {
        let rootURL = config.rootURL
        return [
            "workspace": WorkspaceProject.trimmedPath(for: rootURL),
            "config_path": WorkspaceProject.trimmedPath(for: config.configFileURL),
            "has_config_file": config.hasConfigFile,
            "count": config.subProjects.count,
            "sub_projects": config.subProjects.map { serializeSubProject($0, rootURL: rootURL) },
        ]
    }

    @MainActor
    private static func listSubProjects(_ params: [String: Any]) -> Result<[String: Any], AgentControlError> {
        switch resolveSubProjectWorkspaceURL(params) {
        case .failure(let error):
            return .failure(error)
        case .success(let rootURL):
            let config = WorkspaceProjectConfig.load(for: rootURL)
            return .success(serializeSubProjectConfig(config))
        }
    }

    @MainActor
    private static func addSubProject(_ params: [String: Any]) -> Result<[String: Any], AgentControlError> {
        guard let rawPath = nonEmpty(params["path"] as? String) else {
            return .failure(AgentControlError("missing required parameter 'path'"))
        }
        let rootURL: URL
        switch resolveSubProjectWorkspaceURL(params) {
        case .failure(let error):
            return .failure(error)
        case .success(let url):
            rootURL = url
        }

        let alias = nonEmpty(params["name"] as? String)
        let allowMissing = (params["allow_missing"] as? Bool) ?? false
        switch WorkspaceProjectConfig.addSubProject(
            path: rawPath,
            alias: alias,
            in: rootURL,
            requireDirectoryExists: !allowMissing
        ) {
        case .failure(let error):
            return .failure(AgentControlError(error.localizedDescription))
        case .success(let added):
            let config = WorkspaceProjectConfig.load(for: rootURL)
            var payload = serializeSubProjectConfig(config)
            payload["added"] = serializeSubProject(added, rootURL: rootURL)
            return .success(payload)
        }
    }

    @MainActor
    private static func removeSubProject(_ params: [String: Any]) -> Result<[String: Any], AgentControlError> {
        guard let target = nonEmpty(params["target"] as? String) else {
            return .failure(AgentControlError("missing required parameter 'target'"))
        }
        let rootURL: URL
        switch resolveSubProjectWorkspaceURL(params) {
        case .failure(let error):
            return .failure(error)
        case .success(let url):
            rootURL = url
        }

        let config = WorkspaceProjectConfig.load(for: rootURL)
        let matched: WorkspaceProject
        switch WorkspaceProjectConfig.resolveSubProject(matching: target, in: config) {
        case .failure(let error):
            return .failure(AgentControlError(error.localizedDescription))
        case .success(let project):
            matched = project
        }

        switch WorkspaceProjectConfig.removeSubProject(matched, in: rootURL) {
        case .failure(let error):
            return .failure(AgentControlError(error.localizedDescription))
        case .success(let removed):
            let updatedConfig = WorkspaceProjectConfig.load(for: rootURL)
            var payload = serializeSubProjectConfig(updatedConfig)
            payload["removed"] = serializeSubProject(removed, rootURL: rootURL)
            return .success(payload)
        }
    }

    @MainActor
    private static func renameSubProject(_ params: [String: Any]) -> Result<[String: Any], AgentControlError> {
        guard let target = nonEmpty(params["target"] as? String) else {
            return .failure(AgentControlError("missing required parameter 'target'"))
        }
        guard let newName = params["name"] as? String else {
            return .failure(AgentControlError("missing required parameter 'name' (pass \"\" or --clear to restore folder name)"))
        }
        let rootURL: URL
        switch resolveSubProjectWorkspaceURL(params) {
        case .failure(let error):
            return .failure(error)
        case .success(let url):
            rootURL = url
        }

        let config = WorkspaceProjectConfig.load(for: rootURL)
        let matched: WorkspaceProject
        switch WorkspaceProjectConfig.resolveSubProject(matching: target, in: config) {
        case .failure(let error):
            return .failure(AgentControlError(error.localizedDescription))
        case .success(let project):
            matched = project
        }

        switch WorkspaceProjectConfig.renameSubProject(matched, to: newName, in: rootURL) {
        case .failure(let error):
            return .failure(AgentControlError(error.localizedDescription))
        case .success:
            let updatedConfig = WorkspaceProjectConfig.load(for: rootURL)
            var payload = serializeSubProjectConfig(updatedConfig)
            let updatedProject = updatedConfig.subProjects.first(where: { $0.id == matched.id }) ?? matched
            payload["renamed"] = serializeSubProject(updatedProject, rootURL: rootURL)
            return .success(payload)
        }
    }

    // MARK: - Agent Query, Messaging & Lifecycle

    @MainActor
    private static func listLiveAgents(_ params: [String: Any]) -> [String: Any] {
        let workspaceFilter = nonEmpty(params["workspace"] as? String).map(canonicalPath)
        let sourceFilter = nonEmpty(params["source"] as? String)?.lowercased()
        let statusFilter = nonEmpty(params["status"] as? String)?.lowercased()
        let callerSurfaceID = nonEmpty(params["caller_surface_id"] as? String)

        let revision = RemoteAccessController.shared.adeckDaemonRevision
        let items = RemoteAccessController.shared.adeckDaemonItems
        let prompts = RemoteAccessController.shared.adeckDaemonPrompts

        let agents: [[String: Any]] = items.compactMap { item in
            let isRemote = (item["is_remote"] as? Bool) == true
            let rawCwd = item["cwd"] as? String
            let workspace = isRemote
                ? rawCwd?.trimmingCharacters(in: .whitespacesAndNewlines)
                : rawCwd.map(canonicalPath)
            if let workspaceFilter, workspace != workspaceFilter { return nil }

            let source = item["source"] as? String ?? ""
            if let sourceFilter, source.lowercased() != sourceFilter { return nil }

            let pendingLaunch = item["pending_launch"] as? Bool ?? false
            let status = pendingLaunch ? "starting" : (item["status"] as? String ?? "unknown")
            if let statusFilter, status.lowercased() != statusFilter { return nil }

            let sessionID = item["session_id"] as? String ?? ""
            let surfaceID = item["terminal_id"] as? String ?? ""
            let lastOutput = (item["last_assistant_message"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let openPromptIDs = matchingPrompts(for: item, in: prompts)
                .compactMap { $0["prompt_id"] as? String }

            var entry: [String: Any] = [
                "session_id": sessionID,
                "surface_id": surfaceID,
                "source": source,
                "display_name": item["display_name"] as? String ?? "",
                "title": item["title"] as? String ?? "",
                "workspace": workspace ?? "",
                "status": status,
                "current_tool": item["current_tool"] as? String ?? "",
                "last_message_preview": String(lastOutput.prefix(400)),
                "open_prompt_ids": openPromptIDs,
                "can_message": !surfaceID.isEmpty,
                "is_self": callerSurfaceID != nil && !surfaceID.isEmpty && surfaceID == callerSurfaceID,
                "is_remote": isRemote,
            ]
            if let host = item["remote_host_name"] as? String, !host.isEmpty {
                entry["remote_host"] = host
            }
            return entry
        }
        return [
            "snapshot_revision": revision,
            "agents": agents,
        ]
    }

    @MainActor
    private static func readLiveAgent(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let target = nonEmpty(params["target"] as? String)
            ?? nonEmpty(params["caller_surface_id"] as? String) else {
            return .failure(AgentControlError("missing target (session_id or surface_id)"))
        }
        guard let item = resolveLiveAgentItem(target: target) else {
            return .failure(AgentControlError("no live agent matches '\(target)'"))
        }
        var detail = describeLiveAgentDetail(item: item)
        let sessionID = nonEmpty(detail["session_id"] as? String)
        let surfaceID = nonEmpty(detail["surface_id"] as? String)
        let source = nonEmpty(detail["source"] as? String)
        let cwd = nonEmpty(detail["workspace"] as? String)
        if let sessionID, !SessionSnapshot.isSyntheticSessionId(sessionID) {
            if let rawDetail = try? await AdeckDaemonAgentClient.shared.loadMountedAgentDetail(
                sessionID: sessionID,
                terminalID: surfaceID,
                source: source,
                cwd: cwd,
                maxTurns: 6,
                beforeTurnIndex: nil,
                isEncryptedDeviceRPC: false
            ) {
                let turns = Self.extractCompactRecentTurns(from: rawDetail, limit: 6)
                if !turns.isEmpty {
                    detail["recent_turns"] = turns
                }
            }
        }
        return .success(detail)
    }

    static func extractCompactRecentTurns(
        from detailData: Data,
        limit: Int = 6,
        maxCharsPerSide: Int = 1_200
    ) -> [[String: String]] {
        guard limit > 0,
              let root = try? JSONSerialization.jsonObject(with: detailData) as? [String: Any],
              let turns = root["turns"] as? [[String: Any]],
              !turns.isEmpty else {
            return []
        }
        var result: [[String: String]] = []
        for turn in turns.suffix(limit) {
            var entry: [String: String] = [:]
            if let prompt = nonEmpty(turn["prompt"] as? String) {
                entry["user"] = prompt.count > maxCharsPerSide
                    ? String(prompt.prefix(maxCharsPerSide)) + "…"
                    : prompt
            }
            if let responses = turn["responses"] as? [String] {
                let joined = responses
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n\n")
                if !joined.isEmpty {
                    entry["assistant"] = joined.count > maxCharsPerSide
                        ? String(joined.prefix(maxCharsPerSide)) + "…"
                        : joined
                }
            }
            if !entry.isEmpty {
                result.append(entry)
            }
        }
        return result
    }

    @MainActor
    static func describeLiveAgentDetail(item: [String: Any]) -> [String: Any] {
        let sessionID = item["session_id"] as? String ?? ""
        let surfaceID = item["terminal_id"] as? String ?? ""
        let pendingLaunch = item["pending_launch"] as? Bool ?? false
        let status = pendingLaunch ? "starting" : (item["status"] as? String ?? "unknown")
        let prompts = matchingPrompts(for: item, in: RemoteAccessController.shared.adeckDaemonPrompts)
            .map { prompt -> [String: Any] in
                [
                    "prompt_id": prompt["prompt_id"] as? String ?? "",
                    "kind": prompt["kind"] as? String ?? "",
                    "tool_name": prompt["tool_name"] as? String ?? "",
                    "summary": prompt["summary"] as? String ?? (prompt["question"] as? String ?? ""),
                ]
            }
        let terminalTail = surfaceID.isEmpty ? "" : visibleTextTail(forCoreSurfaceID: surfaceID)
        var detail: [String: Any] = [
            "session_id": sessionID,
            "surface_id": surfaceID,
            "source": item["source"] as? String ?? "",
            "display_name": item["display_name"] as? String ?? "",
            "title": item["title"] as? String ?? "",
            "workspace": item["cwd"] as? String ?? "",
            "status": status,
            "current_tool": item["current_tool"] as? String ?? "",
            "last_user_prompt": item["last_user_prompt"] as? String ?? "",
            "last_assistant_message": item["last_assistant_message"] as? String ?? "",
            "last_activity": item["last_activity"] as? String ?? "",
            "open_prompts": prompts,
            "terminal_tail": terminalTail,
            "is_remote": (item["is_remote"] as? Bool) == true,
        ]
        if let host = item["remote_host_name"] as? String, !host.isEmpty {
            detail["remote_host"] = host
        }
        return detail
    }

    @MainActor
    private static func sendToLiveAgent(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let target = nonEmpty(params["target"] as? String) else {
            return .failure(AgentControlError("missing target (session_id or surface_id)"))
        }
        guard let message = nonEmpty(params["message"] as? String),
              message.utf8.count <= 8_192 else {
            return .failure(AgentControlError("message must be 1..8192 bytes"))
        }
        guard let item = resolveLiveAgentItem(target: target) else {
            return .failure(AgentControlError("no live agent matches '\(target)'"))
        }
        let surfaceID = item["terminal_id"] as? String ?? ""
        let callerSurfaceID = nonEmpty(params["caller_surface_id"] as? String)
        let force = (params["force"] as? Bool) == true
        if !force, let callerSurfaceID, !surfaceID.isEmpty, callerSurfaceID == surfaceID {
            return .failure(AgentControlError("cannot_message_self (pass --force to override)"))
        }
        let status = item["status"] as? String ?? "unknown"
        let pendingLaunch = item["pending_launch"] as? Bool ?? false
        if !force, status != "idle" || pendingLaunch {
            return .failure(AgentControlError("agent_busy (status=\(pendingLaunch ? "starting" : status); pass --force to send anyway)"))
        }
        guard let sessionID = item["session_id"] as? String,
              let foregroundPID = item["foreground_pid"] as? Int,
              let agentPID = item["agent_pid"] as? Int else {
            return .failure(AgentControlError("agent cannot receive terminal input"))
        }

        let baselineAssistant = Self.extractAssistantOutput(from: item)
        let baselineActivity = item["last_activity"] as? String ?? ""

        let outcome = AdeckHUDManager.shared.performRemoteAgentAction("send_message", payload: [
            "session_id": sessionID,
            "expected_foreground_pid": foregroundPID,
            "expected_agent_pid": agentPID,
            "text": message,
            "force": force,
        ])
        switch outcome {
        case .rejected(let code):
            return .failure(AgentControlError(code))
        case .accepted(let delivery):
            let shouldWait = (params["wait"] as? Bool) == true
            if !shouldWait {
                return .success([
                    "delivery": delivery,
                    "session_id": sessionID,
                    "surface_id": surfaceID,
                    "display_name": item["display_name"] as? String ?? "",
                ])
            }
            let rawTimeoutMs = params["timeout_ms"] as? Int ?? 120_000
            let timeoutMs = min(max(rawTimeoutMs, 1_000), 600_000)
            let waitResult = await waitForAgentReply(
                sessionID: sessionID,
                sentPrompt: message,
                baselineAssistant: baselineAssistant,
                baselineActivity: baselineActivity,
                timeoutMs: timeoutMs
            )
            return .success(waitResult)
        }
    }

    @MainActor
    private static func waitForAgentReply(
        sessionID: String,
        sentPrompt: String,
        baselineAssistant: String,
        baselineActivity: String,
        timeoutMs: Int
    ) async -> [String: Any] {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1_000.0)
        var sawBusyOrPrompt = false
        while Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
            guard let current = RemoteAccessController.shared.adeckDaemonItems.first(where: {
                $0["session_id"] as? String == sessionID
            }) else {
                return [
                    "delivery": "agent_exited",
                    "session_id": sessionID,
                ]
            }
            let currentStatus = current["status"] as? String ?? "unknown"
            let currentPrompt = current["last_user_prompt"] as? String ?? ""
            let currentActivity = current["last_activity"] as? String ?? ""
            let currentAssistant = Self.extractAssistantOutput(from: current)
            if currentStatus != "idle" || currentPrompt == sentPrompt || currentActivity != baselineActivity {
                sawBusyOrPrompt = true
            }
            let replyChanged = !currentAssistant.isEmpty && currentAssistant != baselineAssistant
            if sawBusyOrPrompt && currentStatus == "idle" && (replyChanged || currentActivity != baselineActivity) {
                var result = describeLiveAgentDetail(item: current)
                result["delivery"] = "completed"
                result["reply"] = currentAssistant
                return result
            }
        }
        if let latest = RemoteAccessController.shared.adeckDaemonItems.first(where: {
            $0["session_id"] as? String == sessionID
        }) {
            var result = describeLiveAgentDetail(item: latest)
            result["delivery"] = "timed_out"
            result["reply"] = Self.extractAssistantOutput(from: latest)
            return result
        }
        return [
            "delivery": "timed_out",
            "session_id": sessionID,
        ]
    }

    @MainActor
    static func launchLiveAgent(_ params: [String: Any]) -> Result<[String: Any], AgentControlError> {
        guard let agentID = nonEmpty(params["agent_id"] as? String) else {
            return .failure(AgentControlError("missing agent_id"))
        }
        let callerSurfaceID = nonEmpty(params["caller_surface_id"] as? String)
        let resolvedCwd = nonEmpty(params["cwd"] as? String)
            ?? callerSurfaceID.flatMap(surfaceWorkingDirectory(forCoreSurfaceID:))
            ?? TerminalController.preferredParent?.focusedSurface?.effectivePwd
            ?? NSHomeDirectory()
        let canonicalCwd = canonicalPath(resolvedCwd)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonicalCwd, isDirectory: &isDir), isDir.boolValue else {
            return .failure(AgentControlError("working directory does not exist: \(canonicalCwd)"))
        }

        let modelID = (params["model_id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let mode = nonEmpty(params["mode"] as? String) ?? "default"
        let task = (params["task"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteSessionID = UUID().uuidString.lowercased()

        var payload: [String: Any] = [
            "agent_id": agentID,
            "model_id": modelID,
            "cwd": canonicalCwd,
            "task": task,
            "mode": mode,
            "remote_session_id": remoteSessionID,
            "allow_empty_task": task.isEmpty,
        ]
        if let resume = nonEmpty(params["resume_session_id"] as? String) {
            payload["resume_session_id"] = resume
        }
        if let effort = nonEmpty(params["reasoning_effort"] as? String) {
            payload["reasoning_effort"] = effort
        }

        let outcome = AdeckHUDManager.shared.performRemoteAgentAction("launch", payload: payload)
        switch outcome {
        case .accepted(let delivery):
            return .success([
                "delivery": delivery,
                "session_id": remoteSessionID,
                "agent_id": agentID,
                "cwd": canonicalCwd,
                "mode": mode,
            ])
        case .rejected(let code):
            return .failure(AgentControlError(code))
        }
    }

    @MainActor
    private static func interruptLiveAgent(_ params: [String: Any]) -> Result<[String: Any], AgentControlError> {
        guard let target = nonEmpty(params["target"] as? String) else {
            return .failure(AgentControlError("missing target (session_id or surface_id)"))
        }
        guard let item = resolveLiveAgentItem(target: target),
              let sessionID = item["session_id"] as? String,
              let foregroundPID = item["foreground_pid"] as? Int,
              let agentPID = item["agent_pid"] as? Int else {
            return .failure(AgentControlError("no controllable live agent matches '\(target)'"))
        }
        let outcome = AdeckHUDManager.shared.performRemoteAgentAction("interrupt", payload: [
            "session_id": sessionID,
            "expected_foreground_pid": foregroundPID,
            "expected_agent_pid": agentPID,
        ])
        switch outcome {
        case .accepted(let delivery):
            let surfaceID = item["terminal_id"] as? String ?? ""
            if !surfaceID.isEmpty {
                AdeckHUDManager.shared.noteSurfaceInterruptKey(
                    surfaceId: surfaceID,
                    kind: .escape,
                    isAtIdlePrompt: { false }
                )
            }
            return .success([
                "delivery": delivery,
                "session_id": sessionID,
                "surface_id": surfaceID,
            ])
        case .rejected(let code):
            return .failure(AgentControlError(code))
        }
    }

    @MainActor
    private static func closeLiveAgent(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let target = nonEmpty(params["target"] as? String) else {
            return .failure(AgentControlError("missing target (session_id or surface_id)"))
        }
        guard let item = resolveLiveAgentItem(target: target),
              let sessionID = item["session_id"] as? String,
              let foregroundPID = item["foreground_pid"] as? Int,
              let agentPID = item["agent_pid"] as? Int else {
            return .failure(AgentControlError("no controllable live agent matches '\(target)'"))
        }
        let displayName = item["display_name"] as? String ?? "Agent"
        let title = item["title"] as? String ?? sessionID
        let approved = await withCheckedContinuation { continuation in
            AgentApprovalPrompt.present(
                capability: "close_terminal",
                detail: "\(displayName): \(title)"
            ) { allowed in
                continuation.resume(returning: allowed)
            }
        }
        guard approved else {
            return .failure(AgentControlError("The user denied this request."))
        }
        let outcome = AdeckHUDManager.shared.performRemoteAgentAction("close_session", payload: [
            "session_id": sessionID,
            "expected_foreground_pid": foregroundPID,
            "expected_agent_pid": agentPID,
        ])
        switch outcome {
        case .accepted(let delivery):
            let surfaceID = item["terminal_id"] as? String ?? ""
            if !surfaceID.isEmpty {
                AdeckHUDManager.shared.noteSurfaceInterruptKey(
                    surfaceId: surfaceID,
                    kind: .ctrlC,
                    isAtIdlePrompt: { false }
                )
            }
            return .success([
                "delivery": delivery,
                "session_id": sessionID,
                "surface_id": surfaceID,
            ])
        case .rejected(let code):
            return .failure(AgentControlError(code))
        }
    }

    @MainActor
    private static func resolveAgentPrompt(_ params: [String: Any]) -> Result<[String: Any], AgentControlError> {
        guard let promptID = nonEmpty(params["prompt_id"] as? String),
              let decision = nonEmpty(params["decision"] as? String) else {
            return .failure(AgentControlError("missing prompt_id or decision"))
        }
        var payload: [String: Any] = [
            "prompt_id": promptID,
            "decision": decision,
        ]
        if let answer = params["answer"] as? String {
            payload["answer"] = answer
        }
        let outcome = AdeckHUDManager.shared.performRemoteAgentAction("resolve_prompt", payload: payload)
        switch outcome {
        case .accepted(let delivery):
            return .success(["delivery": delivery, "prompt_id": promptID, "decision": decision])
        case .rejected(let code):
            return .failure(AgentControlError(code))
        }
    }

    @MainActor
    private static func listRecentAgentSessions(_ params: [String: Any]) async -> [String: Any] {
        let workspace = nonEmpty(params["workspace"] as? String)
        let query = nonEmpty(params["query"] as? String)
        let agentID = nonEmpty(params["agent_id"] as? String)
        let limit = min(max(params["limit"] as? Int ?? 10, 1), 20)
        let installedIDs = Set(ALAgentCatalog.installed().map(\.id))
        let records = await Task.detached(priority: .utility) {
            AgentSessionScanner.sessionHistory()
        }.value
        let matches = AdeckDaemonUsageProfile.findMatchingSessions(
            in: records,
            workspace: workspace,
            query: query,
            agentID: agentID,
            installedAgentIDs: installedIDs,
            limit: limit
        )
        let formatter = ISO8601DateFormatter()
        let sessions: [[String: Any]] = matches.map { item in
            [
                "session_id": item.sessionID,
                "agent_id": item.agentID,
                "display_name": item.displayName,
                "workspace": item.workspace,
                "title": item.title,
                "last_modified": formatter.string(from: item.lastModified),
                "supports_resume": item.supportsResume,
                "is_running": item.isRunning,
            ]
        }
        return ["sessions": sessions]
    }

    @MainActor
    private static func agentCatalog() -> [String: Any] {
        let agents: [[String: Any]] = ALAgentCatalog.installed().map { agent in
            [
                "id": agent.id,
                "display_name": agent.displayName,
                "supports_resume": agent.supportsResume,
                "models": agent.models.map { ["id": $0.id, "display_name": $0.displayName] },
            ]
        }
        return ["agents": agents]
    }

    // MARK: - AdeckDaemon Query & Control

    @MainActor
    private static func adeckDaemonStatus() -> [String: Any] {
        let settings = AdeckDaemonSettings.shared
        let activeSnapshot = AdeckDaemonRuntime.shared.syncActiveRunSnapshot()
        let selectedConversationID = AdeckDaemonStore.shared.selectedConversationID
        let children: [[String: Any]] = AdeckDaemonStore.shared.dispatches.map { item in
            [
                "dispatch_id": item.id,
                "agent": item.executor,
                "workspace": item.workspacePath,
                "state": item.state,
                "stop_reason": item.stopReason ?? "",
            ]
        }

        var status: [String: Any] = [
            "is_running": AdeckDaemonRuntime.shared.hasActiveRunSync,
            "daemon_running": AdeckDaemonSupervisor.shared.status.isRunning,
            "selected_conversation_id": selectedConversationID ?? "",
            "driver": [
                "agent_id": settings.driverAgent.id,
                "model": settings.driverModelID,
                "backend": "rust_daemon",
            ],
            "supervised_children": children,
        ]
        if let activeSnapshot {
            status["active_run"] = [
                "conversation_id": activeSnapshot.conversationID,
                "run_id": activeSnapshot.runID,
                "is_local": activeSnapshot.isLocal,
                "user_message": activeSnapshot.userMessageText,
                "partial_transcript_tail": String(activeSnapshot.partialTranscript.suffix(2_000)),
                "plan_submitted": activeSnapshot.planSubmitted,
            ]
        }
        return status
    }

    nonisolated static func resolveBotProfile(
        _ rawQuery: String,
        in bots: [VaultAgentProfile],
        includeDisabled: Bool = false
    ) -> Result<VaultAgentProfile, AgentControlError> {
        let candidateBots = bots.filter { ($0.enabled || includeDisabled) && $0.deletedAt == nil }
        var normalized = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("@") {
            normalized.removeFirst()
            normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if normalized.count >= 2, normalized.hasPrefix("\""), normalized.hasSuffix("\"") {
            normalized = String(normalized.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !normalized.isEmpty else {
            return .failure(AgentControlError("bot identifier must not be empty"))
        }

        let lower = normalized.lowercased()
        if let exactID = candidateBots.first(where: { $0.id.lowercased() == lower }) {
            return .success(exactID)
        }
        if let exactName = candidateBots.first(where: {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lower
        }) {
            return .success(exactName)
        }
        if let exactTitle = candidateBots.first(where: {
            $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lower
        }) {
            return .success(exactTitle)
        }

        let prefixMatches = candidateBots.filter { bot in
            bot.id.lowercased().hasPrefix(lower)
                || bot.name.lowercased().hasPrefix(lower)
                || bot.title.lowercased().hasPrefix(lower)
        }
        if prefixMatches.count == 1, let match = prefixMatches.first {
            return .success(match)
        }

        let containsMatches = candidateBots.filter { bot in
            bot.id.lowercased().contains(lower)
                || bot.name.lowercased().contains(lower)
                || bot.title.lowercased().contains(lower)
        }
        if containsMatches.count == 1, let match = containsMatches.first {
            return .success(match)
        }

        let available = candidateBots.map { bot in
            let handle = bot.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let mention = handle.isEmpty ? bot.id : handle
            return "@\(mention) (\(bot.title))"
        }.joined(separator: ", ")
        if available.isEmpty {
            return .failure(AgentControlError("No matching Bots found for '\(rawQuery)'."))
        }
        return .failure(AgentControlError("Bot '\(rawQuery)' not found. Available bots: \(available)"))
    }

    @MainActor
    private static func listAdeckDaemonBots() async -> Result<[String: Any], AgentControlError> {
        await listBots([:])
    }

    @MainActor
    private static func listAdeckDaemonConversations(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        let limit = min(max(params["limit"] as? Int ?? 20, 1), 50)
        let requestedBot = nonEmpty(params["bot"] as? String) ?? nonEmpty(params["agent_id"] as? String)
        var filterBotID: String?
        if let requestedBot {
            let bots = await AdeckDaemonStore.shared.refreshBotsAsync()
            switch resolveBotProfile(requestedBot, in: bots) {
            case .success(let resolved):
                filterBotID = resolved.id
            case .failure(let error):
                return .failure(error)
            }
        }
        do {
            let fetchLimit = filterBotID == nil ? limit : max(limit, 50)
            var summaries = try await AdeckDaemonBackend.shared.loadConversations(limit: fetchLimit)
            if let filterBotID {
                summaries = summaries.filter { $0.effectiveBotID == filterBotID }
            }
            let items: [[String: Any]] = summaries.prefix(limit).map { summary in
                [
                    "id": summary.id,
                    "bot_id": summary.effectiveBotID,
                    "title": summary.title ?? "",
                    "preview": summary.preview ?? "",
                    "message_count": summary.messageCount,
                    "has_active_run": summary.hasActiveRun,
                    "active_run_state": summary.activeRunState?.rawValue ?? "",
                    "pinned": summary.pinned,
                    "updated_at": summary.updatedAt ?? "",
                ]
            }
            return .success(["conversations": items])
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    @MainActor
    private static func readAdeckDaemonConversation(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        let requestedBot = nonEmpty(params["bot"] as? String) ?? nonEmpty(params["agent_id"] as? String)
        var requestedID = nonEmpty(params["conversation_id"] as? String)
        if requestedID == nil, let requestedBot {
            let bots = await AdeckDaemonStore.shared.refreshBotsAsync()
            switch resolveBotProfile(requestedBot, in: bots) {
            case .success(let resolved):
                if let summaries = try? await AdeckDaemonBackend.shared.loadConversations(limit: 50),
                   let latestForBot = summaries.first(where: { $0.effectiveBotID == resolved.id }) {
                    requestedID = latestForBot.id
                } else {
                    return .failure(AgentControlError("No conversation found for bot '@\(resolved.name)'. Send a message first with `adeck +ctl daemon send --bot \(resolved.id) ...`."))
                }
            case .failure(let error):
                return .failure(error)
            }
        }
        if requestedID == nil {
            requestedID = AdeckDaemonStore.shared.selectedConversationID
        }
        let limit = min(max(params["limit"] as? Int ?? 20, 1), 100)
        do {
            let snapshot = try await AdeckDaemonBackend.shared.loadConversationSnapshot(conversationID: requestedID)
            var result = serializeAdeckDaemonSnapshot(snapshot, messageLimit: limit)
            result["bot_id"] = snapshot.effectiveBotID
            return .success(result)
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    struct CallerSessionContext: Equatable, Sendable {
        let sessionID: String?
        let surfaceID: String?
        let source: String?
        let displayName: String?
        let title: String?
        let workspace: String?
    }

    static func enrichDaemonMessage(
        _ message: String,
        with caller: CallerSessionContext?
    ) -> String {
        guard let caller else { return message }
        let usableSessionID = nonEmpty(caller.sessionID).flatMap {
            SessionSnapshot.isSyntheticSessionId($0) ? nil : $0
        }
        let surfaceID = nonEmpty(caller.surfaceID)
        guard usableSessionID != nil || surfaceID != nil else { return message }

        if message.contains("[Caller Session Context]") || message.contains("[Caller Terminal Context]") {
            return message
        }
        if let usableSessionID, message.contains(usableSessionID) {
            return message
        }

        var lines: [String] = []
        if let usableSessionID {
            lines.append("[Caller Session Context]")
            if let displayName = nonEmpty(caller.displayName) {
                if let source = nonEmpty(caller.source),
                   source.caseInsensitiveCompare(displayName) != .orderedSame {
                    lines.append("Agent: \(displayName) (\(source))")
                } else {
                    lines.append("Agent: \(displayName)")
                }
            } else if let source = nonEmpty(caller.source) {
                lines.append("Agent: \(source)")
            }
            lines.append("Session ID: \(usableSessionID)")
            if let surfaceID {
                lines.append("Surface ID: \(surfaceID)")
            }
            if let title = nonEmpty(caller.title) {
                lines.append("Title: \(title)")
            }
            if let workspace = nonEmpty(caller.workspace) {
                lines.append("Workspace: \(workspace)")
            }
            if let surfaceID {
                lines.append("Use `adeck +ctl agent read \(usableSessionID)` (or `adeck +ctl read --surface \(surfaceID)`) to inspect this session's recent turns and terminal context.")
            } else {
                lines.append("Use `adeck +ctl agent read \(usableSessionID)` to inspect this session's recent turns and terminal context.")
            }
        } else if let surfaceID {
            lines.append("[Caller Terminal Context]")
            lines.append("Surface ID: \(surfaceID)")
            if let title = nonEmpty(caller.title) {
                lines.append("Title: \(title)")
            }
            if let workspace = nonEmpty(caller.workspace) {
                lines.append("Workspace: \(workspace)")
            }
            lines.append("Use `adeck +ctl read --surface \(surfaceID)` to inspect this terminal's recent output.")
        }

        return lines.joined(separator: "\n") + "\n\n" + message
    }

    @MainActor
    private static func resolveCallerSessionContext(callerSurfaceID: String?) -> CallerSessionContext? {
        guard let callerSurfaceID = nonEmpty(callerSurfaceID) else { return nil }
        let surface = liveSurface(matching: callerSurfaceID)
        let surfaceUUID = surface?.id.uuidString

        if let item = resolveLiveAgentItem(target: callerSurfaceID) {
            let rawSessionID = nonEmpty(item["session_id"] as? String)
            let canonicalSessionID: String?
            if let surfaceUUID,
               let hudMatch = AdeckHUDManager.shared.session(forSurfaceId: surfaceUUID) {
                let resolved = hudMatch.session.displaySessionId(sessionId: hudMatch.sessionId)
                canonicalSessionID = SessionSnapshot.isSyntheticSessionId(resolved) ? rawSessionID : resolved
            } else {
                canonicalSessionID = rawSessionID
            }
            return CallerSessionContext(
                sessionID: canonicalSessionID,
                surfaceID: callerSurfaceID,
                source: nonEmpty(item["source"] as? String),
                displayName: nonEmpty(item["display_name"] as? String),
                title: nonEmpty(item["title"] as? String)
                    ?? surface.flatMap { AgentSessionTitleStore.usableTitle($0.title) },
                workspace: nonEmpty(item["cwd"] as? String) ?? nonEmpty(surface?.effectivePwd)
            )
        }

        if let surfaceUUID,
           let hudMatch = AdeckHUDManager.shared.session(forSurfaceId: surfaceUUID) {
            let session = hudMatch.session
            let canonicalID = session.displaySessionId(sessionId: hudMatch.sessionId)
            let title = AgentSessionTitleStore.shared.title(forSessionID: hudMatch.sessionId)
                ?? AgentSessionTitleStore.shared.title(forSessionID: canonicalID)
                ?? nonEmpty(session.sessionLabel)
                ?? surface.flatMap { AgentSessionTitleStore.usableTitle($0.title) }
            return CallerSessionContext(
                sessionID: canonicalID,
                surfaceID: callerSurfaceID,
                source: nonEmpty(session.source),
                displayName: nonEmpty(session.sourceLabel),
                title: title,
                workspace: nonEmpty(session.cwd) ?? nonEmpty(surface?.effectivePwd)
            )
        }

        if let surface {
            return CallerSessionContext(
                sessionID: nil,
                surfaceID: callerSurfaceID,
                source: nil,
                displayName: nil,
                title: AgentSessionTitleStore.usableTitle(surface.title),
                workspace: nonEmpty(surface.effectivePwd)
            )
        }

        return CallerSessionContext(
            sessionID: nil,
            surfaceID: callerSurfaceID,
            source: nil,
            displayName: nil,
            title: nil,
            workspace: nil
        )
    }

    @MainActor
    private static func sendToAdeckDaemon(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let message = nonEmpty(params["message"] as? String),
              message.utf8.count <= 32_768 else {
            return .failure(AgentControlError("message must be 1..32768 bytes"))
        }
        let createNew = (params["new_conversation"] as? Bool) == true
        let title = nonEmpty(params["title"] as? String)
        let requestedBot = nonEmpty(params["bot"] as? String) ?? nonEmpty(params["agent_id"] as? String)
        let callerContext = resolveCallerSessionContext(
            callerSurfaceID: nonEmpty(params["caller_surface_id"] as? String)
        )
        let enrichedMessage = Self.enrichDaemonMessage(message, with: callerContext)
        var resolvedBot: VaultAgentProfile?
        if let requestedBot {
            let bots = await AdeckDaemonStore.shared.refreshBotsAsync()
            switch resolveBotProfile(requestedBot, in: bots) {
            case .success(let bot):
                resolvedBot = bot
            case .failure(let error):
                return .failure(error)
            }
        }

        let fallbackWorkspace: String? =
            nonEmpty(resolvedBot?.defaultWorkspace) == nil ? callerContext?.workspace : nil

        let explicitConvID = nonEmpty(params["conversation_id"] as? String)

        do {
            let snapshot: AdeckDaemonConversationSnapshot
            if createNew {
                snapshot = try await AdeckDaemonBackend.shared.createConversation(
                    title: title,
                    agentID: resolvedBot?.id,
                    workspace: fallbackWorkspace
                )
            } else if let explicitConvID,
                      let existing = try? await AdeckDaemonBackend.shared.loadConversationSnapshot(conversationID: explicitConvID) {
                snapshot = existing
            } else if let targetBot = resolvedBot {
                let summaries = (try? await AdeckDaemonBackend.shared.loadConversations(limit: 50)) ?? []
                if let latestForBot = summaries.first(where: { $0.effectiveBotID == targetBot.id }),
                   let existing = try? await AdeckDaemonBackend.shared.loadConversationSnapshot(conversationID: latestForBot.id) {
                    snapshot = existing
                } else {
                    snapshot = try await AdeckDaemonBackend.shared.createConversation(
                        title: title,
                        agentID: targetBot.id,
                        workspace: fallbackWorkspace
                    )
                }
            } else if let existing = try? await AdeckDaemonBackend.shared.loadConversationSnapshot(
                conversationID: AdeckDaemonStore.shared.selectedConversationID
            ) {
                snapshot = existing
            } else {
                snapshot = try await AdeckDaemonBackend.shared.createConversation(
                    title: title,
                    workspace: fallbackWorkspace
                )
            }

            let targetAgentID = resolvedBot?.id ?? snapshot.effectiveBotID
            let operationID = UUID().uuidString.lowercased()
            let submission = try await AdeckDaemonBackend.shared.submitMessage(
                text: enrichedMessage,
                operationID: operationID,
                expectedVersion: snapshot.version,
                conversationID: snapshot.id,
                agentID: targetAgentID
            )
            AdeckDaemonStore.shared.refreshIfViewing(conversationID: submission.conversationID)

            let shouldWait = (params["wait"] as? Bool) == true
            if !shouldWait {
                var response: [String: Any] = [
                    "status": "submitted",
                    "bot_id": targetAgentID,
                    "conversation_id": submission.conversationID,
                    "run_id": submission.run.id,
                    "run_state": submission.run.state.rawValue,
                ]
                if let resolvedBot {
                    response["bot_name"] = resolvedBot.name
                    response["bot_title"] = resolvedBot.title
                }
                if let callerSessionID = nonEmpty(callerContext?.sessionID),
                   !SessionSnapshot.isSyntheticSessionId(callerSessionID) {
                    response["caller_session_id"] = callerSessionID
                }
                if let callerSurfaceID = nonEmpty(callerContext?.surfaceID) {
                    response["caller_surface_id"] = callerSurfaceID
                }
                return .success(response)
            }

            let rawTimeoutMs = params["timeout_ms"] as? Int ?? 180_000
            let timeoutMs = min(max(rawTimeoutMs, 1_000), 600_000)
            let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1_000.0)
            while Date() < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(300))
                if let latest = try? await AdeckDaemonBackend.shared.loadConversationSnapshot(
                    conversationID: submission.conversationID
                ) {
                    let active = latest.activeRun
                    let finished = active == nil || active?.id != submission.run.id
                        || Self.isTerminalRunState(active!.state)
                    if finished {
                        let assistantReply = latest.messages
                            .last(where: { $0.runID == submission.run.id && $0.role == .assistant })?
                            .content
                            ?? latest.messages.last(where: { $0.role == .assistant })?.content
                            ?? ""
                        var result = serializeAdeckDaemonSnapshot(latest, messageLimit: 10)
                        result["status"] = "completed"
                        result["bot_id"] = targetAgentID
                        if let resolvedBot {
                            result["bot_name"] = resolvedBot.name
                            result["bot_title"] = resolvedBot.title
                        }
                        if let callerSessionID = nonEmpty(callerContext?.sessionID),
                           !SessionSnapshot.isSyntheticSessionId(callerSessionID) {
                            result["caller_session_id"] = callerSessionID
                        }
                        if let callerSurfaceID = nonEmpty(callerContext?.surfaceID) {
                            result["caller_surface_id"] = callerSurfaceID
                        }
                        result["run_id"] = submission.run.id
                        result["reply"] = assistantReply
                        return .success(result)
                    }
                }
            }

            let latest = try? await AdeckDaemonBackend.shared.loadConversationSnapshot(
                conversationID: submission.conversationID
            )
            var timeoutResult = latest.map { serializeAdeckDaemonSnapshot($0, messageLimit: 10) } ?? [:]
            timeoutResult["status"] = "timed_out"
            timeoutResult["bot_id"] = targetAgentID
            if let resolvedBot {
                timeoutResult["bot_name"] = resolvedBot.name
                timeoutResult["bot_title"] = resolvedBot.title
            }
            timeoutResult["conversation_id"] = submission.conversationID
            timeoutResult["run_id"] = submission.run.id
            return .success(timeoutResult)
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    @MainActor
    private static func stopAdeckDaemon(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        let activeSnapshot = AdeckDaemonRuntime.shared.syncActiveRunSnapshot()
        var conversationID = nonEmpty(params["conversation_id"] as? String)
        if conversationID == nil,
           let requestedBot = nonEmpty(params["bot"] as? String) ?? nonEmpty(params["agent_id"] as? String) {
            let bots = await AdeckDaemonStore.shared.refreshBotsAsync()
            switch resolveBotProfile(requestedBot, in: bots, includeDisabled: true) {
            case .success(let resolved):
                if let summaries = try? await AdeckDaemonBackend.shared.loadConversations(limit: 50) {
                    let botConvs = summaries.filter { $0.effectiveBotID == resolved.id }
                    conversationID = botConvs.first(where: { $0.hasActiveRun })?.id ?? botConvs.first?.id
                }
                if conversationID == nil {
                    return .success([
                        "status": "idle",
                        "bot_id": resolved.id,
                    ])
                }
            case .failure(let error):
                return .failure(error)
            }
        }
        conversationID = conversationID
            ?? activeSnapshot?.conversationID
            ?? AdeckDaemonStore.shared.selectedConversationID
        guard let conversationID else {
            await AdeckDaemonRuntime.shared.stop()
            return .success(["status": "stopped"])
        }
        do {
            let snapshot = try await AdeckDaemonBackend.shared.loadConversationSnapshot(conversationID: conversationID)
            if let activeRun = snapshot.activeRun {
                try await AdeckDaemonBackend.shared.cancelRun(
                    conversationID: conversationID,
                    runID: activeRun.id
                )
                AdeckDaemonStore.shared.refreshIfViewing(conversationID: conversationID)
                return .success([
                    "status": "cancel_requested",
                    "conversation_id": conversationID,
                    "run_id": activeRun.id,
                ])
            }
            await AdeckDaemonRuntime.shared.stop()
            return .success([
                "status": "idle",
                "conversation_id": conversationID,
            ])
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    // MARK: - Helpers

    @MainActor
    static func resolveLiveAgentItem(target: String) -> [String: Any]? {
        let items = RemoteAccessController.shared.adeckDaemonItems
        if let exactSession = items.first(where: { ($0["session_id"] as? String) == target }) {
            return exactSession
        }
        if let exactSurface = items.first(where: { ($0["terminal_id"] as? String) == target }) {
            return exactSurface
        }
        // `adeck +ctl` callers pass `$GHOSTTY_SURFACE_ID` (numeric core surface ID),
        // while mounted live items key `terminal_id` by the Swift surface UUID.
        if let surface = liveSurface(matching: target) {
            let uuid = surface.id.uuidString
            if let matchedBySurfaceUUID = items.first(where: { ($0["terminal_id"] as? String) == uuid }) {
                return matchedBySurfaceUUID
            }
            if let hudMatch = AdeckHUDManager.shared.session(forSurfaceId: uuid) {
                let session = hudMatch.session
                let canonicalID = session.displaySessionId(sessionId: hudMatch.sessionId)
                if let matchedBySession = items.first(where: { ($0["session_id"] as? String) == canonicalID }) {
                    return matchedBySession
                }
                return [
                    "session_id": canonicalID,
                    "terminal_id": uuid,
                    "source": session.source,
                    "display_name": session.sourceLabel,
                    "title": AgentSessionTitleStore.shared.title(forSessionID: hudMatch.sessionId)
                        ?? AgentSessionTitleStore.shared.title(forSessionID: canonicalID)
                        ?? session.sessionLabel
                        ?? surface.title,
                    "cwd": session.cwd ?? surface.effectivePwd ?? "",
                    "status": session.status.isActive ? "running" : "idle",
                    "last_user_prompt": session.lastUserPrompt ?? "",
                    "last_assistant_message": session.lastAssistantMessage ?? "",
                ]
            }
        }
        if let hudDirect = AdeckHUDManager.shared.session(forSessionId: target) {
            let canonicalID = hudDirect.displaySessionId(sessionId: target)
            return [
                "session_id": canonicalID,
                "terminal_id": hudDirect.adeckSurfaceId ?? "",
                "source": hudDirect.source,
                "display_name": hudDirect.sourceLabel,
                "title": AgentSessionTitleStore.shared.title(forSessionID: target)
                    ?? AgentSessionTitleStore.shared.title(forSessionID: canonicalID)
                    ?? hudDirect.sessionLabel
                    ?? hudDirect.displayName,
                "cwd": hudDirect.cwd ?? "",
                "status": hudDirect.status.isActive ? "running" : "idle",
                "last_user_prompt": hudDirect.lastUserPrompt ?? "",
                "last_assistant_message": hudDirect.lastAssistantMessage ?? "",
            ]
        }
        let lower = target.lowercased()
        let byName = items.filter { item in
            let display = (item["display_name"] as? String ?? "").lowercased()
            let title = (item["title"] as? String ?? "").lowercased()
            return display == lower || title == lower
        }
        return byName.count == 1 ? byName.first : nil
    }

    private static func matchingPrompts(
        for item: [String: Any],
        in prompts: [[String: Any]]
    ) -> [[String: Any]] {
        let sessionID = item["session_id"] as? String ?? ""
        let surfaceID = item["terminal_id"] as? String ?? ""
        return prompts.filter { prompt in
            if !sessionID.isEmpty, (prompt["session_id"] as? String) == sessionID { return true }
            if !surfaceID.isEmpty, (prompt["terminal_id"] as? String) == surfaceID { return true }
            return false
        }
    }

    /// Resolve a live surface by either its core surface ID (u64 string) or
    /// its Swift surface UUID. Agent Control items expose the UUID as
    /// `terminal_id`, while `adeck +ctl` callers pass the core surface ID.
    @MainActor
    private static func liveSurface(matching identifier: String) -> Ghostty.SurfaceView? {
        let target = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        let targetLower = target.lowercased()
        return BaseTerminalController.allLive
            .flatMap(\.allManagedSurfaces)
            .first(where: { view in
                if view.id.uuidString.lowercased() == targetLower { return true }
                guard let raw = view.surface else { return false }
                return String(ghostty_surface_id(raw)) == target
            })
    }

    @MainActor
    private static func visibleTextTail(forCoreSurfaceID coreSurfaceID: String) -> String {
        guard let surface = liveSurface(matching: coreSurfaceID) else { return "" }
        let text = surface.cachedVisibleContents.get().trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.suffix(6_000))
    }

    @MainActor
    static func surfaceWorkingDirectory(forCoreSurfaceID coreSurfaceID: String) -> String? {
        guard let surface = liveSurface(matching: coreSurfaceID) else { return nil }
        return nonEmpty(surface.effectivePwd)
    }

    @MainActor
    private static func serializeAdeckDaemonSnapshot(
        _ snapshot: AdeckDaemonConversationSnapshot,
        messageLimit: Int
    ) -> [String: Any] {
        let recentMessages: [[String: Any]] = snapshot.messages.suffix(messageLimit).map { msg in
            [
                "id": msg.id,
                "role": msg.role.rawValue,
                "status": msg.status.rawValue,
                "content": msg.content,
                "created_at": msg.createdAt,
            ]
        }
        let recentActions: [[String: Any]] = snapshot.actions.suffix(20).map { action in
            [
                "operation_id": action.operationID,
                "kind": action.kind.rawValue,
                "state": action.state.rawValue,
                "target": action.targetRef ?? "",
                "result": action.resultSummary ?? "",
            ]
        }
        let children: [[String: Any]] = AdeckDaemonStore.shared.dispatches
            .filter { $0.sessionID == snapshot.id }
            .map { child in
                [
                    "dispatch_id": child.id,
                    "agent": child.executor,
                    "workspace": child.workspacePath,
                    "state": child.state,
                    "stop_reason": child.stopReason ?? "",
                ]
            }
        var payload: [String: Any] = [
            "conversation_id": snapshot.id,
            "title": snapshot.title ?? "",
            "version": snapshot.version,
            "messages": recentMessages,
            "actions": recentActions,
            "supervised_children": children,
        ]
        if let activeRun = snapshot.activeRun {
            payload["active_run"] = [
                "id": activeRun.id,
                "state": activeRun.state.rawValue,
                "error_code": activeRun.errorCode ?? "",
            ]
        }
        return payload
    }

    private static func extractAssistantOutput(from agent: [String: Any]) -> String {
        if let direct = agent["last_assistant_message"] as? String {
            let trimmed = direct.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let messages = agent["messages"] as? [[String: Any]] {
            for message in messages.reversed() {
                if (message["is_user"] as? Bool) == false,
                   let text = message["text"] as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        return ""
    }

    private static func isTerminalRunState(_ state: AdeckDaemonRunState) -> Bool {
        switch state {
        case .succeeded, .partial, .blocked, .failed, .canceled, .awaitingConfiguration:
            return true
        case .planning, .queued, .dispatching, .running, .verifying, .cancelRequested:
            return false
        }
    }

    static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    static func canonicalPath(_ raw: String) -> String {
        URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
#endif
