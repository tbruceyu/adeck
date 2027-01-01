import Foundation

enum BotMessageRole: String, Codable, Sendable {
    case user
    case assistant
    case system

    init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .system
    }
}

enum BotMessageStatus: String, Codable, Sendable {
    case pending
    case streaming
    case final
    case canceled
    case failed

    init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .final
    }
}

struct BotMessage: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let run_id: String?
    let ordinal: Int
    let role: BotMessageRole
    let content: String
    let status: BotMessageStatus
    let revision: Int
    let client_operation_id: String?
    let created_at: String?
    let updated_at: String?
    /// Client-only count of local attachments on an in-flight optimistic message.
    let localAttachmentCount: Int

    private enum CodingKeys: String, CodingKey {
        case id
        case run_id
        case ordinal
        case role
        case content
        case status
        case revision
        case client_operation_id
        case operation_id
        case created_at
        case updated_at
    }

    init(
        id: String,
        run_id: String? = nil,
        ordinal: Int,
        role: BotMessageRole,
        content: String,
        status: BotMessageStatus,
        revision: Int = 0,
        client_operation_id: String? = nil,
        created_at: String? = nil,
        updated_at: String? = nil,
        localAttachmentCount: Int = 0
    ) {
        self.id = id
        self.run_id = run_id
        self.ordinal = ordinal
        self.role = role
        self.content = content
        self.status = status
        self.revision = revision
        self.client_operation_id = client_operation_id
        self.created_at = created_at
        self.updated_at = updated_at
        self.localAttachmentCount = localAttachmentCount
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        run_id = try container.decodeIfPresent(String.self, forKey: .run_id)
        ordinal = try container.decode(Int.self, forKey: .ordinal)
        role = try container.decode(BotMessageRole.self, forKey: .role)
        content = try container.decode(String.self, forKey: .content)
        status = try container.decode(BotMessageStatus.self, forKey: .status)
        revision = try container.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        client_operation_id = try container.decodeIfPresent(String.self, forKey: .client_operation_id)
            ?? container.decodeIfPresent(String.self, forKey: .operation_id)
        created_at = try container.decodeIfPresent(String.self, forKey: .created_at)
        updated_at = try container.decodeIfPresent(String.self, forKey: .updated_at)
        localAttachmentCount = 0
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(run_id, forKey: .run_id)
        try container.encode(ordinal, forKey: .ordinal)
        try container.encode(role, forKey: .role)
        try container.encode(content, forKey: .content)
        try container.encode(status, forKey: .status)
        try container.encode(revision, forKey: .revision)
        try container.encodeIfPresent(client_operation_id, forKey: .client_operation_id)
        try container.encodeIfPresent(created_at, forKey: .created_at)
        try container.encodeIfPresent(updated_at, forKey: .updated_at)
    }
}

enum BotWorkspaceInfo {
    static let defaultRootDisplayPath = "~/.adeck/daemon/bot"
}

