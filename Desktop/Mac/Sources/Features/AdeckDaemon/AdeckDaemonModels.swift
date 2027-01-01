import Foundation
#if os(macOS)
import AdeckCore
#endif

enum AdeckDaemonMessageRole: String, Codable, Sendable {
    case user
    case assistant
    case system
}

enum AdeckDaemonMessageStatus: String, Codable, Sendable {
    case pending
    case streaming
    case final
    case canceled
    case failed
}

enum AdeckDaemonRunState: String, Codable, Sendable {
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

    var isActive: Bool {
        switch self {
        case .planning, .awaitingConfiguration, .queued, .dispatching, .running, .verifying,
             .cancelRequested:
            true
        case .succeeded, .partial, .blocked, .canceled, .failed:
            false
        }
    }

    var requiresConfiguration: Bool { self == .awaitingConfiguration }

    var mayDispatchWorkers: Bool {
        switch self {
        case .queued, .dispatching, .running, .verifying, .cancelRequested:
            true
        case .planning, .awaitingConfiguration, .succeeded, .partial, .blocked, .canceled, .failed:
            false
        }
    }
}

enum AdeckDaemonWorkspace {
    static var appSupportDirectoryName: String {
        Bundle.main.bundleIdentifier ?? "dev.adeck.mac"
    }
    static let directoryName = "daemon"

    enum WorkspaceError: Error, Equatable {
        case pathOccupiedByFile(String)
    }

    static func directoryURL(
        applicationSupportURL: URL? = nil,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fileManager: FileManager = .default,
        defaults: UserDefaults = .standard
    ) -> URL {
        if applicationSupportURL == nil,
           let custom = AdeckDaemonSettings.configuredWorkingDirectoryURL(defaults: defaults) {
            return custom
        }
        return defaultDirectoryURL(
            applicationSupportURL: applicationSupportURL,
            bundleIdentifier: bundleIdentifier,
            fileManager: fileManager
        )
    }

    static func defaultDirectoryURL(
        applicationSupportURL: URL? = nil,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fileManager: FileManager = .default
    ) -> URL {
        if let applicationSupportURL {
            let directory = (bundleIdentifier?.isEmpty == false) ? bundleIdentifier! : "dev.adeck.mac"
            return applicationSupportURL
                .appendingPathComponent(directory, isDirectory: true)
                .appendingPathComponent(directoryName, isDirectory: true)
        }
        #if os(macOS)
        let path = SocketPath.adeckDaemonBotRootPath(
            homeDirectory: fileManager.homeDirectoryForCurrentUser.path,
            bundleIdentifier: bundleIdentifier
        )
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        #else
        return fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".adeck", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent("workspace", isDirectory: true)
        #endif
    }

    @discardableResult
    static func ensureDirectory(
        applicationSupportURL: URL? = nil,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fileManager: FileManager = .default,
        defaults: UserDefaults = .standard
    ) throws -> URL {
        let target = directoryURL(
            applicationSupportURL: applicationSupportURL,
            bundleIdentifier: bundleIdentifier,
            fileManager: fileManager,
            defaults: defaults
        )
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: target.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw WorkspaceError.pathOccupiedByFile(target.path)
            }
        } else {
            try fileManager.createDirectory(
                at: target,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        return target.standardizedFileURL.resolvingSymlinksInPath()
    }

    static func displayPath(
        for url: URL = directoryURL(),
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        let path = url.standardizedFileURL.path
        let home = homeDirectory.standardizedFileURL.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}

enum AdeckDaemonFailure {
    static func message(for code: String) -> String {
        switch code {
        case "claude_not_installed":
            String(localized: "Install Claude Code on this Mac before planning work.")
        case "driver_not_installed":
            String(localized: "Install the selected Bot engine CLI on this Mac, or choose another engine in Settings → Bots.")
        case "adeck_daemon_tools_unavailable":
            String(localized: "The planner could not connect to its workspace and planning tools. No workers were started.")
        case "invalid_workspace":
            String(localized: "The plan's workspace is unavailable. Plan the task again before dispatching workers.")
        case "adeck_daemon_working_directory_unavailable":
            String(localized: "Adeck Daemon could not access its configured working directory. Check the path in Settings → Bots.")
        case "adeck_daemon_snapshot_unavailable":
            String(localized: "The conversation could not be loaded. Check Remote Access and try again.")
        case "adeck_daemon_empty_response", "adeck_daemon_plan_not_submitted":
            String(localized: "The planner returned no usable response. No workers were started.")
        case "adeck_daemon_host_state_lost":
            String(localized: "The planner was interrupted when this Mac restarted. Send your request again.")
        case "adeck_daemon_reported_error", "adeck_daemon_process_failed":
            String(localized: "The selected Bot engine could not complete this request. Check its login, model, and custom arguments, then try again.")
        default:
            String(localized: "Planning failed. No workers were started. Check the connection and try again.")
        }
    }
}

enum AdeckDaemonActionKind: String, Codable, Sendable {
    case inspectWorkspace = "inspect_workspace"
    case assignAgent = "assign_agent"
    case launchAgent = "launch_agent"
}

enum AdeckDaemonActionState: String, Codable, Sendable {
    case started
    case accepted
    case delivered
    case observed
    case unknown
    case failed
}

struct AdeckDaemonToolActivity: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let name: String
    var input: String
    var output: String?
    var hasOutput: Bool?
    var status: String
    var timestampSecs: Double?
    var checklistMeta: AgentChecklistToolMeta?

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

struct AdeckDaemonCodeDiff: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let toolName: String
    let filePath: String
    let patch: String
    let additions: Int
    let deletions: Int
    let turnID: String?
    let timestampSecs: Double?

    enum CodingKeys: String, CodingKey {
        case id, patch, additions, deletions
        case toolName = "tool_name"
        case filePath = "file_path"
        case turnID = "turn_id"
        case timestampSecs = "timestamp_secs"
    }

    func toAgentCodeDiff(fallbackTurnID: String?) -> AgentCodeDiff {
        AgentCodeDiff(
            id: id,
            toolName: toolName,
            filePath: filePath,
            patch: patch,
            additions: additions,
            deletions: deletions,
            turnID: turnID ?? fallbackTurnID,
            timestamp: timestampSecs.map { Date(timeIntervalSince1970: $0) }
        )
    }
}

struct AdeckDaemonResponseSegment: Codable, Equatable, Sendable {
    let text: String
    let timestampSecs: Double?

