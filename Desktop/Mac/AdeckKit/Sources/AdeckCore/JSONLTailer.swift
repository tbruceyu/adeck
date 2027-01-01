import Foundation

/// An ordered visible message carried inside `ConversationTailDelta`.
public struct ConversationTailMessage: Equatable, Sendable {
    public let isUser: Bool
    public let text: String
    public let timestamp: Date?

    public init(isUser: Bool, text: String, timestamp: Date? = nil) {
        self.isUser = isUser
        self.text = text
        self.timestamp = timestamp
    }
}

/// A delta emitted by `JSONLTailer` whenever `adeck-daemon`'s transcript tail
/// stream observes appended messages, titles, or turn lifecycle events.
public struct ConversationTailDelta: Equatable, Sendable {
    public let sessionId: String
    public let lastUserPrompt: String?
    public let lastAssistantMessage: String?
    public let messages: [ConversationTailMessage]
    public let latestTurnEvent: TranscriptTurnEvent?
    public let sessionTitle: String?
    public let sessionTitleSource: SessionTitleSource?
    public let titleUpdatedAfterLastPrompt: Bool

    public init(
        sessionId: String,
        lastUserPrompt: String?,
        lastAssistantMessage: String?,
        messages: [ConversationTailMessage] = [],
        latestTurnEvent: TranscriptTurnEvent? = nil,
        sessionTitle: String? = nil,
        sessionTitleSource: SessionTitleSource? = nil,
        titleUpdatedAfterLastPrompt: Bool = false
    ) {
        self.sessionId = sessionId
        self.lastUserPrompt = lastUserPrompt
        self.lastAssistantMessage = lastAssistantMessage
        self.messages = messages
        self.latestTurnEvent = latestTurnEvent
        self.sessionTitle = sessionTitle
        self.sessionTitleSource = sessionTitleSource
        self.titleUpdatedAfterLastPrompt = titleUpdatedAfterLastPrompt
    }

    /// A delta only carries signal when at least one field is non-nil or non-empty.
    public var isEmpty: Bool {
        lastUserPrompt == nil
            && lastAssistantMessage == nil
            && messages.isEmpty
            && latestTurnEvent == nil
            && sessionTitle == nil
    }
}

/// Thin SSE client subscribing to `adeck-daemon`'s canonical transcript tail
/// stream (`GET /v1/agent-core/transcript/tail-stream`) and stateless scanner
/// (`POST /v1/agent-core/transcript/tail-scan`).
///
/// All file watching, inode/truncation/Cursor-overwrite handling, bounded
/// partial-line buffering, and multi-agent JSONL lifecycle parsing live in the
/// Rust `adeck-daemon` (`adeck-agent-core::turn_state`) engine.
public final class JSONLTailer: @unchecked Sendable {
    public typealias DeltaHandler = @Sendable (ConversationTailDelta) -> Void

    /// Upper bound on any single buffered JSONL line forwarded to `adeck-daemon`.
    public static let defaultMaxLineBytes = 4 * 1024 * 1024

    private struct StreamDeltaEnvelope: Decodable {
        let sessionId: String
        let delta: AdeckDaemonTranscriptTailDelta

        enum CodingKeys: String, CodingKey {
            case sessionId = "session_id"
            case delta
        }
    }

    private final class Watch: @unchecked Sendable {
        let sessionId: String
        let generation: UInt64
        let filePath: String
        let detectsExistingTurnEvent: Bool
        let existingTurnEventSource: String?
        let maxLineBytes: Int

        private let stateLock = NSLock()
        private var task: URLSessionDataTask?
        private var isCancelled = false
        private var readySignaled = false
        let readySemaphore = DispatchSemaphore(value: 0)
        var sseBuffer = Data()
        var reconnectAttempt = 0

        init(
            sessionId: String,
            generation: UInt64,
            filePath: String,
            detectsExistingTurnEvent: Bool,
            existingTurnEventSource: String?,
            maxLineBytes: Int
        ) {
            self.sessionId = sessionId
            self.generation = generation
            self.filePath = filePath
            self.detectsExistingTurnEvent = detectsExistingTurnEvent
            self.existingTurnEventSource = existingTurnEventSource
            self.maxLineBytes = maxLineBytes
        }

