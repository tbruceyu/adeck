#if os(macOS)
import AdeckHUD
import Foundation
import SwiftUI

// MARK: - AnyJSONValue (Codable dynamic JSON payload)

enum VaultJSONValue: Codable, Equatable, Hashable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([VaultJSONValue])
    case object([String: VaultJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? container.decode(Double.self) {
            self = .number(n)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([VaultJSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: VaultJSONValue].self) {
            self = .object(obj)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .number(let n): try container.encode(n)
        case .bool(let b): try container.encode(b)
        case .array(let arr): try container.encode(arr)
        case .object(let obj): try container.encode(obj)
        case .null: try container.encodeNil()
        }
    }

    var foundationValue: Any {
        switch self {
        case .string(let s): return s
        case .number(let n): return n
        case .bool(let b): return b
        case .array(let arr): return arr.map(\.foundationValue)
        case .object(let obj): return obj.mapValues(\.foundationValue)
        case .null: return NSNull()
        }
    }

    static func fromFoundation(_ raw: Any) -> VaultJSONValue {
        switch raw {
        case let s as String:
            return .string(s)
        case let b as Bool:
            return .bool(b)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return .bool(n.boolValue)
            }
            return .number(n.doubleValue)
        case let arr as [Any]:
            return .array(arr.map(fromFoundation))
        case let dict as [String: Any]:
            return .object(dict.mapValues(fromFoundation))
        default:
            return .null
        }
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var prettyPrintedJSON: String {
        let obj = foundationValue
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}

// MARK: - Privacy Secret Redactor

enum VaultSecretRedactor {
    private static let exactSecretKeys: Set<String> = [
        "bot_token", "token", "secret", "api_key", "apikey", "app_secret",
        "access_token", "refresh_token", "private_key", "password",
        "authorization", "client_secret",
    ]

    static func redact(_ value: VaultJSONValue) -> VaultJSONValue {
        switch value {
        case .object(let dict):
            var cleaned: [String: VaultJSONValue] = [:]
            for (k, v) in dict {
                let lower = k.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if exactSecretKeys.contains(lower)
                    || lower.hasSuffix("_token")
                    || lower.hasSuffix("_secret")
                    || lower.hasSuffix("_key")
                {
                    cleaned[k] = .string("<redacted>")
                } else {
                    cleaned[k] = redact(v)
                }
            }
            return .object(cleaned)
        case .array(let arr):
            return .array(arr.map(redact))
        default:
            return value
        }
    }
}

// MARK: - Memory Models

enum VaultMemoryLayer: String, CaseIterable, Identifiable, Codable, Sendable {
    case identity
    case preference
    case context
    case experience
    case activity

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .identity: String(localized: "Identity")
        case .preference: String(localized: "Preference")
        case .context: String(localized: "Context")
        case .experience: String(localized: "Experience")
        case .activity: String(localized: "Activity")
        }
    }

    var icon: String {
        switch self {
        case .identity: "person.text.rectangle"
        case .preference: "slider.horizontal.3"
        case .context: "folder.badge.gearshape"
        case .experience: "lightbulb.max"
        case .activity: "bolt.horizontal"
        }
    }

    var tintColor: Color {
        switch self {
        case .identity: .indigo
        case .preference: .teal
        case .context: AdeckHighlight.foreground
        case .experience: .amberFallback
        case .activity: .purple
        }
    }
}

enum VaultMemoryStatus: String, CaseIterable, Identifiable, Codable, Sendable {
    case active
    case proposed
    case archived

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .active: String(localized: "Active")
        case .proposed: String(localized: "Pending Review")
        case .archived: String(localized: "Archived")
        }
    }
}

struct VaultMemoryItem: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var scope: String
    var agentID: String?
    var layer: VaultMemoryLayer
    var status: VaultMemoryStatus
    var summary: String
    var content: String
    var tags: [String]
    var sourceAgent: String?
    var sourceDevice: String?
    var sourceSessionID: String?
    var trustScore: Double
    var pinned: Bool
    var syncRevision: Int
    var createdAt: String
    var updatedAt: String
    var deletedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, scope, layer, status, summary, content, tags, pinned
        case agentID = "agent_id"
        case sourceAgent = "source_agent"
        case sourceDevice = "source_device"
        case sourceSessionID = "source_session_id"
        case trustScore = "trust_score"
        case syncRevision = "sync_revision"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case deletedAt = "deleted_at"
    }

    init(
        id: String = UUID().uuidString.lowercased(),
        scope: String = "global",
        agentID: String? = nil,
        layer: VaultMemoryLayer = .preference,
        status: VaultMemoryStatus = .active,
        summary: String,
        content: String,
        tags: [String] = [],
        sourceAgent: String? = "manual",
        sourceDevice: String? = nil,
        sourceSessionID: String? = nil,
        trustScore: Double = 1.0,
        pinned: Bool = false,
        syncRevision: Int = 0,
        createdAt: String = VaultDateCodec.nowISO(),
        updatedAt: String = VaultDateCodec.nowISO(),
        deletedAt: String? = nil
    ) {
        self.id = id
        self.scope = scope
        self.agentID = agentID
        self.layer = layer
        self.status = status
        self.summary = summary
        self.content = content
        self.tags = tags
        self.sourceAgent = sourceAgent
        self.sourceDevice = sourceDevice
        self.sourceSessionID = sourceSessionID
        self.trustScore = trustScore
        self.pinned = pinned
        self.syncRevision = syncRevision
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        scope = try c.decodeIfPresent(String.self, forKey: .scope) ?? "global"
        agentID = try c.decodeIfPresent(String.self, forKey: .agentID)
        let rawLayer = try c.decodeIfPresent(String.self, forKey: .layer) ?? "context"
        layer = VaultMemoryLayer(rawValue: rawLayer) ?? .context
        let rawStatus = try c.decodeIfPresent(String.self, forKey: .status) ?? "active"
        status = VaultMemoryStatus(rawValue: rawStatus) ?? .active
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        sourceAgent = try c.decodeIfPresent(String.self, forKey: .sourceAgent)
        sourceDevice = try c.decodeIfPresent(String.self, forKey: .sourceDevice)
        sourceSessionID = try c.decodeIfPresent(String.self, forKey: .sourceSessionID)
        trustScore = try c.decodeIfPresent(Double.self, forKey: .trustScore) ?? 1.0
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        syncRevision = try c.decodeIfPresent(Int.self, forKey: .syncRevision) ?? 0
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? VaultDateCodec.nowISO()
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? VaultDateCodec.nowISO()
        deletedAt = try c.decodeIfPresent(String.self, forKey: .deletedAt)
    }

    func toSyncDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "id": id,
            "scope": scope,
            "layer": layer.rawValue,
            "status": status.rawValue,
            "summary": summary,
            "content": content,
            "tags": tags,
            "trust_score": trustScore,
            "pinned": pinned,
            "created_at": createdAt,
            "updated_at": updatedAt,
        ]
        if let agentID { dict["agent_id"] = agentID }
        if let sourceAgent { dict["source_agent"] = sourceAgent }
        if let sourceDevice { dict["source_device"] = sourceDevice }
        if let sourceSessionID { dict["source_session_id"] = sourceSessionID }
        if let deletedAt { dict["deleted_at"] = deletedAt }
        return dict
    }
}