struct RemoteBotProfile: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let name: String?
    let title: String?
    let description: String?
    let defaultExecutor: String?
    let defaultModel: String?
    let defaultReasoningEffort: String?
    let defaultPermissionMode: String?
    let defaultWorkspace: String?
    let enabled: Bool

    var displayName: String {
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !title.isEmpty { return title }
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? id : name
    }

    enum CodingKeys: String, CodingKey {
        case id, name, title, description, enabled
        case defaultExecutor = "default_executor"
        case defaultModel = "default_model"
        case defaultReasoningEffort = "default_reasoning_effort"
        case defaultPermissionMode = "default_permission_mode"
        case defaultWorkspace = "default_workspace"
    }

    init(
        id: String,
        name: String? = nil,
        title: String? = nil,
        description: String? = nil,
        defaultExecutor: String? = nil,
        defaultModel: String? = nil,
        defaultReasoningEffort: String? = nil,
        defaultPermissionMode: String? = nil,
        defaultWorkspace: String? = nil,
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.title = title
        self.description = description
        self.defaultExecutor = defaultExecutor
        self.defaultModel = defaultModel
        self.defaultReasoningEffort = defaultReasoningEffort
        self.defaultPermissionMode = defaultPermissionMode
        self.defaultWorkspace = defaultWorkspace
        self.enabled = enabled
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        defaultExecutor = try container.decodeIfPresent(String.self, forKey: .defaultExecutor)
        defaultModel = try container.decodeIfPresent(String.self, forKey: .defaultModel)
        defaultReasoningEffort = try container.decodeIfPresent(String.self, forKey: .defaultReasoningEffort)
        defaultPermissionMode = try container.decodeIfPresent(String.self, forKey: .defaultPermissionMode)
        defaultWorkspace = try container.decodeIfPresent(String.self, forKey: .defaultWorkspace)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    static let builtInDefaults: [RemoteBotProfile] = [
        RemoteBotProfile(
            id: "assistant",
            name: "assistant",
            title: "Assistant",
            description: "General-purpose personal AI coordinator, scheduler, and task router (delegates coding tasks to Coder)."
        ),
        RemoteBotProfile(
            id: "coder",
            name: "coder",
            title: "Coder",
            description: "Specialized in writing, reviewing, and debugging code across repositories."
        ),
    ]
}

struct BotRuntimeDefaults: Codable, Sendable, Equatable {
    let defaultCoordinatorCLI: String?
    let defaultModel: String?
    let defaultReasoningEffort: String?
    let defaultPermissionMode: String?
    let defaultWorkspace: String?

    enum CodingKeys: String, CodingKey {
        case defaultCoordinatorCLI = "default_coordinator_cli"
        case defaultModel = "default_model"
        case defaultReasoningEffort = "default_reasoning_effort"
        case defaultPermissionMode = "default_permission_mode"
        case defaultWorkspace = "default_workspace"
    }

    init(
        defaultCoordinatorCLI: String? = nil,
        defaultModel: String? = nil,
        defaultReasoningEffort: String? = nil,
        defaultPermissionMode: String? = nil,
        defaultWorkspace: String? = nil
    ) {
        self.defaultCoordinatorCLI = defaultCoordinatorCLI
        self.defaultModel = defaultModel
        self.defaultReasoningEffort = defaultReasoningEffort
        self.defaultPermissionMode = defaultPermissionMode
        self.defaultWorkspace = defaultWorkspace
    }

    static let empty = BotRuntimeDefaults()
}

struct BotExecutionOverrides: Equatable, Sendable {
    var coordinatorCLI: String?
    var model: String?
    var reasoningEffort: String?
    var permissionMode: String?
    var workspacePath: String?

    static let empty = BotExecutionOverrides()

    var isEmpty: Bool {
        normalized(coordinatorCLI) == nil
            && normalized(model) == nil
            && normalized(reasoningEffort) == nil
            && normalized(permissionMode) == nil
            && normalized(workspacePath) == nil
    }

    var rpcFields: [String: Any] {
        var out: [String: Any] = [:]
        if let cli = normalized(coordinatorCLI) {
            out["coordinator_cli"] = cli
        }
        if let model = normalized(model) {
            out["model"] = model
        }
        if let effort = normalized(reasoningEffort) {
            out["reasoning_effort"] = effort
        }
        if let mode = normalized(permissionMode) {
            out["permission_mode"] = mode
        }
        if let workspace = normalized(workspacePath) {
            out["workspace_path"] = workspace
        }
        return out
    }

