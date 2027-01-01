import Foundation

/// Selects a status-card preview without changing the stored conversation.
public struct SessionCardPreview: Equatable, Sendable {
    public let text: String?
    public let isAnswer: Bool
    /// A single-line caption sourced from this session's actual user prompt.
    public let userPrompt: String?

    public init(session: SessionSnapshot) {
        let cleanedPrompt = session.lastUserPrompt
            .map(JSONLTailer.stripPromptWrappers)
            .flatMap { $0.isEmpty ? nil : $0 }
        let singleLinePrompt = cleanedPrompt?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        userPrompt = singleLinePrompt?.isEmpty == false ? singleLinePrompt : nil
        let answer = session.lastAssistantMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let errorMessage = session.lastErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        if session.status == .errored, let errorMessage, !errorMessage.isEmpty {
            text = errorMessage
            isAnswer = false
        } else if session.status == .idle, let answer, !answer.isEmpty {
            text = answer
            isAnswer = true
        } else {
            text = cleanedPrompt
            isAnswer = false
        }
    }

    public func lineLimit(isFirstCompletionPresentation: Bool) -> Int {
        isAnswer && isFirstCompletionPresentation ? 7 : 1
    }

    /// Formats preview text identically for collapsed and expanded card states so expanding
    /// never switches renderers or displays fewer characters than the collapsed preview.
    public static func renderedText(_ text: String, useMarkdown: Bool) -> AttributedString {
        useMarkdown
            ? ChatMessageTextFormatter.inlineMarkdown(text)
            : ChatMessageTextFormatter.literalText(text)
    }
}

/// Presentation-ready live summary of an active agent session for sidebar rows.
public struct AgentLiveSessionSummary: Equatable, Sendable {
    public let status: AgentStatus
    public let userPrompt: String?
    public let assistantPreview: String?
    public let currentTool: String?
    public let toolDescription: String?
    public let hasBackgroundTasks: Bool
    public let errorMessage: String?

    public init(session: SessionSnapshot) {
        let preview = SessionCardPreview(session: session)
        status = session.status
        userPrompt = preview.userPrompt
        assistantPreview = preview.isAnswer ? preview.text : nil
        let trimmedTool = session.currentTool?.trimmingCharacters(in: .whitespacesAndNewlines)
        currentTool = trimmedTool?.isEmpty == false ? trimmedTool : nil
        let trimmedDesc = session.toolDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
        toolDescription = trimmedDesc?.isEmpty == false ? trimmedDesc : nil
        hasBackgroundTasks = session.completionDeferredForBackgroundTasks
        let trimmedErr = session.lastErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        errorMessage = trimmedErr?.isEmpty == false ? trimmedErr : nil
    }

    public init(
        status: AgentStatus,
        userPrompt: String? = nil,
        assistantPreview: String? = nil,
        currentTool: String? = nil,
        toolDescription: String? = nil,
        hasBackgroundTasks: Bool = false,
        errorMessage: String? = nil
    ) {
        self.status = status
        self.userPrompt = userPrompt
        self.assistantPreview = assistantPreview
        self.currentTool = currentTool
        self.toolDescription = toolDescription
        self.hasBackgroundTasks = hasBackgroundTasks
        self.errorMessage = errorMessage
    }

    public var isActive: Bool {
        status.isActive
    }

    /// Preferred live tool text while the agent is executing a tool.
    public var activeToolText: String? {
        toolDescription ?? currentTool
    }
}

/// A completion gets one expanded preview per turn, not one per session lifetime.
public struct CompletionPreviewHistory: Sendable {
    private var presentedTurns: [String: Date] = [:]

    public init() {}

    public mutating func begin(sessionID: String, turnEndedAt: Date?) -> Bool {
        guard let turnEndedAt, presentedTurns[sessionID] != turnEndedAt else { return false }
        presentedTurns[sessionID] = turnEndedAt
        return true
    }
}