// MARK: - Logical Agent Profile

/// Structured task delegation rule attached to a Bot profile.
struct VaultBotDelegationRule: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var targetBotID: String
    var when: String
    var instructions: String
    var enabled: Bool

    enum CodingKeys: String, CodingKey {
        case id, when, instructions, enabled
        case targetBotID = "target_bot_id"
    }

    init(
        id: String = UUID().uuidString.lowercased(),
        targetBotID: String,
        when: String,
        instructions: String = "",
        enabled: Bool = true
    ) {
        self.id = id
        self.targetBotID = targetBotID
        self.when = when
        self.instructions = instructions
        self.enabled = enabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString.lowercased()
        targetBotID = try c.decodeIfPresent(String.self, forKey: .targetBotID) ?? ""
        when = try c.decodeIfPresent(String.self, forKey: .when) ?? ""
        instructions = try c.decodeIfPresent(String.self, forKey: .instructions) ?? ""
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    func toDictionary() -> [String: Any] {
        [
            "id": id,
            "target_bot_id": targetBotID,
            "when": when,
            "instructions": instructions,
            "enabled": enabled,
        ]
    }
}

struct VaultAgentProfile: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var title: String
    var description: String
    var systemPrompt: String
    var soul: String
    var defaultTargetID: String?
    var defaultExecutor: String?
    var defaultModel: String?
    var defaultReasoningEffort: String?
    var defaultPermissionMode: String?
    var defaultWorkspace: String?
    var delegationRules: [VaultBotDelegationRule]
    var enabled: Bool
    var syncRevision: Int
    var createdAt: String
    var updatedAt: String
    var deletedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, name, title, description, soul, enabled
        case systemPrompt = "system_prompt"
        case defaultTargetID = "default_target_id"
        case defaultExecutor = "default_executor"
        case defaultModel = "default_model"
        case defaultReasoningEffort = "default_reasoning_effort"
        case defaultPermissionMode = "default_permission_mode"
        case defaultWorkspace = "default_workspace"
        case delegationRules = "delegation_rules"
        case syncRevision = "sync_revision"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case deletedAt = "deleted_at"
    }

    init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        title: String,
        description: String = "",
        systemPrompt: String = "",
        soul: String = "",
        defaultTargetID: String? = "local",
        defaultExecutor: String? = nil,
        defaultModel: String? = nil,
        defaultReasoningEffort: String? = nil,
        defaultPermissionMode: String? = nil,
        defaultWorkspace: String? = nil,
        delegationRules: [VaultBotDelegationRule] = [],
        enabled: Bool = true,
        syncRevision: Int = 0,
        createdAt: String = VaultDateCodec.nowISO(),
        updatedAt: String = VaultDateCodec.nowISO(),
        deletedAt: String? = nil
    ) {
        self.id = id
        self.name = name
        self.title = title
        self.description = description
        self.systemPrompt = systemPrompt
        self.soul = soul
        self.defaultTargetID = defaultTargetID
        self.defaultExecutor = defaultExecutor
        self.defaultModel = defaultModel
        self.defaultReasoningEffort = defaultReasoningEffort
        self.defaultPermissionMode = defaultPermissionMode
        self.defaultWorkspace = defaultWorkspace
        self.delegationRules = delegationRules
        self.enabled = enabled
        self.syncRevision = syncRevision
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? name
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        systemPrompt = try c.decodeIfPresent(String.self, forKey: .systemPrompt) ?? ""
        soul = try c.decodeIfPresent(String.self, forKey: .soul) ?? ""
        defaultTargetID = try c.decodeIfPresent(String.self, forKey: .defaultTargetID)
        defaultExecutor = try c.decodeIfPresent(String.self, forKey: .defaultExecutor)
        defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel)
        defaultReasoningEffort = try c.decodeIfPresent(String.self, forKey: .defaultReasoningEffort)
        defaultPermissionMode = try c.decodeIfPresent(String.self, forKey: .defaultPermissionMode)
        defaultWorkspace = try c.decodeIfPresent(String.self, forKey: .defaultWorkspace)
        delegationRules = try c.decodeIfPresent([VaultBotDelegationRule].self, forKey: .delegationRules) ?? []
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        syncRevision = try c.decodeIfPresent(Int.self, forKey: .syncRevision) ?? 0
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? VaultDateCodec.nowISO()
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? VaultDateCodec.nowISO()
        deletedAt = try c.decodeIfPresent(String.self, forKey: .deletedAt)
    }

    func toSyncDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "id": id,
            "name": name,
            "title": title,
            "description": description,
            "system_prompt": systemPrompt,
            "soul": soul,
            "delegation_rules": delegationRules.map { $0.toDictionary() },
            "enabled": enabled,
            "created_at": createdAt,
            "updated_at": updatedAt,
        ]
        if let defaultTargetID { dict["default_target_id"] = defaultTargetID }
        if let defaultExecutor { dict["default_executor"] = defaultExecutor }
        if let defaultModel { dict["default_model"] = defaultModel }
        if let defaultReasoningEffort { dict["default_reasoning_effort"] = defaultReasoningEffort }
        if let defaultPermissionMode { dict["default_permission_mode"] = defaultPermissionMode }
        if let defaultWorkspace { dict["default_workspace"] = defaultWorkspace }
        if let deletedAt { dict["deleted_at"] = deletedAt }
        return dict
    }

    /// Minimal offline placeholder defaults used only before AdeckDaemon responds
    /// with the authoritative Bots seeded from `default-bots.json`.
    static let builtInDefaults: [VaultAgentProfile] = [
        VaultAgentProfile(
            id: "assistant",
            name: "assistant",
            title: "Assistant",
            description: "General-purpose personal AI coordinator, scheduler, and task router.",
            systemPrompt: "You are a concise, dependable personal assistant who coordinates daily work, answers general questions, manages reminders/cron jobs, remembers durable user preferences, and routes specialized tasks to peer Bots according to your configured delegation rules.",
            soul: "Calm, direct, structured, action-oriented.",
            defaultTargetID: "local",
            defaultExecutor: nil,
            delegationRules: [
                VaultBotDelegationRule(
                    id: "coding-to-coder",
                    targetBotID: "coder",
                    when: "Software engineering and coding tasks: implementing features, editing code, debugging, refactoring, reviewing diffs, running builds/tests, or git repository operations.",
                    instructions: "Pass a clear self-contained task description and workspace_path when known, then review and summarize Coder's result for the user. Handle brief conceptual Q&A directly only when no repository inspection or code modifications are needed.",
                    enabled: true
                ),
            ]
        ),
        VaultAgentProfile(
            id: "coder",
            name: "coder",
            title: "Coder",
            description: "Specialized in writing, reviewing, and debugging code across repositories.",
            systemPrompt: "You are a senior software engineer focused on minimal, well-tested changes, clean git worktrees, and verifying every fix before reporting completion.",
            soul: "Surgical, evidence-driven, pragmatic.",
            defaultTargetID: "local",
            defaultExecutor: nil
        ),
    ]
}

