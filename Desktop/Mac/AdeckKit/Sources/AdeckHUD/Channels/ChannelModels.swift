import Foundation
import AdeckCore

enum ChannelProviderID: String, Codable, CaseIterable, Hashable, Sendable {
    case weChat = "wechat"
}

struct ChannelConversationID: Codable, Hashable, Sendable {
    let provider: ChannelProviderID
    let chatID: String
    let threadID: String?

    var storageKey: String {
        [provider.rawValue, chatID, threadID ?? ""].joined(separator: "|")
    }
}

struct ChannelReplyTarget: Codable, Hashable, Sendable {
    let conversation: ChannelConversationID
    let messageID: String?
    let threadRootMessageID: String?
}

enum ChannelTaskContext {
    @TaskLocal static var replyTarget: ChannelReplyTarget?
}

public struct ChannelProcessIdentity: Equatable, Sendable {
    public let pid: Int
    public let executablePath: String?
    public let arguments: [String]

    public init(pid: Int, executablePath: String?, arguments: [String] = []) {
        self.pid = pid
        self.executablePath = executablePath
        self.arguments = arguments
    }
}

public struct ChannelAgentModelOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

public struct ChannelAgentSlashCommandOption: Hashable, Sendable {
    public let name: String
    public let description: String
    public let insertsSpace: Bool

    public init(name: String, description: String, insertsSpace: Bool = true) {
        self.name = name
        self.description = description
        self.insertsSpace = insertsSpace
    }
}

public struct ChannelAgentOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let models: [ChannelAgentModelOption]
    public let slashCommands: [ChannelAgentSlashCommandOption]

    public init(
        id: String,
        displayName: String,
        models: [ChannelAgentModelOption],
        slashCommands: [ChannelAgentSlashCommandOption] = []
    ) {
        self.id = id
        self.displayName = displayName
        self.models = models
        self.slashCommands = slashCommands
    }
}

public struct ChannelTerminalIdentity: Equatable, Sendable {
    public let surfaceID: String
    public let coreSurfaceID: String
    public let foregroundPID: Int
    public let executablePath: String?
    public let arguments: [String]
    public let processes: [ChannelProcessIdentity]
    public let title: String
    public let cwd: String?
    public let isRemoteSSH: Bool
    public let remoteHost: String?

    public init(
        surfaceID: String,
        coreSurfaceID: String,
        foregroundPID: Int,
        executablePath: String?,
        arguments: [String] = [],
        processes: [ChannelProcessIdentity] = [],
        title: String,
        cwd: String?,
        isRemoteSSH: Bool = false,
        remoteHost: String? = nil
    ) {
        self.surfaceID = surfaceID
        self.coreSurfaceID = coreSurfaceID
        self.foregroundPID = foregroundPID
        self.executablePath = executablePath
        self.arguments = arguments
        self.processes = processes
        self.title = title
        self.cwd = cwd
        self.isRemoteSSH = isRemoteSSH
        self.remoteHost = remoteHost
    }
}

public enum ChannelAgentExecutionMode: String, Sendable {
    case managed
    case autonomous = "default"
    case plan
    case chat
}

public struct ChannelAgentLaunchError: Error, Equatable, Sendable {
    public let code: String
    public let detail: String

    public init(code: String, detail: String) {
        self.code = code
        self.detail = detail
    }
}

public enum ChannelRemoteLaunchEvent: Equatable, Sendable {
    case delivered(surfaceID: String, remoteSessionID: String, agentID: String)
    case blockedPrompt(surfaceID: String, remoteSessionID: String, agentID: String, ruleID: String, screenTail: String)
    case timedOut(surfaceID: String, remoteSessionID: String, agentID: String, stage: String, screenTail: String)
    case submitFailed(surfaceID: String, remoteSessionID: String, agentID: String, reason: String)
}