    enum CodingKeys: String, CodingKey {
        case text
        case timestampSecs = "timestamp_secs"
    }
}

struct AdeckDaemonLiveTranscriptTurn: Codable, Equatable, Sendable {
    let turnID: String?
    let startedAtSecs: Double?
    let activities: [AdeckDaemonToolActivity]
    let diffs: [AdeckDaemonCodeDiff]
    let responseSegments: [AdeckDaemonResponseSegment]

    enum CodingKeys: String, CodingKey {
        case turnID = "turn_id"
        case startedAtSecs = "started_at_secs"
        case activities
        case diffs
        case responseSegments = "responses"
    }
}

struct AdeckDaemonTokenUsage: Codable, Equatable, Hashable, Sendable {
    var inputTokens: UInt64 = 0
    var outputTokens: UInt64 = 0
    var cachedInputTokens: UInt64 = 0
    var cacheWriteTokens: UInt64 = 0
    var lastTurnInputTokens: UInt64 = 0
    var lastTurnCachedInputTokens: UInt64 = 0
    var contextWindow: UInt64?
    var model: String?
    var reportsCache: Bool = false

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

    init(
        inputTokens: UInt64 = 0,
        outputTokens: UInt64 = 0,
        cachedInputTokens: UInt64 = 0,
        cacheWriteTokens: UInt64 = 0,
        lastTurnInputTokens: UInt64 = 0,
        lastTurnCachedInputTokens: UInt64 = 0,
        contextWindow: UInt64? = nil,
        model: String? = nil,
        reportsCache: Bool = false
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.lastTurnInputTokens = lastTurnInputTokens
        self.lastTurnCachedInputTokens = lastTurnCachedInputTokens
        self.contextWindow = contextWindow
        self.model = model
        self.reportsCache = reportsCache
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

    var hasData: Bool {
        inputTokens > 0 || outputTokens > 0 || lastTurnInputTokens > 0 || cachedInputTokens > 0
    }
}

struct AdeckDaemonMessage: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let runID: String?
    let ordinal: Int
    let role: AdeckDaemonMessageRole
    var content: String
    var status: AdeckDaemonMessageStatus
    var revision: Int
    let clientOperationID: String?
    let createdAt: String
    var updatedAt: String
    var activities: [AdeckDaemonToolActivity] = []
    var diffs: [AdeckDaemonCodeDiff] = []
    var responseSegments: [AdeckDaemonResponseSegment] = []
    var usage: AdeckDaemonTokenUsage?
    var turnStartedAtSecs: Double? = nil
    var turnEndedAtSecs: Double? = nil

    enum CodingKeys: String, CodingKey {
        case id, ordinal, role, content, status, revision, activities, diffs, usage
        case responseSegments = "responses"
        case runID = "run_id"
        case clientOperationID = "operation_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case turnStartedAtSecs = "turn_started_at_secs"
        case turnEndedAtSecs = "turn_ended_at_secs"
    }

    init(
        id: String,
        runID: String?,
        ordinal: Int,
        role: AdeckDaemonMessageRole,
        content: String,
        status: AdeckDaemonMessageStatus,
        revision: Int,
        clientOperationID: String?,
        createdAt: String,
        updatedAt: String,
        activities: [AdeckDaemonToolActivity] = [],
        diffs: [AdeckDaemonCodeDiff] = [],
        responseSegments: [AdeckDaemonResponseSegment] = [],
        usage: AdeckDaemonTokenUsage? = nil,
        turnStartedAtSecs: Double? = nil,
        turnEndedAtSecs: Double? = nil
    ) {
        self.id = id
        self.runID = runID
        self.ordinal = ordinal
        self.role = role
        self.content = content
        self.status = status
        self.revision = revision
        self.clientOperationID = clientOperationID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.activities = activities
        self.diffs = diffs
        self.responseSegments = responseSegments
        self.usage = usage
        self.turnStartedAtSecs = turnStartedAtSecs
        self.turnEndedAtSecs = turnEndedAtSecs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        runID = try c.decodeIfPresent(String.self, forKey: .runID)
        ordinal = try c.decode(Int.self, forKey: .ordinal)
        role = try c.decode(AdeckDaemonMessageRole.self, forKey: .role)
        content = try c.decode(String.self, forKey: .content)
        status = try c.decode(AdeckDaemonMessageStatus.self, forKey: .status)
        revision = try c.decode(Int.self, forKey: .revision)
        clientOperationID = try c.decodeIfPresent(String.self, forKey: .clientOperationID)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        updatedAt = try c.decode(String.self, forKey: .updatedAt)
        activities = (try? c.decodeIfPresent([AdeckDaemonToolActivity].self, forKey: .activities)) ?? []
        diffs = (try? c.decodeIfPresent([AdeckDaemonCodeDiff].self, forKey: .diffs)) ?? []
        responseSegments = (try? c.decodeIfPresent([AdeckDaemonResponseSegment].self, forKey: .responseSegments)) ?? []
        usage = try? c.decodeIfPresent(AdeckDaemonTokenUsage.self, forKey: .usage)
        turnStartedAtSecs = try? c.decodeIfPresent(Double.self, forKey: .turnStartedAtSecs)
        turnEndedAtSecs = try? c.decodeIfPresent(Double.self, forKey: .turnEndedAtSecs)
    }
}

struct AdeckDaemonRun: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let userMessageID: String
    let assistantMessageID: String
    var state: AdeckDaemonRunState
    let submissionOperationID: String
    let dispatchGeneration: Int
    var errorCode: String?
    let createdAt: String
    var updatedAt: String
    var startedAt: String?
    var finishedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, state
        case userMessageID = "user_message_id"
        case assistantMessageID = "assistant_message_id"
        case submissionOperationID = "operation_id"
        case dispatchGeneration = "dispatch_generation"
        case errorCode = "error_code"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
    }
}

struct AdeckDaemonAction: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let runID: String
    let ordinal: Int
    let operationID: String
    let kind: AdeckDaemonActionKind
    var targetRef: String?
    var requestSummary: String?
    var resultSummary: String?
    var state: AdeckDaemonActionState
    var revision: Int
    let createdAt: String
    var updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id, ordinal, kind, state, revision
        case runID = "run_id"
        case operationID = "operation_id"
        case targetRef = "target_ref"
        case requestSummary = "request_summary"
        case resultSummary = "result_summary"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

struct AdeckDaemonHostStatus: Codable, Equatable, Sendable {
    let online: Bool
    let supported: Bool
}