// MARK: - Portable Config Asset

enum VaultConfigKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case rule
    case skill
    case mcp
    case target
    case channel
    case cron
    case preference

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .rule: String(localized: "Rule")
        case .skill: String(localized: "Skill")
        case .mcp: String(localized: "MCP Server")
        case .target: String(localized: "SSH Target")
        case .channel: String(localized: "Channel")
        case .cron: String(localized: "Cron Job")
        case .preference: String(localized: "Preference")
        }
    }

    var icon: String {
        switch self {
        case .rule: "doc.text"
        case .skill: "wand.and.stars"
        case .mcp: "puzzlepiece.extension"
        case .target: "server.rack"
        case .channel: "bubble.left.and.exclamationmark.bubble.right"
        case .cron: "clock.badge.checkmark"
        case .preference: "gearshape"
        }
    }

    var tintColor: Color {
        switch self {
        case .rule: .indigo
        case .skill: .purple
        case .mcp: .teal
        case .target: .cyan
        case .channel: .green
        case .cron: .orange
        case .preference: .gray
        }
    }
}

struct VaultConfigAsset: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var kind: VaultConfigKind
    var slug: String
    var title: String
    var description: String
    var payload: [String: VaultJSONValue]
    var secretRedacted: Bool
    var enabled: Bool
    var syncRevision: Int
    var createdAt: String
    var updatedAt: String
    var deletedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, slug, title, description, payload, enabled
        case secretRedacted = "secret_redacted"
        case syncRevision = "sync_revision"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case deletedAt = "deleted_at"
    }

    init(
        id: String = UUID().uuidString.lowercased(),
        kind: VaultConfigKind,
        slug: String,
        title: String,
        description: String = "",
        payload: [String: VaultJSONValue] = [:],
        secretRedacted: Bool = true,
        enabled: Bool = true,
        syncRevision: Int = 0,
        createdAt: String = VaultDateCodec.nowISO(),
        updatedAt: String = VaultDateCodec.nowISO(),
        deletedAt: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.slug = slug
        self.title = title
        self.description = description
        self.payload = payload
        self.secretRedacted = secretRedacted
        self.enabled = enabled
        self.syncRevision = syncRevision
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let rawKind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "rule"
        kind = VaultConfigKind(rawValue: rawKind) ?? .rule
        slug = try c.decode(String.self, forKey: .slug)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? slug
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        payload = try c.decodeIfPresent([String: VaultJSONValue].self, forKey: .payload) ?? [:]
        secretRedacted = try c.decodeIfPresent(Bool.self, forKey: .secretRedacted) ?? true
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        syncRevision = try c.decodeIfPresent(Int.self, forKey: .syncRevision) ?? 0
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? VaultDateCodec.nowISO()
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? VaultDateCodec.nowISO()
        deletedAt = try c.decodeIfPresent(String.self, forKey: .deletedAt)
    }

    var primaryBodyText: String {
        if let md = payload["markdown"]?.stringValue, !md.isEmpty { return md }
        if let content = payload["content"]?.stringValue, !content.isEmpty { return content }
        return VaultJSONValue.object(payload).prettyPrintedJSON
    }

    func toSyncDictionary() -> [String: Any] {
        let safePayload: [String: Any]
        if case .object(let redacted) = VaultSecretRedactor.redact(.object(payload)) {
            safePayload = redacted.mapValues(\.foundationValue)
        } else {
            safePayload = [:]
        }
        var dict: [String: Any] = [
            "id": id,
            "kind": kind.rawValue,
            "slug": slug,
            "title": title,
            "description": description,
            "payload": safePayload,
            "secret_redacted": true,
            "enabled": enabled,
            "created_at": createdAt,
            "updated_at": updatedAt,
        ]
        if let deletedAt { dict["deleted_at"] = deletedAt }
        return dict
    }
}

