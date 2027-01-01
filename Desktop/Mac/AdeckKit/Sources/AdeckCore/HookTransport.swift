import Foundation

/// Minimal context the short-lived hook transport cannot recover in Adeck's
/// process after the sender exits. All session interpretation stays in the host.
public struct HookTransportMetadata: Codable, Sendable {
    public let source: String?
    public let event: String?
    public let immediateParentPID: Int32
    public let workingDirectory: String
    public let tty: String?
    public let environment: [String: String]

    public init(
        source: String?,
        event: String?,
        immediateParentPID: Int32,
        workingDirectory: String,
        tty: String?,
        environment: [String: String]
    ) {
        self.source = source
        self.event = event
        self.immediateParentPID = immediateParentPID
        self.workingDirectory = workingDirectory
        self.tty = tty
        self.environment = environment
    }
}

/// Framing for metadata plus the provider's untouched stdin JSON.
public enum HookTransportEnvelope {
    private static let prefix = Data("ADECK-HOOK/1\n".utf8)
    private static let newline = Data([0x0A])

    public static func encode(
        payload: Data,
        metadata: HookTransportMetadata
    ) -> Data? {
        guard let header = try? JSONEncoder().encode(metadata) else { return nil }
        var result = prefix
        result.append(header)
        result.append(newline)
        result.append(payload)
        return result
    }

    public static func decode(
        _ data: Data
    ) -> (payload: Data, metadata: HookTransportMetadata)? {
        guard data.starts(with: prefix) else { return nil }
        let headerStart = prefix.count
        guard let separator = data.range(
            of: newline,
            in: headerStart..<data.endIndex
        ) else {
            return nil
        }

        let header = data.subdata(in: headerStart..<separator.lowerBound)
        let payloadStart = separator.upperBound
        guard payloadStart < data.endIndex,
              let metadata = try? JSONDecoder().decode(
                  HookTransportMetadata.self,
                  from: header
              ) else {
            return nil
        }
        return (data.subdata(in: payloadStart..<data.endIndex), metadata)
    }
}

/// Provider compatibility and session identity normalization. This is invoked
/// only by Adeck's HookServer; the bridge transports bytes and metadata.
public enum HookRequestNormalizer {
    public static func normalize(
        payload: Data,
        metadata: HookTransportMetadata,
        ancestry: [(pid: Int32, executablePath: String?)],
        argumentsProvider: (Int32) -> [String]? = { _ in nil }
    ) -> Data? {
        guard var json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            return nil
        }

        normalizeAliases(&json, source: metadata.source, event: metadata.event)

        let inferredSource = metadata.source ?? CLIProcessResolver.inferSource(ancestry: ancestry)
        let effectiveSource = CLIProcessResolver.cliVariantOverride(
            declaredSource: inferredSource,
            ancestry: ancestry
        ) ?? inferredSource
        if let effectiveSource {
            json["_source"] = effectiveSource
        }
        if metadata.source == nil, effectiveSource != nil {
            json["_via_plugin"] = true
        }

        let trackedPID = CLIProcessResolver.resolvedTrackedPID(
            immediateParentPID: metadata.immediateParentPID,
            source: effectiveSource,
            ancestry: ancestry
        )
        json["_ppid"] = effectiveSource == "cline" ? 0 : trackedPID
        if trackedPID != metadata.immediateParentPID {
            json["_hook_ppid"] = metadata.immediateParentPID
        }

        // Shared background app-server daemons (TRAE CLI 2.0 `traex app-server`
        // and Codex CLI 0.157+ `codex app-server --listen unix:// ...`) serve
        // multiple terminals and outlive the TUI that started them. Never bind
        // a card's `_ppid` to the daemon so closing one terminal never kills
        // other terminals' sessions during orphan cleanup.
        if effectiveSource == "traecli",
           trackedPID > 0,
           let args = argumentsProvider(trackedPID),
           CLIProcessResolver.isTraeCliAppServer(arguments: args) {
            json["_ppid"] = 0
            json.removeValue(forKey: "_hook_ppid")
        } else if effectiveSource == "codex",
                  trackedPID > 0,
                  let args = argumentsProvider(trackedPID),
                  CLIProcessResolver.isCodexAppServerDaemon(arguments: args) {
            json["_ppid"] = 0
            json.removeValue(forKey: "_hook_ppid")
            json[SessionSnapshot.appServerDaemonKey] = true
        }