    private func normalized(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

struct EffectiveBotExecution: Equatable, Sendable {
    let coordinatorCLI: String
    let modelID: String?
    let reasoningEffort: String?
    let permissionMode: String?
    let workspacePath: String?

    static func resolve(
        overrides: BotExecutionOverrides,
        bot: RemoteBotProfile,
        conversation: BotConversation?,
        runtimeDefaults: BotRuntimeDefaults
    ) -> EffectiveBotExecution {
        func clean(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }

        let explicitCLI = clean(overrides.coordinatorCLI)
        let botCLI = clean(bot.defaultExecutor)
        let globalCLI = clean(runtimeDefaults.defaultCoordinatorCLI)
        let effectiveCLI = explicitCLI ?? botCLI ?? globalCLI ?? "claude"

        // Only inherit a lower-precedence default model when its engine matches
        // the effective engine so cross-CLI model IDs are never sent.
        let modelID: String? = {
            if let explicitModel = clean(overrides.model) {
                return explicitModel
            }
            let effectiveNorm = Self.canonicalEngineKey(effectiveCLI)
            if let botModel = clean(bot.defaultModel) {
                let botSourceNorm = Self.canonicalEngineKey(botCLI ?? globalCLI ?? "claude")
                if explicitCLI == nil || botSourceNorm == effectiveNorm {
                    return botModel
                }
            }
            if let globalModel = clean(runtimeDefaults.defaultModel) {
                let globalSourceNorm = Self.canonicalEngineKey(globalCLI ?? "claude")
                if explicitCLI == nil && botCLI == nil || globalSourceNorm == effectiveNorm {
                    return globalModel
                }
            }
            return nil
        }()

        let effort = clean(overrides.reasoningEffort)
            ?? clean(bot.defaultReasoningEffort)
            ?? clean(runtimeDefaults.defaultReasoningEffort)

        let permission = clean(overrides.permissionMode)
            ?? clean(bot.defaultPermissionMode)
            ?? clean(runtimeDefaults.defaultPermissionMode)

        let workspace = clean(overrides.workspacePath)
            ?? clean(conversation?.defaultWorkspace)
            ?? clean(bot.defaultWorkspace)
            ?? clean(runtimeDefaults.defaultWorkspace)

        return EffectiveBotExecution(
            coordinatorCLI: effectiveCLI,
            modelID: modelID,
            reasoningEffort: effort,
            permissionMode: permission,
            workspacePath: workspace
        )
    }

    private static func canonicalEngineKey(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude", "claude-code": return "claude"
        case "agy", "antigravity", "google-antigravity", "antigravity-cli", "googleantigravity": return "agy"
        case "traecli", "traex", "trae": return "traecli"
        case "cursor", "cursor-cli", "cursor-agent": return "cursor"
        default: return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }
}

struct BotOverviewResponse: Codable, Sendable, Equatable {
    let agents: [RemoteBotProfile]?
    let runtime_defaults: BotRuntimeDefaults?
}

enum BotRunState: String, Codable, Sendable {
    case planning
    case awaitingConfiguration = "awaiting_configuration"
    case queued
    case dispatching
    case running
    case verifying
    case cancelRequested = "cancel_requested"
    case succeeded
    case partial
    case blocked
    case canceled
    case failed
    case unknown

    init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .unknown
    }

    var isActive: Bool {
        switch self {
        case .planning, .awaitingConfiguration, .queued, .dispatching, .running, .verifying,
             .cancelRequested:
            true
        case .succeeded, .partial, .blocked, .canceled, .failed, .unknown:
            false
        }
    }

    var requiresConfiguration: Bool { self == .awaitingConfiguration }
}

struct BotRun: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let state: BotRunState
    let user_message_id: String?
    let assistant_message_id: String?
    let error_code: String?
    let created_at: String?
    let updated_at: String?
}

enum BotActionKind: String, Codable, Sendable {
    case inspectWorkspace = "inspect_workspace"
    case assignAgent = "assign_agent"
    case launchAgent = "launch_agent"
    case unknown

    init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .unknown
    }
}

enum BotActionState: String, Codable, Sendable {
    case started
    case accepted
    case delivered
    case observed
    case unknown
    case failed

    init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .unknown
    }
}

struct BotAction: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let run_id: String?
    let ordinal: Int
    let kind: BotActionKind
    let state: BotActionState
    let target_ref: String?
    let request_summary: String?
    let result_summary: String?
    let created_at: String?
    let updated_at: String?
}