enum AdeckDaemonPlanState: String, Codable, Sendable {
    case planning
    case awaitingConfiguration = "awaiting_configuration"
    case ready
    case dispatching
    case running
    case verifying
    case succeeded
    case partial
    case blocked
    case canceled
    case failed
}

enum AdeckDaemonTicketState: String, Codable, Sendable {
    case pending
    case planned
    case ready
    case configured
    case assigned
    case queued
    case running
    case verifying
    case succeeded
    case partial
    case blocked
    case canceled
    case failed
}

enum AdeckDaemonDependencyKind: String, Codable, Sendable {
    case blocks
    case requires
    case related
}

enum AdeckDaemonWorkerMode: String, Codable, CaseIterable, Sendable {
    case newSession = "new_session"
    case resume
}

enum AdeckDaemonReasoningEffort: String, Codable, CaseIterable, Identifiable, Sendable {
    case low
    case medium
    case high
    case xhigh
    case max

    var id: String { rawValue }

    init?(rawConfigValue: String?) {
        guard let rawConfigValue else { return nil }
        switch rawConfigValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "low": self = .low
        case "medium", "med": self = .medium
        case "high": self = .high
        case "xhigh", "extra_high", "extra-high": self = .xhigh
        case "max": self = .max
        default: return nil
        }
    }

    var localizedTitle: String {
        switch self {
        case .low: return String(localized: "Low")
        case .medium: return String(localized: "Medium")
        case .high: return String(localized: "High")
        case .xhigh: return String(localized: "XHigh")
        case .max: return String(localized: "Max")
        }
    }
}

/// Per-turn execution parameters explicitly selected in the Bot composer so the
/// dispatched coordinator turn always matches the visible composer pills.
struct AdeckDaemonTurnExecutionOverrides: Equatable, Sendable {
    var coordinatorCLI: String?
    var model: String?
    var reasoningEffort: String?
    var permissionMode: String?
}

enum AdeckDaemonExecutionMode: String, Codable, CaseIterable, Sendable {
    case managed
    case autonomous
}

struct AdeckDaemonAssignmentProfile: Codable, Equatable, Sendable {
    var template: String?
    var provider: String?
    var model: String?
    var reasoningMode: String?
    var reasoningEffort: AdeckDaemonReasoningEffort?
    var executionMode: AdeckDaemonExecutionMode?
    var instructions: String?
    var mode: AdeckDaemonWorkerMode?
    var resumeSessionID: String?

    enum CodingKeys: String, CodingKey {
        case template, provider, model, mode, instructions, effort
        case reasoningMode = "reasoning_mode"
        case reasoningEffort = "reasoning_effort"
        case executionMode = "execution_mode"
        case resumeSessionID = "resume_session_id"
    }

    init(
        template: String? = nil,
        provider: String? = nil,
        model: String? = nil,
        reasoningMode: String? = nil,
        reasoningEffort: AdeckDaemonReasoningEffort? = nil,
        executionMode: AdeckDaemonExecutionMode? = nil,
        instructions: String? = nil,
        mode: AdeckDaemonWorkerMode? = nil,
        resumeSessionID: String? = nil
    ) {
        self.template = template
        self.provider = provider
        self.model = model
        self.reasoningMode = reasoningMode
        self.reasoningEffort = reasoningEffort
        self.executionMode = executionMode
        self.instructions = instructions
        self.mode = mode
        self.resumeSessionID = resumeSessionID
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        template = try values.decodeIfPresent(String.self, forKey: .template)
        provider = try values.decodeIfPresent(String.self, forKey: .provider)
        model = try values.decodeIfPresent(String.self, forKey: .model)
        reasoningMode = try values.decodeIfPresent(String.self, forKey: .reasoningMode)
        reasoningEffort = try values.decodeIfPresent(AdeckDaemonReasoningEffort.self, forKey: .reasoningEffort)
            ?? values.decodeIfPresent(AdeckDaemonReasoningEffort.self, forKey: .effort)
        executionMode = try values.decodeIfPresent(AdeckDaemonExecutionMode.self, forKey: .executionMode)
        instructions = try values.decodeIfPresent(String.self, forKey: .instructions)
        mode = try values.decodeIfPresent(AdeckDaemonWorkerMode.self, forKey: .mode)
        resumeSessionID = try values.decodeIfPresent(String.self, forKey: .resumeSessionID)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(template, forKey: .template)
        try values.encodeIfPresent(provider, forKey: .provider)
        try values.encodeIfPresent(model, forKey: .model)
        try values.encodeIfPresent(reasoningMode, forKey: .reasoningMode)
        try values.encodeIfPresent(reasoningEffort, forKey: .reasoningEffort)
        try values.encodeIfPresent(executionMode, forKey: .executionMode)
        try values.encodeIfPresent(instructions, forKey: .instructions)
        try values.encodeIfPresent(mode, forKey: .mode)
        try values.encodeIfPresent(resumeSessionID, forKey: .resumeSessionID)
    }

    static let empty = AdeckDaemonAssignmentProfile()
    static let managedDefault = AdeckDaemonAssignmentProfile(
        template: "general-worker",
        provider: "claude",
        model: "opus",
        reasoningMode: "adaptive",
        reasoningEffort: .high,
        executionMode: .managed,
        mode: .newSession
    )
}

struct AdeckDaemonDependency: Identifiable, Codable, Equatable, Sendable {
    var id: String { "\(ticketID):\(kind.rawValue)" }
    let ticketID: String
    let kind: AdeckDaemonDependencyKind

    enum CodingKeys: String, CodingKey {
        case kind
        case ticketID = "ticket_id"
    }
}