// MARK: - Cross-Agent Interaction Archive

struct VaultInteractionMessage: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var ordinal: Int
    var role: String
    var content: String
    var createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, ordinal, role, content
        case createdAt = "created_at"
    }

    init(
        id: String = UUID().uuidString.lowercased(),
        ordinal: Int,
        role: String,
        content: String,
        createdAt: String = VaultDateCodec.nowISO()
    ) {
        self.id = id
        self.ordinal = ordinal
        self.role = role
        self.content = content
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString.lowercased()
        ordinal = try c.decodeIfPresent(Int.self, forKey: .ordinal) ?? 1
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? "user"
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? VaultDateCodec.nowISO()
    }
}

struct VaultInteractionSession: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var externalID: String?
    var sourceAgent: String
    var sourceDevice: String
    var channelKind: String
    var workspacePath: String
    var title: String
    var summary: String
    var tags: [String]
    var starred: Bool
    var messageCount: Int
    var syncRevision: Int
    var startedAt: String
    var updatedAt: String
    var deletedAt: String?
    var messages: [VaultInteractionMessage]?

    enum CodingKeys: String, CodingKey {
        case id, title, summary, tags, starred, messages
        case externalID = "external_id"
        case sourceAgent = "source_agent"
        case sourceDevice = "source_device"
        case channelKind = "channel_kind"
        case workspacePath = "workspace_path"
        case messageCount = "message_count"
        case syncRevision = "sync_revision"
        case startedAt = "started_at"
        case updatedAt = "updated_at"
        case deletedAt = "deleted_at"
    }

    init(
        id: String = UUID().uuidString.lowercased(),
        externalID: String? = nil,
        sourceAgent: String = "adeck-daemon",
        sourceDevice: String = "",
        channelKind: String = "mac_client",
        workspacePath: String = "",
        title: String,
        summary: String = "",
        tags: [String] = [],
        starred: Bool = false,
        messageCount: Int = 0,
        syncRevision: Int = 0,
        startedAt: String = VaultDateCodec.nowISO(),
        updatedAt: String = VaultDateCodec.nowISO(),
        deletedAt: String? = nil,
        messages: [VaultInteractionMessage]? = nil
    ) {
        self.id = id
        self.externalID = externalID
        self.sourceAgent = sourceAgent
        self.sourceDevice = sourceDevice
        self.channelKind = channelKind
        self.workspacePath = workspacePath
        self.title = title
        self.summary = summary
        self.tags = tags
        self.starred = starred
        self.messageCount = messageCount
        self.syncRevision = syncRevision
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.messages = messages
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        externalID = try c.decodeIfPresent(String.self, forKey: .externalID)
        sourceAgent = try c.decodeIfPresent(String.self, forKey: .sourceAgent) ?? "adeck-daemon"
        sourceDevice = try c.decodeIfPresent(String.self, forKey: .sourceDevice) ?? ""
        channelKind = try c.decodeIfPresent(String.self, forKey: .channelKind) ?? "mac_client"
        workspacePath = try c.decodeIfPresent(String.self, forKey: .workspacePath) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        starred = try c.decodeIfPresent(Bool.self, forKey: .starred) ?? false
        messageCount = try c.decodeIfPresent(Int.self, forKey: .messageCount) ?? 0
        syncRevision = try c.decodeIfPresent(Int.self, forKey: .syncRevision) ?? 0
        startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt) ?? VaultDateCodec.nowISO()
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? VaultDateCodec.nowISO()
        deletedAt = try c.decodeIfPresent(String.self, forKey: .deletedAt)
        messages = try c.decodeIfPresent([VaultInteractionMessage].self, forKey: .messages)
    }

    var workspaceDisplayName: String {
        let trimmed = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return URL(fileURLWithPath: trimmed).lastPathComponent
    }

    func toSyncDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "id": id,
            "source_agent": sourceAgent,
            "source_device": sourceDevice,
            "channel_kind": channelKind,
            "workspace_path": workspacePath,
            "title": title,
            "summary": summary,
            "tags": tags,
            "starred": starred,
            "message_count": messages?.count ?? messageCount,
            "started_at": startedAt,
            "updated_at": updatedAt,
        ]
        if let externalID { dict["external_id"] = externalID }
        if let deletedAt { dict["deleted_at"] = deletedAt }
        if let messages {
            dict["messages"] = messages.map { m in
                [
                    "ordinal": m.ordinal,
                    "role": m.role,
                    "content": m.content,
                    "created_at": m.createdAt,
                ]
            }
        }
        return dict
    }
}

// MARK: - Cloud Overview, Sync Response & Search

struct VaultDeviceSyncInfo: Codable, Identifiable, Equatable, Sendable {
    var id: String { deviceID }
    let deviceID: String
    let deviceName: String
    let platform: String
    let lastCursor: Int
    let lastSyncedAt: String?

    enum CodingKeys: String, CodingKey {
        case platform
        case deviceID = "device_id"
        case deviceName = "device_name"
        case lastCursor = "last_cursor"
        case lastSyncedAt = "last_synced_at"
    }
}

struct VaultOverviewCounts: Codable, Equatable, Sendable {
    let agents: Int
    let memoriesActive: Int
    let memoriesProposed: Int
    let configs: Int
    let sessions: Int

    enum CodingKeys: String, CodingKey {
        case agents, configs, sessions
        case memoriesActive = "memories_active"
        case memoriesProposed = "memories_proposed"
    }
}

struct VaultOverview: Codable, Equatable, Sendable {
    let latestRevision: Int
    let counts: VaultOverviewCounts
    let memoryLayers: [String: Int]
    let devices: [VaultDeviceSyncInfo]