struct BotConversation: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let device_id: String
    let agentID: String?
    let title: String?
    let defaultWorkspace: String?
    let version: Int
    let active_run_id: String?
    let latest_event_sequence: Int
    let pinned: Bool
    let pinned_at: String?
    let created_at: String?
    let updated_at: String?

    var effectiveBotID: String {
        let trimmed = agentID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "assistant" : trimmed
    }

    var hasExplicitTitle: Bool {
        !(title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    init(
        id: String,
        device_id: String,
        agentID: String? = nil,
        title: String? = nil,
        defaultWorkspace: String? = nil,
        version: Int,
        active_run_id: String?,
        latest_event_sequence: Int,
        pinned: Bool = false,
        pinned_at: String? = nil,
        created_at: String? = nil,
        updated_at: String? = nil
    ) {
        self.id = id
        self.device_id = device_id
        self.agentID = agentID
        self.title = title
        self.defaultWorkspace = defaultWorkspace
        self.version = version
        self.active_run_id = active_run_id
        self.latest_event_sequence = latest_event_sequence
        self.pinned = pinned
        self.pinned_at = pinned_at
        self.created_at = created_at
        self.updated_at = updated_at
    }

    private enum CodingKeys: String, CodingKey {
        case id, device_id, agentID = "agent_id", title, defaultWorkspace = "default_workspace", version, active_run_id, latest_event_sequence
        case pinned, pinned_at, created_at, updated_at
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        device_id = try container.decode(String.self, forKey: .device_id)
        agentID = try container.decodeIfPresent(String.self, forKey: .agentID)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        defaultWorkspace = try container.decodeIfPresent(String.self, forKey: .defaultWorkspace)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 0
        active_run_id = try container.decodeIfPresent(String.self, forKey: .active_run_id)
        latest_event_sequence = try container.decodeIfPresent(Int.self, forKey: .latest_event_sequence) ?? 0
        pinned = try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        pinned_at = try container.decodeIfPresent(String.self, forKey: .pinned_at)
        created_at = try container.decodeIfPresent(String.self, forKey: .created_at)
        updated_at = try container.decodeIfPresent(String.self, forKey: .updated_at)
    }
}

struct BotConversationSummary: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let device_id: String
    let agentID: String?
    let title: String?
    let preview: String?
    let message_count: Int
    let has_active_run: Bool
    let active_run_state: BotRunState?
    let pinned: Bool
    let pinned_at: String?
    let created_at: String?
    let updated_at: String?

    var effectiveBotID: String {
        let trimmed = agentID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "assistant" : trimmed
    }

    var hasExplicitTitle: Bool {
        !(title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    var isLiveRunning: Bool {
        guard has_active_run, let state = active_run_state else { return false }
        return state == .queued || state == .dispatching || state == .running
            || state == .cancelRequested
    }

    init(
        id: String,
        device_id: String,
        agentID: String? = nil,
        title: String?,
        preview: String?,
        message_count: Int,
        has_active_run: Bool,
        active_run_state: BotRunState?,
        pinned: Bool = false,
        pinned_at: String? = nil,
        created_at: String?,
        updated_at: String?
    ) {
        self.id = id
        self.device_id = device_id
        self.agentID = agentID
        self.title = title
        self.preview = preview
        self.message_count = message_count
        self.has_active_run = has_active_run
        self.active_run_state = active_run_state
        self.pinned = pinned
        self.pinned_at = pinned_at
        self.created_at = created_at
        self.updated_at = updated_at
    }

    private enum CodingKeys: String, CodingKey {
        case id, device_id, agentID = "agent_id", title, preview, message_count, has_active_run, active_run_state
        case pinned, pinned_at, created_at, updated_at
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        device_id = try container.decode(String.self, forKey: .device_id)
        agentID = try container.decodeIfPresent(String.self, forKey: .agentID)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        preview = try container.decodeIfPresent(String.self, forKey: .preview)
        message_count = try container.decodeIfPresent(Int.self, forKey: .message_count) ?? 0
        has_active_run = try container.decodeIfPresent(Bool.self, forKey: .has_active_run) ?? false
        active_run_state = try container.decodeIfPresent(BotRunState.self, forKey: .active_run_state)
        pinned = try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        pinned_at = try container.decodeIfPresent(String.self, forKey: .pinned_at)
        created_at = try container.decodeIfPresent(String.self, forKey: .created_at)
        updated_at = try container.decodeIfPresent(String.self, forKey: .updated_at)
    }
}

struct BotConversationListResponse: Codable, Sendable, Equatable {
    let items: [BotConversationSummary]
}

struct BotConversationDeleteResult: Decodable, Sendable, Equatable {
    let deleted: Bool
    let id: String
}

struct RemoteBotAttention: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let kind: String
    let title: String
    let detail: String?
    let session_id: String?
    let options: [String]

    init(
        id: String,
        kind: String,
        title: String,
        detail: String? = nil,
        session_id: String? = nil,
        options: [String] = []
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.session_id = session_id
        self.options = options
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "permission_request"
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        session_id = try c.decodeIfPresent(String.self, forKey: .session_id)
        options = try c.decodeIfPresent([String].self, forKey: .options) ?? []
    }

    /// Trimmed, deduplicated preset answer options suitable for inline tap buttons.
    var normalizedOptions: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in options {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}

struct BotConversationSnapshot: Codable, Sendable, Equatable {
    let conversation: BotConversation
    let messages: [BotMessage]
    let activeRun: BotRun?
    let actions: [BotAction]
    let openAttentions: [RemoteBotAttention]
    let hostOnline: Bool
    let supportsBots: Bool

    var eventCursor: Int { conversation.latest_event_sequence }
    var isRunning: Bool { activeRun?.state.isActive == true }

    init(
        conversation: BotConversation,
        messages: [BotMessage],
        activeRun: BotRun?,
        actions: [BotAction],
        openAttentions: [RemoteBotAttention] = [],
        hostOnline: Bool,
        supportsBots: Bool
    ) {
        self.conversation = conversation
        self.messages = messages.sorted { $0.ordinal < $1.ordinal }
        self.activeRun = activeRun
        self.actions = actions.sorted { $0.ordinal < $1.ordinal }
        self.openAttentions = openAttentions
        self.hostOnline = hostOnline
        self.supportsBots = supportsBots
    }

    private enum CodingKeys: String, CodingKey {
        case conversation
        case messages
        case activeRun = "active_run"
        case run
        case actions
        case openAttentions = "open_attentions"
        case attentions
        case host
        case hostOnline = "host_online"
        case deviceOnline = "device_online"
        case supportsBots = "supports_bots"
        case botsSupported = "bots_supported"
        case hostCapabilities = "host_capabilities"
        case capabilities
        case id
        case conversationID = "conversation_id"
        case deviceID = "device_id"
        case agentID = "agent_id"
        case title
        case defaultWorkspace = "default_workspace"
        case version
        case activeRunID = "active_run_id"
        case latestEventSequence = "latest_event_sequence"
        case eventCursor = "event_cursor"
        case pinned
        case pinnedAt = "pinned_at"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    private struct HostStatus: Decodable {
        let online: Bool?
        let supported: Bool?
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let host = try container.decodeIfPresent(HostStatus.self, forKey: .host)
        if let value = try container.decodeIfPresent(BotConversation.self, forKey: .conversation) {
            conversation = value
        } else {
            let id = try container.decodeIfPresent(String.self, forKey: .conversationID)
                ?? container.decode(String.self, forKey: .id)
            let deviceID = try container.decode(String.self, forKey: .deviceID)
            let cursor = try container.decodeIfPresent(Int.self, forKey: .latestEventSequence)
                ?? container.decodeIfPresent(Int.self, forKey: .eventCursor)
                ?? 0
            conversation = BotConversation(
                id: id,
                device_id: deviceID,
                agentID: try container.decodeIfPresent(String.self, forKey: .agentID),
                title: try container.decodeIfPresent(String.self, forKey: .title),
                defaultWorkspace: try container.decodeIfPresent(String.self, forKey: .defaultWorkspace),
                version: try container.decodeIfPresent(Int.self, forKey: .version) ?? 0,
                active_run_id: try container.decodeIfPresent(String.self, forKey: .activeRunID),
                latest_event_sequence: cursor,
                pinned: try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false,
                pinned_at: try container.decodeIfPresent(String.self, forKey: .pinnedAt),
                created_at: try container.decodeIfPresent(String.self, forKey: .createdAt),
                updated_at: try container.decodeIfPresent(String.self, forKey: .updatedAt)
            )
        }
        messages = try container.decodeIfPresent([BotMessage].self, forKey: .messages)?.sorted { $0.ordinal < $1.ordinal } ?? []
        activeRun = try container.decodeIfPresent(BotRun.self, forKey: .activeRun)
            ?? container.decodeIfPresent(BotRun.self, forKey: .run)
        actions = try container.decodeIfPresent([BotAction].self, forKey: .actions)?.sorted { $0.ordinal < $1.ordinal } ?? []
        openAttentions = try container.decodeIfPresent([RemoteBotAttention].self, forKey: .openAttentions)
            ?? container.decodeIfPresent([RemoteBotAttention].self, forKey: .attentions)
            ?? []
        hostOnline = try host?.online
            ?? container.decodeIfPresent(Bool.self, forKey: .hostOnline)
            ?? container.decodeIfPresent(Bool.self, forKey: .deviceOnline)
            ?? false
        let capabilityValues = try container.decodeIfPresent([String].self, forKey: .hostCapabilities)
            ?? container.decodeIfPresent([String].self, forKey: .capabilities)
            ?? []
        supportsBots = try host?.supported
            ?? container.decodeIfPresent(Bool.self, forKey: .supportsBots)
            ?? container.decodeIfPresent(Bool.self, forKey: .botsSupported)
            ?? capabilityValues.contains("bots_v1")
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(conversation, forKey: .conversation)
        try container.encode(messages, forKey: .messages)
        try container.encodeIfPresent(activeRun, forKey: .activeRun)
        try container.encode(actions, forKey: .actions)
        if !openAttentions.isEmpty {
            try container.encode(openAttentions, forKey: .openAttentions)
        }
        try container.encode(hostOnline, forKey: .hostOnline)
        try container.encode(supportsBots, forKey: .supportsBots)
    }
}

struct BotEvent: Decodable, Sendable, Equatable {
    let conversation_id: String
    let sequence: Int
    let event_type: String
    let conversation_version: Int?

    private enum CodingKeys: String, CodingKey {
        case conversationID = "conversation_id"
        case sequence
        case eventSequence = "event_sequence"
        case eventType = "event_type"
        case kind
        case conversationVersion = "conversation_version"
    }

    init(
        conversation_id: String,
        sequence: Int,
        event_type: String,
        conversation_version: Int? = nil
    ) {
        self.conversation_id = conversation_id
        self.sequence = sequence
        self.event_type = event_type
        self.conversation_version = conversation_version
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        conversation_id = try container.decode(String.self, forKey: .conversationID)
        sequence = try container.decodeIfPresent(Int.self, forKey: .sequence)
            ?? container.decode(Int.self, forKey: .eventSequence)
        event_type = try container.decodeIfPresent(String.self, forKey: .eventType)
            ?? container.decode(String.self, forKey: .kind)
        conversation_version = try container.decodeIfPresent(Int.self, forKey: .conversationVersion)
    }
}

struct BotMutationAcknowledgement: Decodable, Sendable {
    let attachment_paths: [String]?

    private enum CodingKeys: String, CodingKey {
        case attachment_paths
    }

    init(attachment_paths: [String]? = nil) {
        self.attachment_paths = attachment_paths
    }

    init(from decoder: any Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        attachment_paths = try? container?.decodeIfPresent([String].self, forKey: .attachment_paths)
    }
}

enum BotAvailability: Equatable {
    case loading
    case available
    case offline
    case unsupported
    case unavailable
}

enum BotEventHandling: Equatable {
    case ignored
    case refresh
    case resync
}