struct AdeckDaemonTicket: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let title: String
    let detail: String?
    let parentID: String?
    var state: AdeckDaemonTicketState
    var dependencies: [AdeckDaemonDependency]
    var assignmentProfile: AdeckDaemonAssignmentProfile?
    var capabilityDiagnostics: [String]
    var acceptanceCriteria: [String]

    enum CodingKeys: String, CodingKey {
        case id, title, detail, description, state, dependencies
        case parentID = "parent_id"
        case dependsOn = "depends_on"
        case assignmentProfile = "assignment_profile"
        case capabilityDiagnostics = "capability_diagnostics"
        case acceptanceCriteria = "acceptance_criteria"
    }

    init(
        id: String,
        title: String,
        detail: String? = nil,
        parentID: String? = nil,
        state: AdeckDaemonTicketState = .pending,
        dependencies: [AdeckDaemonDependency] = [],
        assignmentProfile: AdeckDaemonAssignmentProfile? = nil,
        capabilityDiagnostics: [String] = [],
        acceptanceCriteria: [String] = []
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.parentID = parentID
        self.state = state
        self.dependencies = dependencies
        self.assignmentProfile = assignmentProfile
        self.capabilityDiagnostics = capabilityDiagnostics
        self.acceptanceCriteria = acceptanceCriteria
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        detail = try values.decodeIfPresent(String.self, forKey: .detail)
            ?? values.decodeIfPresent(String.self, forKey: .description)
        parentID = try values.decodeIfPresent(String.self, forKey: .parentID)
        state = try values.decodeIfPresent(AdeckDaemonTicketState.self, forKey: .state) ?? .pending
        if let value = try values.decodeIfPresent([AdeckDaemonDependency].self, forKey: .dependencies) {
            dependencies = value
        } else {
            dependencies = try values.decodeIfPresent([String].self, forKey: .dependsOn)?.map {
                AdeckDaemonDependency(ticketID: $0, kind: .requires)
            } ?? []
        }
        assignmentProfile = try values.decodeIfPresent(AdeckDaemonAssignmentProfile.self, forKey: .assignmentProfile)
        capabilityDiagnostics = try values.decodeIfPresent([String].self, forKey: .capabilityDiagnostics) ?? []
        acceptanceCriteria = try values.decodeIfPresent([String].self, forKey: .acceptanceCriteria) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(title, forKey: .title)
        try values.encodeIfPresent(detail, forKey: .detail)
        try values.encodeIfPresent(parentID, forKey: .parentID)
        try values.encode(state, forKey: .state)
        try values.encode(dependencies, forKey: .dependencies)
        try values.encodeIfPresent(assignmentProfile, forKey: .assignmentProfile)
        try values.encode(capabilityDiagnostics, forKey: .capabilityDiagnostics)
        try values.encode(acceptanceCriteria, forKey: .acceptanceCriteria)
    }
}

struct AdeckDaemonPlan: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var revision: Int
    var state: AdeckDaemonPlanState
    var tickets: [AdeckDaemonTicket]
    var defaultAssignmentProfile: AdeckDaemonAssignmentProfile?
    var configurationConfirmed: Bool

    enum CodingKeys: String, CodingKey {
        case id, revision, state, tickets
        case defaultAssignmentProfile = "default_assignment_profile"
        case configurationConfirmed = "configuration_confirmed"
    }

    init(
        id: String,
        revision: Int = 0,
        state: AdeckDaemonPlanState = .planning,
        tickets: [AdeckDaemonTicket] = [],
        defaultAssignmentProfile: AdeckDaemonAssignmentProfile? = nil,
        configurationConfirmed: Bool = false
    ) {
        self.id = id
        self.revision = revision
        self.state = state
        self.tickets = tickets
        self.defaultAssignmentProfile = defaultAssignmentProfile
        self.configurationConfirmed = configurationConfirmed
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        revision = try values.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        state = try values.decodeIfPresent(AdeckDaemonPlanState.self, forKey: .state) ?? .planning
        tickets = try values.decodeIfPresent([AdeckDaemonTicket].self, forKey: .tickets) ?? []
        defaultAssignmentProfile = try values.decodeIfPresent(
            AdeckDaemonAssignmentProfile.self, forKey: .defaultAssignmentProfile)
        configurationConfirmed = try values.decodeIfPresent(
            Bool.self, forKey: .configurationConfirmed) ?? false
    }

    var mayDispatchWorkers: Bool {
        configurationConfirmed && state != .planning && state != .awaitingConfiguration
    }
}

struct AdeckDaemonConversationSnapshot: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let deviceID: String
    var title: String?
    var version: Int
    var latestEventSequence: Int
    var messages: [AdeckDaemonMessage]
    var activeRun: AdeckDaemonRun?
    var actions: [AdeckDaemonAction]
    var plan: AdeckDaemonPlan?
    var adeckDaemonProjectID: String?
    let host: AdeckDaemonHostStatus
    var pinned: Bool?
    var pinnedAt: String?
    let createdAt: String?
    var updatedAt: String?
    var agentID: String? = nil
    var channelID: String? = nil
    var channelKind: String? = nil
    var transcriptAgentID: String? = nil
    var transcriptPath: String? = nil
    var liveTranscriptTurn: AdeckDaemonLiveTranscriptTurn? = nil

    var effectiveBotID: String {
        let trimmed = (agentID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "assistant" : trimmed
    }

    enum CodingKeys: String, CodingKey {
        case id, title, version, messages, actions, plan, host, pinned
        case adeckDaemonProjectID = "adeck_daemon_project_id"
        case deviceID = "device_id"
        case latestEventSequence = "latest_event_sequence"
        case activeRun = "active_run"
        case pinnedAt = "pinned_at"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case agentID = "agent_id"
        case channelID = "channel_id"
        case channelKind = "channel_kind"
        case transcriptAgentID = "transcript_agent_id"
        case transcriptPath = "transcript_path"
        case liveTranscriptTurn = "live_transcript_turn"
    }
}

/// Semantic origin of a Bot session used to pick a restrained leading icon in the sidebar rail.
enum AdeckDaemonSessionSourceKind: Equatable, Sendable {
    case cron
    case wechat
    case feishu
    case webhook
    case cli
    case local
}