public struct ChannelAgentLaunchRequest: Sendable {
    public let agentID: String
    public let modelID: String
    public let cwd: String
    public let executionMode: ChannelAgentExecutionMode?
    public let reasoningEffort: String?
    public let resumeSessionID: String?
    public let runContext: AgentRunContext?
    public let extraArguments: [String]
    public let environmentVariables: [String: String]
    public let hostInAdeckDaemon: Bool
    public let conversationID: String?
    public let runID: String?
    public let ticketID: String?
    public let dispatchID: String?
    public let taskTitle: String?
    public let remoteHost: String?

    public init(
        agentID: String,
        modelID: String,
        cwd: String,
        executionMode: ChannelAgentExecutionMode? = nil,
        reasoningEffort: String? = nil,
        resumeSessionID: String? = nil,
        runContext: AgentRunContext? = nil,
        extraArguments: [String] = [],
        environmentVariables: [String: String] = [:],
        hostInAdeckDaemon: Bool = false,
        conversationID: String? = nil,
        runID: String? = nil,
        ticketID: String? = nil,
        dispatchID: String? = nil,
        taskTitle: String? = nil,
        remoteHost: String? = nil
    ) {
        self.agentID = agentID
        self.modelID = modelID
        self.cwd = cwd
        self.executionMode = executionMode
        self.reasoningEffort = reasoningEffort
        self.resumeSessionID = resumeSessionID
        self.runContext = runContext
        self.extraArguments = extraArguments
        self.environmentVariables = environmentVariables
        self.hostInAdeckDaemon = hostInAdeckDaemon
        self.conversationID = conversationID
        self.runID = runID
        self.ticketID = ticketID
        self.dispatchID = dispatchID
        self.taskTitle = taskTitle
        self.remoteHost = remoteHost
    }
}

public struct ChannelTerminalQuestionAnswer: Equatable, Sendable {
    public let optionIndices: [Int]
    public let selectedLabels: [String]
    public let customText: String?
    public let isMultiSelect: Bool
    public let optionCount: Int

    public init(
        optionIndices: [Int],
        selectedLabels: [String] = [],
        customText: String? = nil,
        isMultiSelect: Bool = false,
        optionCount: Int = 0
    ) {
        self.optionIndices = optionIndices
        self.selectedLabels = selectedLabels
        self.customText = customText
        self.isMultiSelect = isMultiSelect
        self.optionCount = optionCount
    }
}

public enum ChannelTerminalQuestionSubmitResult: Equatable, Sendable {
    case submitted
    case rejected(code: String)
}

public enum ChannelRemoteActionOutcome: Sendable {
    case accepted(delivery: String)
    case rejected(code: String)
}

@MainActor
public final class ChannelIntegration {
    public var terminalIdentities: (() -> [ChannelTerminalIdentity])?
    public var sendAgentMessage: ((String, Int, Int, String) -> Bool)?
    /// Delivers a prompt to a live terminal Agent using the resolved submit key
    /// (`.enter`, `.tab`, `.altM`) with paste framing and post-send verification.
    public var deliverAgentMessage: ((String, Int, Int, String, AgentSubmitKey) -> Bool)?
    /// Visible screen text of the surface (core surface id, foreground PID,
    /// agent PID), or nil when screen perception is unavailable. The launch
    /// gate uses this to detect trust/login/menu blockers before delivering
    /// a pending task.
    public var readAgentScreen: ((String, Int, Int) -> String?)?
    /// Raw key bytes for a recognized launch prompt (a menu key or "\r").
    public var sendAgentKeys: ((String, Int, Int, String) -> Bool)?
    public var interruptAgent: ((String, Int, Int) -> Bool)?
    /// Switches the live agent's permission mode (`surfaceID`, `expectedForegroundPID`,
    /// `agentPID`, `agentSource`, `sessionID`, `mode`). Supported `mode` values are
    /// `"defaultMode"`, `"acceptEdits"`, `"plan"`, `"fullAccess"`, `"readOnly"`, or `"cycle"`.
    public var switchPermissionMode: ((String, Int, Int, String, String, String) -> Bool)?
    /// Submits structured answers to a live terminal-owned interactive question
    /// picker (such as Antigravity `ask_question` or non-blocking Claude Code
    /// `AskUserQuestion`) by driving the bound PTY cleanly.
    public var answerTerminalQuestion: ((String, Int, Int, String, String, [ChannelTerminalQuestionAnswer]) -> Bool)?
    /// Detailed variant of `answerTerminalQuestion` returning a structured
    /// rejection code (such as `"question_terminal_required"` or
    /// `"question_prompt_not_visible"`) when safe PTY replay cannot proceed.
    public var answerTerminalQuestionDetailed: ((String, Int, Int, String, String, [ChannelTerminalQuestionAnswer]) -> ChannelTerminalQuestionSubmitResult)?
    public var closeAgent: ((String, Int, Int) -> Bool)?
    /// Notifies the desktop host that a terminal surface's live conversation was
    /// explicitly reset (e.g. via `/clear`, `/new`, or `/reset`) so it can clear
    /// stale resumed-session metadata on the backing `SurfaceView`.
    public var onConversationReset: ((String) -> Void)?
    public var launchAgent: ((ChannelAgentLaunchRequest) -> String?)?
    public var launchAgentDetailed: ((ChannelAgentLaunchRequest) -> Result<String, ChannelAgentLaunchError>)?
    public var onRemoteLaunchEvent: ((ChannelRemoteLaunchEvent) -> Void)?
    public var availableAgents: (() -> [ChannelAgentOption])?
    public var availableDirectories: (() -> [String])?
    /// Invoked whenever a bound personal WeChat account receives a message.
    /// All WeChat messages route directly to AdeckDaemon.
    public var onWeChatInboundMessage: ((_ text: String, _ hasUnsupportedMedia: Bool) async -> Void)?

