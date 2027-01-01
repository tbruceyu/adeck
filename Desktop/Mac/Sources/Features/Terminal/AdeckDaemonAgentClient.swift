import AdeckCore
import Darwin
import Foundation
import OSLog

/// Loopback TCP/IP client for AdeckDaemon's `/v1/agent-core/*` service.
///
/// AdeckDaemon is the single source of truth for all Agent manifest, protocol,
/// transcript, tool-use, diff, subagent, signal, model-catalog, launch-flag,
/// and streaming decode operations on macOS.
///
/// Concurrency & payload guarantees:
/// - Communicates strictly over authenticated loopback TCP/IP (`127.0.0.1:<port>`)
///   with a shared keep-alive `URLSession` connection pool (`httpMaximumConnectionsPerHost = 12`).
/// - Bounds outbound concurrency via an async permit pool (`maxConcurrentRequests = 8`).
/// - Coalesces concurrent identical in-flight requests (`inFlightRequests`) with
///   per-waiter cancellation isolation.
/// - Sends minimal-payload field selectors (`fields`), pagination/windowing (`limit`,
///   `offset`, `tail`, `since_secs`), batch queries (`/sessions/batch`, `/subagents/batch`),
///   and `ETag`/`if_none_match` validation against a bounded client-side LRU cache.
actor AdeckDaemonAgentClient {
    static let shared = AdeckDaemonAgentClient()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "AdeckDaemonAgentClient"
    )

    // MARK: - Canonical Wire Models (Shared with Rust `adeck-agent-core`)

    struct RawTokenUsage: Decodable, Sendable {
        let inputTokens: UInt64
        let outputTokens: UInt64
        let cachedInputTokens: UInt64
        let cacheWriteTokens: UInt64
        let reasoningTokens: UInt64
        let lastTurnInputTokens: UInt64
        let lastTurnCachedInputTokens: UInt64
        let contextWindow: UInt64?
        let model: String?
        let callCount: UInt64
        let reportsCache: Bool

        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case cachedInputTokens = "cached_input_tokens"
            case cacheWriteTokens = "cache_write_tokens"
            case reasoningTokens = "reasoning_tokens"
            case lastTurnInputTokens = "last_turn_input_tokens"
            case lastTurnCachedInputTokens = "last_turn_cached_input_tokens"
            case contextWindow = "context_window"
            case model
            case callCount = "call_count"
            case reportsCache = "reports_cache"
        }

        func toAgentTokenUsage() -> AgentTokenUsage {
            AgentTokenUsage(
                inputTokens: inputTokens,
                outputTokens: outputTokens,
                cachedInputTokens: cachedInputTokens,
                cacheWriteTokens: cacheWriteTokens,
                lastTurnInputTokens: lastTurnInputTokens,
                lastTurnCachedInputTokens: lastTurnCachedInputTokens,
                contextWindowLimit: contextWindow,
                model: model,
                reportsCache: reportsCache,
                callCount: callCount
            )
        }
    }

    struct RawUsageTurn: Decodable, Sendable {
        let timestampSecs: Double
        let model: String?
        let inputTokens: UInt64
        let outputTokens: UInt64
        let cacheReadTokens: UInt64
        let cacheWriteTokens: UInt64
        let callCount: UInt64
        let reportsCache: Bool

        enum CodingKeys: String, CodingKey {
            case timestampSecs = "timestamp_secs"
            case model
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case cacheReadTokens = "cache_read_tokens"
            case cacheWriteTokens = "cache_write_tokens"
            case callCount = "call_count"
            case reportsCache = "reports_cache"
        }

        func toTokenUsageTurn() -> TokenUsageTurn {
            TokenUsageTurn(
                timestamp: Date(timeIntervalSince1970: timestampSecs),
                model: model,
                inputTokens: inputTokens,
                outputTokens: outputTokens,
                cacheReadTokens: cacheReadTokens,
                cacheWriteTokens: cacheWriteTokens,
                callCount: callCount,
                reportsCache: reportsCache
            )
        }
    }

    struct RawTranscriptAttachment: Decodable, Equatable, Sendable {
        let ordinal: Int
        let kind: String
        let mediaKind: String
        let path: String?
        let mimeType: String?
        let dataBase64: String?

        enum CodingKeys: String, CodingKey {
            case ordinal, kind, path
            case mediaKind = "media_kind"
            case mimeType = "mime_type"
            case dataBase64 = "data_base64"
        }

        init(
            ordinal: Int,
            kind: String,
            mediaKind: String = "image",
            path: String? = nil,
            mimeType: String? = nil,
            dataBase64: String? = nil
        ) {
            self.ordinal = ordinal
            self.kind = kind
            self.mediaKind = mediaKind
            self.path = path
            self.mimeType = mimeType
            self.dataBase64 = dataBase64
        }
    }

    struct RawTurnTiming: Decodable, Equatable, Sendable {
        let turnId: String
        let startedAtSecs: Double?
        let endedAtSecs: Double?
        let durationSecs: Double?

        enum CodingKeys: String, CodingKey {
            case turnId = "turn_id"
            case startedAtSecs = "started_at_secs"
            case endedAtSecs = "ended_at_secs"
            case durationSecs = "duration_secs"
        }

        func toAgentTurnTiming() -> AgentTurnTiming {
            AgentTurnTiming(
                turnID: turnId,
                startedAt: startedAtSecs.map { Date(timeIntervalSince1970: $0) },
                endedAt: endedAtSecs.map { Date(timeIntervalSince1970: $0) },
                duration: durationSecs
            )
        }
    }

    struct CanonicalTranscriptMessage: Decodable, Equatable, Sendable {
        let id: String
        let role: String
        let text: String
        let turnId: String?
        let timestampSecs: Double?
        let attachments: [RawTranscriptAttachment]

        enum CodingKeys: String, CodingKey {
            case id, role, text, attachments
            case turnId = "turn_id"
            case timestampSecs = "timestamp_secs"
        }

        init(
            id: String,
            role: String,
            text: String,
            turnId: String? = nil,
            timestampSecs: Double? = nil,
            attachments: [RawTranscriptAttachment] = []
        ) {
            self.id = id
            self.role = role
            self.text = text
            self.turnId = turnId
            self.timestampSecs = timestampSecs
            self.attachments = attachments
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            role = try c.decode(String.self, forKey: .role)
            text = try c.decode(String.self, forKey: .text)
            turnId = try c.decodeIfPresent(String.self, forKey: .turnId)
            timestampSecs = try c.decodeIfPresent(Double.self, forKey: .timestampSecs)
            attachments = try c.decodeIfPresent([RawTranscriptAttachment].self, forKey: .attachments) ?? []
        }
    }

    struct RawBotTokenUsageSpan: Decodable, Equatable, Sendable {
        let startedAtSecs: Double?
        let endedAtSecs: Double?

        enum CodingKeys: String, CodingKey {
            case startedAtSecs = "started_at_secs"
            case endedAtSecs = "ended_at_secs"
        }
    }

    struct RawBotTokenUsageSession: Decodable, Sendable {
        let sessionId: String
        let title: String
        let workspace: String
        let botId: String?
        let botName: String?
        let executorId: String?
        let underlyingCliSessionId: String?
        let lastModifiedSecs: Double
        let turns: [RawUsageTurn]
        let turnSpans: [RawBotTokenUsageSpan]

        enum CodingKeys: String, CodingKey {
            case sessionId = "session_id"
            case title, workspace
            case botId = "bot_id"
            case botName = "bot_name"
            case executorId = "executor_id"
            case underlyingCliSessionId = "underlying_cli_session_id"
            case lastModifiedSecs = "last_modified_secs"
            case turns
            case turnSpans = "turn_spans"
        }
    }

    struct RawCatalogSessionRecord: Decodable, Equatable, Sendable {
        let provider: String
        let sessionId: String
        let title: String
        let titleIsSummary: Bool
        let transcriptPath: String
        let workspacePath: String
        let lastModifiedSecs: Double

        enum CodingKeys: String, CodingKey {
            case provider
            case sessionId = "session_id"
            case title
            case titleIsSummary = "title_is_summary"
            case transcriptPath = "transcript_path"
            case workspacePath = "workspace_path"
            case lastModifiedSecs = "last_modified_secs"
        }
    }

    struct RawChecklistStep: Decodable, Sendable {
        let id: String?
        let title: String
        let activeForm: String?
        let status: String
        let priority: String?

        enum CodingKeys: String, CodingKey {
            case id, title, status, priority
            case activeForm = "active_form"
        }

        func toStep(index: Int) -> AgentChecklistStep {
            let parsedStatus = AgentChecklistStepStatus(rawValue: status) ?? .pending
            let stableID = (id?.isEmpty == false) ? "step-\(id!)" : "step-\(index)-\(title)"
            return AgentChecklistStep(
                id: stableID,
                rawID: id,
                title: title,
                activeForm: activeForm,
                status: parsedStatus,
                priority: priority
            )
        }
    }

    struct RawSessionChecklist: Decodable, Sendable {
        let steps: [RawChecklistStep]
        let explanation: String?
        let sourceTool: String?
        let turnId: String?
        let updatedAtSecs: Double?

        enum CodingKeys: String, CodingKey {
            case steps, explanation
            case sourceTool = "source_tool"
            case turnId = "turn_id"
            case updatedAtSecs = "updated_at_secs"
        }

        func toChecklist() -> AgentSessionChecklist? {
            let mapped = steps.enumerated().map { $0.element.toStep(index: $0.offset) }
            guard !mapped.isEmpty else { return nil }
            return AgentSessionChecklist(
                steps: mapped,
                explanation: explanation,
                sourceTool: sourceTool,
                turnID: turnId,
                updatedAt: updatedAtSecs.map { Date(timeIntervalSince1970: $0) }
            )
        }
    }

    struct RawChecklistToolMeta: Decodable, Sendable {
        let kind: String
        let completed: Int
        let total: Int
        let activeTitle: String?
        let taskId: String?
        let status: String?

        enum CodingKeys: String, CodingKey {
            case kind, completed, total, status
            case activeTitle = "active_title"
            case taskId = "task_id"
        }

        func toMeta() -> AgentChecklistToolMeta {
            AgentChecklistToolMeta(
                kind: kind,
                completed: completed,
                total: total,
                activeTitle: activeTitle,
                taskID: taskId,
                status: status.flatMap { AgentChecklistStepStatus(rawValue: $0) }
            )
        }
    }

    struct RawToolUseRecord: Decodable, Sendable {
        let id: String
        let name: String
        let input: String
        let output: String?
        let hasOutput: Bool
        let status: String
        let turnId: String?
        let timestampSecs: Double?
        let checklistMeta: RawChecklistToolMeta?

        enum CodingKeys: String, CodingKey {
            case id, name, input, output, status
            case hasOutput = "has_output"
            case turnId = "turn_id"
            case timestampSecs = "timestamp_secs"
            case checklistMeta = "checklist_meta"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decode(String.self, forKey: .name)
            input = try c.decode(String.self, forKey: .input)
            output = try c.decodeIfPresent(String.self, forKey: .output)
            hasOutput = try c.decodeIfPresent(Bool.self, forKey: .hasOutput)
                ?? !(output?.isEmpty ?? true)
            status = try c.decode(String.self, forKey: .status)
            turnId = try c.decodeIfPresent(String.self, forKey: .turnId)
            timestampSecs = try c.decodeIfPresent(Double.self, forKey: .timestampSecs)
            checklistMeta = try c.decodeIfPresent(RawChecklistToolMeta.self, forKey: .checklistMeta)
        }

        func toAgentToolUse() -> AgentToolUse {
            let parsedStatus: AgentToolUse.Status
            switch status {
            case "failed": parsedStatus = .failed
            case "running": parsedStatus = .running
            default: parsedStatus = .completed
            }
            return AgentToolUse(
                id: id,
                name: name,
                input: input,
                output: output,
                hasOutput: hasOutput,
                status: parsedStatus,
                turnID: turnId,
                timestamp: timestampSecs.map { Date(timeIntervalSince1970: $0) },
                checklistMeta: checklistMeta?.toMeta()
            )
        }
    }

    struct RawCodeDiffRecord: Decodable, Sendable {
        let id: String
        let toolName: String
        let filePath: String
        let patch: String
        let additions: Int
        let deletions: Int
        let turnId: String?
        let timestampSecs: Double?

        enum CodingKeys: String, CodingKey {
            case id
            case toolName = "tool_name"
            case filePath = "file_path"
            case patch, additions, deletions
            case turnId = "turn_id"
            case timestampSecs = "timestamp_secs"
        }

        func toAgentCodeDiff() -> AgentCodeDiff {
            AgentCodeDiff(
                id: id,
                toolName: toolName,
                filePath: filePath,
                patch: patch,
                additions: additions,
                deletions: deletions,
                turnID: turnId,
                timestamp: timestampSecs.map { Date(timeIntervalSince1970: $0) }
            )
        }
    }

    struct RawCursorContextUsage: Decodable, Sendable {
        let usedTokens: UInt64
        let windowLimit: UInt64
        let lastUsedModel: String?

        enum CodingKeys: String, CodingKey {
            case usedTokens = "used_tokens"
            case windowLimit = "window_limit"
            case lastUsedModel = "last_used_model"
        }
    }

    struct RawCodexRolloutSubagentMeta: Decodable, Sendable {
        let threadId: String
        let parentThreadId: String
        let depth: Int
        let agentRole: String?
        let agentNickname: String?

        enum CodingKeys: String, CodingKey {
            case threadId = "thread_id"
            case parentThreadId = "parent_thread_id"
            case depth
            case agentRole = "agent_role"
            case agentNickname = "agent_nickname"
        }
    }

    struct RawClaudeSubagentMeta: Decodable, Sendable {
        let agentType: String?
        let name: String?
        let description: String?
        let parentAgentId: String?
        let spawnDepth: Int?
        let finished: Bool
        let stoppedByUser: Bool

        enum CodingKeys: String, CodingKey {
            case agentType = "agent_type"
            case name, description
            case parentAgentId = "parent_agent_id"
            case spawnDepth = "spawn_depth"
            case finished
            case stoppedByUser = "stopped_by_user"
        }
    }

    struct RawClaudeSubagentStats: Decodable, Sendable {
        let firstTimestampSecs: Double?
        let lastTimestampSecs: Double?
        let inputTokens: UInt64
        let outputTokens: UInt64
        let firstPrompt: String?
        let firstPromptPrefix: String?
        let latestToolActivity: String?
        let sawEndTurn: Bool

        enum CodingKeys: String, CodingKey {
            case firstTimestampSecs = "first_timestamp_secs"
            case lastTimestampSecs = "last_timestamp_secs"
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case firstPrompt = "first_prompt"
            case firstPromptPrefix = "first_prompt_prefix"
            case latestToolActivity = "latest_tool_activity"
            case sawEndTurn = "saw_end_turn"
        }
    }

    struct RawCodexRolloutStats: Decodable, Sendable {
        let firstTimestampSecs: Double?
        let lastTimestampSecs: Double?
        let endedAtSecs: Double?
        let inputTokens: UInt64
        let outputTokens: UInt64
        let firstPrompt: String?
        let firstPromptPrefix: String?
        let latestToolActivity: String?
        let latestTurnStarted: Bool
        let terminalStatus: String?

        enum CodingKeys: String, CodingKey {
            case firstTimestampSecs = "first_timestamp_secs"
            case lastTimestampSecs = "last_timestamp_secs"
            case endedAtSecs = "ended_at_secs"
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case firstPrompt = "first_prompt"
            case firstPromptPrefix = "first_prompt_prefix"
            case latestToolActivity = "latest_tool_activity"
            case latestTurnStarted = "latest_turn_started"
            case terminalStatus = "terminal_status"
        }
    }

    struct RawCursorParentTaskCall: Decodable, Sendable {
        let subagentType: String?
        let description: String?
        let promptPrefix: String

        enum CodingKeys: String, CodingKey {
            case subagentType = "subagent_type"
            case description
            case promptPrefix = "prompt_prefix"
        }
    }

    struct RawCursorSubagentStats: Decodable, Sendable {
        let parsedStartSecs: Double?
        let queryPrefix: String
        let firstPromptLine: String?
        let latestToolActivity: String?
        let turnEndedStatus: String?

        enum CodingKeys: String, CodingKey {
            case parsedStartSecs = "parsed_start_secs"
            case queryPrefix = "query_prefix"
            case firstPromptLine = "first_prompt_line"
            case latestToolActivity = "latest_tool_activity"
            case turnEndedStatus = "turn_ended_status"
        }
    }

    struct RawAgyInvokeSubagentMeta: Decodable, Sendable {
        let role: String?
        let typeName: String?
        let prompt: String
        let startedAtSecs: Double?

        enum CodingKeys: String, CodingKey {
            case role
            case typeName = "type_name"
            case prompt
            case startedAtSecs = "started_at_secs"
        }
    }

    struct RawTranscriptSignals: Decodable, Sendable {
        let modelId: String?
        let displayLabel: String?
        let effort: String?
        let permissionMode: String?

        enum CodingKeys: String, CodingKey {
            case modelId = "model_id"
            case displayLabel = "display_label"
            case effort
            case permissionMode = "permission_mode"
        }
    }

    struct RawLiveModelOption: Decodable, Sendable {
        let id: String
        let displayName: String
        let subtitle: String
        let group: String
        let supportedEfforts: [String]?

        enum CodingKeys: String, CodingKey {
            case id
            case displayName = "display_name"
            case subtitle, group
            case supportedEfforts = "supported_efforts"
        }
    }

    struct RawLiveModelCatalogSnapshot: Decodable, Sendable {
        let options: [RawLiveModelOption]
        let configuredModelId: String?
        let configuredDisplayName: String?
        let configuredEffort: String?
        let modelEfforts: [String: String]

        enum CodingKeys: String, CodingKey {
            case options
            case configuredModelId = "configured_model_id"
            case configuredDisplayName = "configured_display_name"
            case configuredEffort = "configured_effort"
            case modelEfforts = "model_efforts"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            options = try c.decodeIfPresent([RawLiveModelOption].self, forKey: .options) ?? []
            configuredModelId = try c.decodeIfPresent(String.self, forKey: .configuredModelId)
            configuredDisplayName = try c.decodeIfPresent(String.self, forKey: .configuredDisplayName)
            configuredEffort = try c.decodeIfPresent(String.self, forKey: .configuredEffort)
            modelEfforts = try c.decodeIfPresent([String: String].self, forKey: .modelEfforts) ?? [:]
        }
    }

    struct RawExtractedAgentInvocation: Decodable, Sendable {
        let agentId: String
        let executableOverride: String?
        let sessionIdFromArgv: String?
        let resumesLatestSession: Bool
        let safeArguments: [String]
        let permissionMode: String?

        enum CodingKeys: String, CodingKey {
            case agentId = "agent_id"
            case executableOverride = "executable_override"
            case sessionIdFromArgv = "session_id_from_argv"
            case resumesLatestSession = "resumes_latest_session"
            case safeArguments = "safe_arguments"
            case permissionMode = "permission_mode"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            agentId = try c.decode(String.self, forKey: .agentId)
            executableOverride = try c.decodeIfPresent(String.self, forKey: .executableOverride)
            sessionIdFromArgv = try c.decodeIfPresent(String.self, forKey: .sessionIdFromArgv)
            resumesLatestSession = try c.decodeIfPresent(Bool.self, forKey: .resumesLatestSession) ?? false
            safeArguments = try c.decodeIfPresent([String].self, forKey: .safeArguments) ?? []
            permissionMode = try c.decodeIfPresent(String.self, forKey: .permissionMode)
        }
    }

    struct StreamActivity: Decodable, Equatable, Sendable {
        let id: String
        let name: String
        let input: String
        let output: String?
        let status: String
    }

    enum RawCanonicalEvent: Decodable, Sendable {
        case sessionId(String)
        case delta(String)
        case thinking(id: String, text: String, status: String)
        case activity(StreamActivity)
        case status(String)
        case usage(RawTokenUsage)
        case availableTools([String])
        case error(String)
        case other

        private enum CodingKeys: String, CodingKey {
            case kind
            case sessionId = "session_id"
            case text, id, status, activity, usage, tools, message
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let kind = try c.decode(String.self, forKey: .kind)
            switch kind {
            case "session_id":
                self = .sessionId(try c.decode(String.self, forKey: .sessionId))
            case "delta":
                self = .delta(try c.decode(String.self, forKey: .text))
            case "thinking":
                self = .thinking(
                    id: try c.decode(String.self, forKey: .id),
                    text: try c.decode(String.self, forKey: .text),
                    status: try c.decode(String.self, forKey: .status)
                )
            case "activity":
                self = .activity(try c.decode(StreamActivity.self, forKey: .activity))
            case "status":
                self = .status(try c.decode(String.self, forKey: .status))
            case "usage":
                self = .usage(try c.decode(RawTokenUsage.self, forKey: .usage))
            case "available_tools":
                self = .availableTools(try c.decodeIfPresent([String].self, forKey: .tools) ?? [])
            case "error":
                self = .error(try c.decode(String.self, forKey: .message))
            default:
                self = .other
            }
        }
    }

    struct StreamFinishResult: Decodable, Sendable {
        let reply: String
        let cliSessionId: String?
        let activities: [StreamActivity]
        let usage: RawTokenUsage?
        let unknownEventTypes: [String]

        enum CodingKeys: String, CodingKey {
            case reply
            case cliSessionId = "cli_session_id"
            case activities
            case usage
            case unknownEventTypes = "unknown_event_types"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            reply = try c.decode(String.self, forKey: .reply)
            cliSessionId = try c.decodeIfPresent(String.self, forKey: .cliSessionId)
            activities = try c.decodeIfPresent([StreamActivity].self, forKey: .activities) ?? []
            usage = try c.decodeIfPresent(RawTokenUsage.self, forKey: .usage)
            unknownEventTypes = try c.decodeIfPresent([String].self, forKey: .unknownEventTypes) ?? []
        }
    }

    // MARK: - Minimal-Payload Query & Response Types

    enum SessionField: String, Sendable {
        case title
        case cwd
        case usage
        case usageTurns = "usage_turns"
        case signals
        case tools
        case diffs
        case messages
        case turnTimings = "turn_timings"
        case checklist
        case pendingQuestion = "pending_question"
        case mediaTurns = "media_turns"
    }

    struct RawPendingQuestionOption: Decodable, Equatable, Sendable {
        let label: String
        let description: String?
    }

    struct RawPendingQuestionItem: Decodable, Equatable, Sendable {
        let header: String?
        let question: String
        let options: [RawPendingQuestionOption]
        let isMultiSelect: Bool

        enum CodingKeys: String, CodingKey {
            case header, question, options
            case isMultiSelect = "is_multi_select"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            header = try c.decodeIfPresent(String.self, forKey: .header)
            question = try c.decode(String.self, forKey: .question)
            options = try c.decodeIfPresent([RawPendingQuestionOption].self, forKey: .options) ?? []
            isMultiSelect = try c.decodeIfPresent(Bool.self, forKey: .isMultiSelect) ?? false
        }

        func toParsedItem() -> AgentParsedQuestionItem {
            AgentParsedQuestionItem(
                header: header,
                question: question,
                options: options.map { .init(label: $0.label, description: $0.description) },
                isMultiSelect: isMultiSelect
            )
        }
    }

    struct RawPendingQuestion: Decodable, Equatable, Sendable {
        let toolId: String
        let toolName: String
        let turnId: String?
        let items: [RawPendingQuestionItem]

        enum CodingKeys: String, CodingKey {
            case toolId = "tool_id"
            case toolName = "tool_name"
            case turnId = "turn_id"
            case items
        }
    }

    struct SessionQueryResponse: Decodable, Sendable {
        let etag: String?
        let notModified: Bool
        let revision: UInt64
        let byteOffset: UInt64
        let isDelta: Bool
        let title: String?
        let cwd: String?
        let usage: RawTokenUsage?
        let usageTurns: [RawUsageTurn]?
        let usageTurnsTotal: Int?
        let signals: RawTranscriptSignals?
        let tools: [RawToolUseRecord]?
        let toolsTotal: Int?
        let diffs: [RawCodeDiffRecord]?
        let diffsTotal: Int?
        let messages: [CanonicalTranscriptMessage]?
        let messagesTotal: Int?
        let turnTimings: [RawTurnTiming]?
        let checklist: RawSessionChecklist?
        let checklists: [RawSessionChecklist]?
        let pendingQuestion: RawPendingQuestion?
        let mediaTurns: [RawAgyTranscriptMediaTurn]?

        enum CodingKeys: String, CodingKey {
            case etag
            case notModified = "not_modified"
            case revision
            case byteOffset = "byte_offset"
            case isDelta = "is_delta"
            case title, cwd, usage
            case usageTurns = "usage_turns"
            case usageTurnsTotal = "usage_turns_total"
            case signals, tools
            case toolsTotal = "tools_total"
            case diffs
            case diffsTotal = "diffs_total"
            case messages
            case messagesTotal = "messages_total"
            case turnTimings = "turn_timings"
            case checklist
            case checklists
            case pendingQuestion = "pending_question"
            case mediaTurns = "media_turns"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            etag = try c.decodeIfPresent(String.self, forKey: .etag)
            notModified = try c.decodeIfPresent(Bool.self, forKey: .notModified) ?? false
            revision = try c.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
            byteOffset = try c.decodeIfPresent(UInt64.self, forKey: .byteOffset) ?? 0
            isDelta = try c.decodeIfPresent(Bool.self, forKey: .isDelta) ?? false
            title = try c.decodeIfPresent(String.self, forKey: .title)
            cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
            usage = try c.decodeIfPresent(RawTokenUsage.self, forKey: .usage)
            usageTurns = try c.decodeIfPresent([RawUsageTurn].self, forKey: .usageTurns)
            usageTurnsTotal = try c.decodeIfPresent(Int.self, forKey: .usageTurnsTotal)
            signals = try c.decodeIfPresent(RawTranscriptSignals.self, forKey: .signals)
            tools = try c.decodeIfPresent([RawToolUseRecord].self, forKey: .tools)
            toolsTotal = try c.decodeIfPresent(Int.self, forKey: .toolsTotal)
            diffs = try c.decodeIfPresent([RawCodeDiffRecord].self, forKey: .diffs)
            diffsTotal = try c.decodeIfPresent(Int.self, forKey: .diffsTotal)
            messages = try c.decodeIfPresent([CanonicalTranscriptMessage].self, forKey: .messages)
            messagesTotal = try c.decodeIfPresent(Int.self, forKey: .messagesTotal)
            turnTimings = try c.decodeIfPresent([RawTurnTiming].self, forKey: .turnTimings)
            checklist = try c.decodeIfPresent(RawSessionChecklist.self, forKey: .checklist)
            checklists = try c.decodeIfPresent([RawSessionChecklist].self, forKey: .checklists)
            pendingQuestion = try c.decodeIfPresent(RawPendingQuestion.self, forKey: .pendingQuestion)
            mediaTurns = try c.decodeIfPresent([RawAgyTranscriptMediaTurn].self, forKey: .mediaTurns)
        }
    }

    struct RawAgyTranscriptMediaItem: Decodable, Equatable, Sendable {
        let path: String
        let mimeType: String?

        enum CodingKeys: String, CodingKey {
            case path
            case mimeType = "mime_type"
        }
    }

    struct RawAgyTranscriptMediaTurn: Decodable, Equatable, Sendable {
        let turnId: String?
        let text: String
        let media: [RawAgyTranscriptMediaItem]

        enum CodingKeys: String, CodingKey {
            case turnId = "turn_id"
            case text
            case media
        }

        init(
            turnId: String? = nil,
            text: String,
            media: [RawAgyTranscriptMediaItem]
        ) {
            self.turnId = turnId
            self.text = text
            self.media = media
        }
    }

    struct RawCursorStoreFreshness: Decodable, Equatable, Sendable {
        let latestModifiedSecs: Double
        let totalBytes: UInt64

        enum CodingKeys: String, CodingKey {
            case latestModifiedSecs = "latest_modified_secs"
            case totalBytes = "total_bytes"
        }
    }

    struct RawCodexRateLimitWindow: Decodable, Equatable, Sendable {
        let usedPercent: Double
        let windowMinutes: Int?
        let resetsAtSecs: Double?

        enum CodingKeys: String, CodingKey {
            case usedPercent = "used_percent"
            case windowMinutes = "window_minutes"
            case resetsAtSecs = "resets_at_secs"
        }
    }

    struct RawCodexRolloutRateLimitsSnapshot: Decodable, Equatable, Sendable {
        let planType: String?
        let recordTimestampSecs: Double
        let primary: RawCodexRateLimitWindow?
        let secondary: RawCodexRateLimitWindow?

        enum CodingKeys: String, CodingKey {
            case planType = "plan_type"
            case recordTimestampSecs = "record_timestamp_secs"
            case primary, secondary
        }
    }

    struct RawScannedRolloutSession: Decodable, Equatable, Sendable {
        let sessionID: String
        let title: String
        let titleIsSummary: Bool
        let transcriptPath: String
        let workspacePath: String
        let lastModifiedSecs: Double

        enum CodingKeys: String, CodingKey {
            case sessionID = "session_id"
            case title
            case titleIsSummary = "title_is_summary"
            case transcriptPath = "transcript_path"
            case workspacePath = "workspace_path"
            case lastModifiedSecs = "last_modified_secs"
        }
    }

    struct RawDiscoveredSubagentNode: Decodable, Equatable, Sendable {
        let id: String
        let parentID: String?
        let depth: Int
        let agentType: String
        let name: String?
        let description: String
        let status: String
        let startedAtSecs: Double?
        let endedAtSecs: Double?
        let lastActivitySecs: Double?
        let inputTokens: UInt64
        let outputTokens: UInt64
        let latestToolActivity: String?
        let transcriptPath: String?
        let initialPromptPrefix: String?

        enum CodingKeys: String, CodingKey {
            case id
            case parentID = "parent_id"
            case depth
            case agentType = "agent_type"
            case name, description, status
            case startedAtSecs = "started_at_secs"
            case endedAtSecs = "ended_at_secs"
            case lastActivitySecs = "last_activity_secs"
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case latestToolActivity = "latest_tool_activity"
            case transcriptPath = "transcript_path"
            case initialPromptPrefix = "initial_prompt_prefix"
        }
    }

    struct SessionStreamEvent: Decodable, Sendable {
        let etag: String?
        let revision: UInt64
        let byteOffset: UInt64
        let isDelta: Bool
        let tools: [RawToolUseRecord]
        let toolsTotal: Int
        let diffs: [RawCodeDiffRecord]
        let diffsTotal: Int
        let usage: RawTokenUsage?
        let checklist: RawSessionChecklist?
        let checklists: [RawSessionChecklist]?
        let pendingQuestion: RawPendingQuestion?
        let subagentsChanged: Bool

        enum CodingKeys: String, CodingKey {
            case etag, revision
            case byteOffset = "byte_offset"
            case isDelta = "is_delta"
            case tools
            case toolsTotal = "tools_total"
            case diffs
            case diffsTotal = "diffs_total"
            case usage
            case checklist
            case checklists
            case pendingQuestion = "pending_question"
            case subagentsChanged = "subagents_changed"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            etag = try c.decodeIfPresent(String.self, forKey: .etag)
            revision = try c.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
            byteOffset = try c.decodeIfPresent(UInt64.self, forKey: .byteOffset) ?? 0
            isDelta = try c.decodeIfPresent(Bool.self, forKey: .isDelta) ?? false
            tools = try c.decodeIfPresent([RawToolUseRecord].self, forKey: .tools) ?? []
            toolsTotal = try c.decodeIfPresent(Int.self, forKey: .toolsTotal) ?? tools.count
            diffs = try c.decodeIfPresent([RawCodeDiffRecord].self, forKey: .diffs) ?? []
            diffsTotal = try c.decodeIfPresent(Int.self, forKey: .diffsTotal) ?? diffs.count
            usage = try c.decodeIfPresent(RawTokenUsage.self, forKey: .usage)
            checklist = try c.decodeIfPresent(RawSessionChecklist.self, forKey: .checklist)
            checklists = try c.decodeIfPresent([RawSessionChecklist].self, forKey: .checklists)
            pendingQuestion = try c.decodeIfPresent(RawPendingQuestion.self, forKey: .pendingQuestion)
            subagentsChanged = try c.decodeIfPresent(Bool.self, forKey: .subagentsChanged) ?? false
        }
    }

    struct BatchSessionItem: Sendable {
        let key: String
        let agentID: String
        let path: String
        let fallbackDate: Date?

        init(key: String? = nil, agentID: String, path: String, fallbackDate: Date? = nil) {
            self.key = key ?? path
            self.agentID = agentID
            self.path = path
            self.fallbackDate = fallbackDate
        }
    }

    struct BatchSessionEntry: Decodable, Sendable {
        let key: String
        let etag: String?
        let notModified: Bool
        let title: String?
        let cwd: String?
        let usage: RawTokenUsage?
        let usageTurns: [RawUsageTurn]?
        let signals: RawTranscriptSignals?
        let tools: [RawToolUseRecord]?
        let diffs: [RawCodeDiffRecord]?

        enum CodingKeys: String, CodingKey {
            case key, etag
            case notModified = "not_modified"
            case title, cwd, usage
            case usageTurns = "usage_turns"
            case signals, tools, diffs
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = try c.decode(String.self, forKey: .key)
            etag = try c.decodeIfPresent(String.self, forKey: .etag)
            notModified = try c.decodeIfPresent(Bool.self, forKey: .notModified) ?? false
            title = try c.decodeIfPresent(String.self, forKey: .title)
            cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
            usage = try c.decodeIfPresent(RawTokenUsage.self, forKey: .usage)
            usageTurns = try c.decodeIfPresent([RawUsageTurn].self, forKey: .usageTurns)
            signals = try c.decodeIfPresent(RawTranscriptSignals.self, forKey: .signals)
            tools = try c.decodeIfPresent([RawToolUseRecord].self, forKey: .tools)
            diffs = try c.decodeIfPresent([RawCodeDiffRecord].self, forKey: .diffs)
        }
    }

    struct ManifestSnapshot: Codable, Sendable {
        let etag: String
        let desktopManifestJSON: String
        let aliases: [String: String]

        enum CodingKeys: String, CodingKey {
            case etag
            case desktopManifestJSON = "desktop_manifest_json"
            case aliases
        }
    }

    // MARK: - Concurrency Limiter & Coalescing State (Transport backed by Rust AdeckDeskCore)

    private static let ioQueue = DispatchQueue(
        label: "dev.adeck.desk-core.agent-client",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private let maxConcurrentRequests: Int
    private var activePermits = 0
    private var permitWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    private struct CoalescedEntry {
        let task: Task<Data, Error>
        var waiterCount: Int
    }
    private var inFlightRequests: [String: CoalescedEntry] = [:]

    private struct CachedResponse {
        let etag: String
        let data: Data
    }
    private var responseCacheOrder: [String] = []
    private var responseCache: [String: CachedResponse] = [:]
    private let maxCacheEntries = 256

    private var cachedManifest: ManifestSnapshot?

    init(maxConcurrentRequests: Int = 8) {
        self.maxConcurrentRequests = max(1, maxConcurrentRequests)
    }

    // MARK: - Bounded Async Permit Pool (Cancellation-Aware)

    private func acquirePermit() async throws {
        try Task.checkCancellation()
        if activePermits < maxConcurrentRequests {
            activePermits += 1
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                } else {
                    permitWaiters.append((waiterID, cont))
                }
            }
        } onCancel: {
            Task { await self.cancelPermitWaiter(id: waiterID) }
        }
    }

    private func cancelPermitWaiter(id: UUID) {
        if let idx = permitWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = permitWaiters.remove(at: idx)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func releasePermit() {
        while !permitWaiters.isEmpty {
            let next = permitWaiters.removeFirst()
            next.continuation.resume()
            return
        }
        activePermits = max(0, activePermits - 1)
    }

    // MARK: - Cache Helpers

    private func getCached(forKey key: String) -> CachedResponse? {
        responseCache[key]
    }

    private func putCached(key: String, etag: String, data: Data) {
        if responseCache[key] != nil {
            responseCache[key] = CachedResponse(etag: etag, data: data)
            return
        }
        while responseCache.count >= maxCacheEntries, !responseCacheOrder.isEmpty {
            let oldest = responseCacheOrder.removeFirst()
            responseCache.removeValue(forKey: oldest)
        }
        responseCacheOrder.append(key)
        responseCache[key] = CachedResponse(etag: etag, data: data)
    }

    /// Evicts any client-side cached responses referencing deleted transcript
    /// paths or session IDs so subsequent queries never serve stale entries.
    func evictCache(paths: [String], sessionIDs: [String]) {
        let nonEmptyPaths = paths.filter { !$0.isEmpty }
        let nonEmptyIDs = sessionIDs.filter { !$0.isEmpty }
        guard !nonEmptyPaths.isEmpty || !nonEmptyIDs.isEmpty else { return }
        let keysToRemove = responseCache.keys.filter { key in
            nonEmptyPaths.contains { key.contains($0) }
                || nonEmptyIDs.contains { key.contains($0) }
        }
        for key in keysToRemove {
            responseCache.removeValue(forKey: key)
        }
        if !keysToRemove.isEmpty {
            let removed = Set(keysToRemove)
            responseCacheOrder.removeAll { removed.contains($0) }
        }
    }

    // MARK: - Endpoint Resolution & Coalesced Loopback TCP Transport

    private func resolveEndpoint() async throws -> AdeckDaemonHTTPEndpoint {
        if let live = AdeckDaemonLoopbackTransport.resolveLiveEndpoint() {
            return live
        }
        if AdeckDaemonLoopbackTransport.isRunningTests {
            if let testEndpoint = AdeckDaemonTestDaemonHost.shared.ensureRunning() {
                return testEndpoint
            }
        }
        let started = await MainActor.run {
            AdeckDaemonSupervisor.shared
        }.ensureRunning(timeout: 5.0)
        if started, let live = AdeckDaemonLoopbackTransport.resolveLiveEndpoint() {
            return live
        }
        throw URLError(.cannotConnectToHost)
    }

    private func sendCoalesced(
        coalesceKey: String?,
        path: String,
        method: String = "POST",
        bodyData: Data? = nil,
        extraHeaders: [(String, String)] = [],
        timeout: TimeInterval = 12
    ) async throws -> Data {
        try Task.checkCancellation()

        guard let key = coalesceKey else {
            return try await performBoundedRequest(
                path: path,
                method: method,
                bodyData: bodyData,
                extraHeaders: extraHeaders,
                timeout: timeout
            )
        }

        let sharedTask: Task<Data, Error>
        if var existing = inFlightRequests[key] {
            existing.waiterCount += 1
            inFlightRequests[key] = existing
            sharedTask = existing.task
        } else {
            let created = Task<Data, Error> {
                try await self.performBoundedRequest(
                    path: path,
                    method: method,
                    bodyData: bodyData,
                    extraHeaders: extraHeaders,
                    timeout: timeout
                )
            }
            inFlightRequests[key] = CoalescedEntry(task: created, waiterCount: 1)
            sharedTask = created
        }

        return try await withTaskCancellationHandler {
            defer {
                Task { self.finishCoalescedWaiter(key: key, cancelled: false) }
            }
            return try await sharedTask.value
        } onCancel: {
            Task { await self.finishCoalescedWaiter(key: key, cancelled: true) }
        }
    }

    private func finishCoalescedWaiter(key: String, cancelled: Bool) {
        guard var entry = inFlightRequests[key] else { return }
        entry.waiterCount -= 1
        if entry.waiterCount <= 0 {
            inFlightRequests.removeValue(forKey: key)
            if cancelled {
                entry.task.cancel()
            }
        } else {
            inFlightRequests[key] = entry
        }
    }

    private func performBoundedRequest(
        path: String,
        method: String,
        bodyData: Data?,
        extraHeaders: [(String, String)],
        timeout: TimeInterval
    ) async throws -> Data {
        try await acquirePermit()
        defer { releasePermit() }

        let endpoint = try await resolveEndpoint()
        do {
            return try await executeHTTP(
                endpoint: endpoint,
                path: path,
                method: method,
                bodyData: bodyData,
                extraHeaders: extraHeaders,
                timeout: timeout
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let err as URLError where err.code == .cancelled {
            throw CancellationError()
        } catch {
            // Re-discover on daemon port rotation or retry once on transient
            // keep-alive socket reset (e.g. NSURLErrorNetworkConnectionLost).
            AdeckDaemonLoopbackTransport.invalidateEndpointCache()
            let isTransientReset: Bool = {
                if let urlErr = error as? URLError {
                    return urlErr.code == .networkConnectionLost
                        || urlErr.code == .cannotConnectToHost
                }
                return false
            }()
            if let refreshed = AdeckDaemonLoopbackTransport.resolveLiveEndpoint(),
               refreshed != endpoint || isTransientReset {
                return try await executeHTTP(
                    endpoint: refreshed,
                    path: path,
                    method: method,
                    bodyData: bodyData,
                    extraHeaders: extraHeaders,
                    timeout: timeout
                )
            }
            throw error
        }
    }

    private func executeHTTP(
        endpoint: AdeckDaemonHTTPEndpoint,
        path: String,
        method: String,
        bodyData: Data?,
        extraHeaders: [(String, String)],
        timeout: TimeInterval
    ) async throws -> Data {
        try await AdeckDaemonLoopbackTransport.executeAsyncOverRust(
            endpoint: endpoint,
            path: path,
            method: method,
            bodyData: bodyData,
            extraHeaders: extraHeaders,
            timeout: timeout
        )
    }

    // MARK: - Manifest & Canonical Agent ID

    func fetchDesktopManifest() async throws -> ManifestSnapshot {
        var headers: [(String, String)] = []
        if let existing = cachedManifest {
            headers.append(("If-None-Match", existing.etag))
        }
        let data = try await sendCoalesced(
            coalesceKey: "GET:/v1/agent-core/manifest",
            path: "/v1/agent-core/manifest?format=raw_desktop",
            method: "GET",
            extraHeaders: headers
        )
        if data.isEmpty, let existing = cachedManifest {
            return existing
        }
        let snapshot = try JSONDecoder().decode(ManifestSnapshot.self, from: data)
        cachedManifest = snapshot
        AdeckDaemonManifestCache.shared.update(snapshot)
        return snapshot
    }

    // MARK: - Minimal-Payload Session Query & Batch Query

    func querySession(
        agentID: String,
        path: String,
        fields: [SessionField],
        afterRevision: UInt64? = nil,
        limit: Int? = nil,
        offset: Int? = nil,
        tail: Int? = nil,
        sinceSecs: Double? = nil,
        includeToolOutput: Bool? = nil,
        maxPatchBytes: Int? = nil,
        fallbackDate: Date? = nil
    ) async throws -> SessionQueryResponse {
        let fieldNames = fields.map(\.rawValue).sorted()
        let fieldsKey = fieldNames.joined(separator: ",")
        let revKey = afterRevision.map(String.init) ?? ""
        let limitKey = limit.map(String.init) ?? ""
        let offsetKey = offset.map(String.init) ?? ""
        let tailKey = tail.map(String.init) ?? ""
        let sinceKey = sinceSecs.map { String(Int($0)) } ?? ""
        let outputKey = includeToolOutput.map { $0 ? "1" : "0" } ?? ""
        let patchKey = maxPatchBytes.map(String.init) ?? ""
        let cacheParts: [String] = [
            "session", agentID, path, fieldsKey, revKey,
            limitKey, offsetKey, tailKey, sinceKey, outputKey, patchKey,
        ]
        let cacheKey = cacheParts.joined(separator: "|")

        let cached = afterRevision == nil ? getCached(forKey: cacheKey) : nil
        var body: [String: Any] = [
            "agent_id": agentID,
            "path": path,
            "fields": fieldNames,
        ]
        if let cached {
            body["if_none_match"] = cached.etag
        }
        if let afterRevision { body["after_revision"] = afterRevision }
        if let limit { body["limit"] = limit }
        if let offset { body["offset"] = offset }
        if let tail { body["tail"] = tail }
        if let sinceSecs { body["since_secs"] = sinceSecs }
        if let includeToolOutput { body["include_tool_output"] = includeToolOutput }
        if let maxPatchBytes { body["max_patch_bytes"] = maxPatchBytes }
        if let fallbackDate { body["fallback_epoch_secs"] = fallbackDate.timeIntervalSince1970 }

        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let data = try await sendCoalesced(
            coalesceKey: cacheKey,
            path: "/v1/agent-core/session/query",
            bodyData: bodyData
        )
        let decoded = try JSONDecoder().decode(SessionQueryResponse.self, from: data)
        if decoded.notModified, let cached,
           let cachedDecoded = try? JSONDecoder().decode(SessionQueryResponse.self, from: cached.data) {
            return cachedDecoded
        }
        if afterRevision == nil, let etag = decoded.etag, !decoded.notModified {
            putCached(key: cacheKey, etag: etag, data: data)
        }
        return decoded
    }

    /// Reduces daemon-emitted tool activities into the canonical
    /// `AgentSessionChecklist` via `POST /v1/agent-core/checklist/reduce`.
    func reduceChecklist(tools: [AgentToolUse]) async -> AgentSessionChecklist? {
        guard !tools.isEmpty else { return nil }
        let payloadTools: [[String: Any]] = tools.map { tool in
            var dict: [String: Any] = [
                "id": tool.id,
                "name": tool.name,
                "input": tool.input,
                "status": {
                    switch tool.status {
                    case .failed: return "failed"
                    case .running: return "running"
                    case .completed: return "completed"
                    }
                }(),
            ]
            if let output = tool.output { dict["output"] = output }
            if let turnID = tool.turnID { dict["turn_id"] = turnID }
            if let ts = tool.timestamp { dict["timestamp_secs"] = ts.timeIntervalSince1970 }
            return dict
        }
        struct Envelope: Decodable {
            let checklist: RawSessionChecklist?
        }
        guard let bodyData = try? JSONSerialization.data(withJSONObject: ["tools": payloadTools]),
              let data = try? await sendCoalesced(
                  coalesceKey: "checklist-reduce|\(tools.count)|\(tools.last?.id ?? "")|\(tools.last?.input.utf8.count ?? 0)",
                  path: "/v1/agent-core/checklist/reduce",
                  bodyData: bodyData
              ),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else {
            return nil
        }
        return envelope.checklist?.toChecklist()
    }

    /// Resolves local mounted Agent session detail natively inside `adeck-daemon`
    /// via `POST /v1/mounted-agents/detail`, returning the serialized `detail` object.
    func loadMountedAgentDetail(
        sessionID: String,
        terminalID: String?,
        source: String?,
        cwd: String?,
        transcriptPath: String? = nil,
        maxTurns: Int,
        beforeTurnIndex: Int?,
        isEncryptedDeviceRPC: Bool
    ) async throws -> Data {
        var body: [String: Any] = [
            "session_id": sessionID,
            "max_turns": maxTurns,
            "is_encrypted_device_rpc": isEncryptedDeviceRPC,
        ]
        if let terminalID, !terminalID.isEmpty { body["terminal_id"] = terminalID }
        if let source, !source.isEmpty { body["source"] = source }
        if let cwd, !cwd.isEmpty { body["cwd"] = cwd }
        if let transcriptPath, !transcriptPath.isEmpty { body["transcript_path"] = transcriptPath }
        if let beforeTurnIndex, beforeTurnIndex >= 0 { body["before_turn_index"] = beforeTurnIndex }

        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let beforeTag = beforeTurnIndex.map(String.init) ?? "end"
        let coalesceKey = "mounted-detail|\(sessionID)|\(terminalID ?? "")|\(maxTurns)|b\(beforeTag)|\(isEncryptedDeviceRPC ? "e2ee" : "legacy")"
        let data = try await sendCoalesced(
            coalesceKey: coalesceKey,
            path: "/v1/mounted-agents/detail",
            bodyData: bodyData,
            timeout: 15
        )
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["ok"] as? Bool == true,
              let detailObj = root["detail"],
              JSONSerialization.isValidJSONObject(detailObj) else {
            let errMsg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
                ?? "invalid_agent_detail_response"
            throw NSError(
                domain: "AdeckDaemonAgentClient",
                code: 502,
                userInfo: [NSLocalizedDescriptionKey: errMsg]
            )
        }
        return try JSONSerialization.data(withJSONObject: detailObj)
    }

    /// Loads the lightweight machine-wide historical Agent session index directly
    /// from `adeck-daemon` via `POST /v1/mounted-agents/history`, returning the
    /// serialized `history` object (never parsing CLI transcripts in Swift).
    func loadMountedAgentHistory(
        maxTotal: Int? = nil,
        limitPerDir: Int? = nil,
        knownSignature: Int64? = nil
    ) async throws -> Data {
        var body: [String: Any] = [:]
        if let maxTotal, maxTotal > 0 { body["max_total"] = maxTotal }
        if let limitPerDir, limitPerDir > 0 { body["limit_per_dir"] = limitPerDir }
        if let knownSignature { body["known_signature"] = knownSignature }

        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let sigTag = knownSignature.map(String.init) ?? "none"
        let coalesceKey = "mounted-history|\(maxTotal ?? 0)|\(limitPerDir ?? 0)|\(sigTag)"
        let data = try await sendCoalesced(
            coalesceKey: coalesceKey,
            path: "/v1/mounted-agents/history",
            bodyData: bodyData,
            timeout: 15
        )
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["ok"] as? Bool == true,
              let historyObj = root["history"],
              JSONSerialization.isValidJSONObject(historyObj) else {
            let errMsg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
                ?? "invalid_agent_history_response"
            throw NSError(
                domain: "AdeckDaemonAgentClient",
                code: 502,
                userInfo: [NSLocalizedDescriptionKey: errMsg]
            )
        }
        return try JSONSerialization.data(withJSONObject: historyObj)
    }

    /// Lazily fetches a single tool's full output and status in O(1) from
    /// AdeckDaemon's typed session cache when a collapsed tool card is expanded.
    func fetchToolOutput(
        agentID: String,
        path: String,
        toolID: String
    ) async throws -> (output: String?, status: String?) {
        struct Envelope: Decodable {
            let output: String?
            let status: String?
        }
        let body: [String: Any] = [
            "agent_id": agentID,
            "path": path,
            "tool_id": toolID,
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let coalesceKey = "tool-output|\(agentID)|\(path)|\(toolID)"
        let data = try await sendCoalesced(
            coalesceKey: coalesceKey,
            path: "/v1/agent-core/session/tool-output",
            bodyData: bodyData
        )
        let env = try JSONDecoder().decode(Envelope.self, from: data)
        return (env.output, env.status)
    }

    /// Scans first-line CWD metadata for multiple rollout files in parallel chunks.
    func scanCwdBatch(
        paths: [String],
        maxConcurrency: Int? = nil
    ) async throws -> [String: String] {
        guard !paths.isEmpty else { return [:] }
        struct Envelope: Decodable { let results: [String: String] }
        let chunkSize = 128
        var merged: [String: String] = [:]
        merged.reserveCapacity(paths.count)
        for start in stride(from: 0, to: paths.count, by: chunkSize) {
            try Task.checkCancellation()
            let slice = Array(paths[start..<min(start + chunkSize, paths.count)])
            var body: [String: Any] = ["paths": slice]
            if let maxConcurrency { body["max_concurrency"] = maxConcurrency }
            let bodyData = try JSONSerialization.data(withJSONObject: body)
            let data = try await sendCoalesced(
                coalesceKey: nil,
                path: "/v1/agent-core/cwd/scan-batch",
                bodyData: bodyData,
                timeout: 20
            )
            let env = try JSONDecoder().decode(Envelope.self, from: data)
            for (k, v) in env.results {
                merged[k] = v
            }
        }
        return merged
    }

    /// Subscribes to AdeckDaemon's deduplicated server-side watcher SSE stream
    /// (`GET /v1/agent-core/session/stream`) via the unified Rust `AdeckDeskCore`
    /// SSE client, yielding an initial snapshot followed by incremental deltas
    /// whenever the transcript or subagent directory changes on disk.
    nonisolated func streamSessionUpdates(
        agentID: String,
        path: String,
        subagentDirectory: String? = nil,
        includeToolOutput: Bool = false,
        maxPatchBytes: Int? = nil
    ) -> AsyncThrowingStream<SessionStreamEvent, Error> {
        final class StreamBox: @unchecked Sendable {
            let continuation: AsyncThrowingStream<SessionStreamEvent, Error>.Continuation
            init(_ continuation: AsyncThrowingStream<SessionStreamEvent, Error>.Continuation) {
                self.continuation = continuation
            }
        }
        final class CancelBox: @unchecked Sendable {
            let ptr: OpaquePointer?
            init() { self.ptr = adeck_desk_cancel_token_new() }
            func cancel() {
                if let ptr { adeck_desk_cancel_token_cancel(ptr) }
            }
            deinit {
                if let ptr { adeck_desk_cancel_token_free(ptr) }
            }
        }

        return AsyncThrowingStream { continuation in
            let cancelBox = CancelBox()
            let task = Task {
                do {
                    let endpoint = try await self.resolveEndpoint()
                    var comps = URLComponents()
                    comps.path = "/v1/agent-core/session/stream"
                    var queryItems = [
                        URLQueryItem(name: "agent_id", value: agentID),
                        URLQueryItem(name: "path", value: path),
                        URLQueryItem(name: "include_tool_output", value: includeToolOutput ? "true" : "false"),
                    ]
                    if let subagentDirectory, !subagentDirectory.isEmpty {
                        queryItems.append(URLQueryItem(name: "subagent_dir", value: subagentDirectory))
                    }
                    if let maxPatchBytes {
                        queryItems.append(URLQueryItem(name: "max_patch_bytes", value: String(maxPatchBytes)))
                    }
                    comps.queryItems = queryItems
                    guard let requestPath = comps.string,
                          let endpointJSON = DeskCoreFFIJSON.encode(endpoint) else {
                        throw URLError(.badURL)
                    }

                    Self.ioQueue.async {
                        let box = StreamBox(continuation)
                        let boxCtx = Unmanaged.passRetained(box).toOpaque()
                        defer { Unmanaged<StreamBox>.fromOpaque(boxCtx).release() }

                        let cb: adeck_desk_sse_event_cb_fn = { _, _, rawJSONPtr, ctx in
                            guard let ctx, let rawJSONPtr else { return }
                            let holder = Unmanaged<StreamBox>.fromOpaque(ctx).takeUnretainedValue()
                            let payload = String(cString: rawJSONPtr)
                            if let data = payload.data(using: .utf8),
                               let event = try? JSONDecoder().decode(SessionStreamEvent.self, from: data) {
                                holder.continuation.yield(event)
                            }
                        }

                        var httpStatus: Int32 = 0
                        var outErr: UnsafeMutablePointer<CChar>?
                        let status = AdeckDaemonLoopbackTransport.withSharedRustClient { clientPtr -> Int32 in
                            guard let clientPtr else { return Int32(ADECK_DESK_ERR_UNAVAILABLE.rawValue) }
                            return "GET".withCString { methodPtr in
                                requestPath.withCString { pathPtr in
                                    endpointJSON.withCString { epPtr in
                                        adeck_desk_daemon_client_stream_sse(
                                            clientPtr,
                                            methodPtr,
                                            pathPtr,
                                            nil,
                                            0,
                                            0,
                                            10_000,
                                            cancelBox.ptr,
                                            epPtr,
                                            cb,
                                            boxCtx,
                                            &httpStatus,
                                            &outErr
                                        )
                                    }
                                }
                            }
                        }
                        let errMsg = DeskCoreFFIJSON.takeString(outErr)
                        switch status {
                        case Int32(ADECK_DESK_OK.rawValue), Int32(ADECK_DESK_ERR_CANCELLED.rawValue):
                            continuation.finish()
                        default:
                            continuation.finish(throwing: NSError(
                                domain: "AdeckDaemonAgentClient",
                                code: httpStatus > 0 ? Int(httpStatus) : Int(status),
                                userInfo: [NSLocalizedDescriptionKey: errMsg ?? "Session stream failed"]
                            ))
                        }
                    }
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                cancelBox.cancel()
                task.cancel()
            }
        }
    }

    func batchQuerySessions(
        items: [BatchSessionItem],
        fields: [SessionField],
        limit: Int? = nil,
        offset: Int? = nil,
        tail: Int? = nil,
        sinceSecs: Double? = nil,
        includeToolOutput: Bool? = nil,
        maxConcurrency: Int? = nil
    ) async throws -> [BatchSessionEntry] {
        guard !items.isEmpty else { return [] }
        struct Envelope: Decodable { let results: [BatchSessionEntry] }

        // Chunk large batches safely under the daemon's 256-item ceiling.
        let chunkSize = 128
        var allResults: [BatchSessionEntry] = []
        allResults.reserveCapacity(items.count)

        for start in stride(from: 0, to: items.count, by: chunkSize) {
            try Task.checkCancellation()
            let slice = items[start..<min(start + chunkSize, items.count)]
            let payloadItems: [[String: Any]] = slice.map { item in
                var dict: [String: Any] = [
                    "key": item.key,
                    "agent_id": item.agentID,
                    "path": item.path,
                ]
                if let fb = item.fallbackDate {
                    dict["fallback_epoch_secs"] = fb.timeIntervalSince1970
                }
                return dict
            }
            var body: [String: Any] = [
                "items": payloadItems,
                "fields": fields.map(\.rawValue),
            ]
            if let limit { body["limit"] = limit }
            if let offset { body["offset"] = offset }
            if let tail { body["tail"] = tail }
            if let sinceSecs { body["since_secs"] = sinceSecs }
            if let includeToolOutput { body["include_tool_output"] = includeToolOutput }
            if let maxConcurrency { body["max_concurrency"] = maxConcurrency }

            let bodyData = try JSONSerialization.data(withJSONObject: body)
            let data = try await sendCoalesced(
                coalesceKey: nil,
                path: "/v1/agent-core/sessions/batch",
                bodyData: bodyData,
                timeout: 30
            )
            let decoded = try JSONDecoder().decode(Envelope.self, from: data)
            allResults.append(contentsOf: decoded.results)
        }
        return allResults
    }

    // MARK: - Model Catalog & Live Signals

    func loadLiveModelCatalog(
        agentID: String,
        workingDirectory: String?,
        homeDirectory: URL
    ) async throws -> RawLiveModelCatalogSnapshot {
        struct Envelope: Decodable { let catalog: RawLiveModelCatalogSnapshot }
        var body: [String: Any] = [
            "action": "load",
            "agent_id": agentID,
            "home_directory": homeDirectory.path,
        ]
        if let workingDirectory { body["working_directory"] = workingDirectory }
        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let coalesceKey = "catalog|\(agentID)|\(workingDirectory ?? "")|\(homeDirectory.path)"
        let data = try await sendCoalesced(
            coalesceKey: coalesceKey,
            path: "/v1/agent-core/model-catalog",
            bodyData: bodyData
        )
        return try JSONDecoder().decode(Envelope.self, from: data).catalog
    }

    func staticModelPresets(agentID: String) async throws -> [RawLiveModelOption] {
        struct Envelope: Decodable { let presets: [RawLiveModelOption] }
        let bodyData = try JSONSerialization.data(withJSONObject: [
            "action": "presets",
            "agent_id": agentID,
        ])
        let data = try await sendCoalesced(
            coalesceKey: "presets|\(agentID)",
            path: "/v1/agent-core/model-catalog",
            bodyData: bodyData
        )
        let presets = try JSONDecoder().decode(Envelope.self, from: data).presets
        if !presets.isEmpty {
            AdeckDaemonModelMetadataCache.shared.setStaticPresets(presets, for: agentID)
        }
        return presets
    }

    func locateUnderlyingCLITranscript(
        executorID: String,
        cliSessionID: String,
        workspacePath: String?,
        adeckDaemonDataDirectory: String,
        homeDirectory: String
    ) async throws -> String? {
        struct Envelope: Decodable { let path: String? }
        var body: [String: Any] = [
            "executor_id": executorID,
            "cli_session_id": cliSessionID,
            "adeck_daemon_data_dir": adeckDaemonDataDirectory,
            "home_dir": homeDirectory,
        ]
        if let workspacePath { body["workspace_path"] = workspacePath }
        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let key = "locate|\(executorID)|\(cliSessionID)|\(adeckDaemonDataDirectory)"
        let data = try await sendCoalesced(
            coalesceKey: key,
            path: "/v1/agent-core/transcript/locate",
            bodyData: bodyData
        )
        return try JSONDecoder().decode(Envelope.self, from: data).path
    }
}

// MARK: - Manifest & Alias Cache (Zero-Main-Thread-Blocking Read Layer)

/// Thread-safe in-memory + disk-backed cache of the canonical desktop manifest
/// and agent alias table fetched from AdeckDaemon over loopback TCP/IP.
final class AdeckDaemonManifestCache: @unchecked Sendable {
    static let shared = AdeckDaemonManifestCache()

    private let lock = NSLock()
    private var snapshot: AdeckDaemonAgentClient.ManifestSnapshot?
    private var refreshScheduled = false

    private static var diskCacheURL: URL {
        URL(fileURLWithPath: SocketPath.adeckDaemonDataDirectoryPath(), isDirectory: true)
            .appendingPathComponent("manifest-cache.json")
    }

    private init() {
        guard !AdeckDaemonLoopbackTransport.isRunningTests else { return }
        if let data = try? Data(contentsOf: Self.diskCacheURL),
           let cached = try? JSONDecoder().decode(AdeckDaemonAgentClient.ManifestSnapshot.self, from: data),
           cached.desktopManifestJSON.contains("\"builtInSlashCommands\"") {
            self.snapshot = cached
        }
    }

    func currentSnapshot() -> AdeckDaemonAgentClient.ManifestSnapshot? {
        lock.withLock { snapshot }
    }

    func update(_ newSnapshot: AdeckDaemonAgentClient.ManifestSnapshot) {
        lock.withLock {
            snapshot = newSnapshot
            refreshScheduled = false
        }
        if let data = try? JSONEncoder().encode(newSnapshot) {
            let url = Self.diskCacheURL
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: url, options: .atomic)
        }
    }

    func scheduleBackgroundRefresh() {
        let shouldStart: Bool = lock.withLock {
            guard !refreshScheduled else { return false }
            refreshScheduled = true
            return true
        }
        guard shouldStart else { return }
        Task.detached(priority: .utility) {
            _ = try? await AdeckDaemonAgentClient.shared.fetchDesktopManifest()
        }
    }

    /// Fast O(1) canonical desktop agent ID resolution backed by AdeckDaemon's manifest alias map.
    func canonicalDesktopID(_ raw: String) -> String? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        return lock.withLock { snapshot?.aliases[normalized] }
    }
}

/// Bounded in-memory cache for immutable daemon-provided model presets and
/// formatted model display names so `@MainActor` startup and SwiftUI render
/// paths never block on loopback HTTP.
final class AdeckDaemonModelMetadataCache: @unchecked Sendable {
    static let shared = AdeckDaemonModelMetadataCache()

    private static let maxDisplayNameEntries = 256

    private let lock = NSLock()
    private var presetsByAgent: [String: [AdeckDaemonAgentClient.RawLiveModelOption]] = [:]
    private var presetsRefreshInFlight: Set<String> = []
    private var claudeDisplayNames: [String: String] = [:]
    private var displayNameRefreshInFlight: Set<String> = []

    func staticPresets(for agentID: String) -> [AdeckDaemonAgentClient.RawLiveModelOption]? {
        let key = agentID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lock.withLock { presetsByAgent[key] }
    }

    func setStaticPresets(_ presets: [AdeckDaemonAgentClient.RawLiveModelOption], for agentID: String) {
        let key = agentID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        lock.withLock {
            presetsByAgent[key] = presets
            presetsRefreshInFlight.remove(key)
        }
    }

    func scheduleStaticPresetsRefresh(for agentID: String) {
        let key = agentID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        let shouldStart: Bool = lock.withLock {
            guard !presetsRefreshInFlight.contains(key) else { return false }
            presetsRefreshInFlight.insert(key)
            return true
        }
        guard shouldStart else { return }
        Task.detached(priority: .utility) {
            let fetched = try? await AdeckDaemonAgentClient.shared.staticModelPresets(agentID: agentID)
            self.lock.withLock {
                if let fetched, !fetched.isEmpty {
                    self.presetsByAgent[key] = fetched
                }
                _ = self.presetsRefreshInFlight.remove(key)
            }
        }
    }

    func claudeDisplayName(for rawID: String) -> String? {
        lock.withLock { claudeDisplayNames[rawID] }
    }

    func setClaudeDisplayName(_ name: String, for rawID: String) {
        lock.withLock {
            if claudeDisplayNames.count >= Self.maxDisplayNameEntries, claudeDisplayNames[rawID] == nil {
                claudeDisplayNames.removeAll(keepingCapacity: true)
            }
            claudeDisplayNames[rawID] = name
            displayNameRefreshInFlight.remove(rawID)
        }
    }

    func scheduleClaudeDisplayNameRefresh(for rawID: String) {
        let shouldStart: Bool = lock.withLock {
            guard !displayNameRefreshInFlight.contains(rawID) else { return false }
            displayNameRefreshInFlight.insert(rawID)
            return true
        }
        guard shouldStart else { return }
        Task.detached(priority: .utility) {
            _ = AdeckDaemonAgentClient.formatClaudeModelDisplayNameSync(rawID)
            self.lock.withLock {
                _ = self.displayNameRefreshInFlight.remove(rawID)
            }
        }
    }

    func clearForTesting() {
        lock.withLock {
            presetsByAgent.removeAll()
            presetsRefreshInFlight.removeAll()
            claudeDisplayNames.removeAll()
            displayNameRefreshInFlight.removeAll()
        }
    }
}

/// Bounded in-memory positive + negative cache for pure deterministic launch-flag
/// RPCs (`/v1/agent-core/launch-flags/*`). Caches only successful daemon responses
/// (never transport errors) and clears automatically when the daemon PID changes.
final class AdeckDaemonLaunchFlagsCache: @unchecked Sendable {
    static let shared = AdeckDaemonLaunchFlagsCache()

    private static let maxEntriesPerTable = 256

    private struct ProcessKey: Hashable {
        let executablePath: String?
        let arguments: [String]
    }

    private struct MergePermissionKey: Hashable {
        let rawMode: String?
        let agentID: String
        let arguments: [String]
        let overrideExisting: Bool
    }

    private let lock = NSLock()
    private var cachedDaemonPID: Int32?
    private var processExtractions: [ProcessKey: AdeckDaemonAgentClient.RawExtractedAgentInvocation?] = [:]
    private var shellExtractions: [String: AdeckDaemonAgentClient.RawExtractedAgentInvocation?] = [:]
    private var mergedPermissions: [MergePermissionKey: [String]] = [:]
    private var deduplicatedArgs: [[String]: [String]] = [:]

    private func reconcileDaemonPIDLocked(_ pid: Int32?) {
        guard let pid, pid > 0 else { return }
        if cachedDaemonPID != pid {
            cachedDaemonPID = pid
            processExtractions.removeAll(keepingCapacity: true)
            shellExtractions.removeAll(keepingCapacity: true)
            mergedPermissions.removeAll(keepingCapacity: true)
            deduplicatedArgs.removeAll(keepingCapacity: true)
        }
    }

    func lookupProcess(
        executablePath: String?,
        arguments: [String],
        daemonPID: Int32?
    ) -> AdeckDaemonAgentClient.RawExtractedAgentInvocation?? {
        let key = ProcessKey(executablePath: executablePath, arguments: arguments)
        return lock.withLock {
            reconcileDaemonPIDLocked(daemonPID)
            return processExtractions[key]
        }
    }

    func storeProcess(
        _ invocation: AdeckDaemonAgentClient.RawExtractedAgentInvocation?,
        executablePath: String?,
        arguments: [String],
        daemonPID: Int32?
    ) {
        let key = ProcessKey(executablePath: executablePath, arguments: arguments)
        lock.withLock {
            reconcileDaemonPIDLocked(daemonPID)
            if processExtractions.count >= Self.maxEntriesPerTable, processExtractions[key] == nil {
                processExtractions.removeAll(keepingCapacity: true)
            }
            processExtractions[key] = invocation
        }
    }

    func lookupShellCommand(
        _ command: String,
        daemonPID: Int32?
    ) -> AdeckDaemonAgentClient.RawExtractedAgentInvocation?? {
        lock.withLock {
            reconcileDaemonPIDLocked(daemonPID)
            return shellExtractions[command]
        }
    }

    func storeShellCommand(
        _ invocation: AdeckDaemonAgentClient.RawExtractedAgentInvocation?,
        command: String,
        daemonPID: Int32?
    ) {
        lock.withLock {
            reconcileDaemonPIDLocked(daemonPID)
            if shellExtractions.count >= Self.maxEntriesPerTable, shellExtractions[command] == nil {
                shellExtractions.removeAll(keepingCapacity: true)
            }
            shellExtractions[command] = invocation
        }
    }

    func lookupMergedPermission(
        rawMode: String?,
        agentID: String,
        arguments: [String],
        overrideExisting: Bool,
        daemonPID: Int32?
    ) -> [String]? {
        let key = MergePermissionKey(
            rawMode: rawMode,
            agentID: agentID,
            arguments: arguments,
            overrideExisting: overrideExisting
        )
        return lock.withLock {
            reconcileDaemonPIDLocked(daemonPID)
            return mergedPermissions[key]
        }
    }

    func storeMergedPermission(
        _ result: [String],
        rawMode: String?,
        agentID: String,
        arguments: [String],
        overrideExisting: Bool,
        daemonPID: Int32?
    ) {
        let key = MergePermissionKey(
            rawMode: rawMode,
            agentID: agentID,
            arguments: arguments,
            overrideExisting: overrideExisting
        )
        lock.withLock {
            reconcileDaemonPIDLocked(daemonPID)
            if mergedPermissions.count >= Self.maxEntriesPerTable, mergedPermissions[key] == nil {
                mergedPermissions.removeAll(keepingCapacity: true)
            }
            mergedPermissions[key] = result
        }
    }

    func lookupDeduplicated(_ arguments: [String], daemonPID: Int32?) -> [String]? {
        lock.withLock {
            reconcileDaemonPIDLocked(daemonPID)
            return deduplicatedArgs[arguments]
        }
    }

    func storeDeduplicated(_ result: [String], arguments: [String], daemonPID: Int32?) {
        lock.withLock {
            reconcileDaemonPIDLocked(daemonPID)
            if deduplicatedArgs.count >= Self.maxEntriesPerTable, deduplicatedArgs[arguments] == nil {
                deduplicatedArgs.removeAll(keepingCapacity: true)
            }
            deduplicatedArgs[arguments] = result
        }
    }

    func clearForTesting() {
        lock.withLock {
            cachedDaemonPID = nil
            processExtractions.removeAll()
            shellExtractions.removeAll()
            mergedPermissions.removeAll()
            deduplicatedArgs.removeAll()
        }
    }
}

// MARK: - Loopback Transport & Background Synchronous Bridge (Zero FFI)

/// Shared loopback endpoint discovery and synchronous HTTP bridge for background
/// worker threads and synchronous unit tests. Never touches FFI or local CLI parsers;
/// every request flows over pooled loopback TCP/IP to AdeckDaemon.
enum AdeckDaemonLoopbackTransport {
    private static let endpointCacheLock = NSLock()
    private static var cachedEndpoint: AdeckDaemonHTTPEndpoint?
    private static var cachedEndpointAt: Date = .distantPast
    private static let endpointCacheTTL: TimeInterval = 1.0

    static var isRunningTests: Bool {
        AdeckDaemonStoreClient.isRunningTests
    }

    static func invalidateEndpointCache() {
        endpointCacheLock.lock()
        cachedEndpoint = nil
        cachedEndpointAt = .distantPast
        endpointCacheLock.unlock()
    }

    static func resolveLiveEndpoint() -> AdeckDaemonHTTPEndpoint? {
        if isRunningTests {
            if let isolated = AdeckDaemonTestDaemonHost.shared.ensureRunning() {
                return isolated
            }
        }

        let now = Date()
        endpointCacheLock.lock()
        if let cached = cachedEndpoint,
           now.timeIntervalSince(cachedEndpointAt) < endpointCacheTTL,
           kill(pid_t(cached.pid), 0) == 0 {
            endpointCacheLock.unlock()
            return cached
        }
        endpointCacheLock.unlock()

        let resolved = AdeckDaemonHTTPEndpoint.loadLive()
        if let resolved {
            endpointCacheLock.lock()
            cachedEndpoint = resolved
            cachedEndpointAt = now
            endpointCacheLock.unlock()
        }
        return resolved
    }

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "AdeckDaemonLoopbackTransport"
    )

    /// Hard ceiling for any unavoidable synchronous loopback call on the main
    /// thread in production so a restarting or wedged daemon can never freeze
    /// the UI for 12–26 seconds. Healthy loopback calls complete in ~1–5ms.
    static let mainThreadSyncTimeoutCap: TimeInterval = 0.35

    static func effectiveSyncTransportPolicy(
        requestedTimeout: TimeInterval,
        isMainThread: Bool,
        isRunningTests: Bool
    ) -> (timeout: TimeInterval, maxAttempts: Int, semaphoreGrace: TimeInterval) {
        if isMainThread && !isRunningTests {
            return (
                timeout: min(requestedTimeout, mainThreadSyncTimeoutCap),
                maxAttempts: 1,
                semaphoreGrace: 0.05
            )
        }
        return (
            timeout: requestedTimeout,
            maxAttempts: 2,
            semaphoreGrace: 1.0
        )
    }

    private static let sharedRustClientLock = NSLock()
    private static var sharedRustClientPtr: OpaquePointer? = {
        let epPath = SocketPath.adeckDaemonHTTPEndpointFilePath()
        let dataDir = SocketPath.adeckDaemonDataDirectoryPath()
        let sockPath = SocketPath.adeckDaemonControlSocketPath()
        return epPath.withCString { epPtr in
            dataDir.withCString { dirPtr in
                sockPath.withCString { sockPtr in
                    adeck_desk_daemon_client_new(epPtr, dirPtr, sockPtr)
                }
            }
        }
    }()

    static func withSharedRustClient<T>(_ body: (OpaquePointer?) -> T) -> T {
        sharedRustClientLock.lock()
        let ptr = sharedRustClientPtr
        sharedRustClientLock.unlock()
        return body(ptr)
    }

    private static let asyncIOQueue = DispatchQueue(
        label: "dev.adeck.desk-core.loopback-async",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static func executeSyncOverRust(
        endpoint: AdeckDaemonHTTPEndpoint,
        path: String,
        method: String,
        bodyData: Data?,
        extraHeaders: [(String, String)] = [],
        timeout: TimeInterval,
        cancelToken: OpaquePointer? = nil
    ) -> (status: Int32, httpStatus: Int32, body: Data, errorMessage: String?) {
        guard let endpointJSON = DeskCoreFFIJSON.encode(endpoint) else {
            return (Int32(ADECK_DESK_ERR_OTHER.rawValue), 0, Data(), "Failed to encode endpoint")
        }
        let headersJSON: String? = extraHeaders.isEmpty
            ? nil
            : DeskCoreFFIJSON.encode(Dictionary(extraHeaders, uniquingKeysWith: { _, new in new }))
        let timeoutMs = UInt64(max(0.05, timeout) * 1000.0)

        return withSharedRustClient { clientPtr in
            guard let clientPtr else {
                return (Int32(ADECK_DESK_ERR_UNAVAILABLE.rawValue), 0, Data(), "Rust daemon client unavailable")
            }
            var httpStatus: Int32 = 0
            var outETag: UnsafeMutablePointer<CChar>?
            var outBodyPtr: UnsafeMutablePointer<UInt8>?
            var outBodyLen: Int = 0
            var outErrCode: UnsafeMutablePointer<CChar>?
            var outErr: UnsafeMutablePointer<CChar>?

            let call: (UnsafePointer<CChar>?) -> Int32 = { headersPtr in
                method.withCString { methodPtr in
                    path.withCString { pathPtr in
                        endpointJSON.withCString { epPtr in
                            if let bodyData {
                                return bodyData.withUnsafeBytes { rawBuf in
                                    let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                                    return adeck_desk_daemon_client_request(
                                        clientPtr,
                                        methodPtr,
                                        pathPtr,
                                        headersPtr,
                                        base,
                                        rawBuf.count,
                                        timeoutMs,
                                        false,
                                        cancelToken,
                                        epPtr,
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
                                headersPtr,
                                nil,
                                0,
                                timeoutMs,
                                false,
                                cancelToken,
                                epPtr,
                                &httpStatus,
                                &outETag,
                                &outBodyPtr,
                                &outBodyLen,
                                &outErrCode,
                                &outErr
                            )
                        }
                    }
                }
            }

            let status: Int32
            if let headersJSON {
                status = headersJSON.withCString(call)
            } else {
                status = call(nil)
            }

            _ = DeskCoreFFIJSON.takeString(outETag)
            _ = DeskCoreFFIJSON.takeString(outErrCode)
            let body = DeskCoreFFIJSON.takeBytes(outBodyPtr, count: outBodyLen)
            let errMsg = DeskCoreFFIJSON.takeString(outErr)
            return (status, httpStatus, body, errMsg)
        }
    }

    static func executeAsyncOverRust(
        endpoint: AdeckDaemonHTTPEndpoint,
        path: String,
        method: String,
        bodyData: Data?,
        extraHeaders: [(String, String)] = [],
        timeout: TimeInterval
    ) async throws -> Data {
        final class CancelBox: @unchecked Sendable {
            let ptr: OpaquePointer?
            init() { self.ptr = adeck_desk_cancel_token_new() }
            func cancel() {
                if let ptr { adeck_desk_cancel_token_cancel(ptr) }
            }
            deinit {
                if let ptr { adeck_desk_cancel_token_free(ptr) }
            }
        }
        let cancelBox = CancelBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                asyncIOQueue.async {
                    let res = executeSyncOverRust(
                        endpoint: endpoint,
                        path: path,
                        method: method,
                        bodyData: bodyData,
                        extraHeaders: extraHeaders,
                        timeout: timeout,
                        cancelToken: cancelBox.ptr
                    )
                    switch res.status {
                    case Int32(ADECK_DESK_OK.rawValue):
                        continuation.resume(returning: res.httpStatus == 304 ? Data() : res.body)
                    case Int32(ADECK_DESK_ERR_CANCELLED.rawValue):
                        continuation.resume(throwing: CancellationError())
                    case Int32(ADECK_DESK_ERR_TIMEOUT.rawValue):
                        continuation.resume(throwing: URLError(.timedOut))
                    case Int32(ADECK_DESK_ERR_HTTP.rawValue):
                        continuation.resume(throwing: NSError(
                            domain: "AdeckDaemonAgentClient",
                            code: Int(res.httpStatus),
                            userInfo: [NSLocalizedDescriptionKey: res.errorMessage ?? "HTTP \(res.httpStatus)"]
                        ))
                    default:
                        continuation.resume(throwing: URLError(.networkConnectionLost))
                    }
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
    }

    /// Executes a synchronous loopback HTTP request directly through the unified
    /// Rust `Desktop/AdeckDeskCore` client (zero `DispatchSemaphore`). Callers
    /// MUST invoke this off the main thread in production UI paths; async callers
    /// should prefer `await AdeckDaemonAgentClient.shared.*`.
    static func requestSync(
        path: String,
        method: String = "POST",
        bodyObject: Any? = nil,
        timeout: TimeInterval = 12,
        endpointOverride: AdeckDaemonHTTPEndpoint? = nil
    ) -> Data? {
        let bodyData: Data?
        if let bodyObject {
            guard let encoded = try? JSONSerialization.data(withJSONObject: bodyObject) else {
                return nil
            }
            bodyData = encoded
        } else {
            bodyData = nil
        }

        let isMain = Thread.isMainThread
        let policy = effectiveSyncTransportPolicy(
            requestedTimeout: timeout,
            isMainThread: isMain,
            isRunningTests: isRunningTests
        )
        if isMain && !isRunningTests {
            logger.warning(
                "Synchronous daemon loopback call on main thread capped to \(policy.timeout, format: .fixed(precision: 2))s: \(method, privacy: .public) \(path, privacy: .public)"
            )
        }

        for attempt in 0..<policy.maxAttempts {
            guard let endpoint = endpointOverride ?? resolveLiveEndpoint() else {
                return nil
            }
            let res = executeSyncOverRust(
                endpoint: endpoint,
                path: path,
                method: method,
                bodyData: bodyData,
                timeout: policy.timeout
            )
            if res.status == Int32(ADECK_DESK_OK.rawValue), (200..<300).contains(Int(res.httpStatus)) {
                return res.body
            }
            if attempt + 1 < policy.maxAttempts && res.httpStatus == 0 {
                invalidateEndpointCache()
                continue
            }
            return nil
        }
        return nil
    }

    static func decodeSync<T: Decodable>(
        _ type: T.Type,
        path: String,
        method: String = "POST",
        bodyObject: Any? = nil,
        timeout: TimeInterval = 12,
        endpointOverride: AdeckDaemonHTTPEndpoint? = nil
    ) -> T? {
        guard let data = requestSync(
            path: path,
            method: method,
            bodyObject: bodyObject,
            timeout: timeout,
            endpointOverride: endpointOverride
        ) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// Non-blocking async loopback request helper (zero `DispatchSemaphore`).
    static func decodeAsync<T: Decodable>(
        _ type: T.Type,
        path: String,
        method: String = "POST",
        bodyObject: Any? = nil,
        timeout: TimeInterval = 8
    ) async -> T? {
        let bodyData: Data?
        if let bodyObject {
            guard let encoded = try? JSONSerialization.data(withJSONObject: bodyObject) else {
                return nil
            }
            bodyData = encoded
        } else {
            bodyData = nil
        }

        for attempt in 0..<2 {
            guard let endpoint = resolveLiveEndpoint() else {
                return nil
            }
            do {
                let data = try await executeAsyncOverRust(
                    endpoint: endpoint,
                    path: path,
                    method: method,
                    bodyData: bodyData,
                    timeout: timeout
                )
                return try? JSONDecoder().decode(type, from: data)
            } catch {
                if attempt == 0 {
                    invalidateEndpointCache()
                    continue
                }
                return nil
            }
        }
        return nil
    }
}

// MARK: - Typed Facade Methods on AdeckDaemonAgentClient (Background Sync + Async)

extension AdeckDaemonAgentClient {
    /// Returns the canonical desktop manifest JSON from AdeckDaemon (using the
    /// in-memory / disk cache on main-thread cold start to guarantee zero main-thread
    /// blocking while refreshing asynchronously from AdeckDaemon).
    static func desktopManifestJSONSync() -> String? {
        if let cached = AdeckDaemonManifestCache.shared.currentSnapshot() {
            AdeckDaemonManifestCache.shared.scheduleBackgroundRefresh()
            return cached.desktopManifestJSON
        }
        if Thread.isMainThread && !AdeckDaemonLoopbackTransport.isRunningTests {
            AdeckDaemonManifestCache.shared.scheduleBackgroundRefresh()
            return nil
        }
        guard let snapshot = AdeckDaemonLoopbackTransport.decodeSync(
            ManifestSnapshot.self,
            path: "/v1/agent-core/manifest?format=raw_desktop",
            method: "GET"
        ) else {
            return nil
        }
        AdeckDaemonManifestCache.shared.update(snapshot)
        return snapshot.desktopManifestJSON
    }

    static func canonicalDesktopIDSync(_ raw: String) -> String {
        if let hit = AdeckDaemonManifestCache.shared.canonicalDesktopID(raw) {
            return hit
        }
        if Thread.isMainThread && !AdeckDaemonLoopbackTransport.isRunningTests {
            AdeckDaemonManifestCache.shared.scheduleBackgroundRefresh()
        } else {
            if let snapshot = AdeckDaemonLoopbackTransport.decodeSync(
                ManifestSnapshot.self,
                path: "/v1/agent-core/manifest?format=raw_desktop",
                method: "GET"
            ) {
                AdeckDaemonManifestCache.shared.update(snapshot)
                if let hit = AdeckDaemonManifestCache.shared.canonicalDesktopID(raw) {
                    return hit
                }
            }
            struct Envelope: Decodable { let canonicalId: String
                enum CodingKeys: String, CodingKey { case canonicalId = "canonical_id" }
            }
            let encoded = raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? raw
            if let env = AdeckDaemonLoopbackTransport.decodeSync(
                Envelope.self,
                path: "/v1/agent-core/canonical-id?id=\(encoded)",
                method: "GET"
            ) {
                return env.canonicalId
            }
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func parseTokenUsageSync(agentID: String, path: String) -> AgentTokenUsage? {
        guard let resp = AdeckDaemonLoopbackTransport.decodeSync(
            SessionQueryResponse.self,
            path: "/v1/agent-core/session/query",
            bodyObject: [
                "agent_id": agentID,
                "path": path,
                "fields": ["usage"],
            ]
        ), let raw = resp.usage else {
            return nil
        }
        let usage = raw.toAgentTokenUsage()
        return usage.hasData ? usage : nil
    }

    static func parseTokenUsageTurnsSync(
        agentID: String,
        path: String,
        fallbackDate: Date
    ) -> [TokenUsageTurn] {
        guard let resp = AdeckDaemonLoopbackTransport.decodeSync(
            SessionQueryResponse.self,
            path: "/v1/agent-core/session/query",
            bodyObject: [
                "agent_id": agentID,
                "path": path,
                "fields": ["usage_turns"],
                "fallback_epoch_secs": fallbackDate.timeIntervalSince1970,
            ]
        ), let turns = resp.usageTurns else {
            return []
        }
        return turns.map { $0.toTokenUsageTurn() }
    }

    static func parseToolUsesSync(
        agentID: String,
        path: String,
        limit: Int? = nil,
        tail: Int? = nil,
        includeOutput: Bool = true
    ) -> [AgentToolUse] {
        var body: [String: Any] = [
            "agent_id": agentID,
            "path": path,
            "fields": ["tools"],
            "include_tool_output": includeOutput,
        ]
        if let limit { body["limit"] = limit }
        if let tail { body["tail"] = tail }
        guard let resp = AdeckDaemonLoopbackTransport.decodeSync(
            SessionQueryResponse.self,
            path: "/v1/agent-core/session/query",
            bodyObject: body
        ), let tools = resp.tools else {
            return []
        }
        return tools.map { $0.toAgentToolUse() }
    }

    static func parseCodeDiffsSync(
        agentID: String,
        path: String,
        limit: Int? = nil,
        tail: Int? = nil
    ) -> [AgentCodeDiff] {
        var body: [String: Any] = [
            "agent_id": agentID,
            "path": path,
            "fields": ["diffs"],
        ]
        if let limit { body["limit"] = limit }
        if let tail { body["tail"] = tail }
        guard let resp = AdeckDaemonLoopbackTransport.decodeSync(
            SessionQueryResponse.self,
            path: "/v1/agent-core/session/query",
            bodyObject: body
        ), let diffs = resp.diffs else {
            return []
        }
        return diffs.map { $0.toAgentCodeDiff() }
    }

    static func unifiedDiffSync(
        path: String,
        oldText: String,
        newText: String,
        contextLines: Int = 3
    ) -> String? {
        struct Envelope: Decodable { let patch: String? }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/diff/unified",
            bodyObject: [
                "path": path,
                "old_text": oldText,
                "new_text": newText,
                "context_lines": max(0, contextLines),
            ]
        )?.patch
    }

    static func loadContributionDiffsSync(
        sessionID: String,
        logDirectory: String? = nil
    ) -> [AgentCodeDiff] {
        guard !sessionID.isEmpty else { return [] }
        struct Envelope: Decodable { let diffs: [RawCodeDiffRecord]? }
        var body: [String: Any] = ["session_id": sessionID]
        if let logDirectory, !logDirectory.isEmpty {
            body["log_directory"] = logDirectory
        }
        guard let diffs = AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/diff/contribution",
            bodyObject: body
        )?.diffs else {
            return []
        }
        return diffs.map { $0.toAgentCodeDiff() }
    }

    static func parseAgyMediaTurnsSync(path: String) -> [RawAgyTranscriptMediaTurn] {
        guard !path.isEmpty else { return [] }
        return AdeckDaemonLoopbackTransport.decodeSync(
            SessionQueryResponse.self,
            path: "/v1/agent-core/session/query",
            bodyObject: [
                "agent_id": "agy",
                "path": path,
                "fields": ["media_turns"],
            ]
        )?.mediaTurns ?? []
    }

    static func cursorStorePathSync(
        forTranscriptPath path: String,
        sessionID: String? = nil
    ) -> String? {
        struct Envelope: Decodable {
            let dbPath: String?
            enum CodingKeys: String, CodingKey { case dbPath = "db_path" }
        }
        var body: [String: Any] = [
            "transcript_path": path,
            "fields": ["store_path"],
        ]
        if let sessionID, !sessionID.isEmpty {
            body["session_id"] = sessionID
        }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/cursor-store/query",
            bodyObject: body
        )?.dbPath
    }

    static func cursorStoreFreshnessSync(
        forTranscriptPath path: String,
        sessionID: String? = nil
    ) -> RawCursorStoreFreshness? {
        struct Envelope: Decodable {
            let freshness: RawCursorStoreFreshness?
        }
        var body: [String: Any] = [
            "transcript_path": path,
            "fields": ["freshness"],
        ]
        if let sessionID, !sessionID.isEmpty {
            body["session_id"] = sessionID
        }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/cursor-store/query",
            bodyObject: body
        )?.freshness
    }

    static func cursorAuthToken(vscdbPath: String? = nil) async -> String? {
        struct Envelope: Decodable {
            let authToken: String?
            enum CodingKeys: String, CodingKey { case authToken = "auth_token" }
        }
        var body: [String: Any] = ["fields": ["auth_token"]]
        if let vscdbPath, !vscdbPath.isEmpty {
            body["vscdb_path"] = vscdbPath
        }
        return await AdeckDaemonLoopbackTransport.decodeAsync(
            Envelope.self,
            path: "/v1/agent-core/cursor-store/query",
            bodyObject: body
        )?.authToken
    }

    static func loadLatestCodexRateLimits(
        codexHome: String? = nil
    ) async -> RawCodexRolloutRateLimitsSnapshot? {
        struct Envelope: Decodable { let snapshot: RawCodexRolloutRateLimitsSnapshot? }
        var body: [String: Any] = [:]
        if let codexHome, !codexHome.isEmpty {
            body["codex_home"] = codexHome
        }
        return await AdeckDaemonLoopbackTransport.decodeAsync(
            Envelope.self,
            path: "/v1/agent-core/signals/codex-rate-limits",
            bodyObject: body
        )?.snapshot
    }

    static func parseCodexRolloutRateLimitsSync(
        jsonl: String,
        fallbackSecs: Double
    ) -> RawCodexRolloutRateLimitsSnapshot? {
        struct Envelope: Decodable { let snapshot: RawCodexRolloutRateLimitsSnapshot? }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/signals/codex-rate-limits",
            bodyObject: [
                "jsonl": jsonl,
                "fallback_secs": fallbackSecs,
            ]
        )?.snapshot
    }

    static func scanRolloutSessionsResultSync(
        provider: String,
        bases: [String] = [],
        cwd: String? = nil,
        limit: Int? = nil,
        lookbackDays: Int? = nil
    ) -> (ok: Bool, sessions: [RawScannedRolloutSession]) {
        struct Envelope: Decodable {
            let ok: Bool
            let sessions: [RawScannedRolloutSession]?
        }
        var body: [String: Any] = ["provider": provider]
        if !bases.isEmpty { body["bases"] = bases }
        if let cwd { body["cwd"] = cwd }
        if let limit { body["limit"] = limit }
        if let lookbackDays { body["lookback_days"] = lookbackDays }
        guard let env = AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/sessions/scan-rollouts",
            bodyObject: body
        ), env.ok else {
            return (false, [])
        }
        return (true, env.sessions ?? [])
    }

    static func subagentQuickCountSync(
        agentID: String,
        parentSessionID: String,
        transcriptPath: String,
        sessionsRoot: String? = nil
    ) -> Int {
        struct Envelope: Decodable { let count: Int }
        var body: [String: Any] = [
            "kind": "quick_count",
            "agent_id": agentID,
            "parent_session_id": parentSessionID,
            "path": transcriptPath,
        ]
        if let sessionsRoot, !sessionsRoot.isEmpty {
            body["sessions_root"] = sessionsRoot
        }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/subagents/query",
            bodyObject: body
        )?.count ?? 0
    }

    static func discoverSubagentNodesSync(
        agentID: String,
        parentSessionID: String,
        transcriptPath: String,
        sessionsRoot: String? = nil
    ) -> [RawDiscoveredSubagentNode] {
        struct Envelope: Decodable { let nodes: [RawDiscoveredSubagentNode]? }
        var body: [String: Any] = [
            "kind": "discover_tree",
            "agent_id": agentID,
            "parent_session_id": parentSessionID,
            "path": transcriptPath,
        ]
        if let sessionsRoot, !sessionsRoot.isEmpty {
            body["sessions_root"] = sessionsRoot
        }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/subagents/query",
            bodyObject: body
        )?.nodes ?? []
    }

    static func cursorStoreContextUsageSync(fromStoreDB dbPath: String) -> RawCursorContextUsage? {
        struct Envelope: Decodable {
            let contextUsage: RawCursorContextUsage?
            enum CodingKeys: String, CodingKey { case contextUsage = "context_usage" }
        }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/cursor-store/query",
            bodyObject: [
                "db_path": dbPath,
                "fields": ["context_usage"],
            ]
        )?.contextUsage
    }

    static func cursorRootBlobContextUsageSync(_ data: Data) -> (usedTokens: UInt64, windowLimit: UInt64)? {
        guard !data.isEmpty else { return nil }
        struct Envelope: Decodable {
            let contextUsage: RawCursorContextUsage?
            enum CodingKeys: String, CodingKey { case contextUsage = "context_usage" }
        }
        guard let parsed = AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/cursor-store/query",
            bodyObject: [
                "root_blob_base64": data.base64EncodedString(),
                "fields": ["context_usage"],
            ]
        )?.contextUsage else {
            return nil
        }
        return (parsed.usedTokens, parsed.windowLimit)
    }

    static func cursorStoreMessagesJSONSync(fromStoreDB dbPath: String) -> [[String: Any]]? {
        guard let data = AdeckDaemonLoopbackTransport.requestSync(
            path: "/v1/agent-core/cursor-store/query",
            bodyObject: [
                "db_path": dbPath,
                "fields": ["messages"],
            ]
        ),
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let arr = obj["messages"] as? [[String: Any]],
        !arr.isEmpty else {
            return nil
        }
        return arr
    }

    static func parseCodexSubagentMetaResultSync(
        path: String
    ) -> (ok: Bool, meta: RawCodexRolloutSubagentMeta?) {
        struct Envelope: Decodable { let meta: RawCodexRolloutSubagentMeta? }
        guard let envelope = AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/subagents/query",
            bodyObject: ["kind": "codex_meta", "path": path]
        ) else {
            return (false, nil)
        }
        return (true, envelope.meta)
    }

    static func parseCodexSubagentMetaSync(path: String) -> RawCodexRolloutSubagentMeta? {
        parseCodexSubagentMetaResultSync(path: path).meta
    }

    static func parseCodexSubagentMetaPrefixSync(
        _ prefix: String,
        fallbackThreadID: String
    ) -> RawCodexRolloutSubagentMeta? {
        struct Envelope: Decodable { let meta: RawCodexRolloutSubagentMeta? }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/subagents/query",
            bodyObject: [
                "kind": "codex_meta_prefix",
                "prefix": prefix,
                "fallback_thread_id": fallbackThreadID,
            ]
        )?.meta
    }

    static func parseClaudeSubagentMetaSync(path: String) -> RawClaudeSubagentMeta? {
        struct Envelope: Decodable { let meta: RawClaudeSubagentMeta? }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/subagents/query",
            bodyObject: ["kind": "claude_meta", "path": path]
        )?.meta
    }

    static func parseClaudeSubagentStatsSync(path: String) -> RawClaudeSubagentStats? {
        struct Envelope: Decodable { let stats: RawClaudeSubagentStats? }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/subagents/query",
            bodyObject: ["kind": "claude_stats", "path": path]
        )?.stats
    }

    static func parseCodexRolloutStatsSync(path: String) -> RawCodexRolloutStats? {
        struct Envelope: Decodable { let stats: RawCodexRolloutStats? }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/subagents/query",
            bodyObject: ["kind": "codex_stats", "path": path]
        )?.stats
    }

    static func parseCursorParentTaskCallsSync(path: String) -> [RawCursorParentTaskCall] {
        struct Envelope: Decodable { let calls: [RawCursorParentTaskCall]? }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/subagents/query",
            bodyObject: ["kind": "cursor_parent_tasks", "path": path]
        )?.calls ?? []
    }

    static func parseCursorSubagentStatsSync(path: String) -> RawCursorSubagentStats? {
        struct Envelope: Decodable { let stats: RawCursorSubagentStats? }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/subagents/query",
            bodyObject: ["kind": "cursor_stats", "path": path]
        )?.stats
    }

    static func parseAgyInvokeSubagentMetaSync(path: String) -> [String: RawAgyInvokeSubagentMeta] {
        struct Envelope: Decodable {
            let metaByConversation: [String: RawAgyInvokeSubagentMeta]?
            enum CodingKeys: String, CodingKey {
                case metaByConversation = "meta_by_conversation"
            }
        }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/subagents/query",
            bodyObject: ["kind": "agy_invoke_meta", "path": path]
        )?.metaByConversation ?? [:]
    }

    static func agySubagentCountSync(parentSessionID: String, transcriptPath: String) -> Int {
        struct Envelope: Decodable { let count: Int }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/subagents/query",
            bodyObject: [
                "kind": "agy_count",
                "parent_session_id": parentSessionID,
                "path": transcriptPath,
            ]
        )?.count ?? 0
    }

    static func parseLatestCodexSignalsSync(fromJSONL text: String) -> RawTranscriptSignals? {
        struct Envelope: Decodable { let signals: RawTranscriptSignals? }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/signals/parse",
            bodyObject: ["agent_id": "codex", "jsonl": text]
        )?.signals
    }

    static func latestCodexSignalsSync(atPath path: String) -> RawTranscriptSignals? {
        AdeckDaemonLoopbackTransport.decodeSync(
            SessionQueryResponse.self,
            path: "/v1/agent-core/session/query",
            bodyObject: ["agent_id": "codex", "path": path, "fields": ["signals"]]
        )?.signals
    }

    static func parseLatestClaudeSignalsSync(fromJSONL text: String) -> RawTranscriptSignals? {
        struct Envelope: Decodable { let signals: RawTranscriptSignals? }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/signals/parse",
            bodyObject: ["agent_id": "claude", "jsonl": text]
        )?.signals
    }

    static func latestClaudeSignalsSync(atPath path: String) -> RawTranscriptSignals? {
        AdeckDaemonLoopbackTransport.decodeSync(
            SessionQueryResponse.self,
            path: "/v1/agent-core/session/query",
            bodyObject: ["agent_id": "claude", "path": path, "fields": ["signals"]]
        )?.signals
    }

    static func extractCodexFirstLineCwdResultSync(path: String) -> (ok: Bool, cwd: String?) {
        struct Envelope: Decodable { let cwd: String? }
        guard let envelope = AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/cwd/scan",
            bodyObject: ["path": path]
        ) else {
            return (false, nil)
        }
        return (true, envelope.cwd)
    }

    static func extractCodexFirstLineCwdSync(path: String) -> String? {
        extractCodexFirstLineCwdResultSync(path: path).cwd
    }

    static func scanCodexFirstLineCwdBatchResultSync(
        paths: [String]
    ) -> (ok: Bool, results: [String: String]) {
        guard !paths.isEmpty else { return (true, [:]) }
        struct Envelope: Decodable { let results: [String: String] }
        let chunkSize = 128
        var merged: [String: String] = [:]
        merged.reserveCapacity(paths.count)
        var allSucceeded = true
        for start in stride(from: 0, to: paths.count, by: chunkSize) {
            let slice = Array(paths[start..<min(start + chunkSize, paths.count)])
            if let env = AdeckDaemonLoopbackTransport.decodeSync(
                Envelope.self,
                path: "/v1/agent-core/cwd/scan-batch",
                bodyObject: ["paths": slice],
                timeout: 20
            ) {
                for (k, v) in env.results {
                    merged[k] = v
                }
            } else {
                allSucceeded = false
            }
        }
        return (allSucceeded, merged)
    }

    static func scanCodexFirstLineCwdBatchSync(paths: [String]) -> [String: String] {
        scanCodexFirstLineCwdBatchResultSync(paths: paths).results
    }

    static func extractTranscriptTitleResultSync(
        agentID: String,
        path: String
    ) -> (ok: Bool, title: String?) {
        guard let response = AdeckDaemonLoopbackTransport.decodeSync(
            SessionQueryResponse.self,
            path: "/v1/agent-core/session/query",
            bodyObject: ["agent_id": agentID, "path": path, "fields": ["title"]]
        ) else {
            return (false, nil)
        }
        return (true, response.title)
    }

    static func extractTranscriptTitleSync(agentID: String, path: String) -> String? {
        extractTranscriptTitleResultSync(agentID: agentID, path: path).title
    }

    static func loadLiveModelCatalogSync(
        agentID: String,
        workingDirectory: String?,
        homeDirectory: URL
    ) -> RawLiveModelCatalogSnapshot? {
        struct Envelope: Decodable { let catalog: RawLiveModelCatalogSnapshot? }
        var body: [String: Any] = [
            "action": "load",
            "agent_id": agentID,
            "home_directory": homeDirectory.path,
        ]
        if let workingDirectory { body["working_directory"] = workingDirectory }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/model-catalog",
            bodyObject: body
        )?.catalog
    }

    static func staticModelPresetsSync(agentID: String) -> [RawLiveModelOption] {
        if let cached = AdeckDaemonModelMetadataCache.shared.staticPresets(for: agentID) {
            return cached
        }
        if Thread.isMainThread && !AdeckDaemonLoopbackTransport.isRunningTests {
            AdeckDaemonModelMetadataCache.shared.scheduleStaticPresetsRefresh(for: agentID)
            return []
        }
        struct Envelope: Decodable { let presets: [RawLiveModelOption]? }
        guard let presets = AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/model-catalog",
            bodyObject: ["action": "presets", "agent_id": agentID]
        )?.presets else {
            return []
        }
        if !presets.isEmpty {
            AdeckDaemonModelMetadataCache.shared.setStaticPresets(presets, for: agentID)
        }
        return presets
    }

    static func formatClaudeModelDisplayNameSync(_ rawID: String) -> String {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rawID }
        if let cached = AdeckDaemonModelMetadataCache.shared.claudeDisplayName(for: rawID) {
            return cached
        }
        if Thread.isMainThread && !AdeckDaemonLoopbackTransport.isRunningTests {
            AdeckDaemonModelMetadataCache.shared.scheduleClaudeDisplayNameRefresh(for: rawID)
            return rawID
        }
        struct Envelope: Decodable {
            let displayName: String?
            enum CodingKeys: String, CodingKey { case displayName = "display_name" }
        }
        guard let displayName = AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/model-catalog",
            bodyObject: ["action": "format_name", "raw_model_id": rawID]
        )?.displayName else {
            return rawID
        }
        AdeckDaemonModelMetadataCache.shared.setClaudeDisplayName(displayName, for: rawID)
        return displayName
    }

    static func extractLaunchFlagsSync(
        executablePath: String?,
        arguments: [String]
    ) -> RawExtractedAgentInvocation? {
        if (executablePath?.isEmpty ?? true) && arguments.isEmpty {
            return nil
        }
        let daemonPID = AdeckDaemonLoopbackTransport.resolveLiveEndpoint()?.pid
        if let cached = AdeckDaemonLaunchFlagsCache.shared.lookupProcess(
            executablePath: executablePath,
            arguments: arguments,
            daemonPID: daemonPID
        ) {
            return cached
        }
        struct Envelope: Decodable { let invocation: RawExtractedAgentInvocation? }
        var body: [String: Any] = ["arguments": arguments]
        if let executablePath { body["executable_path"] = executablePath }
        guard let envelope = AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/launch-flags/extract",
            bodyObject: body
        ) else {
            return nil
        }
        AdeckDaemonLaunchFlagsCache.shared.storeProcess(
            envelope.invocation,
            executablePath: executablePath,
            arguments: arguments,
            daemonPID: daemonPID
        )
        return envelope.invocation
    }

    static func extractLaunchFlagsSync(fromShellCommand command: String) -> RawExtractedAgentInvocation? {
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let daemonPID = AdeckDaemonLoopbackTransport.resolveLiveEndpoint()?.pid
        if let cached = AdeckDaemonLaunchFlagsCache.shared.lookupShellCommand(
            command,
            daemonPID: daemonPID
        ) {
            return cached
        }
        struct Envelope: Decodable { let invocation: RawExtractedAgentInvocation? }
        guard let envelope = AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/launch-flags/extract",
            bodyObject: ["shell_command": command]
        ) else {
            return nil
        }
        AdeckDaemonLaunchFlagsCache.shared.storeShellCommand(
            envelope.invocation,
            command: command,
            daemonPID: daemonPID
        )
        return envelope.invocation
    }

    static func mergePermissionModeSync(
        _ rawPermissionMode: String?,
        agentID: String,
        arguments: [String],
        overrideExisting: Bool
    ) -> [String] {
        let trimmedMode = rawPermissionMode?.trimmingCharacters(in: .whitespacesAndNewlines)
        if (trimmedMode == nil || trimmedMode!.isEmpty) && arguments.count <= 1 {
            return arguments
        }
        let daemonPID = AdeckDaemonLoopbackTransport.resolveLiveEndpoint()?.pid
        if let cached = AdeckDaemonLaunchFlagsCache.shared.lookupMergedPermission(
            rawMode: rawPermissionMode,
            agentID: agentID,
            arguments: arguments,
            overrideExisting: overrideExisting,
            daemonPID: daemonPID
        ) {
            return cached
        }
        struct Envelope: Decodable { let arguments: [String]? }
        var body: [String: Any] = [
            "agent_id": agentID,
            "arguments": arguments,
            "override_existing": overrideExisting,
        ]
        if let rawPermissionMode { body["raw_permission_mode"] = rawPermissionMode }
        guard let result = AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/launch-flags/merge-permission",
            bodyObject: body
        )?.arguments else {
            return arguments
        }
        AdeckDaemonLaunchFlagsCache.shared.storeMergedPermission(
            result,
            rawMode: rawPermissionMode,
            agentID: agentID,
            arguments: arguments,
            overrideExisting: overrideExisting,
            daemonPID: daemonPID
        )
        return result
    }

    static func deduplicateArgumentsSync(_ arguments: [String]) -> [String] {
        guard arguments.count > 1 else { return arguments }
        let daemonPID = AdeckDaemonLoopbackTransport.resolveLiveEndpoint()?.pid
        if let cached = AdeckDaemonLaunchFlagsCache.shared.lookupDeduplicated(
            arguments,
            daemonPID: daemonPID
        ) {
            return cached
        }
        struct Envelope: Decodable { let arguments: [String]? }
        guard let result = AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/launch-flags/deduplicate",
            bodyObject: ["arguments": arguments]
        )?.arguments else {
            return arguments
        }
        AdeckDaemonLaunchFlagsCache.shared.storeDeduplicated(
            result,
            arguments: arguments,
            daemonPID: daemonPID
        )
        return result
    }

    static func locateUnderlyingCLITranscriptSync(
        executorID: String,
        cliSessionID: String,
        workspacePath: String?,
        adeckDaemonDataDirectory: String,
        homeDirectory: String
    ) -> String? {
        struct Envelope: Decodable { let path: String? }
        var body: [String: Any] = [
            "executor_id": executorID,
            "cli_session_id": cliSessionID,
            "adeck_daemon_data_dir": adeckDaemonDataDirectory,
            "home_dir": homeDirectory,
        ]
        if let workspacePath { body["workspace_path"] = workspacePath }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/transcript/locate",
            bodyObject: body
        )?.path
    }

    static func fetchTranscriptConversationSync(
        agentID: String,
        path: String
    ) -> (messages: [CanonicalTranscriptMessage], turnTimings: [RawTurnTiming])? {
        guard !path.isEmpty,
              let response = AdeckDaemonLoopbackTransport.decodeSync(
                  SessionQueryResponse.self,
                  path: "/v1/agent-core/session/query",
                  bodyObject: [
                      "agent_id": agentID,
                      "path": path,
                      "fields": ["messages", "turn_timings"],
                  ]
              ),
              let messages = response.messages else {
            return nil
        }
        return (messages, response.turnTimings ?? [])
    }

    static func fetchBotTokenUsageSessionsSync(
        databasePath: String? = nil
    ) -> [RawBotTokenUsageSession]? {
        struct Envelope: Decodable {
            let sessions: [RawBotTokenUsageSession]
        }
        if let databasePath, !databasePath.isEmpty {
            return AdeckDaemonLoopbackTransport.decodeSync(
                Envelope.self,
                path: "/v1/agent-core/usage/bot-sessions",
                bodyObject: ["database_path": databasePath]
            )?.sessions
        }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/usage/bot-sessions",
            method: "GET"
        )?.sessions
    }

    static func querySessionsCatalogSync(
        provider: String? = nil,
        cwd: String? = nil,
        limit: Int? = nil,
        afterEpochSecs: Double? = nil
    ) -> [RawCatalogSessionRecord]? {
        struct Envelope: Decodable {
            let sessions: [RawCatalogSessionRecord]
        }
        var body: [String: Any] = [:]
        if let provider, !provider.isEmpty { body["provider"] = provider }
        if let cwd, !cwd.isEmpty { body["cwd"] = cwd }
        if let limit { body["limit"] = limit }
        if let afterEpochSecs { body["after_epoch_secs"] = afterEpochSecs }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/sessions/catalog",
            bodyObject: body
        )?.sessions
    }

    static func fetchRemoteScanScriptSync() -> String? {
        struct Envelope: Decodable {
            let script: String?
        }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/remote/scan-script",
            method: "GET"
        )?.script
    }

    /// Propagates transcript deletions asynchronously to AdeckDaemon
    /// (`POST /v1/agent-core/sessions/delete`) off the main thread so the daemon
    /// immediately evicts parse/incremental/store caches, records deletion
    /// tombstones, and removes companion transcript files without stalling UI.
    static func deleteSessions(
        _ items: [(agent: String, sessionID: String, transcriptPath: String)]
    ) {
        guard !items.isEmpty else { return }
        let paths = items.map(\.transcriptPath)
        let ids = items.map(\.sessionID)
        let payloadItems: [[String: String]] = items.map { item in
            [
                "agent": item.agent,
                "session_id": item.sessionID,
                "transcript_path": item.transcriptPath,
            ]
        }
        Task.detached(priority: .userInitiated) {
            await AdeckDaemonAgentClient.shared.evictCache(paths: paths, sessionIDs: ids)
            _ = AdeckDaemonLoopbackTransport.requestSync(
                path: "/v1/agent-core/sessions/delete",
                method: "POST",
                bodyObject: ["items": payloadItems],
                timeout: 3.0
            )
        }
    }
}