struct AdeckDaemonConversationSummary: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let deviceID: String
    let title: String?
    let preview: String?
    let messageCount: Int
    let hasActiveRun: Bool
    let activeRunState: AdeckDaemonRunState?
    let adeckDaemonProjectID: String?
    let pinned: Bool
    let pinnedAt: String?
    let createdAt: String?
    let updatedAt: String?
    let channelKind: String?
    let workspacePath: String?
    let executorID: String?
    let targetID: String?
    let coordinatorCLISessionID: String?
    let agentID: String?
    let channelID: String?
    let sessionKey: String?

    var effectiveBotID: String {
        let trimmed = (agentID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "assistant" : trimmed
    }

    var isLiveRunning: Bool {
        guard hasActiveRun, let state = activeRunState else { return false }
        return state == .queued || state == .dispatching || state == .running
            || state == .cancelRequested
    }

    var hasExplicitTitle: Bool {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
    }

    var resolvedTitle: String {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return String(localized: "New Session")
    }

    /// Whether this session was triggered by a scheduled Cron job.
    var isCronSession: Bool {
        if let key = sessionKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           key.hasPrefix("cron:") {
            return true
        }
        if (channelKind ?? "").lowercased() == "cron" {
            return true
        }
        let trimmedTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmedTitle.hasPrefix("cron:") || trimmedTitle.hasPrefix("cron：")
    }

    /// Extracts `<job_id>` from canonical `cron:<job_id>:run:<run_id>` session keys.
    var cronJobID: String? {
        guard let key = sessionKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            return nil
        }
        let parts = key.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2,
              parts[0].lowercased() == "cron",
              !parts[1].isEmpty else {
            return nil
        }
        return String(parts[1])
    }

    /// Stable grouping key for collapsing repeated runs of the same Cron job in the sidebar.
    var cronDeduplicationKey: String? {
        guard isCronSession else { return nil }
        if let jobID = cronJobID {
            return "job:\(jobID)"
        }
        return "title:\(railDisplayTitle.lowercased())"
    }

    /// Compact title for sidebar rows: strips the redundant `"Cron: "` prefix because
    /// the leading schedule icon already identifies Cron sessions.
    var railDisplayTitle: String {
        let base = resolvedTitle
        guard isCronSession else { return base }
        let lowered = base.lowercased()
        let prefixLength: Int?
        if lowered.hasPrefix("cron:") {
            prefixLength = 5
        } else if lowered.hasPrefix("cron：") {
            prefixLength = 5
        } else {
            prefixLength = nil
        }
        guard let prefixLength else { return base }
        let stripped = String(base.dropFirst(prefixLength)).trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? base : stripped
    }

    var railSourceKind: AdeckDaemonSessionSourceKind {
        if isCronSession { return .cron }
        switch (channelKind ?? "").lowercased() {
        case "wechat_claw", "wechat":
            return .wechat
        case "feishu_cli", "feishu":
            return .feishu
        case "webhook":
            return .webhook
        case "cli":
            return .cli
        default:
            return .local
        }
    }

    var effectiveWorkspacePath: String? {
        let candidate = (workspacePath ?? preview ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return candidate.isEmpty ? nil : candidate
    }

    var workspaceDisplayName: String? {
        guard let path = effectiveWorkspacePath else { return nil }
        let standardized = (path as NSString).standardizingPath
        let name = (standardized as NSString).lastPathComponent
        if !name.isEmpty, name != "/" {
            return name
        }
        return standardized
    }

    /// True when the workspace path points to Adeck's default Bot scratch directory
    /// (`.../bot` or `.../bot/<Bot>/Session<N>-...`) rather than a user project repository.
    var isAutoGeneratedBotWorkspace: Bool {
        guard let path = effectiveWorkspacePath else { return true }
        let standardized = (path as NSString).standardizingPath
        let loweredPath = standardized.lowercased()
        if loweredPath.contains("/.adeck/daemon/bot/")
            || loweredPath.hasSuffix("/.adeck/daemon/bot")
            || loweredPath.contains("/.adeck/workspaces/bot/")
            || loweredPath.hasSuffix("/.adeck/workspaces/bot") {
            return true
        }
        let name = (standardized as NSString).lastPathComponent
        let loweredName = name.lowercased()
        if loweredName == "bot" {
            return true
        }
        if loweredName.hasPrefix("session"),
           loweredName.contains("-") || loweredName.contains("_") {
            let suffix = loweredName.dropFirst("session".count)
            if let first = suffix.first, first.isNumber || first == "_" || first == "-" {
                return true
            }
        }
        return false
    }

    /// Project directory display name with default/auto-generated Bot scratch folders omitted.
    var meaningfulWorkspaceDisplayName: String? {
        guard !isAutoGeneratedBotWorkspace else { return nil }
        return workspaceDisplayName
    }

    var channelBadgeLabel: String? {
        if isCronSession {
            return String(localized: "Cron")
        }
        switch (channelKind ?? "").lowercased() {
        case "feishu_cli", "feishu":
            return String(localized: "Feishu")
        case "wechat_claw", "wechat":
            return String(localized: "WeChat")
        case "webhook":
            return String(localized: "Webhook")
        case "cli":
            return "CLI"
        default:
            return nil
        }
    }

    var isExternalChannel: Bool {
        let kind = (channelKind ?? "").lowercased()
        return !kind.isEmpty && kind != "mac_client"
    }

    var shortID: String {
        String(id.prefix(6))
    }

    enum CodingKeys: String, CodingKey {
        case id, title, preview, pinned
        case deviceID = "device_id"
        case messageCount = "message_count"
        case hasActiveRun = "has_active_run"
        case activeRunState = "active_run_state"
        case adeckDaemonProjectID = "adeck_daemon_project_id"
        case pinnedAt = "pinned_at"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case channelKind = "channel_kind"
        case workspacePath = "workspace_path"
        case executorID = "executor_id"
        case targetID = "target_id"
        case coordinatorCLISessionID = "coordinator_cli_session_id"
        case agentID = "agent_id"
        case channelID = "channel_id"
        case sessionKey = "session_key"
    }

    init(
        id: String,
        deviceID: String,
        title: String?,
        preview: String?,
        messageCount: Int,
        hasActiveRun: Bool,
        activeRunState: AdeckDaemonRunState?,
        adeckDaemonProjectID: String?,
        pinned: Bool = false,
        pinnedAt: String? = nil,
        createdAt: String?,
        updatedAt: String?,
        channelKind: String? = nil,
        workspacePath: String? = nil,
        executorID: String? = nil,
        targetID: String? = nil,
        coordinatorCLISessionID: String? = nil,
        agentID: String? = nil,
        channelID: String? = nil,
        sessionKey: String? = nil
    ) {
        self.id = id
        self.deviceID = deviceID
        self.title = title
        self.preview = preview
        self.messageCount = messageCount
        self.hasActiveRun = hasActiveRun
        self.activeRunState = activeRunState
        self.adeckDaemonProjectID = adeckDaemonProjectID
        self.pinned = pinned
        self.pinnedAt = pinnedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.channelKind = channelKind
        self.workspacePath = workspacePath
        self.executorID = executorID
        self.targetID = targetID
        self.coordinatorCLISessionID = coordinatorCLISessionID
        self.agentID = agentID
        self.channelID = channelID
        self.sessionKey = sessionKey
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        deviceID = try values.decode(String.self, forKey: .deviceID)
        title = try values.decodeIfPresent(String.self, forKey: .title)
        preview = try values.decodeIfPresent(String.self, forKey: .preview)
        messageCount = try values.decodeIfPresent(Int.self, forKey: .messageCount) ?? 0
        hasActiveRun = try values.decodeIfPresent(Bool.self, forKey: .hasActiveRun) ?? false
        activeRunState = try values.decodeIfPresent(AdeckDaemonRunState.self, forKey: .activeRunState)
        adeckDaemonProjectID = try values.decodeIfPresent(String.self, forKey: .adeckDaemonProjectID)
        pinned = try values.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        pinnedAt = try values.decodeIfPresent(String.self, forKey: .pinnedAt)
        createdAt = try values.decodeIfPresent(String.self, forKey: .createdAt)
        updatedAt = try values.decodeIfPresent(String.self, forKey: .updatedAt)
        channelKind = try values.decodeIfPresent(String.self, forKey: .channelKind)
        workspacePath = try values.decodeIfPresent(String.self, forKey: .workspacePath)
        executorID = try values.decodeIfPresent(String.self, forKey: .executorID)
        targetID = try values.decodeIfPresent(String.self, forKey: .targetID)
        coordinatorCLISessionID = try values.decodeIfPresent(String.self, forKey: .coordinatorCLISessionID)
        agentID = try values.decodeIfPresent(String.self, forKey: .agentID)
        channelID = try values.decodeIfPresent(String.self, forKey: .channelID)
        sessionKey = try values.decodeIfPresent(String.self, forKey: .sessionKey)
    }
}