        func setTask(_ newTask: URLSessionDataTask?) {
            stateLock.lock()
            let cancelled = isCancelled
            task = cancelled ? nil : newTask
            stateLock.unlock()
            if cancelled {
                newTask?.cancel()
            }
        }

        func markReady() {
            stateLock.lock()
            let shouldSignal = !readySignaled
            readySignaled = true
            stateLock.unlock()
            if shouldSignal {
                readySemaphore.signal()
            }
        }

        var cancelled: Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            return isCancelled
        }

        func cancel() {
            stateLock.lock()
            isCancelled = true
            let currentTask = task
            task = nil
            let shouldSignal = !readySignaled
            readySignaled = true
            stateLock.unlock()
            currentTask?.cancel()
            if shouldSignal {
                readySemaphore.signal()
            }
        }
    }

    private final class StreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var watchesByTaskID: [Int: Watch] = [:]
        weak var owner: JSONLTailer?

        func register(_ watch: Watch, for task: URLSessionDataTask) {
            lock.lock()
            watchesByTaskID[task.taskIdentifier] = watch
            lock.unlock()
        }

        func unregister(taskID: Int) -> Watch? {
            lock.lock()
            defer { lock.unlock() }
            return watchesByTaskID.removeValue(forKey: taskID)
        }

        private func watch(for taskID: Int) -> Watch? {
            lock.lock()
            defer { lock.unlock() }
            return watchesByTaskID[taskID]
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                watch(for: dataTask.taskIdentifier)?.markReady()
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard let watch = watch(for: dataTask.taskIdentifier), !watch.cancelled else { return }
            watch.sseBuffer.append(data)
            drainSSEFrames(for: watch)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let watch = unregister(taskID: task.taskIdentifier) else { return }
            watch.markReady()
            guard !watch.cancelled else { return }
            owner?.handleStreamDisconnected(watch: watch)
        }

        private func drainSSEFrames(for watch: Watch) {
            while let range = findEventDelimiter(in: watch.sseBuffer) {
                let frameData = Data(watch.sseBuffer[..<range.lowerBound])
                watch.sseBuffer.removeSubrange(..<range.upperBound)
                processSSEFrame(frameData, watch: watch)
            }
        }

        private func findEventDelimiter(in data: Data) -> Range<Data.Index>? {
            let lf = Data([0x0A, 0x0A])
            let crlf = Data([0x0D, 0x0A, 0x0D, 0x0A])
            let r1 = data.range(of: lf)
            let r2 = data.range(of: crlf)
            switch (r1, r2) {
            case let (a?, b?):
                return a.lowerBound <= b.lowerBound ? a : b
            case let (a?, nil):
                return a
            case let (nil, b?):
                return b
            case (nil, nil):
                return nil
            }
        }

        private func processSSEFrame(_ frameData: Data, watch: Watch) {
            guard let text = String(data: frameData, encoding: .utf8) else { return }
            var eventName = ""
            var dataLines: [String] = []
            for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
                let line = String(rawLine)
                if line.hasPrefix("event:") {
                    eventName = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("data:") {
                    var value = String(line.dropFirst(5))
                    if value.hasPrefix(" ") {
                        value.removeFirst()
                    }
                    dataLines.append(value)
                }
            }
            if eventName == "tail_ready" {
                watch.markReady()
                return
            }
            guard eventName == "tail_delta", !dataLines.isEmpty else { return }
            let joined = dataLines.joined(separator: "\n")
            guard let payloadData = joined.data(using: .utf8),
                  let env = try? JSONDecoder().decode(StreamDeltaEnvelope.self, from: payloadData) else {
                return
            }
            let mapped = JSONLTailer.conversationDelta(sessionId: env.sessionId, wire: env.delta)
            guard !mapped.isEmpty else { return }
            owner?.emitDelta(mapped, from: watch)
        }
    }

    private let queue: DispatchQueue
    private let maxLineBytes: Int
    private let onDelta: DeltaHandler
    private var watches: [String: Watch] = [:]
    private var sessionGenerations: [String: UInt64] = [:]
    private var nextGeneration: UInt64 = 1

    private let streamDelegate: StreamDelegate
    private let streamSession: URLSession

    public init(
        queue: DispatchQueue = DispatchQueue(label: "dev.adeck.hud.jsonl-tailer"),
        maxLineBytes: Int = JSONLTailer.defaultMaxLineBytes,
        onDelta: @escaping DeltaHandler
    ) {
        self.queue = queue
        self.maxLineBytes = max(1, maxLineBytes)
        self.onDelta = onDelta

        let delegate = StreamDelegate()
        let delegateQueue = OperationQueue()
        delegateQueue.name = "dev.adeck.hud.jsonl-tailer.sse"
        delegateQueue.maxConcurrentOperationCount = 1
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 32
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 86_400
        config.timeoutIntervalForResource = 86_400

        self.streamDelegate = delegate
        self.streamSession = URLSession(
            configuration: config,
            delegate: delegate,
            delegateQueue: delegateQueue
        )
        delegate.owner = self
    }

    deinit {
        for watch in watches.values {
            watch.cancel()
        }
        streamSession.invalidateAndCancel()
    }

    // MARK: - Public API

    public func attach(
        sessionId: String,
        filePath: String,
        detectsExistingTurnEvent: Bool = false,
        existingTurnEventSource: String? = nil
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.detachOnQueue(sessionId: sessionId)
            let generation = self.nextGeneration
            self.nextGeneration &+= 1
            self.sessionGenerations[sessionId] = generation
            self.attachOnQueue(
                sessionId: sessionId,
                filePath: filePath,
                generation: generation,
                detectsExistingTurnEvent: detectsExistingTurnEvent,
                existingTurnEventSource: existingTurnEventSource,
                waitForReady: true
            )
        }
    }

    public func detach(sessionId: String) {
        queue.async { [weak self] in
            self?.detachOnQueue(sessionId: sessionId)
        }
    }

    public func detachAll() {
        queue.async { [weak self] in
            guard let self else { return }
            self.sessionGenerations.removeAll()
            for key in Array(self.watches.keys) {
                self.cancelWatchOnQueue(sessionId: key)
            }
        }
    }

    public var activeSessionCount: Int {
        queue.sync { watches.count }
    }

    // MARK: - Watch lifecycle

    private func attachOnQueue(
        sessionId: String,
        filePath: String,
        generation: UInt64,
        detectsExistingTurnEvent: Bool,
        existingTurnEventSource: String?,
        waitForReady: Bool
    ) {
        guard sessionGenerations[sessionId] == generation else { return }
        guard FileManager.default.fileExists(atPath: filePath) else {
            sessionGenerations.removeValue(forKey: sessionId)
            return
        }

        let watch = Watch(
            sessionId: sessionId,
            generation: generation,
            filePath: filePath,
            detectsExistingTurnEvent: detectsExistingTurnEvent,
            existingTurnEventSource: existingTurnEventSource,
            maxLineBytes: maxLineBytes
        )
        watches[sessionId] = watch
        startStream(for: watch, waitForReady: waitForReady)
    }

    private func startStream(for watch: Watch, waitForReady: Bool) {
        guard !watch.cancelled else { return }
        guard let req = AdeckDaemonStoreClient.transcriptTailStreamRequest(
            sessionId: watch.sessionId,
            path: watch.filePath,
            source: watch.existingTurnEventSource,
            detectsExistingTurnEvent: watch.detectsExistingTurnEvent,
            maxLineBytes: watch.maxLineBytes
        ) else {
            scheduleReconnect(for: watch)
            return
        }
        let task = streamSession.dataTask(with: req)
        streamDelegate.register(watch, for: task)
        watch.setTask(task)
        task.resume()

        if waitForReady {
            _ = watch.readySemaphore.wait(timeout: .now() + 1.5)
        }
    }

    private func handleStreamDisconnected(watch: Watch) {
        queue.async { [weak self] in
            guard let self,
                  self.sessionGenerations[watch.sessionId] == watch.generation,
                  self.watches[watch.sessionId] === watch,
                  !watch.cancelled else {
                return
            }
            AdeckDaemonStoreClient.invalidateEndpointCache()
            self.scheduleReconnect(for: watch)
        }
    }

    private func scheduleReconnect(for watch: Watch) {
        watch.reconnectAttempt = min(watch.reconnectAttempt + 1, 5)
        let delayMs = min(2000, 150 * (1 << (watch.reconnectAttempt - 1)))
        queue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
            guard let self,
                  self.sessionGenerations[watch.sessionId] == watch.generation,
                  self.watches[watch.sessionId] === watch,
                  !watch.cancelled else {
                return
            }
            let replacement = Watch(
                sessionId: watch.sessionId,
                generation: watch.generation,
                filePath: watch.filePath,
                detectsExistingTurnEvent: watch.detectsExistingTurnEvent,
                existingTurnEventSource: watch.existingTurnEventSource,
                maxLineBytes: watch.maxLineBytes
            )
            replacement.reconnectAttempt = watch.reconnectAttempt
            self.watches[watch.sessionId] = replacement
            self.startStream(for: replacement, waitForReady: false)
        }
    }

    private func emitDelta(_ delta: ConversationTailDelta, from watch: Watch) {
        queue.async { [weak self] in
            guard let self,
                  self.sessionGenerations[watch.sessionId] == watch.generation,
                  self.watches[watch.sessionId] === watch,
                  !watch.cancelled else {
                return
            }
            watch.reconnectAttempt = 0
            self.onDelta(delta)
        }
    }

    private func cancelWatchOnQueue(sessionId: String) {
        guard let watch = watches.removeValue(forKey: sessionId) else { return }
        watch.cancel()
    }

    private func detachOnQueue(sessionId: String) {
        sessionGenerations.removeValue(forKey: sessionId)
        cancelWatchOnQueue(sessionId: sessionId)
    }

    private static func conversationDelta(
        sessionId: String,
        wire: AdeckDaemonTranscriptTailDelta
    ) -> ConversationTailDelta {
        ConversationTailDelta(
            sessionId: sessionId,
            lastUserPrompt: wire.lastUserPrompt,
            lastAssistantMessage: wire.lastAssistantMessage,
            messages: wire.messages.map {
                ConversationTailMessage(
                    isUser: $0.isUser,
                    text: $0.text,
                    timestamp: $0.timestampSecs.map { Date(timeIntervalSince1970: $0) }
                )
            },
            latestTurnEvent: wire.latestTurnEvent?.asTranscriptTurnEvent(),
            sessionTitle: wire.sessionTitle,
            sessionTitleSource: wire.sessionTitleSource.flatMap(SessionTitleSource.init(rawValue:)),
            titleUpdatedAfterLastPrompt: wire.titleUpdatedAfterLastPrompt
        )
    }

    // MARK: - Stateless Scanning (delegated to `adeck-daemon`)

    public struct ScanResult: Equatable {
        public struct Delta: Equatable {
            public var lastUserPrompt: String?
            public var lastAssistantMessage: String?
            public var messages: [ConversationTailMessage] = []
            public var latestTurnEvent: TranscriptTurnEvent?
            public var sessionTitle: String?
            public var sessionTitleSource: SessionTitleSource?
            public var titleUpdatedAfterLastPrompt: Bool = false
            public init() {}
            public var isEmpty: Bool {
                lastUserPrompt == nil
                    && lastAssistantMessage == nil
                    && messages.isEmpty
                    && latestTurnEvent == nil
                    && sessionTitle == nil
            }
        }
        public let delta: Delta
        public let trailingFragment: Data
    }

    /// Delegate newline-delimited JSONL scanning to `adeck-daemon`'s canonical
    /// `POST /v1/agent-core/transcript/tail-scan` endpoint.
    public static func scanLines(_ data: Data) -> ScanResult {
        guard !data.isEmpty,
              let wire = AdeckDaemonStoreClient.scanTranscriptTail(data: data) else {
            return ScanResult(delta: ScanResult.Delta(), trailingFragment: data)
        }
        let delta = decodeTailDelta(from: wire.delta)
        let trailing = Data(base64Encoded: wire.trailingFragmentBase64) ?? Data()
        return ScanResult(delta: delta, trailingFragment: trailing)
    }

    /// Delegate bounded file-tail scanning (`tailBytes` from EOF, resolving
    /// `<dir>/events.jsonl` when needed) to `adeck-daemon`'s canonical
    /// `POST /v1/agent-core/transcript/tail-scan` endpoint.
    public static func scanFileTail(
        path: String,
        tailBytes: Int = 65_536
    ) -> ScanResult.Delta {
        guard !path.isEmpty,
              let wire = AdeckDaemonStoreClient.scanTranscriptFileTail(
                  path: path,
                  tailBytes: tailBytes
              ) else {
            return ScanResult.Delta()
        }
        return decodeTailDelta(from: wire.delta)
    }

    private static func decodeTailDelta(
        from wire: AdeckDaemonTranscriptTailDelta
    ) -> ScanResult.Delta {
        var delta = ScanResult.Delta()
        delta.lastUserPrompt = wire.lastUserPrompt
        delta.lastAssistantMessage = wire.lastAssistantMessage
        delta.messages = wire.messages.map {
            ConversationTailMessage(
                isUser: $0.isUser,
                text: $0.text,
                timestamp: $0.timestampSecs.map { Date(timeIntervalSince1970: $0) }
            )
        }
        delta.latestTurnEvent = wire.latestTurnEvent?.asTranscriptTurnEvent()
        delta.sessionTitle = wire.sessionTitle
        delta.sessionTitleSource = wire.sessionTitleSource.flatMap(SessionTitleSource.init(rawValue:))
        delta.titleUpdatedAfterLastPrompt = wire.titleUpdatedAfterLastPrompt
        return delta
    }

    // MARK: - Lightweight In-Memory Hook Prompt Utilities

    public struct VisibleMessage: Equatable {
        public enum Role: Equatable {
            case user
            case assistant
        }

        public let role: Role
        public let text: String
    }

    public enum UserPromptProvenance: Equatable, Sendable {
        case unspecified
        case human
        case nonHuman
    }

    private static let humanPromptSources: Set<String> = [
        "typed",
        "queued",
        "suggestion_accepted",
    ]

    private static let nonHumanPromptSources: Set<String> = [
        "system",
        "sdk",
        "internal",
        "task_notification",
        "task-notification",
        "peer",
        "cron",
        "hook",
        "synthetic",
        "agent",
        "subagent",
    ]

    public static func userPromptProvenance(from dict: [String: Any]) -> UserPromptProvenance {
        var hasProvenance = false
        var explicitHumanOrigin = false

        if let origin = dict["origin"] {
            hasProvenance = true
            guard let origin = origin as? [String: Any],
                  origin["kind"] as? String == "human" else {
                return .nonHuman
            }
            explicitHumanOrigin = true
        }
        if let turnOrigin = dict["turnOrigin"] as? String {
            hasProvenance = true
            guard turnOrigin == "human" else { return .nonHuman }
        }
        if let promptSource = dict["promptSource"] as? String {
            hasProvenance = true
            let normalized = promptSource
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if nonHumanPromptSources.contains(normalized) {
                return .nonHuman
            }
            if !humanPromptSources.contains(normalized) && !explicitHumanOrigin {
                return .nonHuman
            }
        }
        return hasProvenance ? .human : .unspecified
    }

    public static func visibleMessage(
        from json: [String: Any],
        includeSidechain: Bool = false
    ) -> VisibleMessage? {
        if json["isMeta"] as? Bool == true ||
            (!includeSidechain && (json["isSidechain"] as? Bool == true || json["is_sidechain"] as? Bool == true)) ||
            json["renderedRole"] as? String == "system" ||
            json["toolUseResult"] != nil ||
            json["sourceToolAssistantUUID"] != nil {
            return nil
        }

        let kind: String
        if let type = json["type"] as? String {
            kind = type
        } else if let role = json["role"] as? String,
                  role == "user" || role == "assistant" {
            kind = role
        } else {
            return nil
        }

        let message = (json["message"] as? [String: Any]) ?? json

        switch kind {
        case "user", "USER_INPUT":
            let provenance = userPromptProvenance(from: json)
            guard provenance != .nonHuman || includeSidechain else { return nil }
            let hasProvenance = provenance == .human
            guard let rawText = extractText(from: message["content"]) else { return nil }
            if isClaudeLocalCommandText(rawText) { return nil }
            if let formattedCommand = formattedClaudeSlashCommandPrompt(rawText) {
                return VisibleMessage(role: .user, text: formattedCommand)
            }
            if !hasProvenance, isInternalUserText(rawText) { return nil }
            let text = stripPromptWrappers(rawText)
            guard !text.isEmpty else { return nil }
            if isClaudeLocalCommandText(text) { return nil }
            if !hasProvenance, isInternalUserText(text) { return nil }
            return VisibleMessage(role: .user, text: text)

        case "assistant", "PLANNER_RESPONSE":
            if let text = extractText(from: message["content"]) {
                return VisibleMessage(role: .assistant, text: text)
            }
            return nil

        default:
            return nil
        }
    }

    public static func codexEventMessage(from json: [String: Any]) -> VisibleMessage? {
        guard (json["type"] as? String) == "event_msg",
              let payload = json["payload"] as? [String: Any],
              let eventType = payload["type"] as? String else {
            return nil
        }

        switch eventType {
        case "user_message":
            guard let raw = payload["message"] as? String else { return nil }
            let text = stripPromptWrappers(raw)
            guard !text.isEmpty, !isInternalUserText(text) else { return nil }
            return VisibleMessage(role: .user, text: text)

        case "agent_message":
            guard let raw = payload["message"] as? String else { return nil }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return VisibleMessage(role: .assistant, text: text)

        case "item_completed":
            guard let item = payload["item"] as? [String: Any],
                  let itemType = item["type"] as? String else { return nil }
            let role: VisibleMessage.Role
            switch itemType {
            case "UserMessage": role = .user
            case "AgentMessage": role = .assistant
            default: return nil
            }
            var parts: [String] = []
            if let blocks = item["content"] as? [[String: Any]] {
                for block in blocks {
                    guard (block["type"] as? String)?.lowercased() == "text",
                          let raw = block["text"] as? String else { continue }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { parts.append(trimmed) }
                }
            } else if let raw = item["text"] as? String {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { parts.append(trimmed) }
            }
            let joined = parts.joined(separator: "\n")
            guard !joined.isEmpty else { return nil }
            if role == .user {
                let cleaned = stripPromptWrappers(joined)
                guard !cleaned.isEmpty, !isInternalUserText(cleaned) else { return nil }
                return VisibleMessage(role: .user, text: cleaned)
            }
            return VisibleMessage(role: .assistant, text: joined)

        case "task_complete":
            guard let raw = payload["last_agent_message"] as? String else { return nil }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return VisibleMessage(role: .assistant, text: text)

        default:
            return nil
        }
    }

    public static func stripPromptWrappers(_ text: String) -> String {
        var out = text
        var extractedQuery = false

        for (open, close) in [("<USER_REQUEST>", "</USER_REQUEST>"), ("<user_query>", "</user_query>")] {
            if let start = out.range(of: open) {
                if let end = out.range(of: close, range: start.upperBound..<out.endIndex) {
                    out = String(out[start.upperBound..<end.lowerBound])
                } else {
                    out = String(out[start.upperBound...])
                }
                extractedQuery = true
            }
        }

        if !extractedQuery {
            for (open, close) in [
                ("<timestamp>", "</timestamp>"),
                ("<image_files>", "</image_files>"),
                ("<attached_files>", "</attached_files>"),
                ("<user_info>", "</user_info>"),
            ] {
                while let start = out.range(of: open),
                      let end = out.range(of: close, range: start.upperBound..<out.endIndex) {
                    out.removeSubrange(start.lowerBound..<end.upperBound)
                }
            }
        }

        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let claudeLocalUICommands: Set<String> = [
        "/add-dir", "/agents", "/allowed-tools", "/bug", "/clear", "/color",
        "/compact", "/config", "/context", "/copy", "/cost", "/diff", "/doctor",
        "/effort", "/exit", "/export", "/extra-usage", "/fast", "/feedback",
        "/fork", "/help", "/hooks", "/ide", "/keybindings", "/login", "/logout",
        "/mcp", "/memory", "/model", "/output-style", "/permissions",
        "/plugin", "/privacy-settings", "/quit", "/rate-limit-options",
        "/release-notes", "/rename", "/resume", "/rewind", "/sandbox",
        "/stats", "/status", "/statusline", "/stickers", "/tasks",
        "/terminal-setup", "/theme", "/todos", "/upgrade", "/usage", "/vim",
        "/voice", "/worktree",
    ]

    private static let claudePromptCapableLocalCommands: Set<String> = [
        "/plan",
    ]

    public static func isClaudeLocalCommandText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if [
            "<local-command-stdout>",
            "<local-command-stderr>",
            "<local-command-caveat>",
        ].contains(where: { trimmed.hasPrefix($0) }) {
            return true
        }
        guard let parsed = parseClaudeCommandEnvelope(trimmed) else { return false }
        return isLocalOnlyClaudeCommand(parsed)
    }

    public static func isClaudePromptCapableCommandWithArgs(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = parseClaudeCommandEnvelope(trimmed),
              let args = parsed.args, !args.isEmpty else { return false }
        return claudePromptCapableLocalCommands.contains(parsed.name.lowercased())
    }

    public static func formattedClaudeSlashCommandPrompt(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = parseClaudeCommandEnvelope(trimmed) else { return nil }
        guard !isLocalOnlyClaudeCommand(parsed) else { return nil }
        if let args = parsed.args, !args.isEmpty {
            return "\(parsed.name) \(args)"
        }
        return parsed.name
    }

    private static func isLocalOnlyClaudeCommand(_ parsed: (name: String, args: String?)) -> Bool {
        let lower = parsed.name.lowercased()
        if claudeLocalUICommands.contains(lower) {
            return true
        }
        if claudePromptCapableLocalCommands.contains(lower) {
            return parsed.args == nil
        }
        return false
    }

    private static func parseClaudeCommandEnvelope(_ trimmed: String) -> (name: String, args: String?)? {
        guard trimmed.hasPrefix("<command-name>") || trimmed.hasPrefix("<command-message>") else {
            return nil
        }
        let name: String
        if let rawName = extractEnvelopeTag("command-name", in: trimmed)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawName.isEmpty {
            name = rawName.hasPrefix("/") ? rawName : "/\(rawName)"
        } else if let rawMsg = extractEnvelopeTag("command-message", in: trimmed)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawMsg.isEmpty {
            name = rawMsg.hasPrefix("/") ? rawMsg : "/\(rawMsg)"
        } else {
            return nil
        }
        let args = extractEnvelopeTag("command-args", in: trimmed)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (name, args?.isEmpty == true ? nil : args)
    }

    private static func extractEnvelopeTag(_ tag: String, in text: String) -> String? {
        let open = "<\(tag)>"
        let close = "</\(tag)>"
        guard let start = text.range(of: open)?.upperBound,
              let end = text.range(of: close, range: start..<text.endIndex)?.lowerBound else {
            return nil
        }
        return String(text[start..<end])
    }

    public static func isInternalUserText(_ text: String) -> Bool {
        if isClaudeLocalCommandText(text) { return true }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return [
            "<task-notification>",
            "<system-reminder>",
            "<system_reminder>",
            "<dynamic_tool_catalog>",
        ].contains { trimmed.hasPrefix($0) }
    }

    public static func extractText(from content: Any?) -> String? {
        if let raw = content as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let blocks = content as? [[String: Any]] {
            var parts: [String] = []
            for block in blocks {
                guard (block["type"] as? String) == "text" else { continue }
                if let text = block["text"] as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { parts.append(trimmed) }
                }
            }
            if parts.isEmpty { return nil }
            return parts.joined(separator: "\n")
        }
        return nil
    }
}