/// Stateful streaming first-line CWD scanner proxied over loopback TCP/IP to AdeckDaemon.
final class AdeckDaemonCodexCwdScannerClient {
    private var pinnedEndpoint: AdeckDaemonHTTPEndpoint?
    private var scannerID: String?
    private(set) var isFinished = false

    init() {
        struct Envelope: Decodable {
            let scannerId: String
            enum CodingKeys: String, CodingKey { case scannerId = "scanner_id" }
        }
        let endpoint = AdeckDaemonLoopbackTransport.resolveLiveEndpoint()
        self.pinnedEndpoint = endpoint
        self.scannerID = AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/cwd/scanners",
            bodyObject: [:],
            endpointOverride: endpoint
        )?.scannerId
        if self.scannerID == nil {
            self.isFinished = true
        }
    }

    deinit {
        if let id = scannerID, !isFinished {
            let endpoint = pinnedEndpoint
            Task.detached(priority: .utility) {
                _ = AdeckDaemonLoopbackTransport.requestSync(
                    path: "/v1/agent-core/cwd/scanners/\(id)",
                    method: "DELETE",
                    endpointOverride: endpoint
                )
            }
        }
    }

    func consume(_ chunk: Data.SubSequence) -> String? {
        guard let id = scannerID, !isFinished, !chunk.isEmpty else { return nil }
        struct Envelope: Decodable {
            let cwd: String?
            let finished: Bool
        }
        let encoded = Data(chunk).base64EncodedString()
        guard let resp = AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/cwd/scanners/\(id)/consume",
            bodyObject: ["bytes_base64": encoded],
            endpointOverride: pinnedEndpoint
        ) else {
            isFinished = true
            return nil
        }
        isFinished = resp.finished || resp.cwd != nil
        return resp.cwd
    }
}