struct AdeckDaemonConversationListResponse: Codable, Equatable, Sendable {
    let items: [AdeckDaemonConversationSummary]
}

struct AdeckDaemonConversationDeleteResult: Codable, Equatable, Sendable {
    let deleted: Bool
    let id: String
}

struct AdeckDaemonSubmission: Codable, Sendable {
    let conversationID: String
    let version: Int
    let run: AdeckDaemonRun
    let userMessage: AdeckDaemonMessage?
    let assistantMessage: AdeckDaemonMessage?
    let deduplicated: Bool

    enum CodingKeys: String, CodingKey {
        case version, run, deduplicated
        case conversationID = "conversation_id"
        case userMessage = "user_message"
        case assistantMessage = "assistant_message"
    }
}

struct AdeckDaemonCancelResult: Codable, Sendable {
    let run: AdeckDaemonRun
    let version: Int
    let deduplicated: Bool
}

struct AdeckDaemonDispatch: Equatable, Sendable {
    enum Kind: String, Sendable {
        case start = "bot_run_start"
        case cancel = "bot_run_cancel"
    }

    let kind: Kind
    let conversationID: String
    let runID: String
    let dispatchGeneration: Int
    let lease: String
    let sessionGeneration: Int
    let nextHostSequence: Int
    let sessionID: String?
    let reconcile: Bool
    let userMessage: String?
    let isLocal: Bool

    init(
        kind: Kind,
        conversationID: String,
        runID: String,
        dispatchGeneration: Int,
        lease: String,
        sessionGeneration: Int,
        nextHostSequence: Int,
        sessionID: String? = nil,
        reconcile: Bool = false,
        userMessage: String? = nil,
        isLocal: Bool = false
    ) {
        self.kind = kind
        self.conversationID = conversationID
        self.runID = runID
        self.dispatchGeneration = dispatchGeneration
        self.lease = lease
        self.sessionGeneration = sessionGeneration
        self.nextHostSequence = nextHostSequence
        self.sessionID = sessionID
        self.reconcile = reconcile
        self.userMessage = userMessage
        self.isLocal = isLocal
    }

    init?(frame: [String: Any]) {
        guard let rawKind = frame["type"] as? String,
              let kind = Kind(rawValue: rawKind),
              let conversationID = frame["conversation_id"] as? String,
              UUID(uuidString: conversationID) != nil,
              let runID = frame["run_id"] as? String,
              UUID(uuidString: runID) != nil,
              let dispatchGeneration = frame["dispatch_generation"] as? Int,
              dispatchGeneration > 0,
              let lease = frame["lease"] as? String,
              !lease.isEmpty,
              let sessionGeneration = frame["session_generation"] as? Int,
              sessionGeneration >= 0,
              let nextHostSequence = frame["next_host_sequence"] as? Int,
              nextHostSequence > 0 else { return nil }
        self.kind = kind
        self.conversationID = conversationID
        self.runID = runID
        self.dispatchGeneration = dispatchGeneration
        self.lease = lease
        self.sessionGeneration = sessionGeneration
        self.nextHostSequence = nextHostSequence
        self.sessionID = frame["session_id"] as? String
        self.reconcile = frame["reconcile"] as? Bool ?? false
        self.userMessage = frame["user_message"] as? String
        self.isLocal = false
    }
}

struct AdeckDaemonActionUpdate: Equatable, Sendable {
    let operationID: String
    let ordinal: Int
    let kind: AdeckDaemonActionKind
    let state: AdeckDaemonActionState
    let targetRef: String?
    let requestSummary: String?
    let resultSummary: String?
}

struct AdeckDaemonProjectReference: Codable, Equatable, Sendable {
    let id: String
    let deviceID: String
    let conversationID: String
    let runID: String
    let objective: String
    let state: AdeckDaemonPlanState
    let version: Int
    let currentPlanRevisionID: String?
    let configurationRevision: Int
    let latestEventSequence: Int

    enum CodingKeys: String, CodingKey {
        case id, objective, state, version
        case deviceID = "device_id"
        case conversationID = "conversation_id"
        case runID = "run_id"
        case currentPlanRevisionID = "current_plan_revision_id"
        case configurationRevision = "configuration_revision"
        case latestEventSequence = "latest_event_sequence"
    }
}

struct AdeckDaemonPlanRevisionReference: Codable, Equatable, Sendable {
    let id: String
    let number: Int
    let contentHash: String
    let objective: String
    let createdAt: String?

    enum CodingKeys: String, CodingKey {
        case id, number, objective
        case contentHash = "content_hash"
        case createdAt = "created_at"
    }
}