        if nonEmptyString(json["session_id"]) == nil,
           let source = metadata.source,
           !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let sessionPID = CLIProcessResolver.resolvedSessionPID(
                immediateParentPID: metadata.immediateParentPID,
                source: effectiveSource ?? source,
                ancestry: ancestry
            )
            json["session_id"] = "\(source)-ppid-\(sessionPID)"
        }
        guard nonEmptyString(json["session_id"]) != nil else { return nil }

        applyEnvironment(metadata, to: &json)
        return try? JSONSerialization.data(withJSONObject: json)
    }

    private static func normalizeAliases(
        _ json: inout [String: Any],
        source: String?,
        event: String?
    ) {
        if nonEmptyString(json["hook_event_name"]) == nil {
            json["hook_event_name"] =
                nonEmptyString(json["hookEventName"])
                ?? nonEmptyString(json["eventName"])
                ?? nonEmptyString(json["agent_action_name"])
                ?? nonEmptyString(json["event"])
                ?? event
        }

        if nonEmptyString(json["session_id"]) == nil {
            json["session_id"] =
                nonEmptyString(json["sessionId"])
                ?? nestedString(json, container: "payload", keys: ["session_id", "sessionId"])
                ?? nestedString(json, container: "data", keys: ["session_id", "sessionId"])
                ?? nonEmptyString(json["trajectory_id"])
                ?? nonEmptyString(json["conversation_id"])
                ?? nonEmptyString(json["conversationId"])
        }

        if nonEmptyString(json["cwd"]) == nil,
           let workingDir = nonEmptyString(json["working_dir"]) ?? nonEmptyString(json["workingDir"]) {
            json["cwd"] = workingDir
        }

        if nonEmptyString(json["transcript_path"]) == nil,
           let path = nonEmptyString(json["transcriptPath"]) {
            json["transcript_path"] = path
        }

        if source == "windsurf" {
            if nonEmptyString(json["model"]) == nil,
               let modelName = nonEmptyString(json["model_name"]) {
                json["model"] = modelName
            }
            if let toolInfo = json["tool_info"] as? [String: Any] {
                if nonEmptyString(json["prompt"]) == nil,
                   let prompt = nonEmptyString(toolInfo["prompt"]) {
                    json["prompt"] = prompt
                }
                if nonEmptyString(json["last_assistant_message"]) == nil,
                   let response = nonEmptyString(toolInfo["response"]) {
                    json["last_assistant_message"] = response
                }
                if nonEmptyString(json["cwd"]) == nil,
                   let toolCwd = nonEmptyString(toolInfo["cwd"]) {
                    json["cwd"] = toolCwd
                }
                if json["tool_input"] == nil {
                    json["tool_input"] = toolInfo
                }
                if nonEmptyString(json["tool_name"]) == nil {
                    let actionName = (nonEmptyString(json["agent_action_name"])
                        ?? nonEmptyString(json["hook_event_name"]) ?? "").lowercased()
                    if let mcpTool = nonEmptyString(toolInfo["mcp_tool_name"]) {
                        json["tool_name"] = mcpTool
                    } else if actionName.contains("run_command") || nonEmptyString(toolInfo["command_line"]) != nil {
                        json["tool_name"] = "Bash"
                    } else if actionName.contains("write_code") {
                        json["tool_name"] = "Edit"
                    } else if actionName.contains("read_code") {
                        json["tool_name"] = "Read"
                    }
                }
            }
        }

        if source == "google-antigravity" || source == "agy" {
            if nonEmptyString(json["prompt"]) == nil,
               let userInput = nonEmptyString(json["lastUserInput"]) {
                json["prompt"] = userInput
            }
            if nonEmptyString(json["model"]) == nil,
               let modelName = nonEmptyString(json["modelName"]) {
                json["model"] = modelName
            }
            if nonEmptyString(json["cwd"]) == nil,
               let roots = json["workspacePaths"] as? [String],
               let firstRoot = roots.compactMap(nonEmptyString).first {
                json["cwd"] = firstRoot
            }
            if let toolCall = json["toolCall"] as? [String: Any] {
                if nonEmptyString(json["tool_use_id"]) == nil,
                   let callId = nonEmptyString(toolCall["id"]) {
                    json["tool_use_id"] = callId
                }
                if nonEmptyString(json["tool_name"]) == nil,
                   let toolName = nonEmptyString(toolCall["name"]) {
                    json["tool_name"] = toolName
                }
                if json["tool_input"] == nil,
                   let args = toolCall["args"] as? [String: Any] {
                    json["tool_input"] = args
                }
            }
            if let currentEvent = nonEmptyString(json["hook_event_name"]) {
                if currentEvent == "PreInvocation" {
                    let invocationNum = (json["invocationNum"] as? Int)
                        ?? (json["invocationNum"] as? NSNumber)?.intValue
                        ?? 0
                    if invocationNum == 0 {
                        json["hook_event_name"] = "UserPromptSubmit"
                        json["_adeck_from_pre_invocation"] = true
                    }
                } else if currentEvent == "PostToolUse",
                          nonEmptyString(json["error"]) != nil {
                    json["hook_event_name"] = "PostToolUseFailure"
                }
            }
        }

        if source == "copilot" {
            if nonEmptyString(json["hook_event_name"]) == nil, let event {
                json["hook_event_name"] = event
            }
            if nonEmptyString(json["session_id"]) == nil,
               let sessionId = nonEmptyString(json["sessionId"]) {
                json["session_id"] = sessionId
            }
            if let toolName = nonEmptyString(json["toolName"]) {
                json["tool_name"] = toolName
            }
            if let args = nonEmptyString(json["toolArgs"])?.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: args) as? [String: Any] {
                json["tool_input"] = object
            }
        }

        if source == "cline" {
            if nonEmptyString(json["hook_event_name"]) == nil,
               let name = nonEmptyString(json["hookName"]) {
                json["hook_event_name"] = name
            }
            if nonEmptyString(json["session_id"]) == nil,
               let taskId = nonEmptyString(json["taskId"]) {
                json["session_id"] = taskId
            }
            if nonEmptyString(json["tool_name"]) == nil {
                if let pre = json["preToolUse"] as? [String: Any],
                   let toolName = nonEmptyString(pre["toolName"]) {
                    json["tool_name"] = toolName
                    if json["tool_input"] == nil,
                       let parameters = pre["parameters"] as? [String: Any] {
                        json["tool_input"] = parameters
                    }
                } else if let post = json["postToolUse"] as? [String: Any],
                          let toolName = nonEmptyString(post["toolName"]) {
                    json["tool_name"] = toolName
                }
            }
        }
    }

    private static func applyEnvironment(
        _ metadata: HookTransportMetadata,
        to json: inout [String: Any]
    ) {
        let env = metadata.environment
        let mappings: [(String, String)] = [
            ("TERM_PROGRAM", "_term_app"),
            ("__CFBundleIdentifier", "_term_bundle"),
            ("KITTY_WINDOW_ID", "_kitty_window"),
            ("TMUX", "_tmux"),
            ("TMUX_PANE", "_tmux_pane"),
            ("ADECK_SURFACE_ID", "_adeck_surface_id"),
            ("ADECK_CWD", "_adeck_cwd"),
            ("ADECK_RUN_ID", "_adeck_run_id"),
            ("ADECK_PARENT_RUN_ID", "_adeck_parent_run_id"),
            ("ADECK_ROOT_RUN_ID", "_adeck_root_run_id"),
            ("ADECK_DEFINITION_ID", "_adeck_definition_id"),
            ("ADECK_RUN_ROLE", "_adeck_role"),
            ("ADECK_NOTIFICATION_POLICY", "_adeck_notification_policy"),
            ("CMUX_SURFACE_ID", "_cmux_surface_id"),
            ("CMUX_WORKSPACE_ID", "_cmux_workspace_id"),
            ("ZELLIJ", "_zellij"),
            ("ZELLIJ_PANE_ID", "_zellij_pane_id"),
            ("ZELLIJ_SESSION_NAME", "_zellij_session_name"),
            ("WEZTERM_PANE", "_wezterm_pane"),
            ("SUPERSET_WORKSPACE_ID", "_superset_workspace_id"),
        ]
        for (source, destination) in mappings {
            if let value = nonEmptyString(env[source]) {
                json[destination] = value
            }
        }
        if let pane = nonEmptyString(env["SUPERSET_PANE_ID"])
            ?? nonEmptyString(env["SUPERSET_TERMINAL_ID"]) {
            json["_superset_pane_id"] = pane
        }
        if let raw = nonEmptyString(env["ITERM_SESSION_ID"]) {
            json["_iterm_session"] = raw.split(separator: ":", maxSplits: 1).last.map(String.init) ?? raw
        }
        if let tty = metadata.tty, !tty.isEmpty {
            json["_tty"] = tty
        }

        if let adeckCwd = nonEmptyString(env["ADECK_CWD"]) {
            json["cwd"] = adeckCwd
        } else if nonEmptyString(json["cwd"]) == nil,
                  !metadata.workingDirectory.isEmpty {
            json["cwd"] = metadata.workingDirectory
        }
    }

    private static func nestedString(
        _ json: [String: Any],
        container: String,
        keys: [String]
    ) -> String? {
        guard let nested = json[container] as? [String: Any] else { return nil }
        for key in keys {
            if let value = nonEmptyString(nested[key]) { return value }
        }
        return nil
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