/// Stateful streaming stdout decoder proxied over loopback TCP/IP to AdeckDaemon.
final class AdeckDaemonStreamDecoderClient {
    private let agentID: String
    private var pinnedEndpoint: AdeckDaemonHTTPEndpoint?
    private var decoderID: String?
    private var finished = false

    init(agentID: String) {
        self.agentID = agentID
    }

    deinit {
        if let id = decoderID, !finished {
            let endpoint = pinnedEndpoint
            Task.detached(priority: .utility) {
                _ = AdeckDaemonLoopbackTransport.requestSync(
                    path: "/v1/agent-core/stream/decoders/\(id)",
                    method: "DELETE",
                    endpointOverride: endpoint
                )
            }
        }
    }

    private func ensureDecoderID() -> String? {
        if let id = decoderID { return id }
        struct Envelope: Decodable {
            let decoderId: String
            enum CodingKeys: String, CodingKey { case decoderId = "decoder_id" }
        }
        let endpoint = AdeckDaemonLoopbackTransport.resolveLiveEndpoint()
        self.pinnedEndpoint = endpoint
        let created = AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/stream/decoders",
            bodyObject: ["agent_id": agentID],
            endpointOverride: endpoint
        )?.decoderId
        self.decoderID = created
        return created
    }

    func pushLineEvents(_ line: String) -> [AdeckDaemonAgentClient.RawCanonicalEvent] {
        guard let id = ensureDecoderID() else { return [] }
        struct Envelope: Decodable {
            let events: [AdeckDaemonAgentClient.RawCanonicalEvent]
        }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/stream/decoders/\(id)/lines",
            bodyObject: ["line": line],
            endpointOverride: pinnedEndpoint
        )?.events ?? []
    }

    func pushLines(_ lines: [String]) -> [AdeckDaemonAgentClient.RawCanonicalEvent] {
        guard !lines.isEmpty, let id = ensureDecoderID() else { return [] }
        struct Envelope: Decodable {
            let events: [AdeckDaemonAgentClient.RawCanonicalEvent]
        }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/stream/decoders/\(id)/lines",
            bodyObject: ["lines": lines],
            endpointOverride: pinnedEndpoint
        )?.events ?? []
    }

    @discardableResult
    func pushLine(_ line: String) -> String? {
        guard let id = ensureDecoderID() else { return nil }
        guard let data = AdeckDaemonLoopbackTransport.requestSync(
            path: "/v1/agent-core/stream/decoders/\(id)/lines",
            bodyObject: ["line": line],
            endpointOverride: pinnedEndpoint
        ) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func finish(stderr: String = "") -> AdeckDaemonAgentClient.StreamFinishResult? {
        guard let id = decoderID, !finished else { return nil }
        finished = true
        struct Envelope: Decodable {
            let result: AdeckDaemonAgentClient.StreamFinishResult
        }
        return AdeckDaemonLoopbackTransport.decodeSync(
            Envelope.self,
            path: "/v1/agent-core/stream/decoders/\(id)/finish",
            bodyObject: ["stderr": stderr],
            endpointOverride: pinnedEndpoint
        )?.result
    }
}