struct AdeckDaemonProfileRecord: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let ticketID: String
    let configurationRevision: Int
    let template: String
    let provider: String
    let model: String
    let reasoningMode: String
    let effort: AdeckDaemonReasoningEffort
    let executionMode: AdeckDaemonExecutionMode
    let instructions: String
    let profileHash: String

    enum CodingKeys: String, CodingKey {
        case id, template, provider, model, effort, instructions
        case ticketID = "ticket_id"
        case configurationRevision = "configuration_revision"
        case reasoningMode = "reasoning_mode"
        case executionMode = "execution_mode"
        case profileHash = "profile_hash"
    }

    var assignmentProfile: AdeckDaemonAssignmentProfile {
        AdeckDaemonAssignmentProfile(
            template: template,
            provider: provider,
            model: model,
            reasoningMode: reasoningMode,
            reasoningEffort: effort,
            executionMode: executionMode,
            instructions: instructions,
            mode: .newSession
        )
    }
}

struct AdeckDaemonAssignmentRecord: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let ticketID: String
    let profileID: String
    let attempt: Int
    let state: String
    let definitionHash: String
    let version: Int
    let startedAt: String?
    let finishedAt: String?

    init(
        id: String,
        ticketID: String,
        profileID: String,
        attempt: Int,
        state: String,
        definitionHash: String,
        version: Int,
        startedAt: String? = nil,
        finishedAt: String? = nil
    ) {
        self.id = id
        self.ticketID = ticketID
        self.profileID = profileID
        self.attempt = attempt
        self.state = state
        self.definitionHash = definitionHash
        self.version = version
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, attempt, state, version
        case ticketID = "ticket_id"
        case profileID = "profile_id"
        case definitionHash = "definition_hash"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
    }
}

enum AdeckDaemonWorktreePolicy: String, Codable, CaseIterable, Sendable {
    case fresh = "fresh"
    case reusePrevious = "reuse_previous"
    case sharedWorkspace = "shared_workspace"
}