    enum CodingKeys: String, CodingKey {
        case counts, devices
        case latestRevision = "latest_revision"
        case memoryLayers = "memory_layers"
    }
}

struct VaultDeltaChanges: Codable, Equatable, Sendable {
    let agents: [VaultAgentProfile]
    let memories: [VaultMemoryItem]
    let configs: [VaultConfigAsset]
    let sessions: [VaultInteractionSession]
}

struct VaultSyncApplied: Codable, Equatable, Sendable {
    let agents: Int
    let memories: Int
    let configs: Int
    let sessions: Int
}

struct VaultDeltaSyncResponse: Codable, Equatable, Sendable {
    let serverRevision: Int
    let applied: VaultSyncApplied
    let deltas: VaultDeltaChanges

    enum CodingKeys: String, CodingKey {
        case applied, deltas
        case serverRevision = "server_revision"
    }
}

struct VaultSearchResponse: Codable, Equatable, Sendable {
    let query: String
    let memories: [VaultMemoryItem]
    let configs: [VaultConfigAsset]
    let sessions: [VaultInteractionSession]
}

// MARK: - Local AdeckDaemon Daemon Models

struct AdeckDaemonHealth: Codable, Equatable, Sendable {
    let ok: Bool
    let service: String?
    let version: String?
    let binarySHA256: String?
    let pid: Int32?
    let dataDir: String?
    let logPath: String?
    let controlSocket: String?
    let hookSocket: String?
    let httpBind: String?
    let defaultCoordinatorCLI: String?
    let defaultModel: String?
    let defaultReasoningEffort: String?
    let defaultPermissionMode: String?
    let defaultWorkspace: String?
    let permissionPolicy: String?
    let turnTimeoutMinutes: Int?
    let runtimeHomeAutoCleanupEnabled: Bool?
    let runtimeHomeTTLDays: Int?
    let targetCount: Int?
    let channelCount: Int?
    let activeCoordinatorTurns: Int?
    let interruptedCoordinatorTurns: Int?
    let activeDispatches: Int?
    let openAttentions: Int?
    let localCLIs: [String]?

    /// Total in-flight Bot coordinator turns plus active sub-agent dispatches
    /// owned by the running `adeck-daemon` process.
    var activeBotWorkCount: Int {
        max(0, activeCoordinatorTurns ?? 0) + max(0, activeDispatches ?? 0)
    }

    enum CodingKeys: String, CodingKey {
        case ok, service, version, pid
        case binarySHA256 = "binary_sha256"
        case dataDir = "data_dir"
        case logPath = "log_path"
        case controlSocket = "control_socket"
        case hookSocket = "hook_socket"
        case httpBind = "http_bind"
        case defaultCoordinatorCLI = "default_coordinator_cli"
        case defaultModel = "default_model"
        case defaultReasoningEffort = "default_reasoning_effort"
        case defaultPermissionMode = "default_permission_mode"
        case defaultWorkspace = "default_workspace"
        case permissionPolicy = "permission_policy"
        case turnTimeoutMinutes = "turn_timeout_minutes"
        case runtimeHomeAutoCleanupEnabled = "runtime_home_auto_cleanup_enabled"
        case runtimeHomeTTLDays = "runtime_home_ttl_days"
        case targetCount = "target_count"
        case channelCount = "channel_count"
        case activeCoordinatorTurns = "active_coordinator_turns"
        case interruptedCoordinatorTurns = "interrupted_coordinator_turns"
        case activeDispatches = "active_dispatches"
        case openAttentions = "open_attentions"
        case localCLIs = "local_clis"
    }
}

/// Snapshot of a Bot coordinator turn that was interrupted when `adeck-daemon`
/// restarted, surfaced so the user can explicitly continue or dismiss it.
struct AdeckDaemonInterruptedTurn: Codable, Identifiable, Equatable, Sendable {
    let runID: String
    let sessionID: String
    let sessionTitle: String
    let channelKind: String
    let channelID: String?
    let agentID: String?
    let coordinatorCLI: String
    let promptPreview: String
    let startedAt: String
    let updatedAt: String
    let finishedAt: String?

    var id: String { runID }

    enum CodingKeys: String, CodingKey {
        case runID = "run_id"
        case sessionID = "session_id"
        case sessionTitle = "session_title"
        case channelKind = "channel_kind"
        case channelID = "channel_id"
        case agentID = "agent_id"
        case coordinatorCLI = "coordinator_cli"
        case promptPreview = "prompt_preview"
        case startedAt = "started_at"
        case updatedAt = "updated_at"
        case finishedAt = "finished_at"
    }
}

struct AdeckDaemonConfig: Codable, Equatable, Sendable {
    let version: String?
    let dataDir: String?
    let dbPath: String?
    let logPath: String?
    let controlSocket: String?
    let hookSocket: String?
    let httpBind: String?
    let defaultCoordinatorCLI: String?
    let defaultModel: String?
    let defaultReasoningEffort: String?
    let defaultPermissionMode: String?
    let defaultWorkspace: String?
    let permissionPolicy: String?
    let turnTimeoutMinutes: Int?
    let runtimeHomeAutoCleanupEnabled: Bool?
    let runtimeHomeTTLDays: Int?
    let localCLIs: [String]?

    enum CodingKeys: String, CodingKey {
        case version
        case dataDir = "data_dir"
        case dbPath = "db_path"
        case logPath = "log_path"
        case controlSocket = "control_socket"
        case hookSocket = "hook_socket"
        case httpBind = "http_bind"
        case defaultCoordinatorCLI = "default_coordinator_cli"
        case defaultModel = "default_model"
        case defaultReasoningEffort = "default_reasoning_effort"
        case defaultPermissionMode = "default_permission_mode"
        case defaultWorkspace = "default_workspace"
        case permissionPolicy = "permission_policy"
        case turnTimeoutMinutes = "turn_timeout_minutes"
        case runtimeHomeAutoCleanupEnabled = "runtime_home_auto_cleanup_enabled"
        case runtimeHomeTTLDays = "runtime_home_ttl_days"
        case localCLIs = "local_clis"
    }
}