    public init() {}
}

struct ChannelAgentSnapshot: Identifiable, Sendable {
    let id: String
    let shortID: String
    let sessionID: String
    let hookSessionID: String?
    let source: String
    let displayName: String
    let title: String
    let cwd: String?
    let status: AgentStatus
    let surfaceID: String
    let coreSurfaceID: String
    let foregroundPID: Int
    let agentPID: Int
    let executablePath: String?
    let lastActivity: Date
    let lastAssistantMessage: String?
    let interrupted: Bool
    let isRemote: Bool
    let remoteHostId: String?
    let remoteHostName: String?

    init(
        id: String,
        shortID: String,
        sessionID: String,
        hookSessionID: String?,
        source: String,
        displayName: String,
        title: String,
        cwd: String?,
        status: AgentStatus,
        surfaceID: String,
        coreSurfaceID: String,
        foregroundPID: Int,
        agentPID: Int,
        executablePath: String?,
        lastActivity: Date,
        lastAssistantMessage: String?,
        interrupted: Bool,
        isRemote: Bool = false,
        remoteHostId: String? = nil,
        remoteHostName: String? = nil
    ) {
        self.id = id
        self.shortID = shortID
        self.sessionID = sessionID
        self.hookSessionID = hookSessionID
        self.source = source
        self.displayName = displayName
        self.title = title
        self.cwd = cwd
        self.status = status
        self.surfaceID = surfaceID
        self.coreSurfaceID = coreSurfaceID
        self.foregroundPID = foregroundPID
        self.agentPID = agentPID
        self.executablePath = executablePath
        self.lastActivity = lastActivity
        self.lastAssistantMessage = lastAssistantMessage
        self.interrupted = interrupted
        self.isRemote = isRemote
        self.remoteHostId = remoteHostId
        self.remoteHostName = remoteHostName
    }
}

extension AgentStatus {
    var channelLabel: String {
        switch self {
        case .idle: return L10n.shared["status_idle"]
        case .processing: return L10n.shared["status_processing"]
        case .running: return L10n.shared["status_running"]
        case .waitingApproval, .waitingQuestion: return L10n.shared["status_waiting"]
        case .errored: return L10n.shared["status_errored"]
        }
    }
}

struct ChannelPromptSnapshot: Identifiable, Sendable {
    enum Kind: String, Sendable {
        case permission
        case question
    }

    let id: UUID
    let shortID: String
    let kind: Kind
    let sessionID: String
    let agentShortID: String?
    let title: String
    let detail: String
    let options: [String]
    let isSecret: Bool
}