struct AdeckDaemonAttentionRecord: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let ticketID: String?
    let assignmentID: String?
    let kind: String
    let severity: String
    let state: String
    let summary: String
    let question: String?
    let options: [String]
    let resolution: String?
    let version: Int
    let createdAt: String?
    let updatedAt: String?
    let resolvedAt: String?

    var isOpen: Bool { state == "open" }
    var displayQuestion: String {
        if let question, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return question
        }
        return summary
    }

    init(
        id: String,
        ticketID: String? = nil,
        assignmentID: String? = nil,
        kind: String,
        severity: String = "warning",
        state: String = "open",
        summary: String,
        question: String? = nil,
        options: [String] = [],
        resolution: String? = nil,
        version: Int = 0,
        createdAt: String? = nil,
        updatedAt: String? = nil,
        resolvedAt: String? = nil
    ) {
        self.id = id
        self.ticketID = ticketID
        self.assignmentID = assignmentID
        self.kind = kind
        self.severity = severity
        self.state = state
        self.summary = summary
        self.question = question
        self.options = options
        self.resolution = resolution
        self.version = version
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.resolvedAt = resolvedAt
    }

    private struct DetailsPayload: Codable {
        let question: String?
        let options: [String]?
        let resolution: String?
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, severity, state, summary, details, version
        case ticketID = "ticket_id"
        case assignmentID = "assignment_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case resolvedAt = "resolved_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        ticketID = try c.decodeIfPresent(String.self, forKey: .ticketID)
        assignmentID = try c.decodeIfPresent(String.self, forKey: .assignmentID)
        kind = try c.decode(String.self, forKey: .kind)
        severity = try c.decodeIfPresent(String.self, forKey: .severity) ?? "warning"
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "open"
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        let details = try? c.decodeIfPresent(DetailsPayload.self, forKey: .details)
        question = details?.question
        options = details?.options ?? []
        resolution = details?.resolution
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 0
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
        resolvedAt = try c.decodeIfPresent(String.self, forKey: .resolvedAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(ticketID, forKey: .ticketID)
        try c.encodeIfPresent(assignmentID, forKey: .assignmentID)
        try c.encode(kind, forKey: .kind)
        try c.encode(severity, forKey: .severity)
        try c.encode(state, forKey: .state)
        try c.encode(summary, forKey: .summary)
        let details = DetailsPayload(
            question: question,
            options: options.isEmpty ? nil : options,
            resolution: resolution
        )
        try c.encode(details, forKey: .details)
        try c.encode(version, forKey: .version)
        try c.encodeIfPresent(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(updatedAt, forKey: .updatedAt)
        try c.encodeIfPresent(resolvedAt, forKey: .resolvedAt)
    }
}

struct AdeckDaemonVerificationRecord: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let ticketID: String
    let assignmentID: String?
    let state: String
    let verifier: String
    let summary: String
    let evidence: [String: String]?
    let filesModified: [String]
    let completionSource: String?
    let gitDiffStat: String?
    let released: Bool?
    let retained: Bool?
    let finishedAt: String?

    init(
        id: String,
        ticketID: String,
        assignmentID: String?,
        state: String,
        verifier: String,
        summary: String,
        evidence: [String: String]? = nil,
        filesModified: [String] = [],
        completionSource: String? = nil,
        gitDiffStat: String? = nil,
        released: Bool? = nil,
        retained: Bool? = nil,
        finishedAt: String? = nil
    ) {
        self.id = id
        self.ticketID = ticketID
        self.assignmentID = assignmentID
        self.state = state
        self.verifier = verifier
        self.summary = summary
        self.evidence = evidence
        self.filesModified = filesModified
        self.completionSource = completionSource
        self.gitDiffStat = gitDiffStat
        self.released = released
        self.retained = retained
        self.finishedAt = finishedAt
    }

    private struct EvidencePayload: Codable {
        let output: String?
        let completionSource: String?
        let gitDiffStat: String?
        let terminalOutput: String?
        let worktreePath: String?
        let filesModified: [String]?
        let released: Bool?
        let retained: Bool?

        enum CodingKeys: String, CodingKey {
            case output, released, retained
            case completionSource = "completion_source"
            case gitDiffStat = "git_diff_stat"
            case terminalOutput = "terminal_output"
            case worktreePath = "worktree_path"
            case filesModified = "files_modified"
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, state, verifier, summary, evidence
        case ticketID = "ticket_id"
        case assignmentID = "assignment_id"
        case finishedAt = "finished_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        ticketID = try c.decode(String.self, forKey: .ticketID)
        assignmentID = try c.decodeIfPresent(String.self, forKey: .assignmentID)
        state = try c.decode(String.self, forKey: .state)
        verifier = try c.decode(String.self, forKey: .verifier)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        finishedAt = try c.decodeIfPresent(String.self, forKey: .finishedAt)
        if let structured = try? c.decodeIfPresent(EvidencePayload.self, forKey: .evidence) {
            var flat: [String: String] = [:]
            if let output = structured.output { flat["output"] = output }
            if let src = structured.completionSource { flat["completion_source"] = src }
            if let diff = structured.gitDiffStat { flat["git_diff_stat"] = diff }
            if let term = structured.terminalOutput { flat["terminal_output"] = term }
            if let wt = structured.worktreePath { flat["worktree_path"] = wt }
            evidence = flat.isEmpty ? nil : flat
            filesModified = structured.filesModified ?? []
            completionSource = structured.completionSource
            gitDiffStat = structured.gitDiffStat
            released = structured.released
            retained = structured.retained
        } else {
            let flat = try? c.decodeIfPresent([String: String].self, forKey: .evidence)
            evidence = flat
            filesModified = []
            completionSource = flat?["completion_source"]
            gitDiffStat = flat?["git_diff_stat"]
            released = nil
            retained = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(ticketID, forKey: .ticketID)
        try c.encodeIfPresent(assignmentID, forKey: .assignmentID)
        try c.encode(state, forKey: .state)
        try c.encode(verifier, forKey: .verifier)
        try c.encode(summary, forKey: .summary)
        let payload = EvidencePayload(
            output: evidence?["output"],
            completionSource: completionSource ?? evidence?["completion_source"],
            gitDiffStat: gitDiffStat ?? evidence?["git_diff_stat"],
            terminalOutput: evidence?["terminal_output"],
            worktreePath: evidence?["worktree_path"],
            filesModified: filesModified.isEmpty ? nil : filesModified,
            released: released,
            retained: retained
        )
        try c.encode(payload, forKey: .evidence)
        try c.encodeIfPresent(finishedAt, forKey: .finishedAt)
    }

    var fullOutput: String {
        if let output = evidence?["output"], !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return output
        }
        return summary
    }
}

enum AdeckDaemonDAGValidationIssue: Equatable, Sendable {
    case duplicateTicketID(String)
    case missingDependency(ticketID: String, dependencyID: String)
    case selfDependency(String)
    case cycle([String])
}

struct AdeckDaemonDAGNodeLayout: Equatable, Sendable {
    let ticketID: String
    let column: Int
    let row: Int
}

enum AdeckDaemonDAG {
    struct OutlineRow: Equatable, Sendable {
        let ticket: AdeckDaemonTicket
        let depth: Int
    }

    static func outline(_ tickets: [AdeckDaemonTicket]) -> [OutlineRow] {
        let ids = Set(tickets.map(\.id))
        let children = Dictionary(grouping: tickets, by: { $0.parentID ?? "" })
        var visited: Set<String> = []
        var rows: [OutlineRow] = []
        func append(_ ticket: AdeckDaemonTicket, depth: Int) {
            guard visited.insert(ticket.id).inserted else { return }
            rows.append(OutlineRow(ticket: ticket, depth: depth))
            for child in children[ticket.id, default: []] {
                append(child, depth: depth + 1)
            }
        }
        for ticket in tickets where ticket.parentID == nil || !ids.contains(ticket.parentID ?? "") {
            append(ticket, depth: 0)
        }
        // Malformed lineage must not hide tickets or recurse indefinitely.
        for ticket in tickets where !visited.contains(ticket.id) { append(ticket, depth: 0) }
        return rows
    }

    static func validate(_ tickets: [AdeckDaemonTicket]) -> [AdeckDaemonDAGValidationIssue] {
        var issues: [AdeckDaemonDAGValidationIssue] = []
        let grouped = Dictionary(grouping: tickets, by: \.id)
        for id in grouped.keys.sorted() where grouped[id, default: []].count > 1 {
            issues.append(.duplicateTicketID(id))
        }
        let ids = Set(grouped.keys)
        for ticket in tickets {
            for dependency in ticket.dependencies {
                if dependency.ticketID == ticket.id {
                    issues.append(.selfDependency(ticket.id))
                } else if !ids.contains(dependency.ticketID) {
                    issues.append(.missingDependency(
                        ticketID: ticket.id, dependencyID: dependency.ticketID))
                }
            }
        }
        if let cycle = cycle(in: tickets, validIDs: ids) {
            issues.append(.cycle(cycle))
        }
        return issues
    }

    static func layout(_ tickets: [AdeckDaemonTicket]) -> [AdeckDaemonDAGNodeLayout] {
        let unique = Dictionary(tickets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ids = Set(unique.keys)
        var depth: [String: Int] = [:]
        var visiting: Set<String> = []

        func resolve(_ id: String) -> Int {
            if let value = depth[id] { return value }
            guard !visiting.contains(id), let ticket = unique[id] else { return 0 }
            visiting.insert(id)
            let dependencies = ticket.dependencies.map(\.ticketID).filter { ids.contains($0) && $0 != id }
            let value = dependencies.map(resolve).max().map { $0 + 1 } ?? 0
            visiting.remove(id)
            depth[id] = value
            return value
        }

        for id in unique.keys.sorted() { _ = resolve(id) }
        let columns = Dictionary(grouping: unique.keys, by: { depth[$0, default: 0] })
        return columns.keys.sorted().flatMap { column in
            columns[column, default: []].sorted().enumerated().map {
                AdeckDaemonDAGNodeLayout(ticketID: $0.element, column: column, row: $0.offset)
            }
        }
    }

    private static func cycle(in tickets: [AdeckDaemonTicket], validIDs: Set<String>) -> [String]? {
        let graph = Dictionary(
            tickets.map { ticket in
                (ticket.id, ticket.dependencies.map(\.ticketID).filter(validIDs.contains))
            },
            uniquingKeysWith: { first, _ in first }
        )
        var visited: Set<String> = []
        var stack: [String] = []
        var stacked: Set<String> = []

        func visit(_ id: String) -> [String]? {
            if let index = stack.firstIndex(of: id) {
                return Array(stack[index...]) + [id]
            }
            guard !visited.contains(id) else { return nil }
            visited.insert(id)
            stack.append(id)
            stacked.insert(id)
            defer {
                _ = stack.popLast()
                stacked.remove(id)
            }
            for dependency in graph[id, default: []].sorted() {
                if stacked.contains(dependency), let index = stack.firstIndex(of: dependency) {
                    return Array(stack[index...]) + [dependency]
                }
                if let found = visit(dependency) { return found }
            }
            return nil
        }

        for id in graph.keys.sorted() {
            if let found = visit(id) { return found }
        }
        return nil
    }
}