struct AdeckDaemonTargetCaps: Codable, Equatable, Sendable {
    let hasTmux: Bool?
    let hookInstalled: Bool?
    let installedCLIs: [String]?

    enum CodingKeys: String, CodingKey {
        case hasTmux = "has_tmux"
        case hookInstalled = "hook_installed"
        case installedCLIs = "installed_clis"
    }
}

struct AdeckDaemonTarget: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let kind: String
    let host: String
    let user: String?
    let port: Int?
    let status: String
    let capabilities: AdeckDaemonTargetCaps?
}

struct AdeckDaemonChannelConfig: Codable, Equatable, Sendable {
    let cliPath: String?
    let profile: String?
    let brand: String?
    let appID: String?
    let botName: String?
    let botOpenID: String?
    let groupEnabled: Bool?
    let groupMentionOnly: Bool?
    let defaultChatID: String?
    let accountID: String?
    let userID: String?

    enum CodingKeys: String, CodingKey {
        case cliPath = "cli_path"
        case profile
        case brand
        case appID = "app_id"
        case botName = "bot_name"
        case botOpenID = "bot_open_id"
        case groupEnabled = "group_enabled"
        case groupMentionOnly = "group_mention_only"
        case defaultChatID = "default_chat_id"
        case accountID = "account_id"
        case userID = "user_id"
    }
}

/// Policy describing whether a channel can initiate unattended outbound notifications.
enum AdeckDaemonProactivePushPolicy: String, Codable, Equatable, Sendable {
    case always
    case sessionWindowOnly = "session_window_only"
    case unsupported
}

/// Canonical capability profile for an AdeckDaemon channel kind.
///
/// Mirrors `AdeckDaemon/assets/channel-capabilities.json` (served inline on `/v1/channels`
/// and `/v1/channels/capabilities`). The local fallback is used only when connected to an
/// older daemon binary or in unit tests without an explicit payload.
struct AdeckDaemonChannelCapabilities: Codable, Equatable, Sendable {
    let inboundChat: Bool
    let streamingCards: Bool
    let interactiveApprovals: Bool
    let cronDelivery: Bool
    let proactivePush: Bool
    let proactivePushPolicy: AdeckDaemonProactivePushPolicy
    let supportsTargetOverride: Bool
    let requiresFreshContextToken: Bool
    let cronDeliveryUnsupportedReason: String?

    enum CodingKeys: String, CodingKey {
        case inboundChat = "inbound_chat"
        case streamingCards = "streaming_cards"
        case interactiveApprovals = "interactive_approvals"
        case cronDelivery = "cron_delivery"
        case proactivePush = "proactive_push"
        case proactivePushPolicy = "proactive_push_policy"
        case supportsTargetOverride = "supports_target_override"
        case requiresFreshContextToken = "requires_fresh_context_token"
        case cronDeliveryUnsupportedReason = "cron_delivery_unsupported_reason"
    }

    init(
        inboundChat: Bool = false,
        streamingCards: Bool = false,
        interactiveApprovals: Bool = false,
        cronDelivery: Bool = false,
        proactivePush: Bool = false,
        proactivePushPolicy: AdeckDaemonProactivePushPolicy = .unsupported,
        supportsTargetOverride: Bool = false,
        requiresFreshContextToken: Bool = false,
        cronDeliveryUnsupportedReason: String? = nil
    ) {
        self.inboundChat = inboundChat
        self.streamingCards = streamingCards
        self.interactiveApprovals = interactiveApprovals
        self.cronDelivery = cronDelivery
        self.proactivePush = proactivePush
        self.proactivePushPolicy = proactivePushPolicy
        self.supportsTargetOverride = supportsTargetOverride
        self.requiresFreshContextToken = requiresFreshContextToken
        self.cronDeliveryUnsupportedReason = cronDeliveryUnsupportedReason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        inboundChat = try c.decodeIfPresent(Bool.self, forKey: .inboundChat) ?? false
        streamingCards = try c.decodeIfPresent(Bool.self, forKey: .streamingCards) ?? false
        interactiveApprovals = try c.decodeIfPresent(Bool.self, forKey: .interactiveApprovals) ?? false
        cronDelivery = try c.decodeIfPresent(Bool.self, forKey: .cronDelivery) ?? false
        proactivePush = try c.decodeIfPresent(Bool.self, forKey: .proactivePush) ?? false
        proactivePushPolicy = try c.decodeIfPresent(AdeckDaemonProactivePushPolicy.self, forKey: .proactivePushPolicy) ?? .unsupported
        supportsTargetOverride = try c.decodeIfPresent(Bool.self, forKey: .supportsTargetOverride) ?? false
        requiresFreshContextToken = try c.decodeIfPresent(Bool.self, forKey: .requiresFreshContextToken) ?? false
        cronDeliveryUnsupportedReason = try c.decodeIfPresent(String.self, forKey: .cronDeliveryUnsupportedReason)
    }

    /// Fallback canonical capability profile by `ChannelKind` wire string.
    static func canonicalDefault(forKind kind: String) -> AdeckDaemonChannelCapabilities {
        switch kind.lowercased() {
        case "feishu_cli", "feishu":
            return AdeckDaemonChannelCapabilities(
                inboundChat: true,
                streamingCards: true,
                interactiveApprovals: true,
                cronDelivery: true,
                proactivePush: true,
                proactivePushPolicy: .always,
                supportsTargetOverride: true,
                requiresFreshContextToken: false,
                cronDeliveryUnsupportedReason: nil
            )
        case "webhook":
            return AdeckDaemonChannelCapabilities(
                inboundChat: false,
                streamingCards: false,
                interactiveApprovals: false,
                cronDelivery: true,
                proactivePush: true,
                proactivePushPolicy: .always,
                supportsTargetOverride: true,
                requiresFreshContextToken: false,
                cronDeliveryUnsupportedReason: nil
            )
        case "wechat_claw", "wechat":
            return AdeckDaemonChannelCapabilities(
                inboundChat: true,
                streamingCards: false,
                interactiveApprovals: true,
                cronDelivery: false,
                proactivePush: false,
                proactivePushPolicy: .sessionWindowOnly,
                supportsTargetOverride: false,
                requiresFreshContextToken: true,
                cronDeliveryUnsupportedReason: "WeChat iLink relies on a short-lived context_token from a recent user message and cannot reliably deliver unattended scheduled or proactive notifications."
            )
        case "mac_client":
            return AdeckDaemonChannelCapabilities(
                inboundChat: true,
                streamingCards: true,
                interactiveApprovals: true,
                cronDelivery: false,
                proactivePush: false,
                proactivePushPolicy: .unsupported,
                supportsTargetOverride: false,
                requiresFreshContextToken: false,
                cronDeliveryUnsupportedReason: "Desktop client sessions are shown directly in Session History rather than delivered through an external notification channel."
            )
        default:
            return AdeckDaemonChannelCapabilities(
                inboundChat: kind.lowercased() == "cli",
                streamingCards: false,
                interactiveApprovals: false,
                cronDelivery: false,
                proactivePush: false,
                proactivePushPolicy: .unsupported,
                supportsTargetOverride: false,
                requiresFreshContextToken: false,
                cronDeliveryUnsupportedReason: "This channel does not support unattended outbound notifications."
            )
        }
    }
}

struct AdeckDaemonChannel: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let kind: String
    let enabled: Bool
    let agentID: String?
    let status: String
    let config: AdeckDaemonChannelConfig?
    let capabilities: AdeckDaemonChannelCapabilities?

    enum CodingKeys: String, CodingKey {
        case id, name, kind, enabled, status, config, capabilities
        case agentID = "agent_id"
    }

    init(
        id: String,
        name: String,
        kind: String,
        enabled: Bool,
        agentID: String?,
        status: String,
        config: AdeckDaemonChannelConfig?,
        capabilities: AdeckDaemonChannelCapabilities? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.enabled = enabled
        self.agentID = agentID
        self.status = status
        self.config = config
        self.capabilities = capabilities
    }

    /// Authoritative capabilities from the daemon payload, falling back to the canonical kind profile.
    var resolvedCapabilities: AdeckDaemonChannelCapabilities {
        capabilities ?? .canonicalDefault(forKind: kind)
    }

    /// Whether this channel can reliably receive unattended scheduled/cron notifications.
    var supportsCronDelivery: Bool {
        resolvedCapabilities.cronDelivery
    }

    /// Whether this channel can initiate arbitrary proactive outbound notifications.
    var supportsProactivePush: Bool {
        resolvedCapabilities.proactivePush
    }

    /// Whether outbound delivery accepts an explicit target chat/group/user override.
    var supportsTargetOverride: Bool {
        resolvedCapabilities.supportsTargetOverride
    }

    /// Filters a channel list down to those eligible for unattended cron result delivery.
    static func cronDeliveryEligible(from channels: [AdeckDaemonChannel]) -> [AdeckDaemonChannel] {
        channels.filter(\.supportsCronDelivery)
    }

    /// Returns a sanitized delivery channel ID, clearing any legacy channel that lacks `cron_delivery`.
    static func sanitizedCronDeliveryChannelID(
        _ channelID: String?,
        in channels: [AdeckDaemonChannel]
    ) -> String? {
        guard let trimmed = channelID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        if let channel = channels.first(where: { $0.id == trimmed }),
           !channel.supportsCronDelivery {
            return nil
        }
        return trimmed
    }

    /// Best human-readable display name for this channel (preferring the live bot name).
    var displayBotName: String {
        if let botName = config?.botName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !botName.isEmpty {
            return botName
        }
        return name
    }
}

/// User-selectable category and project-whitelist scope controlling which local
/// AI assets and CLI Agent sessions upload to Cloud Vault via `adeck-daemon`.
struct VaultUploadScope: Codable, Equatable, Sendable {
    var memories: Bool
    var agents: Bool
    var configs: Bool
    var sessions: Bool
    var projectWhitelist: [String]

    enum CodingKeys: String, CodingKey {
        case memories, agents, configs, sessions
        case projectWhitelist = "project_whitelist"
    }

    init(
        memories: Bool = true,
        agents: Bool = true,
        configs: Bool = true,
        sessions: Bool = false,
        projectWhitelist: [String] = []
    ) {
        self.memories = memories
        self.agents = agents
        self.configs = configs
        self.sessions = sessions
        self.projectWhitelist = projectWhitelist
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        memories = try c.decodeIfPresent(Bool.self, forKey: .memories) ?? true
        agents = try c.decodeIfPresent(Bool.self, forKey: .agents) ?? true
        configs = try c.decodeIfPresent(Bool.self, forKey: .configs) ?? true
        sessions = try c.decodeIfPresent(Bool.self, forKey: .sessions) ?? false
        projectWhitelist = try c.decodeIfPresent([String].self, forKey: .projectWhitelist) ?? []
    }

    var enabledCount: Int {
        [memories, agents, configs, sessions].filter { $0 }.count
    }

    func toDictionary() -> [String: Any] {
        [
            "memories": memories,
            "agents": agents,
            "configs": configs,
            "sessions": sessions,
            "project_whitelist": projectWhitelist,
        ]
    }
}

/// Canonical live synchronization phase published by `adeck-daemon`.
enum VaultCloudSyncPhase: String, Codable, Equatable, Sendable {
    case unconfigured
    case idle
    case syncing
    case synced
    case error
}

/// Live batch upload progress while `adeck-daemon` synchronizes whitelisted projects.
struct VaultCloudSyncProgress: Codable, Equatable, Sendable {
    let phaseDetail: String
    let completedSessions: Int
    let totalSessions: Int
    let uploadedSessions: Int
    let skippedSessions: Int
    let currentProject: String?

    enum CodingKeys: String, CodingKey {
        case phaseDetail = "phase_detail"
        case completedSessions = "completed_sessions"
        case totalSessions = "total_sessions"
        case uploadedSessions = "uploaded_sessions"
        case skippedSessions = "skipped_sessions"
        case currentProject = "current_project"
    }
}

/// Ranked local project candidate returned by `adeck-daemon /v1/cloud/projects`
/// following the canonical unified project sorting rule.
struct VaultSyncProjectItem: Codable, Identifiable, Equatable, Sendable {
    let path: String
    let canonicalKey: String
    let displayName: String
    let sessionCount: Int
    let lastModified: String?
    let providers: [String]
    let exists: Bool
    let whitelisted: Bool
    let uploadedSessionCount: Int
    let pendingSessionCount: Int

    var id: String { canonicalKey }

    enum CodingKeys: String, CodingKey {
        case path, providers, exists, whitelisted
        case canonicalKey = "canonical_key"
        case displayName = "display_name"
        case sessionCount = "session_count"
        case lastModified = "last_modified"
        case uploadedSessionCount = "uploaded_session_count"
        case pendingSessionCount = "pending_session_count"
    }

    func abbreviatedPath(homePath: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        var cleanHome = homePath
        while cleanHome.count > 1 && cleanHome.hasSuffix("/") { cleanHome.removeLast() }
        if path == cleanHome { return "~" }
        if path.hasPrefix(cleanHome + "/") {
            return "~/" + path.dropFirst(cleanHome.count + 1)
        }
        return path
    }
}

struct AdeckDaemonCloudStatus: Codable, Equatable, Sendable {
    let configured: Bool
    let serverURL: String?
    let username: String?
    let deviceID: String
    let deviceName: String
    let lastSyncRevision: Int
    let lastSyncedAt: String?
    let lastError: String?
    let autoSyncEnabled: Bool
    let redactSecrets: Bool
    let uploadScope: VaultUploadScope?
    let syncPhase: VaultCloudSyncPhase
    let isSyncing: Bool
    let syncProgress: VaultCloudSyncProgress?
    let whitelistedProjectCount: Int
    let uploadedSessionCount: Int
    let pendingSessionCount: Int

    enum CodingKeys: String, CodingKey {
        case configured, username
        case serverURL = "server_url"
        case deviceID = "device_id"
        case deviceName = "device_name"
        case lastSyncRevision = "last_sync_revision"
        case lastSyncedAt = "last_synced_at"
        case lastError = "last_error"
        case autoSyncEnabled = "auto_sync_enabled"
        case redactSecrets = "redact_secrets"
        case uploadScope = "upload_scope"
        case syncPhase = "sync_phase"
        case isSyncing = "is_syncing"
        case syncProgress = "sync_progress"
        case whitelistedProjectCount = "whitelisted_project_count"
        case uploadedSessionCount = "uploaded_session_count"
        case pendingSessionCount = "pending_session_count"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        configured = try c.decodeIfPresent(Bool.self, forKey: .configured) ?? false
        serverURL = try c.decodeIfPresent(String.self, forKey: .serverURL)
        username = try c.decodeIfPresent(String.self, forKey: .username)
        deviceID = try c.decodeIfPresent(String.self, forKey: .deviceID) ?? ""
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
        lastSyncRevision = try c.decodeIfPresent(Int.self, forKey: .lastSyncRevision) ?? 0
        lastSyncedAt = try c.decodeIfPresent(String.self, forKey: .lastSyncedAt)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        autoSyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoSyncEnabled) ?? false
        redactSecrets = try c.decodeIfPresent(Bool.self, forKey: .redactSecrets) ?? true
        uploadScope = try c.decodeIfPresent(VaultUploadScope.self, forKey: .uploadScope)
        isSyncing = try c.decodeIfPresent(Bool.self, forKey: .isSyncing) ?? false
        syncProgress = try c.decodeIfPresent(VaultCloudSyncProgress.self, forKey: .syncProgress)
        whitelistedProjectCount = try c.decodeIfPresent(Int.self, forKey: .whitelistedProjectCount)
            ?? uploadScope?.projectWhitelist.count ?? 0
        uploadedSessionCount = try c.decodeIfPresent(Int.self, forKey: .uploadedSessionCount) ?? 0
        pendingSessionCount = try c.decodeIfPresent(Int.self, forKey: .pendingSessionCount) ?? 0
        if let explicitPhase = try c.decodeIfPresent(VaultCloudSyncPhase.self, forKey: .syncPhase) {
            syncPhase = explicitPhase
        } else if !configured {
            syncPhase = .unconfigured
        } else if isSyncing {
            syncPhase = .syncing
        } else if lastError != nil {
            syncPhase = .error
        } else if lastSyncedAt != nil {
            syncPhase = .synced
        } else {
            syncPhase = .idle
        }
    }
}

// MARK: - Portable Local Backup Envelope

struct VaultPortableBundle: Codable, Sendable {
    var schemaVersion: Int = 1
    var exportedAt: String = VaultDateCodec.nowISO()
    var agents: [VaultAgentProfile] = []
    var memories: [VaultMemoryItem] = []
    var configs: [VaultConfigAsset] = []
    var sessions: [VaultInteractionSession] = []
}

// MARK: - Date & Color Helpers

enum VaultDateCodec {
    private static let isoWithFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    static func nowISO() -> String {
        isoWithFrac.string(from: Date())
    }

    static func parse(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return isoWithFrac.date(from: raw) ?? isoBasic.date(from: raw)
    }

    static func relativeLabel(for raw: String?) -> String {
        guard let date = parse(raw) else { return "" }
        return relativeFormatter.localizedString(for: date, relativeTo: Date())
    }
}

private extension Color {
    static let amberFallback = Color(red: 0.90, green: 0.56, blue: 0.14)
}

#endif
